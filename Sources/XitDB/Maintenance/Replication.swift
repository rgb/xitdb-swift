// Replication: bringing a replica up to date by copying the bytes it does
// not have. Committed bytes never change except for the root header, so a
// replica that holds a prefix of the source needs only what follows it;
// one of another file, or one that has diverged, is replaced from zero.
// Zig's replicaState, replicationStart, readCommitted and applyReplicated.

/// What a replica sends its source, so that the source knows which bytes
/// to send back: see ``Database/replicationStart(for:)``.
public struct ReplicaState: Sendable, Equatable {
    /// The replica's committed size.
    public var committedSize: UInt64

    /// The checksum of the trailer that ends the replica's committed bytes.
    /// It covers the file ID and the commit's random ID, so it identifies
    /// both the file and the history that led to the commit.
    public var checksum: UInt64

    /// A state from its two values, as received over a wire.
    public init(committedSize: UInt64, checksum: UInt64) {
        self.committedSize = committedSize
        self.checksum = checksum
    }
}

/// Where ``Database/readCommitted(from:to:into:)-(_,_,Sink)`` writes the bytes it
/// reads, a chunk at a time: a growing buffer, a file, a socket.
///
/// A sink may throw any error; the call that was writing to it carries the
/// error as ``XitDBError/callerError(_:)``. ``ArrayByteSink`` collects the
/// bytes in memory.
public protocol ByteSink {
    /// Takes the next bytes.
    mutating func write(_ bytes: Span<UInt8>) throws
}

/// Where ``Database/applyReplicated(at:from:count:)`` reads the bytes it
/// writes, a chunk at a time.
///
/// A source may throw any error; the call that was reading from it carries
/// the error as ``XitDBError/callerError(_:)``. ``ArrayByteSource`` reads
/// from bytes in memory.
public protocol ByteSource {
    /// Fills `buffer` with the next bytes, as many as it has at hand, and
    /// returns how many: fewer than the buffer holds when fewer are at
    /// hand, as a socket gives them, and zero only when they have run out.
    /// A count larger than the buffer is an error of the source's, which
    /// the sync reports as ``XitDBError/endOfStream``.
    mutating func read(into buffer: inout MutableSpan<UInt8>) throws -> Int
}

/// A sink that collects the bytes in memory, in order: what a source sends
/// when the bytes are to be kept whole. For bytes read straight into an
/// array in one copy, ``Database/readCommitted(from:to:into:)-(_,_,[UInt8])``
/// takes the array itself.
public struct ArrayByteSink: ByteSink, Sendable {
    /// The bytes taken so far.
    public var bytes: [UInt8]

    /// A sink that appends to `bytes`.
    public init(_ bytes: [UInt8] = []) {
        self.bytes = bytes
    }

    /// Appends the bytes.
    public mutating func write(_ bytes: Span<UInt8>) {
        self.bytes.append(bytesOf: bytes)
    }
}

/// A source over bytes in memory, read from the start: what a replica
/// applies when the bytes arrived whole.
public struct ArrayByteSource: ByteSource, Sendable {
    private let bytes: [UInt8]
    private var position = 0

    /// A source over `bytes`.
    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// Fills `buffer` with the next bytes, as many as are left.
    public mutating func read(into buffer: inout MutableSpan<UInt8>) -> Int {
        let count = min(buffer.count, bytes.count - position)
        buffer.copyBytes(from: bytes.span, at: position, count: count)
        position += count
        return count
    }
}

extension Database {
    /// This database's ``ReplicaState``: its committed size and the
    /// checksum of the trailer that ends it.
    ///
    /// A database without a first commit, which is what a sync from 0 that
    /// did not finish leaves, has a state of its own: a committed size of
    /// zero and a checksum of zero. A source answers 0 to it, so the next
    /// sync replaces the database.
    ///
    /// - Throws: What ``committedSize`` throws, for a database that has a
    ///   first commit: it must check out to have a state.
    public var replicaState: ReplicaState {
        get throws(XitDBError) {
            // a full copy that didn't finish has no first commit
            if try reader.recordedSize() == 0 { return ReplicaState(committedSize: 0, checksum: 0) }
            let committedSize = try reader.committedSize
            return ReplicaState(
                committedSize: committedSize, checksum: try reader.rootTrailer(endingAt: committedSize).checksum)
        }
    }

