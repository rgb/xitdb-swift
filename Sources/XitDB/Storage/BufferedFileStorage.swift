/// A storage that reads and writes a file through an in-memory buffer. This
/// is the storage to use for a database in a file.
///
/// Writes collect in the buffer and reach the file together, when the buffer
/// is flushed, instead of one system call at a time. A database flushes when
/// it commits. Bytes that were written and not flushed are lost if the
/// storage goes away, which is what should happen to a transaction that was
/// never committed.
///
/// The buffer is one window onto the file. It starts where the first write
/// lands and grows as writes continue from there. It is flushed and started
/// again when a write lands beyond its end or would grow it past
/// ``bufferLimit``. A write before the window goes straight to the file.
///
/// The storage opens its file itself and is the only thing that writes
/// through it: a file written by anything else while the window holds
/// bytes would lose them or keep stale ones.
///
/// A ``Snapshot`` of a database in this storage reads the file through the
/// file storage underneath, so the file stays open until the storage and
/// the last snapshot have gone. A lock is the storage's, and is let go when
/// the storage goes or is closed, whatever snapshots are left. Every byte a
/// snapshot reads is in the file: a commit flushes the window before it
/// rewrites the root header, and the window holds only what came after.
public final class BufferedFileStorage: WritableStorage {
    /// The file underneath, which a snapshot reads through.
    let file: FileStorage

    // The window's two properties are looked at by every read, before the
    // file is: the window holds what is not yet written. The run-time check
    // of exclusive access on them was two checks a read, half of what a
    // read through a buffered file cost over one through its file (brief
    // 36, part one). The check is off for the two, as it is for the memory
    // storage's buffer, which makes every use of them `unsafe` to the
    // compiler.
    //
    // Safe: what the check catches is an access to one of them that begins
    // while another one, a modification, is still going on on the same
    // thread. Every modification is in a method below and lasts only while
    // that method runs `MemoryBuffer` code (a write into the window, a cut
    // of it, its emptying) or is a plain store, of a number or of a whole
    // window put aside or back; none of that
    // takes a closure or calls anything of the caller's. The one access
    // that lasts across other code is the READ of the window in
    // `flush()`, while the write to the file runs, which reaches neither
    // property. So no access can begin while a modification is in
    // progress. (The check says nothing about two threads; the class is
    // not `Sendable`.)

    /// The window: bytes written and not yet flushed, which belong in the
    /// file from `memoryPosition` on.
    @exclusivity(unchecked) private(set) var memory = MemoryBuffer()

    /// Where in the file the window starts. It keeps its value while the
    /// window is empty, and can then be beyond the end of the file.
    @exclusivity(unchecked) private(set) var memoryPosition: UInt64 = 0

    /// The file's length, cached so that `length` need not ask the
    /// operating system each time. Another process may write to the file
    /// whenever this one is not, so it is only kept while this storage is
    /// writing, and it is dropped whenever the buffer is flushed.
    private(set) var fileLength: UInt64?

    /// While a replacement is under way, the window as it was when the
    /// replacement began, with its place: what the old file had not been
    /// given yet. After a commit whose flush failed that is the commit's
    /// root header, which is the commit; it is put back if the
    /// replacement is given up, and dropped when the new file has the
    /// name. `nil` when no replacement is under way, and that is how
    /// ``abandonReplacement()`` knows that there is nothing to go back to.
    private var windowOfTheOldFile: (memory: MemoryBuffer, position: UInt64)?

    /// The most bytes the buffer holds before it is flushed.
    public let bufferLimit: UInt64

    /// The buffer limit used when none is given: 2 MiB.
    public static let defaultBufferLimit: UInt64 = 2 * 1024 * 1024

