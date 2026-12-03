import Synchronization

extension UInt64 {
    /// This position moved forward by `distance`.
    ///
    /// Positions and sizes read from a file are added with this, so that a
    /// corrupt one is reported and cannot overflow.
    ///
    /// - Throws: `endOfStream` if the result is beyond any position a
    ///   storage has, which is what reading there would report.
    func offset(by distance: UInt64) throws(XitDBError) -> UInt64 {
        let (result, overflow) = addingReportingOverflow(distance)
        if overflow { throw .endOfStream }
        return result
    }
}

/// A key-value pair with the hash it is stored under. (A struct and not a
/// tuple, because a tuple of these needs its metadata looked up at run time
/// each time one is destroyed, which showed in iterating over a map.)
struct HashedPair {
    var hash: KeyHash
    var pair: KeyValuePair
}

/// What a replication from zero replaces: the database's header, shared
/// by the database and its reader, so that both stay `let` properties and
/// only this box is read through a dynamic exclusivity check.
final class DatabaseIdentity {
    var header: DatabaseHeader

    /// The committed size the engine holds for a commit it has made and
    /// that is not known to be synced: the size it wrote into the root
    /// header, from that write returning until a sync after a root header
    /// passes. It holds one as well for the commit whose root header its
    /// own sync wrote again, where the storage's sync then failed
    /// (``Database/sync()``). `nil` at every other time, and always for a
    /// database that only reads.
    ///
    /// While a size is held the reader goes by it and does not ask the
    /// storage for the root header's (``DatabaseReader/rootHeader()``). A
    /// sync that failed can leave a system holding the header's bytes in
    /// memory only, or giving back the ones from before; the database that
    /// made the commit must not go back with it. It is what a buffered
    /// storage does for a commit whose flush failed, done here for every
    /// storage. The commit's own bytes are read from the storage as ever:
    /// they went to the disk with the commit's first sync, which passed.
    var heldCommittedSize: UInt64?

    init(header: DatabaseHeader) {
        self.header = header
    }
}

/// Everything the read side of the engine needs from a database: its bytes,
/// its hash size and its file ID.
///
/// Code that only reads depends on this and not on ``Database``, so that the
/// same code can later read a snapshot of committed data from any thread.
///
/// A class and not a struct: as a struct of three fields over
/// ``BuiltInStorage`` the optimiser compiled its methods with `self` taken
/// apart into those fields, and the sorted map paid about an eighth of its
/// read time for it; a reference is passed whole. There is
/// no state to copy either way, since every field is a `let`.
///
/// **What no file can make the read side do.** Beside the checks of each
/// record's own bytes, the read side holds what it reads to four things,
/// so that no file makes a read run without end or outside the file's
/// data: no position read as data lies before where data starts
/// (``readData(into:at:)``); the size of an array list or of a sorted map or
/// set, and a counted map's or set's count, is within what the file could
/// hold (``checkCount(_:bytesEach:)``); a walk of a hash trie enters no
/// more blocks than the file has room for; and a walk of a tree enters no
/// more nodes than its file, or the elements it gives, allow
/// (``SlotIterator/Bound``). A descent is bounded by the depth its
/// collection can have, as it was.
///
/// They do not vouch for a position answered from a tree's counts, which
/// the original does not either: no count is held against the nodes under
/// it. A copy made by its slot and frozen by its cursor, then written
/// beside its original in one transaction, has a header or a branch's
/// counts that disagree with its tree, with no byte damaged, and is read
/// as the original reads it.
final class DatabaseReader {
    /// The bytes, as the engine holds a storage. Only its reads are used
    /// here.
    let storage: BuiltInStorage

    /// The storage itself, where it is a file storage that only reads and
    /// reads through a memory map: it is told each committed size this
    /// reader verifies, which is how far it may read through the map. For
    /// every other storage there is nobody to tell, and the telling costs a
    /// reader in memory one test of this for nothing.
    private let takerOfTheLimit: FileStorage?
    /// The hash size, which a replication cannot change.
    let hashSize: UInt16
    private let identity: DatabaseIdentity