    /// Where to start sending committed bytes to a replica in `state`: its
    /// committed size if its bytes are a prefix of this database, or 0 if
    /// it must be replaced, because it is a replica of another file or has
    /// diverged from this one.
    ///
    /// A state is never an error: a size beyond this database's, or one
    /// where no trailer with that checksum ends, gives 0.
    ///
    /// - Throws: What ``committedSize`` throws, and the storage's errors.
    public func replicationStart(for state: ReplicaState) throws(XitDBError) -> UInt64 {
        if state.committedSize > (try reader.committedSize) { return 0 }
        let trailer: RootTrailer
        do throws(XitDBError) {
            trailer = try reader.rootTrailer(endingAt: state.committedSize)
        } catch {
            switch error {
            case .invalidDatabase, .invalidEnumTag: return 0
            default: throw error
            }
        }
        return trailer.checksum == state.checksum ? state.committedSize : 0
    }

    /// Writes the committed bytes from `start` up to `end` to `sink`, a
    /// chunk at a time.
    ///
    /// `start` is usually from ``replicationStart(for:)``, and `end` cannot
    /// be past ``committedSize``. Committed bytes never change except for
    /// the root header's committed size, so from 0 a committed size that
    /// matches `end` is written in place of the file's, which makes the
    /// bytes a complete database by themselves, of the format version this
    /// database has. From anywhere else the bytes are sent as they are.
    ///
    /// - Throws: ``XitDBError/invalidRange`` if `start` is past `end`, `end`
    ///   past the committed size, or `start` inside the root header;
    ///   ``XitDBError/invalidDatabase`` if no trailer ends at `end`, which
    ///   is only checked from 0; ``XitDBError/endOfStream`` if the storage
    ///   ends before `end`; the storage's errors; and the sink's, carried as
    ///   ``XitDBError/callerError(_:)``.
    public func readCommitted<Sink: ByteSink>(from start: UInt64, to end: UInt64, into sink: inout Sink)
        throws(XitDBError)
    {
        try checkRange(from: start, to: end)
        if start == 0 {
            // the bytes must end with a trailer
            _ = try reader.rootTrailer(endingAt: end)
            let header = self.header
            try stream(from: 0, to: header.fileSizePosition, into: &sink)
            let bytes = InlineArray<8, UInt8> { (output: inout OutputSpan<UInt8>) in output.appendBigEndian(end) }
            try XitDBError.carryingAll { try sink.write(bytes.span) }
            try stream(from: header.dataStart, to: end, into: &sink)
        } else {
            try stream(from: start, to: end, into: &sink)
        }
    }

    /// Appends the committed bytes from `start` up to `end` to `bytes`:
    /// ``readCommitted(from:to:into:)-(_,_,Sink)`` for an array, which knows how many
    /// bytes are coming, makes room for them once, and has them read
    /// straight into it, in one copy.
    ///
    /// - Throws: What ``readCommitted(from:to:into:)-(_,_,Sink)`` throws.
    public func readCommitted(from start: UInt64, to end: UInt64, into bytes: inout [UInt8]) throws(XitDBError) {
        try checkRange(from: start, to: end)
        // the bytes must end with a trailer
        if start == 0 { _ = try reader.rootTrailer(endingAt: end) }

        let first = bytes.count
        bytes.append(contentsOf: repeatElement(0, count: Int(end - start)))
        var span = bytes.mutableSpan
        let read = try storage.readForStream(into: &span, range: first..<(first + Int(end - start)), at: start)
        guard read == Int(end - start) else { throw .endOfStream }
        if start == 0 {
            // the committed size that matches `end`, in place of the file's
            let size = InlineArray<8, UInt8> { (output: inout OutputSpan<UInt8>) in output.appendBigEndian(end) }
            span.copyBytes(from: size.span, count: 8, to: first + Int(header.fileSizePosition))
        }
    }