    /// Puts a buffer in front of a file storage. Package-level: the tests
    /// use it to put their own calls on the file, and the benchmark to
    /// count them; a client opens the file through
    /// ``init(path:access:durability:lock:reading:bufferLimit:)``, so that nothing
    /// else can write through it.
    ///
    /// - Parameters:
    ///   - file: The storage to buffer. Nothing else may write through it
    ///     afterwards.
    ///   - bufferLimit: The most bytes to hold before flushing. A write
    ///     larger than this goes straight to the file.
    package init(_ file: FileStorage, bufferLimit: UInt64 = BufferedFileStorage.defaultBufferLimit) {
        self.file = file
        self.bufferLimit = bufferLimit
    }

    /// Opens a file as a buffered storage.
    ///
    /// - Parameters:
    ///   - path: The path of the file.
    ///   - access: Whether the file must exist, and whether to create or
    ///     empty it.
    ///   - durability: How far to go to put a commit on the disk.
    ///   - lock: The advisory lock to take on the file, or
    ///     ``FileLock/unlocked`` for none.
    ///   - reading: How the file is read, by file calls or through a
    ///     memory map, as
    ///     ``FileStorage/init(path:access:durability:lock:reading:)``
    ///     says, with what a map asks of the file and of the lock. What the
    ///     buffer holds is read from the buffer either way.
    ///
    ///     With the map, a file that something shortens ends the process:
    ///     a read of a part that is no longer there is not an error but a
    ///     signal. The library does not shorten a file below what is
    ///     committed. A program that shortens or rewrites the file in
    ///     place does, and so does your own call of ``truncate(to:)`` below
    ///     what a ``Snapshot`` reads while it is being read on another
    ///     thread: replace such a file by a new file and a rename, never
    ///     in place. The same holds for a volume that goes away, and on
    ///     iOS for a file whose data protection makes it unreadable while
    ///     the device is locked.
    ///   - bufferLimit: The most bytes to hold before flushing.
    /// - Throws: ``XitDBError/memoryMapNeedsLock`` if the map is asked for
    ///   without the lock it needs, before the file is opened;
    ///   ``XitDBError/lockHeld`` if another opener's lock keeps out the one
    ///   asked for; ``XitDBError/storageFailure(errno:)`` if the file
    ///   cannot be opened. A path with a NUL byte in it is refused with
    ///   `EINVAL`, rather than opening the file that the part before the
    ///   NUL names.
    public convenience init(
        path: String,
        access: FileAccess,
        durability: Durability = .full,
        lock: FileLock = .unlocked,
        reading: FileReading = .fileCalls,
        bufferLimit: UInt64 = BufferedFileStorage.defaultBufferLimit
    ) throws(XitDBError) {
        self.init(
            try FileStorage(
                path: path, access: access, durability: durability, lock: lock, reading: reading),
            bufferLimit: bufferLimit
        )
    }

    /// How the storage was asked to read its file:
    /// ``FileStorage/requestedReading``
    /// of the file storage underneath.
    public var requestedReading: FileReading {
        file.requestedReading
    }

    /// Whether the storage's reads of the file go through a memory map:
    /// ``FileStorage/isMemoryMapped`` of the file storage underneath. What
    /// the buffer holds is read from the buffer either way.
    public var isMemoryMapped: Bool {
        file.isMemoryMapped
    }