    /// The root header of the one commit a snapshot's database reads, which
    /// ``rootHeader()`` returns instead of reading one; `nil` for a live
    /// database, whose root header is read at every use.
    let pinnedRoot: RootHeader?

    /// For a snapshot's database, the commit's own root slot, which the
    /// pinned root is unless the snapshot is of a sub-collection.
    let pinnedCommitRoot: Slot?

    /// Where the committed data begins in the file: the header's
    /// `dataStart`, 32 or 37 by the format's version. It is looked at for
    /// every record read, so it is kept here and not read through the
    /// header's box, whose stored `var` costs a run-time check of exclusive
    /// access at each read; as an atomic it is a `let` and a plain load. A
    /// replication from zero, which can change the version, stores it
    /// again (``headerChanged()``).
    private let dataStart: Atomic<UInt64>

    /// The length the storage was last known to have, for the checks that
    /// hold a size or a number of blocks against what the file could hold.
    /// A plain file storage answers its length by a system call, so it is
    /// asked again only when something does not fit in the length known so
    /// far (``checkCount(_:bytesEach:)``): a sound file costs a comparison.
    private let knownLength = Atomic<UInt64>(0)

    /// The file ID, which the trailers' checksums cover.
    var fileID: UInt64 { identity.header.fileID }

    /// The database's header as it is now: a replication from zero
    /// replaces it, and with it the format's version, which decides where
    /// the root header's committed size and the first committed byte are.
    var header: DatabaseHeader { identity.header }

    init(
        storage: BuiltInStorage, identity: DatabaseIdentity, pinnedRoot: RootHeader? = nil,
        pinnedCommitRoot: Slot? = nil
    ) {
        self.storage = storage
        takerOfTheLimit = storage.takerOfTheLimit
        hashSize = identity.header.hashSize
        self.identity = identity
        self.pinnedRoot = pinnedRoot
        self.pinnedCommitRoot = pinnedCommitRoot
        dataStart = Atomic<UInt64>(identity.header.dataStart)
    }

    /// Takes where data starts from the header again, after a replication
    /// from zero replaced it; and forgets how long the storage was, since
    /// what it holds now is another database, which may be shorter.
    func headerChanged() {
        dataStart.store(identity.header.dataStart, ordering: .relaxed)
        lengthChanged()
    }

    /// Forgets the length the storage was last known to have, after the
    /// storage was cut or its file replaced: the next count that is held
    /// against it asks the storage again. Left as it was, a length from
    /// before would let a count pass that the shorter storage cannot hold.
    func lengthChanged() {
        knownLength.store(0, ordering: .relaxed)
    }

    // MARK: What a file can hold

    /// Reads data at a position that came from the file: the storage's
    /// read, which gives nothing for a position before where data starts.
    /// Every position a writer stores is the length the file had when it
    /// appended what the position leads to, and the first thing appended
    /// is at the start of data, so a smaller one is damage: no record can
    /// be there, as none can be beyond the end.
    ///
    /// Every caller holds what it got against what it asked for and reports
    /// a read that came back short as `endOfStream`, which is how a
    /// position before the data is reported too: the check is a comparison
    /// and adds no failure of its own to its callers.
    ///
    /// - Returns: The number of bytes read: none for a position before
    ///   where data starts, and fewer than `buffer` holds where the storage
    ///   ends first.
    /// - Throws: The storage's errors.
    @inline(__always)
    func readData(into buffer: inout MutableSpan<UInt8>, at position: UInt64) throws(XitDBError) -> Int {
        guard position >= dataStart.load(ordering: .relaxed) else { return 0 }
        return try storage.read(into: &buffer, at: position)
    }

    /// ``readData(into:at:)`` into a part of `buffer`.
    @inline(__always)
    func readData(
        into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at position: UInt64
    ) throws(XitDBError) -> Int {
        guard position >= dataStart.load(ordering: .relaxed) else { return 0 }
        return try storage.read(into: &buffer, range: range, at: position)
    }

    /// The storage's length as it is now, asked for and kept. A snapshot's
    /// storage answers its commit's size, so that is what bounds a
    /// snapshot's database, however long the file has grown since.
    private func lengthNow() throws(XitDBError) -> UInt64 {
        let length = try storage.length
        knownLength.store(length, ordering: .relaxed)
        return length
    }