    /// The checks of `readCommitted`'s range, in Zig's order: a start past
    /// the end is refused before the committed size is read, so that a
    /// replica with no database behind it reports the range and not its
    /// own state.
    ///
    /// - Throws: `invalidRange`, or what ``committedSize`` throws.
    private func checkRange(from start: UInt64, to end: UInt64) throws(XitDBError) {
        if start > end { throw .invalidRange }
        if end > (try reader.committedSize) { throw .invalidRange }
        if start > 0 && start < header.dataStart { throw .invalidRange }
    }

    /// The committed bytes from `start` up to `end`, in memory.
    ///
    /// - Throws: What ``readCommitted(from:to:into:)-(_,_,Sink)`` throws.
    public func readCommitted(from start: UInt64, to end: UInt64) throws(XitDBError) -> [UInt8] {
        var bytes: [UInt8] = []
        try readCommitted(from: start, to: end, into: &bytes)
        return bytes
    }

    /// Writes `count` bytes from `source` at `start` and commits them.
    ///
    /// The bytes must be what ``readCommitted(from:to:into:)-(_,_,Sink)`` gave, so
    /// they end with a trailer. Otherwise than at 0, `start` must be this
    /// database's ``committedSize``: anything past the committed bytes,
    /// such as what an interrupted sync left, is discarded, the bytes are
    /// written, and the root header's committed size is set to where they
    /// end. The commit syncs as any other: the data, then the committed
    /// size, then the size's sync.
    ///
    /// At 0 this database is replaced by the bytes, which are a different
    /// database with its own header. The header is read from the source
    /// and checked before anything is changed: bytes that are no database,
    /// or one of another hash size, leave this database as it was. Then
    /// the copy is made: the incoming header is written with an empty root
    /// header and synced, the root header that came with the bytes is
    /// passed over, the rest is written, and the committed size is set once
    /// everything has arrived and ends with a trailer. The bytes between
    /// the database header and the committed size, which are padding, or in
    /// a version 1 file a copy of the root slot that nothing reads, are not
    /// taken from the source: the replica has zeros there.
    ///
    /// Where the copy is made depends on the storage.
    ///
    /// On a file, a ``FileStorage`` or a ``BufferedFileStorage``, it is
    /// made in a new file beside the database's, named after it with
    /// `.incoming` added, which is given the database's name once the
    /// committed size is written and synced. Until then the file under the
    /// name is the old database, for every other opener and for every
    /// ``Snapshot`` taken before, which goes on reading the old file after
    /// the copy too. A copy that fails, for any reason, leaves this
    /// database the one it was, its ``header`` and its ``replicaState``
    /// with it, and removes the new file; a process that ends in the
    /// middle of a copy leaves the old database under the name, and a file
    /// of the copy beside it, which the next copy removes, and which a
    /// storage removes that opens the database for writing with
    /// ``FileLock/exclusive``. The one failure after which this database is
    /// the new one is the last step's: the sync of the directory after the
    /// new file has been given the name. So a full copy onto a file needs
    /// room for both files at once, and a directory in which the process
    /// may make and rename a file; where it may not, the copy fails with
    /// ``XitDBError/storageFailure(errno:)`` and nothing is changed. The
    /// new file takes the old one's permission bits; on Linux its owner
    /// and group too, as far as the system lets the process, and not its
    /// extended attributes; on Apple platforms what the system's own
    /// copying of a file's metadata carries, extended attributes and the
    /// access control list among it, and the data protection class. A path
    /// that is a symbolic link keeps its link: the file it leads to is the
    /// one replaced.
    ///
    /// In a ``MemoryStorage`` and in a storage of the caller's own the copy
    /// is made in place, as the original makes it: the storage is emptied
    /// first, and this database's ``header`` is the incoming one from the
    /// moment the incoming header is in the storage, its format version
    /// included. What a failure leaves there is what the original leaves.
    /// The data is written in blocks of 4096 bytes, counted from where it
    /// starts, each once all of it has arrived, so a source that ends short
    /// or throws leaves the blocks that arrived whole and nothing of the
    /// one it stopped in: a database without a first commit, with the
    /// incoming header, a committed size of zero, and those blocks. With no
    /// whole block it is no longer than a new database, and is what a
    /// creation that did not finish leaves, which
    /// ``init(creating:hashSize:hashID:fileID:)`` creates over. Its
    /// ``replicaState`` is a size of zero and a checksum of zero, to which
    /// the source answers 0, so the next sync replaces it; everything else
    /// throws ``XitDBError/invalidDatabase`` until then, as
    /// ``init(opening:hashSize:)`` says of such a database. A file can hold
    /// such a database too, left by the original or by a version of this
    /// library that copied onto files in place, and is opened, recovered
    /// and replaced the same way.
    ///
    /// Otherwise than at 0, on every storage, a source that ends short or
    /// throws leaves the blocks that arrived whole, or bytes that do not
    /// end with a trailer, past the committed size, where the next sync or
    /// transaction discards them. A sync that fails before anything is
    /// written, as on a storage that refuses its first write, leaves this
    /// database as it was.
    ///
    /// - Throws: ``XitDBError/invalidRange`` for a `start` that is neither
    ///   0 nor the committed size, for a `start` and a `count` whose end no
    ///   position can be, and at 0 for a `count` too small to hold a
    ///   database: its header, or the headers and one trailer of the
    ///   version the incoming header names, 57 bytes in version 2 and 62 in
    ///   version 1. Each of these is refused before anything is touched,
    ///   and before the source is read beyond the header;
    ///   ``XitDBError/endOfStream`` if the source runs out before `count`
    ///   bytes, or claims to have given more than its buffer holds;
    ///   ``XitDBError/invalidDatabase`` if the bytes do not end with a
    ///   trailer that checks, or, at 0, do not start with a database
    ///   header, which changes nothing; ``XitDBError/invalidVersion`` and
    ///   ``XitDBError/invalidHashSize`` at 0 for a database of a format
    ///   version this implementation does not read, or of another hash
    ///   size, which change nothing; the storage's errors; and the
    ///   source's, carried as ``XitDBError/callerError(_:)``. A failure at
    ///   the end of the sync's commit is thrown as a transaction's is
    ///   (``Database/withTransaction(_:)``):
    ///   ``XitDBError/commitNotSynced(_:)``, after which the bytes are
    ///   committed, for the sync after the root header and for a write of
    ///   the root header that the storage has all the same; the storage's
    ///   error for a write of it that committed nothing; and
    ///   ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` where
    ///   the storage cannot say. At 0 onto a file, which is written into a
    ///   new file, a commit in doubt does not arise, and
    ///   ``XitDBError/commitNotSynced(_:)`` says that the new file has the
    ///   name and the directory could not be synced.
    public func applyReplicated<Source: ByteSource>(at start: UInt64, from source: inout Source, count: UInt64)
        throws(XitDBError)
    {
        // What this database was, to go back to if a copy from 0 fails on
        // a storage that writes the copy into a new file: its header, and
        // the size it holds for a commit that is not known to be synced.
        let (before, held) = (header, heldCommittedSize)
        do throws(XitDBError) {
            try applyStreamed(at: start, from: &source, count: count)
        } catch {
            giveUpReplacement(backTo: before, holding: held)
            throw error
        }
    }