    /// Reads the bytes that start at `offset` into a part of `buffer`, as
    /// many as fit there, taking them from the storage's own buffer where it
    /// holds them and from the file elsewhere.
    ///
    /// - Parameters:
    ///   - buffer: Where to put the bytes.
    ///   - range: The part of `buffer` to read into, which must lie within
    ///     it.
    ///   - offset: The position of the first byte to read.
    /// - Returns: The number of bytes read, which is less than `range.count`
    ///   only when the storage ends first.
    /// - Throws: ``XitDBError/storageFailure(errno:)`` if reading the file
    ///   fails; ``XitDBError/storageClosed`` after ``close()``.
    public func read(
        into buffer: inout MutableSpan<UInt8>,
        range: Range<Int>,
        at offset: UInt64
    ) throws(XitDBError) -> Int {
        precondition(range.lowerBound >= 0 && range.upperBound <= buffer.count, "the range is out of bounds")
        var total = 0
        while total < range.count {
            let (position, overflow) = offset.addingReportingOverflow(UInt64(total))
            if overflow { break }
            let remaining = range.count - total
            let destination = range.lowerBound + total
            let windowEnd = unsafe memoryPosition + UInt64(memory.count)

            if unsafe position >= memoryPosition && position < windowEnd {
                // from the window
                let read = unsafe memory.read(
                    into: &buffer,
                    range: destination..<range.upperBound,
                    at: position - memoryPosition
                )
                // The window holds at least one byte at this position, so
                // this cannot be zero. Stopping is better than looping if it
                // ever is.
                if read == 0 { break }
                total += read
                continue
            }

            // from the file, stopping where the window starts
            let wanted =
                unsafe position < memoryPosition
                ? Int(min(UInt64(remaining), memoryPosition - position))
                : remaining
            let read = try file.read(into: &buffer, range: destination..<(destination + wanted), at: position)
            total += read
            if read == wanted { continue }

            // The file ended. If the window starts beyond the end of the file
            // and holds bytes, the storage goes on: the gap up to the window
            // will be zeros once the window is flushed, so it reads as zeros
            // now, as in Zig since `2b8a980`, which reported the end of the
            // stream here until then.
            guard unsafe position < memoryPosition && memory.count > 0 else { break }
            for index in (destination + read)..<(destination + wanted) {
                buffer[index] = 0
            }
            total += wanted - read
        }
        return total
    }

    /// The length of the storage: the file's length, or the end of the
    /// buffered bytes if that is further.
    ///
    /// - Throws: ``XitDBError/storageFailure(errno:)`` if the file's length
    ///   cannot be read; ``XitDBError/storageClosed`` after ``close()``.
    public var length: UInt64 {
        get throws(XitDBError) {
            // `??` would lose the typed error.
            let fileLength: UInt64
            if let known = self.fileLength {
                fileLength = known
            } else {
                fileLength = try file.length
            }
            // A failed write or a rollback can leave an empty window positioned
            // beyond the end of the file.
            if unsafe memory.count == 0 { return fileLength }
            return unsafe max(memoryPosition + UInt64(memory.count), fileLength)
        }
    }

    /// Writes `bytes` at `offset`, into the buffer if they continue or fall
    /// inside it and to the file otherwise.
    ///
    /// - Parameters:
    ///   - bytes: The bytes to write.
    ///   - offset: The position of the first byte written.
    /// - Throws: ``XitDBError/storageFailure(errno:)`` if the buffer had to
    ///   be flushed or the bytes written to the file, and that failed. Also,
    ///   at once and without buffering anything, for bytes that would lie
    ///   beyond the largest offset a file can have: the same error, at the
    ///   same moment, as ``FileStorage`` gives. ``XitDBError/storageClosed``
    ///   after ``close()``, with nothing buffered.
    public func write(_ bytes: Span<UInt8>, at offset: UInt64) throws(XitDBError) {
        guard bytes.count > 0 else { return }
        // Zig accepts these writes into the buffer and fails when it flushes.
        try file.checkWritable(bytes, at: offset)
        let count = UInt64(bytes.count)
        let end = offset + count

        // The buffer is one contiguous window of the file that starts at
        // `memoryPosition`. Start a new window at this write if the buffer
        // is empty, the write is beyond the end of the window, or the write
        // would grow the window beyond the limit.
        let bufferSize = unsafe UInt64(memory.count)
        if unsafe bufferSize == 0
            || offset > memoryPosition + bufferSize
            || (offset >= memoryPosition && offset - memoryPosition + count > bufferLimit)
        {
            try flush()
            unsafe memoryPosition = offset
        }

        if unsafe offset >= memoryPosition && offset - memoryPosition + count <= bufferLimit {
            // into the buffer
            try unsafe memory.write(bytes, at: offset - memoryPosition)
        } else {
            // to the file. A direct write that overlaps the buffered bytes
            // would be overwritten by a later flush of what the buffer holds
            // for the same place, so flush first.
            if unsafe offset < memoryPosition + UInt64(memory.count) && end > memoryPosition {
                try flush()
            }
            try writeToFile(bytes, at: offset)
        }

        // The file's length is cached only after a write that succeeded, as
        // the original does since `9e83ab5`: a write that fails may leave
        // nothing to flush, and then nothing would clear a length cached
        // before it.
        if fileLength == nil {
            fileLength = try file.length
        }
    }