    /// Refuses a count that the file could not hold: `count` things of
    /// `bytesEach` bytes each, none of them shared, are more than the
    /// storage's length. An array list's element and a sorted collection's
    /// entry each have a slot of their own, and a counted map's entry a
    /// pair of its own, so a larger count than this is one no writer wrote.
    /// A linked array list is not held to it: a list joined to itself holds
    /// its nodes twice.
    ///
    /// The storage is asked for its length only when the count does not
    /// fit in the length known so far, and that part is kept out of the
    /// callers: a count that fits costs them a multiplication and a
    /// comparison.
    ///
    /// - Throws: `invalidCount` for such a count, and the storage's errors.
    @inline(__always)
    func checkCount(_ count: UInt64, bytesEach: UInt64) throws(XitDBError) {
        let (needed, overflow) = count.multipliedReportingOverflow(by: bytesEach)
        if overflow || needed > knownLength.load(ordering: .relaxed) {
            try checkCountAgainstTheStorage(needed: needed, overflow: overflow)
        }
    }

    /// What ``checkCount(_:bytesEach:)`` does for a count that does not fit
    /// the length known so far: asks the storage again, and refuses the
    /// count if it still does not fit, or if its bytes are more than a
    /// number holds.
    @inline(never)
    func checkCountAgainstTheStorage(needed: UInt64, overflow: Bool) throws(XitDBError) {
        guard !overflow, needed <= (try lengthNow()) else { throw .invalidCount }
    }

    /// Refuses a byte array that the file could not hold: `size` bytes
    /// from `start`, where both come from the file, are more than the
    /// storage has. A damaged file can say any size, and a size is not
    /// allocated for before it has passed here.
    ///
    /// As with ``checkCount(_:bytesEach:)``, the storage is asked for its
    /// length only when the array does not fit in the length known so far:
    /// on a file that is a system call, and a read of a byte array would
    /// otherwise make one each time. An array that fits a length the
    /// storage once had is let through. If the storage has been cut since,
    /// by another process, the read that follows comes short and says so
    /// itself, with ``XitDBError/endOfStream``, and what was allocated for
    /// it is no more than the storage once held.
    ///
    /// - Throws: `endOfStream` for an array that reaches past the end of
    ///   the storage as it is now, and the storage's errors.
    @inline(__always)
    func checkExtent(from start: UInt64, size: UInt64) throws(XitDBError) {
        let known = knownLength.load(ordering: .relaxed)
        if start > known || size > known - start {
            try checkExtentAgainstTheStorage(from: start, size: size)
        }
    }

    /// What ``checkExtent(from:size:)`` does for an array that does not fit
    /// the length known so far: asks the storage again, and refuses the
    /// array if it still does not fit.
    @inline(never)
    func checkExtentAgainstTheStorage(from start: UInt64, size: UInt64) throws(XitDBError) {
        let length = try lengthNow()
        guard start <= length, size <= length - start else { throw .endOfStream }
    }

    /// The most pieces of `byteCount` bytes the file has room for: its
    /// length as it is now over the size of one, for a walk that enters
    /// blocks or nodes each of which is a piece of the file of its own.
    ///
    /// - Throws: The storage's errors.
    func piecesTheFileHolds(of byteCount: UInt64) throws(XitDBError) -> UInt64 {
        try lengthNow() / byteCount
    }

    // MARK: Records