    /// What ``applyReplicated(at:from:count:)`` does, without what it does
    /// about a failure.
    private func applyStreamed<Source: ByteSource>(at start: UInt64, from source: inout Source, count: UInt64)
        throws(XitDBError)
    {
        // A range whose end is past every position is no range, and is
        // refused before anything is touched, as the original refuses it.
        if start.addingReportingOverflow(count).overflow { throw .invalidRange }
        var position = start
        var remaining = count
        if start == 0 {
            // The bytes are a different database, with its own header,
            // which is read and checked before this one is touched.
            if count < DatabaseHeader.byteCount { throw .invalidRange }
            let headerBytes = try take(Int(DatabaseHeader.byteCount), from: &source)
            let incoming = try incomingHeader(headerBytes.span)
            position = incoming.dataStart
            // The smallest database is its headers and one trailer: fewer
            // bytes are no copy of one, and are refused here, before this
            // database is emptied for them.
            if count < incoming.minimumFileSize { throw .invalidRange }
            try beginFullCopy(of: incoming, headerBytes: headerBytes.span)
            // The root header that came with the bytes isn't needed.
            _ = try take(Int(position - DatabaseHeader.byteCount), from: &source)
            remaining = count - position
        } else if start == (try reader.committedSize) {
            // discard anything past the committed bytes, such as the remains
            // of an interrupted sync
            try truncate()
        } else {
            throw .invalidRange
        }

        // One buffer for the whole sync: a chunk at most, and never more
        // than what remains, so that the source is never asked for more
        // than the count. As the end nears it is cut down in place, which
        // keeps its storage; a new one for every short read near the end
        // was allocated and zeroed again, once per byte for a source that
        // gives one at a time.
        var buffer = [UInt8](repeating: 0, count: Int(min(remaining, UInt64(Self.streamChunk))))
        // What has arrived of a block that is not whole yet. The data
        // reaches the storage in the original's blocks, each once all of
        // it has arrived, so a source that stops leaves the blocks before
        // the one it stopped in and nothing of that one.
        var partial: [UInt8] = []
        while remaining > 0 {
            let unread = remaining - UInt64(partial.count)
            if unread < UInt64(buffer.count) {
                buffer.removeLast(buffer.count - Int(unread))
            }
            var span = buffer.mutableSpan
            let read = try XitDBError.carryingAll { try source.read(into: &span) }
            guard read > 0, read <= buffer.count else { throw .endOfStream }
            // The last block is as long as what remains, and whole when
            // all of that has arrived.
            let arrived = partial.count + read
            let whole = UInt64(arrived) == remaining ? arrived : arrived - arrived % Self.copyBlock
            if partial.isEmpty {
                if whole > 0 {
                    try storage.write(buffer.span.extracting(0..<whole), at: position)
                }
                partial.append(contentsOf: buffer[whole..<read])
            } else {
                partial.append(contentsOf: buffer[0..<read])
                if whole > 0 {
                    try storage.write(partial.span.extracting(0..<whole), at: position)
                    partial.removeFirst(whole)
                }
            }
            position = try position.offset(by: UInt64(whole))
            remaining -= UInt64(whole)
        }

        try commitApplied(at: start, count: count)
    }