    /// Cuts the storage down to `length` bytes.
    ///
    /// Buffered bytes beyond the new end are discarded, not flushed. A
    /// rollback must not depend on writing the data it is throwing away,
    /// because that write may be the one that failed, on a full disk for
    /// example.
    ///
    /// - Parameter length: The new length in bytes.
    /// A length below what a ``Snapshot`` reads takes those bytes from
    /// under it, as ``FileStorage/truncate(to:)`` says, with what that
    /// means where the file is read through a memory map.
    ///
    /// - Throws: ``XitDBError/invalidLength`` if `length` is larger than the
    ///   storage's length, or ``XitDBError/storageFailure(errno:)`` if the
    ///   file cannot be shortened; ``XitDBError/storageClosed`` after
    ///   ``close()``.
    public func truncate(to length: UInt64) throws(XitDBError) {
        guard length <= (try self.length) else { throw .invalidLength }
        let bufferSize = unsafe UInt64(memory.count)
        if unsafe length <= memoryPosition {
            unsafe memory.removeAll()
        } else if unsafe length < memoryPosition + bufferSize {
            try unsafe memory.truncate(to: length - memoryPosition)
        }
        fileLength = nil
        // This can lengthen the file: when the window started beyond the end
        // of the file, the gap before it becomes part of the file here.
        try file.resize(to: length)
    }

    /// A read of the stream of committed bytes
    /// (``FileStorage/readForStream(into:range:at:)``): what is committed
    /// is in the file, before the window, and is read as the file reads a
    /// stream; a read that reaches the window is an ordinary read.
    func readForStream(
        into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at offset: UInt64
    ) throws(XitDBError) -> Int {
        let (end, overflow) = offset.addingReportingOverflow(UInt64(range.count))
        if unsafe memory.count == 0 || (!overflow && end <= memoryPosition) {
            return try file.readForStream(into: &buffer, range: range, at: offset)
        }
        return try read(into: &buffer, range: range, at: offset)
    }

    // MARK: Replacing the file

    /// Whether a replacement of the file underneath has begun and not ended.
    var isReplacing: Bool { file.isReplacing }

    /// Whether the path the file was opened with still leads to it
    /// (``FileStorage/leadsToItsFile()``).
    func leadsToItsFile() throws(XitDBError) -> Bool {
        try file.leadsToItsFile()
    }

    /// Whether the path this storage was opened with still leads to the
    /// file the storage reads: ``FileStorage/isStillAtPath`` of the file
    /// storage underneath. `false` means that another file has been given
    /// the name, or none has it, and that opening the path again would not
    /// give the file this storage reads. It says where the path leads, and
    /// not whether the file changed.
    ///
    /// - Throws: ``XitDBError/storageFailure(errno:)`` if the system cannot
    ///   be asked about the open file or about the path;
    ///   ``XitDBError/storageClosed`` after ``close()``.
    public var isStillAtPath: Bool {
        get throws(XitDBError) {
            try file.isStillAtPath
        }
    }

    /// Begins the replacement of the file underneath by a new one
    /// (``FileStorage/beginReplacement()``). What the window holds was to go
    /// into the old file, which does not get it now: the window is put
    /// aside with its place, and an empty one takes the new file's bytes.
    /// It is not thrown away, because it can hold a commit: the root
    /// header of a commit whose flush failed is here and nowhere else, and
    /// a replacement that is given up must leave the old file's database
    /// with that commit, as it was.
    func beginReplacement() throws(XitDBError) {
        try file.beginReplacement()
        windowOfTheOldFile = unsafe (memory: memory, position: memoryPosition)
        unsafe memory = MemoryBuffer()
        unsafe memoryPosition = 0
        fileLength = nil
    }