    /// Reads exactly as many bytes as the result holds, at a position that
    /// came from the file.
    ///
    /// **Always compiled into its caller**, with ``slot(at:)``,
    /// ``uint64(at:)``, an array list's checked header, the two trees' node
    /// readers and the storage's own `switch`
    /// (``BuiltInStorage/read(into:range:at:)``). The marks are not habit:
    /// take one away and measure.
    ///
    /// The descents read a slot or a node at every level, and the
    /// optimiser used to compile these reads into them, down to the one
    /// call of the storage's class, by a margin. When the comparison with
    /// where data starts was first added here, with a failure of its own,
    /// the nine-byte read grew from 64 instructions to 86 and stayed a
    /// call in seven functions: the hash map's and the array list's
    /// descents, for reading and for writing, the hash map's removal, the
    /// sorted map's search and the walk's step. Each call cost about forty
    /// instructions.
    ///
    /// The measurement is the benchmark's own count, the `instructions` of
    /// its lines in memory, in a release build, against version 0.5.0
    /// (`XitDBBenchmark map_insert list_append linked_append
    /// sorted_insert`). Without the marks, an array list's read by index
    /// took 26% more instructions and 27% more time and its append 12%
    /// more instructions, a hash map's get 11% and its put 7%, a sorted
    /// map's get 8%. With them, and with the comparison as a read that
    /// gives nothing, the twelve lines are within a per cent of 0.5.0 or
    /// under it, but for the array list's read by index: 27 instructions
    /// on 1,406, which is what its seven comparisons are.
    ///
    /// - Throws: `endOfStream` if the storage ends first, or if the
    ///   position is before where data starts.
    @inline(__always)
    func bytes<let count: Int>(at position: UInt64) throws(XitDBError) -> InlineArray<count, UInt8> {
        var buffer = InlineArray<count, UInt8>(repeating: 0)
        var span = buffer.mutableSpan
        let read = try readData(into: &span, at: position)
        guard read == count else { throw .endOfStream }
        return buffer
    }

    /// The eight bytes of the committed size in the root header, which lie
    /// before where data starts and are the one thing there that is read
    /// as a number.
    ///
    /// - Throws: `endOfStream` if the storage ends first.
    private func committedSizeField(of header: DatabaseHeader) throws(XitDBError) -> UInt64 {
        var buffer = InlineArray<8, UInt8>(repeating: 0)
        var span = buffer.mutableSpan
        let read = try storage.read(into: &span, at: header.fileSizePosition)
        guard read == 8 else { throw .endOfStream }
        return buffer.span.bigEndian(at: 0)
    }

    /// The slot at `position`. Always compiled into its caller: see
    /// ``bytes(at:)``.
    @inline(__always)
    func slot(at position: UInt64) throws(XitDBError) -> Slot {
        let buffer: InlineArray<9, UInt8> = try bytes(at: position)
        return try Slot(decoding: buffer.span)
    }

    /// The number at `position`. Always compiled into its caller: see
    /// ``bytes(at:)``.
    @inline(__always)
    func uint64(at position: UInt64) throws(XitDBError) -> UInt64 {
        let buffer: InlineArray<8, UInt8> = try bytes(at: position)
        return buffer.span.bigEndian(at: 0)
    }

    func arrayListHeader(at position: UInt64) throws(XitDBError) -> ArrayListHeader {
        let buffer: InlineArray<16, UInt8> = try bytes(at: position)
        return try ArrayListHeader(decoding: buffer.span)
    }

    /// An array list's header as a read takes it, its size held against
    /// what the file could hold: every element has a slot of its own in
    /// the list's blocks. The writes read the header by
    /// ``arrayListHeader(at:)``, as they did.
    ///
    /// - Throws: `invalidCount` for a size the file has no room for, and
    ///   what reading the header throws.
    @inline(__always)
    func checkedArrayListHeader(at position: UInt64) throws(XitDBError) -> ArrayListHeader {
        let header = try arrayListHeader(at: position)
        try checkCount(header.size, bytesEach: Slot.byteCount)
        return header
    }

    /// A sorted map's or set's header as a read takes it, its size held
    /// against what the file could hold: every entry has a slot of its own
    /// in a leaf, and no node is in the tree twice. A linked array list's
    /// header is not held to this, and neither are the writes, which read
    /// the header by ``bTreeHeader(at:)``.
    ///
    /// - Throws: `invalidCount` for a size the file has no room for, and
    ///   what reading the header throws.
    func checkedSortedHeader(at position: UInt64) throws(XitDBError) -> BTreeHeader {
        let header = try bTreeHeader(at: position)
        try checkCount(header.size, bytesEach: Slot.byteCount)
        return header
    }