    /// Writes bytes held in memory at `start` and commits them:
    /// ``applyReplicated(at:from:count:)`` for an array, whose bytes go to
    /// the storage straight from it, with no copy between.
    ///
    /// - Throws: What ``applyReplicated(at:from:count:)`` throws.
    public func applyReplicated(at start: UInt64, bytes: [UInt8]) throws(XitDBError) {
        let (before, held) = (header, heldCommittedSize)
        do throws(XitDBError) {
            try applyArray(at: start, bytes: bytes)
        } catch {
            giveUpReplacement(backTo: before, holding: held)
            throw error
        }
    }

    /// What ``applyReplicated(at:bytes:)`` does, without what it does about
    /// a failure.
    private func applyArray(at start: UInt64, bytes: [UInt8]) throws(XitDBError) {
        // As for a source: a range whose end no position can be is refused
        // before anything is touched.
        if start.addingReportingOverflow(UInt64(bytes.count)).overflow { throw .invalidRange }
        var position = start
        var first = 0
        if start == 0 {
            // The bytes are a different database, with its own header,
            // which is checked before this one is touched.
            let headerSize = Int(DatabaseHeader.byteCount)
            if bytes.count < headerSize { throw .invalidRange }
            let incoming = try incomingHeader(bytes.span.extracting(0..<headerSize))
            position = incoming.dataStart
            // Fewer bytes than the smallest database are no copy of one.
            if UInt64(bytes.count) < incoming.minimumFileSize { throw .invalidRange }
            try beginFullCopy(of: incoming, headerBytes: bytes.span.extracting(0..<headerSize))
            // The root header that came with the bytes isn't needed.
            first = Int(position)
        } else if start == (try reader.committedSize) {
            // discard anything past the committed bytes, such as the remains
            // of an interrupted sync
            try truncate()
        } else {
            throw .invalidRange
        }
        if first < bytes.count {
            try storage.write(bytes.span.extracting(first..<bytes.count), at: position)
        }
        try commitApplied(at: start, count: UInt64(bytes.count))
    }