    /// Ends a replacement by giving the new file the old one's name
    /// (``FileStorage/commitReplacement()``), with the window written out
    /// first. Once the new file has the name, what was put aside for the
    /// old file is dropped, whether or not the directory's sync after it
    /// passed: the old file is no longer the database.
    func commitReplacement() throws(XitDBError) {
        try flush()
        defer {
            if !file.isReplacing { windowOfTheOldFile = nil }
        }
        try file.commitReplacement()
    }

    /// Ends a replacement by going back to the old file
    /// (``FileStorage/abandonReplacement()``). What the window holds was to
    /// go into the new file, and is thrown away with it; the window put
    /// aside when the replacement began is put back, at its place, so
    /// that the storage holds for the old file what it held. Nothing where
    /// no replacement is under way, which is where no window is kept
    /// aside: one is kept from a replacement's beginning to its end and
    /// at no other time.
    func abandonReplacement() {
        guard let kept = windowOfTheOldFile else { return }
        unsafe memory = kept.memory
        unsafe memoryPosition = kept.position
        windowOfTheOldFile = nil
        fileLength = nil
        file.abandonReplacement()
    }

    /// Writes the buffered bytes to the file and empties the buffer.
    ///
    /// - Throws: ``XitDBError/storageFailure(errno:)`` if writing fails. The
    ///   bytes stay in the buffer, and a later flush tries again.
    ///   ``XitDBError/storageClosed`` after ``close()``.
    public func flush() throws(XitDBError) {
        fileLength = nil
        if unsafe memory.count > 0 {
            let position = unsafe memoryPosition
            try unsafe memory.withBytes { (bytes: Span<UInt8>) throws(XitDBError) in
                try writeToFile(bytes, at: position)
            }
            unsafe memory.removeAll()
        }
        // Nothing of the file's own to do, but for a storage that was
        // closed, which says so.
        try file.flush()
    }

    /// Flushes, then asks the operating system to put the file's data on the
    /// disk, as far as the file storage's durability level calls for; after
    /// a root header, with the sync of the file's directory where a full
    /// copy onto the file has left one owed (``FileStorage/sync(_:)``).
    ///
    /// - Parameter point: Which of a commit's two syncs this is.
    /// - Throws: ``XitDBError/storageFailure(errno:)`` if flushing or syncing
    ///   fails; ``XitDBError/storageClosed`` after ``close()``.
    public func sync(_ point: SyncPoint) throws(XitDBError) {
        try flush()
        try file.sync(point)
    }

    /// Closes the storage, which gives up its file now: ``FileStorage/close()``
    /// of the file storage underneath, with everything said there.
    ///
    /// What the buffer holds and has not yet written to the file is
    /// dropped, as it is when a process ends: flush first to keep it. A
    /// commit whose call returned has flushed already; one whose call
    /// threw ``XitDBError/commitNotSynced(_:)`` may have left its root
    /// header here, which only a flush puts in the file. The lock is let
    /// go at once, and every
    /// later read and write throws ``XitDBError/storageClosed``, of the
    /// storage and through a database opened over it and what was made
    /// from that database. A
    /// ``Snapshot`` taken before goes on reading its commit, and keeps the
    /// file open until the last one goes. Closing twice does nothing more.
    ///
    /// - Returns: `true` if the file is closed as the call returns, and
    ///   `false` if a snapshot holds it open still.
    @discardableResult
    public func close() -> Bool {
        unsafe memory.removeAll()
        unsafe memoryPosition = 0
        windowOfTheOldFile = nil
        fileLength = nil
        return file.close()
    }

    private func writeToFile(_ bytes: Span<UInt8>, at position: UInt64) throws(XitDBError) {
        // If the write fails partway, the file's length is unknown.
        let known = fileLength
        fileLength = nil
        try file.write(bytes, at: position)
        if let known {
            fileLength = max(known, position + UInt64(bytes.count))
        }
    }
}

@available(*, unavailable, message: "a buffered file storage is used from one thread at a time")
extension BufferedFileStorage: Sendable {}