    /// A counted hash map's or set's count as a read takes it, held
    /// against what the file could hold: every entry is a pair of its own,
    /// its hash and two slots.
    ///
    /// - Throws: `invalidCount` for a count the file has no room for, and
    ///   what reading it throws.
    func checkedHashMapCount(at position: UInt64) throws(XitDBError) -> UInt64 {
        let count = try uint64(at: position)
        try checkCount(count, bytesEach: UInt64(hashSize) + 2 * Slot.byteCount)
        return count
    }

    func bTreeHeader(at position: UInt64) throws(XitDBError) -> BTreeHeader {
        let buffer: InlineArray<16, UInt8> = try bytes(at: position)
        return try BTreeHeader(decoding: buffer.span)
    }

    /// The raw bytes of an index block, for copying it.
    func indexBlockBytes(at position: UInt64) throws(XitDBError) -> InlineArray<144, UInt8> {
        try bytes(at: position)
    }

    func indexBlock(at position: UInt64) throws(XitDBError) -> IndexBlock {
        let buffer = try indexBlockBytes(at: position)
        return try IndexBlock(decoding: buffer.span)
    }

    /// Reads the hashed key-value pair record at `position`: its hash and
    /// its two slots.
    ///
    /// The record is read in one call. For hashes of up to sixty-four bytes
    /// nothing is allocated.
    ///
    /// - Throws: `endOfStream` if the record is not all there, or
    ///   `invalidEnumTag` if one of its slots has an unknown tag.
    func hashedPair(at position: UInt64) throws(XitDBError) -> HashedPair {
        let size = Int(hashSize) + 18
        if size <= 82 {
            var buffer = InlineArray<82, UInt8>(repeating: 0)
            var span = buffer.mutableSpan
            // This may read past the record into what follows it, which is
            // harmless, or come back short because the storage ends.
            let read = try readData(into: &span, at: position)
            guard read >= size else { throw .endOfStream }
            return try Self.decodeHashedPair(buffer.span.extracting(0..<size), hashSize: hashSize)
        }
        var buffer = [UInt8](repeating: 0, count: size)
        var span = buffer.mutableSpan
        let read = try readData(into: &span, at: position)
        guard read == size else { throw .endOfStream }
        return try Self.decodeHashedPair(buffer.span, hashSize: hashSize)
    }

    private static func decodeHashedPair(_ record: Span<UInt8>, hashSize: UInt16) throws(XitDBError) -> HashedPair {
        let pair = try KeyValuePair(decodingHashed: record, hashSize: hashSize)
        return HashedPair(hash: KeyHash(record.extracting(0..<Int(hashSize))), pair: pair)
    }

    func sortedPair(at position: UInt64) throws(XitDBError) -> KeyValuePair {
        let buffer: InlineArray<18, UInt8> = try bytes(at: position)
        return try KeyValuePair(decodingSorted: buffer.span)
    }

    // MARK: The root

    /// The committed size from the root header, and the root slot from the
    /// trailer that ends there.
    ///
    /// Only the size is read from the root header, at the position the
    /// file's format version gives it. The copy of the root slot that a
    /// version 1 file keeps before it is never looked at: nothing updates
    /// it. A snapshot's reader has its commit pinned and reads nothing
    /// here.
    ///
    /// - Throws: `invalidDatabase` if the size is too small to hold a
    ///   database or the trailer's checksum does not match,
    ///   `truncatedDatabase` if the storage is shorter than the size, or
    ///   `endOfStream` if the storage ends inside the root header.
    func rootHeader() throws(XitDBError) -> RootHeader {
        if let pinnedRoot { return pinnedRoot }
        let header = identity.header
        // A commit this database made and that is not known to be synced
        // is read by the size the engine holds, and the storage is not
        // asked for the root header's: see `heldCommittedSize`.
        let fileSize: UInt64
        if let held = identity.heldCommittedSize {
            fileSize = held
        } else {
            fileSize = try committedSizeField(of: header)
        }
        if fileSize < header.minimumFileSize { throw .invalidDatabase }
        // The storage is asked for its length HERE, every time, and this is
        // not to be answered from a length known earlier, though on a file
        // it is a system call for every operation that starts at the root.
        // It is the guard of a reader through a memory map: a file cut
        // below its committed size by another process, with the header
        // still saying the old size, is refused here, at the next operation
        // through the root, before a mapped page past the file's end is
        // touched, which would be a signal and no error. Committed size and
        // length are both read new, so that when this passes every position
        // below the size is in the file as it is now. The length it brings
        // back is kept, so that what an operation begun here reads is held
        // against what the system has just said (``checkExtent(from:size:)``,
        // ``checkCount(_:bytesEach:)``).
        if try lengthNow() < fileSize { throw .truncatedDatabase }
        // The committed bytes must end with a trailer.
        let root = try rootTrailer(endingAt: fileSize).root
        // They are verified now: a file storage that only reads may read
        // this much through its memory map.
        if takerOfTheLimit != nil { tellTheLimit(fileSize) }
        return RootHeader(root: root, fileSize: fileSize)
    }