    /// The header of the database a sync from 0 brings, from its first
    /// twenty bytes, checked as opening checks one.
    ///
    /// - Throws: `invalidDatabase` for bytes that do not start a database,
    ///   `invalidVersion` for a version this implementation does not read,
    ///   `invalidHashSize` for a hash size that is not this database's.
    private func incomingHeader(_ bytes: Span<UInt8>) throws(XitDBError) -> DatabaseHeader {
        let incoming = try DatabaseHeader(decoding: bytes)
        guard incoming.hashSize == header.hashSize else { throw .invalidHashSize }
        return incoming
    }

    /// Starts a full copy: empties the storage and writes the incoming
    /// database's header, as it came, with an empty root header. From here
    /// until the copy's committed size is written the storage holds a
    /// database without a first commit, which the next sync from 0
    /// replaces if this one does not finish.
    ///
    /// This database becomes the incoming one once that header is in the
    /// storage, and not before: a copy that fails without having changed
    /// the storage, as on a file opened to be read, which refuses the
    /// copy's first step, leaves this database the one it
    /// was. (The original takes the header before it writes it, and would
    /// go on reading a sound file by another file's ID and version.)
    private func beginFullCopy(of incoming: DatabaseHeader, headerBytes: Span<UInt8>) throws(XitDBError) {
        if storage.replacesItsFile {
            try storage.beginReplacement()
        } else {
            try storage.truncate(to: 0)
        }
        // The storage is another file now, or empty: a size held for a
        // commit of the old database is not this storage's. Where the old
        // file is gone back to, it is held again (`giveUpReplacement`).
        heldCommittedSize = nil
        try storage.write(headerBytes, at: 0)
        become(incoming)
        try writeEmptyRootHeader()
        // Sync the headers before the data, which could otherwise reach
        // the disk without them and leave a file that can't be opened.
        try storage.sync(.beforeRootHeader)
    }

    /// Takes exactly `count` bytes from `source`, however few it gives at
    /// a time, and never asks it for more.
    ///
    /// - Throws: `endOfStream` if the source runs out first or claims to
    ///   have given more than its buffer holds, and the source's own error
    ///   carried as `callerError`.
    private func take<Source: ByteSource>(_ count: Int, from source: inout Source) throws(XitDBError) -> [UInt8] {
        var taken: [UInt8] = []
        taken.reserveCapacity(count)
        var buffer = [UInt8](repeating: 0, count: count)
        while taken.count < count {
            if count - taken.count < buffer.count {
                buffer.removeLast(buffer.count - (count - taken.count))
            }
            var span = buffer.mutableSpan
            let read = try XitDBError.carryingAll { try source.read(into: &span) }
            guard read > 0, read <= buffer.count else { throw .endOfStream }
            taken.append(contentsOf: buffer[0..<read])
        }
        return taken
    }