    /// Tells the storage that takes its limit from the engine that `size`
    /// bytes are committed and verified. Kept out of ``rootHeader()``'s
    /// body, which every read starts with: with the call in it the
    /// optimiser stopped compiling that function into an array list's read
    /// by index, which then took 1.6% more instructions in memory, where
    /// there is nobody to tell.
    @inline(never)
    private func tellTheLimit(_ size: UInt64) {
        takerOfTheLimit?.committedBytesVerified(upTo: size)
    }

    /// The root header's committed size as it is, with nothing checked:
    /// zero until the first commit, or a full copy, has finished, and zero
    /// too for a storage that ends before the size. Zig's `readFileSize`.
    /// A database whose size is zero has no first commit.
    func recordedSize() throws(XitDBError) -> UInt64 {
        if let pinnedRoot { return pinnedRoot.fileSize }
        if let held = identity.heldCommittedSize { return held }
        let header = identity.header
        if try storage.length < header.dataStart { return 0 }
        return try committedSizeField(of: header)
    }

    /// Whether the storage holds a full copy that did not finish: a
    /// database without a first commit that is longer than a new one. (One
    /// no longer than a new database is a creation that did not finish.)
    func holdsUnfinishedCopy() throws(XitDBError) -> Bool {
        guard try storage.length > identity.header.minimumFileSize else { return false }
        return try recordedSize() == 0
    }

    /// The number of bytes that belong to committed transactions.
    var committedSize: UInt64 {
        get throws(XitDBError) {
            try rootHeader().fileSize
        }
    }

    /// The most recently committed root slot.
    func rootSlot() throws(XitDBError) -> Slot {
        try rootHeader().root
    }

    /// Whether `size` is a commit's: no smaller than a database, no more
    /// than the storage holds now, and ending with a root trailer of this
    /// database. It is what ``rootHeader()`` asks of the committed size it
    /// reads, asked of a size the caller names, and answered without an
    /// error: a size that cannot be shown to be a commit's is not taken
    /// for one.
    func isACommitsSize(_ size: UInt64) -> Bool {
        guard size >= identity.header.minimumFileSize else { return false }
        guard let length = try? storage.length, length >= size else { return false }
        return (try? rootTrailer(endingAt: size)) != nil
    }

    /// The trailer that ends at `end`.
    ///
    /// `end` is a size, the file's own or one a caller asks about, and not
    /// a position that data led to: the bytes are read wherever it puts
    /// them, and a size too small to have a trailer before it is told by
    /// the checksum, as it was, and not as a position before the data.
    func rootTrailer(endingAt end: UInt64) throws(XitDBError) -> RootTrailer {
        if end < RootTrailer.byteCount { throw .invalidDatabase }
        let position = end - RootTrailer.byteCount
        var buffer = InlineArray<25, UInt8>(repeating: 0)
        var span = buffer.mutableSpan
        let read = try storage.read(into: &span, at: position)
        guard read == 25 else { throw .endOfStream }
        return try RootTrailer(decoding: buffer.span, fileID: fileID, position: position)
    }

    /// The slot pointer a root cursor stands for right now: the root slot in
    /// the newest trailer. A trailer never changes, so everything read
    /// through the result comes from one commit.
    func resolvedRoot() throws(XitDBError) -> SlotPointer {
        let header = try rootHeader()
        return SlotPointer(position: header.fileSize - RootTrailer.byteCount, slot: header.root)
    }
}