    /// What a sync does after `count` bytes were written from `start`: the
    /// bytes must end with a trailer, and the root header's committed size
    /// is set to where they end, with the syncs of a commit.
    ///
    /// - Throws: In place, what `writeRootHeader(over:)` throws for the
    ///   root header's write and `commitNotSynced` for the sync after it,
    ///   as a transaction's commit. In a new file, which a copy from 0 onto a file is written
    ///   into, the storage's error as it came for both, since the old file
    ///   is the database until the new one has its name, and
    ///   `commitNotSynced` where the name was given and the directory
    ///   could not be synced.
    private func commitApplied(at start: UInt64, count: UInt64) throws(XitDBError) {
        guard count > 0 else { return }
        _ = try reader.rootTrailer(endingAt: try start.offset(by: count))
        try storage.sync(.beforeRootHeader)
        guard storage.isReplacing else {
            // In place the root header is written over the size the sync
            // began at: the replica's committed size, or, for a copy from
            // 0, the empty root header the copy began with.
            try writeRootHeader(over: start)
            try syncAfterTheRootHeader()
            return
        }
        // A copy from 0 onto a file was written into a new file. Its root
        // header and its sync commit nothing yet: a failure of either is
        // thrown as it came, and the caller goes back to the old file.
        let size = try writeRootHeaderOfANewFile()
        try storage.sync(.afterRootHeader)
        // The new file is whole and on the disk as far as the storage's
        // durability asks: now it is given the old file's name, which is
        // the commit. If that fails with the replacement still under way,
        // the name was not given, and the old file is the database. If it
        // fails with the replacement ended, the new file has the name and
        // the directory could not be synced: the commit stands, and the
        // storage is owed a sync, which asks for the directory's too. The
        // engine holds the copy's size from here, as it holds a commit
        // whose sync failed, so that a sync of the database's that fails
        // says of this commit too that it stands and is not synced.
        do throws(XitDBError) {
            try storage.commitReplacement()
        } catch {
            guard storage.isReplacing else {
                hasUnsyncedCommit = true
                heldCommittedSize = size
                throw .commitNotSynced(error)
            }
            throw error
        }
        // The new file was synced before it had the name, and so is the
        // directory now: nothing is owed, whatever the old file was owed.
        nothingIsOwedASync()
    }

    /// Ends a copy from 0 that failed on a storage that writes the copy
    /// into a new file: the storage goes back to the old file, which is as
    /// it was, and this object to the database in it. Nothing where no
    /// replacement is under way: where the copy was made in place, where it
    /// failed before the new file was begun, and where it failed after the
    /// new file had been given the name, which is then the database.
    private func giveUpReplacement(backTo before: DatabaseHeader, holding held: UInt64?) {
        guard storage.isReplacing else { return }
        storage.abandonReplacement()
        become(before)
        heldCommittedSize = held
    }

    /// The size of the chunks the streams move: large enough that a file is
    /// read or written in few calls, small enough to sit in a buffer. A
    /// whole number of blocks.
    private static let streamChunk = 64 * copyBlock

    /// The size of the blocks in which a sync's data reaches the storage,
    /// which is the original's. They count from where the data starts: the
    /// committed size for an append, the end of the root header for a copy
    /// from 0.
    private static let copyBlock = 4096

    /// Streams the storage's bytes from `start` up to `end` into `sink`.
    ///
    /// - Throws: `endOfStream` if the storage ends first.
    private func stream<Sink: ByteSink>(from start: UInt64, to end: UInt64, into sink: inout Sink)
        throws(XitDBError)
    {
        var buffer = [UInt8](repeating: 0, count: Self.streamChunk)
        var position = start
        while position < end {
            var span = buffer.mutableSpan
            let chunk = Int(min(end - position, UInt64(Self.streamChunk)))
            let read = try storage.readForStream(into: &span, range: 0..<chunk, at: position)
            guard read == chunk else { throw .endOfStream }
            try XitDBError.carryingAll { try sink.write(buffer.span.extracting(0..<chunk)) }
            position += UInt64(chunk)
        }
    }
}
