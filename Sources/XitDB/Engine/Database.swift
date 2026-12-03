/// A XitDB database: an immutable, append-only store of nested collections,
/// kept in one storage.
///
/// A database never changes bytes it has committed. A write copies what it
/// touches to the end of the storage and commits by appending a trailer that
/// names the new root and then rewriting the small root header at the start
/// to point at it. Everything committed before stays readable, which is what
/// makes every past state of a database available and copying one free.
///
/// Reading and writing start from ``rootCursor``.
///
/// A database is not `Sendable`. It belongs to one thread or task at a time.
/// Only one database at a time may write to a storage; any number may read
/// from it, through storages of their own. A ``Snapshot`` is read from any
/// thread, and is told of a rewrite of its file only through the storage
/// object it was taken from, never through another one on the same path.
public final class Database {
    /// Where the database's bytes are kept, as the engine holds a storage:
    /// a built-in one by its class, any other behind the protocol.
    let storage: BuiltInStorage

    /// The read side of the engine over this database's storage.
    let reader: DatabaseReader

    /// The header, in the box the reader shares. A class's stored `var` is
    /// read through a dynamic exclusivity check; the reader is used on every
    /// node read, so it is a `let`, and the one thing a replication from
    /// zero replaces, the header, lives here and is read once per use.
    private let identity: DatabaseIdentity

    /// The header at the start of the database: its file ID, hash size and
    /// hash ID, and the version of the file format. A replication from
    /// zero replaces it with the source's.
    public var header: DatabaseHeader { identity.header }

    /// Where the transaction in progress started, or `nil` between
    /// transactions.
    ///
    /// Everything at or after this position was written by the transaction
    /// and may be changed in place. Everything before it is committed and is
    /// copied before it is changed.
    var transactionStart: UInt64?

    /// The position of the slot the transaction's own cursor is at: the
    /// root-slot copy for a transaction run on the root, the appended
    /// element's slot for a history append's callback. It is the one
    /// position a write may go on at after a freeze: the
    /// slot lives in the engine's own record, which no path started inside
    /// the transaction can copy, and every write re-reads it first. Set
    /// when the transaction's callback cursor is made, cleared when the
    /// transaction ends.
    var bodyPosition: UInt64?

    /// How many byte writers have a body running. A freeze, explicit or a
    /// concat's, is refused while one is open: it would move the frozen
    /// point past the record the writer is filling.
    var openByteWriters = 0

    /// For an engine under a ``SnapshotDatabase`` or a ``ReadOnlyDatabase``,
    /// that database, so that a read-only cursor's `database` is the one
    /// its holder made. Weak: the database owns its engine, not the other
    /// way.
    weak var readingOwner: AnyObject?

    /// Whether this engine is the one under a ``ReadOnlyDatabase``, which
    /// outlives that database where a cursor holds the engine on: a
    /// read-only cursor's `database` is then a database that only reads,
    /// made again over the engine, and never the engine, whose root is
    /// read-write. Set once, when the read-only database is made.
    var servesAReadOnlyDatabase = false

    /// For an engine under a ``ReadOnlyDatabase`` that reads a
    /// ``ReadOnlyFileStorage``, that storage, the object the database
    /// opened or was given: the engine itself holds the file storage
    /// inside it. Kept here and not in the read-only database, which a
    /// cursor outlives and makes again over this engine, so that the
    /// database made again hands out the same object. Set once, when the
    /// read-only database is made; nothing on a read's path looks at it.
    var readOnlyFileStorage: ReadOnlyFileStorage?

    /// Whether the storage is owed the sync that ends a commit: this
    /// database has made a commit, or may have, that is not known to be on
    /// the disk, or has given the storage a root header again in a
    /// ``sync()`` that did not pass.
    ///
    /// It is `true` from the moment a root header is given to the storage,
    /// a commit's or the one ``sync()`` writes again, until a sync after a
    /// root header passes: the one that ends that commit, the one that ends
    /// a later commit, or ``sync()``. So it is `false` after every call
    /// that committed and returned and after every ``sync()`` that
    /// returned, and `true` after ``XitDBError/commitNotSynced(_:)``. It is
    /// `true` as well after
    /// ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)``, whether or
    /// not the commit turns out to stand, and after a storage's error from
    /// a root header's write that committed nothing: a commit that stands
    /// owes its sync, and where none was made, the root header was written
    /// to all the same, and the sync writes again the size the database
    /// goes by, and changes nothing that the database reads. And it is
    /// `true` after a ``sync()`` that threw once it had tried that write,
    /// whatever was owed before, on a database just opened too: what the
    /// disk has of those eight bytes is not known until a sync has passed.
    ///
    /// While the database holds a commit, which is from
    /// ``XitDBError/commitNotSynced(_:)`` until a sync passes, it reads that
    /// commit by the size it wrote and does not ask the storage for it: a
    /// system can give back older bytes after a sync that failed, and the
    /// database that made a commit does not go back with it. Another opener
    /// of the same file reads the storage's bytes, and can see the commit
    /// before until ``sync()`` or a later commit has written the root header
    /// again. A ``sync()`` that failed makes the database hold nothing that
    /// it did not hold: it made no commit, and reads as it read, by a size
    /// it held, or else what the storage reads.
    ///
    /// What it does not say:
    ///
    /// - Anything of a commit another object made. A database opened on a
    ///   file whose last writer left a commit that was not synced says
    ///   `false`; so does the one opened after a creation or a recovery
    ///   threw ``XitDBError/commitNotSynced(_:)``, since those hand out no
    ///   database. ``sync()`` writes the root header again and syncs all
    ///   the same, which is the call for such a database.
    /// - Anything of a sync the program asked of the storage itself, of
    ///   which the database is not told: it goes on saying `true` until
    ///   its own ``sync()`` or a commit passes.
    /// - More than the storage's sync does. At ``Durability/ordered`` the
    ///   sync that passed promised order and not the drive's flush; at
    ///   ``Durability/unsynced`` it made no call at all; a
    ///   ``MemoryStorage`` has no disk. There it is `false` after a commit
    ///   that returned, as everywhere.
    ///
    /// Reading it asks the storage nothing and never throws.
    public internal(set) var hasUnsyncedCommit = false

    /// The number of commits this object has made. A write looks at it
    /// before and after, to know whether it committed anything.
    private(set) var commitCount: UInt64 = 0

    /// The number of the transaction in progress, or of the last one when
    /// none is: transactions are numbered from one as they start. A cursor
    /// records it when it is made, which is how a write through a cursor
    /// from an earlier transaction is told from one made in this one.
    private(set) var transactionNumber: UInt64 = 0

    /// How many times a transaction has frozen so far: ``freeze()`` and a
    /// concat, each once, counted across transactions. A cursor records it
    /// when it is made; a write through a cursor made before a freeze is
    /// refused, since what it would write in place may be shared since.
    private(set) var freezeNumber: UInt64 = 0

    /// The numbers of the transactions that did not commit, as ranges, so
    /// that a read through a cursor made in one of them can be refused: its
    /// bytes were truncated and the offsets reused. Consecutive numbers
    /// share a range, so this grows by one range per commit that a failure
    /// follows, far less than the file does.
    private var failedTransactions: [ClosedRange<UInt64>] = []

    /// How many writes the engine has issued to the storage, counted so
    /// that an operation can tell whether it wrote anything before it
    /// failed, which poisons the transaction. An init part writing its own
    /// slot back unchanged is not counted.
    private(set) var writesIssued: UInt64 = 0

    /// Whether the transaction in progress is poisoned: an operation in it
    /// failed after it had written to the storage. Every further write and
    /// the commit fail with ``XitDBError/poisonedTransaction``.
    private(set) var poisoned = false

    /// The source of the file ID of a new database and of every commit ID,
    /// shared with the target a compaction opens.
    let random: RandomSource

    /// The hasher the database was given, or `nil` if it was given none:
    /// what turns a key into its hash. Its size is the header's hash size.
    let hasher: KeyHasher?

    /// Opens the database in a storage.
    ///
    /// - Parameters:
    ///   - storage: Where the database's bytes are. The database becomes
    ///     the only writer to it.
    ///   - hashSize: The size in bytes the database's hashes must have, or
    ///     `nil` to take whatever the database records. Give it when the
    ///     keys come from one algorithm, such as 20 for SHA-1, so that a
    ///     database hashed another way is refused at once.
    ///
    /// Opening reads and checks the header and then the root header, in
    /// that order, and writes nothing. A root header that cannot be
    /// trusted, because its committed size is past the end of the storage,
    /// smaller than a database can be, or not at a trailer whose checksum
    /// verifies, is refused with the position after the last trailer that
    /// does verify; ``recover(_:ignoringRootHeader:)`` cuts the storage back to it. Nothing is
    /// dropped by opening.
    ///
    /// **A full copy that did not finish opens.** When a sync from 0
    /// (``applyReplicated(at:from:count:)``) stops before all its bytes
    /// have arrived, the storage holds the source's header, a committed
    /// size of zero and the 4096-byte blocks of data that arrived whole:
    /// a database without a first commit. With at least one block it is
    /// longer than a new database. Opening it then succeeds and checks
    /// nothing, so that the next sync can replace it: its ``replicaState``
    /// is a size of zero and a checksum of zero, for which the source
    /// answers 0, and a sync from 0 replaces it. Everything else on it
    /// throws ``XitDBError/invalidDatabase``: ``committedSize``, every read
    /// and write through ``rootCursor``, ``snapshot()``,
    /// ``replicationStart(for:)``, reading committed bytes, a sync from
    /// anywhere but 0, and compaction from it or into it. ``recover(_:ignoringRootHeader:)``,
    /// instead of opening, cuts such a storage back to the last commit of
    /// the source that arrived whole.
    ///
    /// A copy that stopped inside its first block of data left no block,
    /// and neither did one whose blocks were still in a
    /// ``BufferedFileStorage``'s buffer when its process ended. The file
    /// then holds the two headers and no more, which is what a creation
    /// that did not finish leaves.
    ///
    /// **A creation that did not finish does not open.** A storage with a
    /// header, a committed size of zero and no more bytes than a new
    /// database has is what a process that died while creating a database
    /// left. It is refused with one of the errors below, by what is there.
    /// ``init(creating:hashSize:hashID:fileID:)`` accepts it and creates
    /// over it, with a new file ID unless one is given; where the first
    /// commit's trailer is whole, which
    /// ``XitDBError/untrustedRootHeader(lastVerified:)`` says, ``recover(_:ignoringRootHeader:)``
    /// finishes the creation with the file ID the storage has.
    ///
    /// - Throws: ``XitDBError/invalidDatabase`` if the storage is empty or
    ///   does not start with a database header, or if no trailer in it
    ///   verifies, so that it holds no commit; ``XitDBError/invalidVersion``
    ///   if it was written in a version of the format this implementation
    ///   does not read; ``XitDBError/invalidHashSize`` if `hashSize` was
    ///   given and is not the database's;
    ///   ``XitDBError/untrustedRootHeader(lastVerified:)`` if the root
    ///   header cannot be trusted and some trailer verifies;
    ///   ``XitDBError/endOfStream`` if the storage is too short to hold its
    ///   headers; and ``XitDBError/storageFailure(errno:)`` if the storage
    ///   fails.
    public convenience init(opening storage: any WritableStorage, hashSize: Int? = nil) throws(XitDBError) {
        try self.init(opening: storage, hashSize: hashSize, random: RandomSource(SystemRandomNumberGenerator()))
    }

    /// Opens the database in a storage, with the hasher of its keys.
    ///
    /// This is ``init(opening:hashSize:)`` with the hash size the hasher's:
    /// it opens what that opens and refuses what that refuses, and the
    /// database holds the hasher from then on, as do its snapshots and the
    /// target ``compact(into:hashID:fileID:offsetMap:)`` makes.
    ///
    /// A hasher chosen while the program runs passes as it is. To choose
    /// one by the file, read the header first:
    ///
    /// ```swift
    /// let header = try DatabaseHeader(reading: storage)
    /// let hashing: any KeyHashing.Type = header.hashSize == 20 ? Insecure.SHA1.self : SHA256.self
    /// let database = try Database(opening: storage, hashing: hashing)
    /// ```
    ///
    /// - Parameters:
    ///   - storage: Where the database's bytes are. The database becomes
    ///     the only writer to it.
    ///   - hashing: The hash function of the database's keys. Its
    ///     ``KeyHashing/size`` must be the database's hash size. Only the
    ///     size is checked: the header's hash ID is not, since XitDB never
    ///     interprets it.
    /// - Throws: ``XitDBError/invalidHashSize`` if the database's hash size
    ///   is not the hasher's, which is checked once the header has been
    ///   read and before anything else is, and otherwise what
    ///   ``init(opening:hashSize:)`` throws for a storage opened without a
    ///   stated size.
    public convenience init(opening storage: any WritableStorage, hashing: (some KeyHashing).Type) throws(XitDBError) {
        try self.init(
            opening: storage, hashSize: nil, random: RandomSource(SystemRandomNumberGenerator()),
            hasher: KeyHasher(hashing))
    }

    /// Creates a database in an empty storage, at format version 2.
    ///
    /// A storage that holds what a creation that did not finish left is
    /// accepted as well, and created over: a database header for this hash
    /// size, a committed size of zero, and no more bytes than a new
    /// database has, as a process that died while creating one leaves.
    /// Such a storage holds nothing, since its first commit never
    /// finished. It is emptied, and the database is created as in an empty
    /// storage, with a new file ID unless one is given. Any other bytes are
    /// refused and left as they are, a database without a first commit that
    /// is longer than a new one among them: that is a full copy that did
    /// not finish, which ``init(opening:hashSize:)`` opens.
    ///
    /// - Parameters:
    ///   - storage: Where the database's bytes go. It must be empty or
    ///     hold what an unfinished creation left, and the database becomes
    ///     the only writer to it.
    ///   - hashSize: The size in bytes of every hash in the database, such
    ///     as 20 for SHA-1: from 1 to 65535.
    ///   - hashID: An identifier of the hash algorithm, recorded in the
    ///     header for whoever reads the file. XitDB never interprets it.
    ///   - fileID: The database's file ID. Left out, a random one is chosen,
    ///     which is what a database should normally have.
    /// - Throws: ``XitDBError/storageNotEmpty`` if the storage holds bytes
    ///   that are not what an unfinished creation left;
    ///   ``XitDBError/invalidHashSize`` if `hashSize` is 0 or more than
    ///   65535, or if the storage holds an unfinished creation of a
    ///   database with another hash size, which is left as it is; and
    ///   ``XitDBError/storageFailure(errno:)`` if the storage fails. A
    ///   creation ends with the database's first commit, of an empty root,
    ///   and where the write of its root header throws, the root header
    ///   is read back at once. So a failure at the end of it is
    ///   ``XitDBError/commitNotSynced(_:)``, after which the storage holds
    ///   the new database, to be opened: the sync after the root header
    ///   failed, or the root header's write threw and the storage has it
    ///   whole all the same. Where that write threw and the storage has
    ///   the root header still empty, the storage's error is thrown as it
    ///   came, and the storage holds a creation that did not finish, which
    ///   the next creation creates over and
    ///   ``recover(_:ignoringRootHeader:)`` finishes; a write of the root
    ///   header that is cut short leaves that, since a new database's
    ///   committed size has only its last byte other than zero.
    ///   ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` is left
    ///   for a storage that cannot be read back, or that leaves the size
    ///   neither zero nor whole, which is what creating refuses with
    ///   ``XitDBError/storageNotEmpty`` and a recovery finishes too.
    public convenience init(
        creating storage: any WritableStorage,
        hashSize: Int,
        hashID: HashID? = nil,
        fileID: UInt64? = nil
    ) throws(XitDBError) {
        try self.init(
            creating: storage, hashSize: hashSize, hashID: hashID, fileID: fileID,
            random: RandomSource(SystemRandomNumberGenerator()))
    }

    /// Creates a database in an empty storage, with the hasher of its
    /// keys.
    ///
    /// This is ``init(creating:hashSize:hashID:fileID:)`` with the hash
    /// size the hasher's ``KeyHashing/size``: it writes the same bytes,
    /// accepts and refuses the same storages, and the database holds the
    /// hasher from then on, as do its snapshots and the target
    /// ``compact(into:hashID:fileID:offsetMap:)`` makes. Nothing of the
    /// hasher is written but its size: say which hash it is in `hashID`,
    /// for whoever reads the file.
    ///
    /// - Parameters:
    ///   - storage: Where the database's bytes go. It must be empty or
    ///     hold what an unfinished creation left, and the database becomes
    ///     the only writer to it.
    ///   - hashing: The hash function of the database's keys.
    ///   - hashID: An identifier of the hash algorithm, recorded in the
    ///     header for whoever reads the file. XitDB never interprets it,
    ///     and takes none from the hasher.
    ///   - fileID: The database's file ID. Left out, a random one is chosen,
    ///     which is what a database should normally have.
    /// - Throws: What ``init(creating:hashSize:hashID:fileID:)`` throws:
    ///   ``XitDBError/invalidHashSize`` if the hasher's size is 0 or more
    ///   than 65535, or if the storage holds an unfinished creation of a
    ///   database with another hash size.
    public convenience init(
        creating storage: any WritableStorage,
        hashing: (some KeyHashing).Type,
        hashID: HashID? = nil,
        fileID: UInt64? = nil
    ) throws(XitDBError) {
        let hasher = KeyHasher(hashing)
        try self.init(
            creating: storage, hashSize: hasher.size, hashID: hashID, fileID: fileID,
            random: RandomSource(SystemRandomNumberGenerator()), hasher: hasher)
    }

    /// Opens or creates a database, as Zig's `DB.init` does: a hash size on
    /// an empty storage creates, and so it does on what a creation that
    /// did not finish left. For the ported tests, which follow Zig's
    /// shape, and with a source of randomness of the caller's, so that a
    /// test can fix the file ID and the commit IDs and compare whole files.
    package convenience init(
        storage: any WritableStorage,
        hashSize: UInt16?,
        hashID: HashID? = nil,
        fileID: UInt64? = nil,
        random: any RandomNumberGenerator = SystemRandomNumberGenerator()
    ) throws(XitDBError) {
        try self.init(
            storage: storage, hashSize: hashSize, hashID: hashID, fileID: fileID, random: RandomSource(random))
    }

    /// Opens or creates a database, as above, drawing from a source another
    /// database draws from: what a compaction opens its target with.
    ///
    /// This is the original's `init` step for step, which the two public
    /// initialisers each do a part of. A database whose first commit never
    /// finished holds nothing. If it is no bigger than a new database, it
    /// was interrupted while being created, so it is created again;
    /// otherwise it is a full copy that was interrupted, which is left for
    /// the next sync to replace. Where the storage cannot be emptied
    /// because its file was opened to be read, the cut is refused, and so
    /// is the opening, with the storage's error, as the original refuses
    /// it since `2b8a980`; until then both left an unfinished creation
    /// there and opened it as a database without a first commit.
    /// ``init(opening:hashSize:)`` refuses such a file with errors of its
    /// own, and cuts nothing.
    ///
    /// - Throws: What the two public initialisers throw, except
    ///   ``XitDBError/storageNotEmpty``; `invalidHashSize` also if a hasher
    ///   is given whose size is not the hash size.
    package convenience init(
        storage: any WritableStorage,
        hashSize: UInt16?,
        hashID: HashID? = nil,
        fileID: UInt64? = nil,
        random: RandomSource,
        hasher: KeyHasher? = nil
    ) throws(XitDBError) {
        // A hasher of another size than the one asked for is refused before
        // anything is cut.
        if let hasher, let hashSize, hasher.size != Int(hashSize) { throw .invalidHashSize }
        // Without a hash size nothing can be created, so nothing is cut.
        if let hashSize, try storage.length > 0, let left = try Database.unfinishedCreation(in: storage) {
            if left.hashSize != hashSize { throw .invalidHashSize }
            try storage.truncate(to: 0)
        }
        if try storage.length == 0 {
            guard let hashSize else { throw .invalidHashSize }
            try self.init(
                creating: storage, hashSize: Int(hashSize), hashID: hashID, fileID: fileID, random: random,
                hasher: hasher)
        } else {
            let header = try DatabaseHeader(reading: storage)
            if let hashSize, header.hashSize != hashSize { throw .invalidHashSize }
            if let hasher, Int(header.hashSize) != hasher.size { throw .invalidHashSize }
            self.init(header: header, storage: storage, random: random, hasher: hasher)
            // Only a database that has its first commit is checked.
            if try reader.recordedSize() > 0 {
                try reader.verifyRootHeader()
            }
        }
    }

    /// Opens a database with a given source of randomness for its commit
    /// IDs.
    package convenience init(opening storage: any WritableStorage, hashSize: Int?, random: any RandomNumberGenerator)
        throws(XitDBError)
    {
        try self.init(opening: storage, hashSize: hashSize, random: RandomSource(random))
    }

    /// Opens a database drawing its commit IDs from a source another
    /// database draws from, with the hasher it was given, if any.
    ///
    /// - Throws: What ``init(opening:hashSize:)`` throws, `invalidHashSize`
    ///   also if the database's hash size is not the hasher's.
    package convenience init(
        opening storage: any WritableStorage, hashSize: Int?, random: RandomSource, hasher: KeyHasher? = nil
    ) throws(XitDBError) {
        let header = try DatabaseHeader(reading: storage)
        if let hashSize, Int(header.hashSize) != hashSize { throw .invalidHashSize }
        if let hasher, Int(header.hashSize) != hasher.size { throw .invalidHashSize }
        self.init(header: header, storage: storage, random: random, hasher: hasher)
        // A full copy that did not finish opens as it is, with nothing
        // checked, so that the next sync from 0 can replace it. Everything
        // else is checked, a creation that did not finish included, which
        // the check refuses.
        if try !reader.holdsUnfinishedCopy() {
            try reader.verifyRootHeader()
        }
    }

    /// A database over a storage whose header has been read, with nothing
    /// else read or checked.
    private init(header: DatabaseHeader, storage: any WritableStorage, random: RandomSource, hasher: KeyHasher?) {
        let storage = BuiltInStorage(storage)
        self.storage = storage
        identity = DatabaseIdentity(header: header)
        self.reader = DatabaseReader(storage: storage, identity: identity)
        self.transactionStart = nil
        self.random = random
        self.hasher = hasher
    }

    /// The header of a creation that did not finish, if that is what a
    /// storage holds: a database header that reads, no first commit, and
    /// no more bytes than a new database of its version has. `nil` for
    /// anything else, bytes that are no database included.
    ///
    /// - Throws: Only the storage's own errors.
    package static func unfinishedCreation(in storage: any ReadableStorage) throws(XitDBError) -> DatabaseHeader? {
        let header: DatabaseHeader
        do throws(XitDBError) {
            header = try DatabaseHeader(reading: storage)
        } catch {
            switch error {
            case .invalidDatabase, .invalidVersion, .endOfStream: return nil
            default: throw error
            }
        }
        let length = try storage.length
        guard length <= header.minimumFileSize else { return nil }
        if length >= header.dataStart {
            var size = InlineArray<8, UInt8>(repeating: 0)
            var span = size.mutableSpan
            let read = try storage.read(into: &span, at: header.fileSizePosition)
            guard read == 8 else { return nil }
            let recorded: UInt64 = size.span.bigEndian(at: 0)
            if recorded != 0 { return nil }
        }
        return header
    }

    /// Creates a database with a given source of randomness for its file ID
    /// and commit IDs.
    package convenience init(
        creating storage: any WritableStorage,
        hashSize: Int,
        hashID: HashID?,
        fileID: UInt64?,
        random: any RandomNumberGenerator
    ) throws(XitDBError) {
        try self.init(
            creating: storage, hashSize: hashSize, hashID: hashID, fileID: fileID, random: RandomSource(random))
    }

    /// Creates a database drawing its file ID, when none is given, and its
    /// commit IDs from a source another database draws from, in that
    /// order: the file ID is drawn here, before the first commit, whose ID
    /// is zero. The database holds the hasher it is given, if any.
    ///
    /// - Throws: What ``init(creating:hashSize:hashID:fileID:)`` throws,
    ///   `invalidHashSize` also, before anything is looked at, if a hasher
    ///   is given whose size is not `hashSize`.
    package init(
        creating storage: any WritableStorage,
        hashSize: Int,
        hashID: HashID?,
        fileID: UInt64?,
        random: RandomSource,
        hasher: KeyHasher? = nil
    ) throws(XitDBError) {
        if let hasher, hasher.size != hashSize { throw .invalidHashSize }
        // An empty storage, or what a creation that did not finish left,
        // which holds nothing and is created over. Anything else is
        // refused before a byte is written.
        var createsOver = false
        if try storage.length > 0 {
            guard let left = try Database.unfinishedCreation(in: storage) else { throw .storageNotEmpty }
            guard Int(left.hashSize) == hashSize else { throw .invalidHashSize }
            createsOver = true
        }
        guard let hashSize = UInt16(exactly: hashSize), hashSize > 0 else { throw .invalidHashSize }
        if createsOver {
            try storage.truncate(to: 0)
        }
        let header = DatabaseHeader(
            fileID: fileID ?? random.next(),
            hashID: hashID ?? HashID(rawValue: 0),
            hashSize: hashSize
        )

        let storage = BuiltInStorage(storage)
        self.storage = storage
        identity = DatabaseIdentity(header: header)
        self.reader = DatabaseReader(storage: storage, identity: identity)
        self.transactionStart = nil
        self.random = random
        self.hasher = hasher

        let headerBytes = InlineArray<20, UInt8> { (output: inout OutputSpan<UInt8>) in
            header.encode(into: &output)
        }
        try storage.write(headerBytes.span, at: 0)
        // The root header, empty, and a commit of an empty root, so that
        // the file ends with a trailer as it does after any transaction.
        try writeEmptyRootHeader()
        // The first commit's ID is zero, so a new database's bytes
        // depend only on its header.
        try commitRoot(Slot(), commitID: 0, over: 0)
        try syncAfterTheRootHeader()
    }

    /// The engine under a ``SnapshotDatabase``: a database over a snapshot's
    /// read half with the root pinned, at no I/O cost. It reads the
    /// snapshot's commit whatever the writer has done since; nothing public
    /// writes through it, since the type that holds it has no writing
    /// members, and the storage's snapshot case refuses a write from inside
    /// the module with ``XitDBError/cursorNotWritable``. Like every database it
    /// belongs to one thread or task at a time: each task that reads a
    /// snapshot opens a database of its own over it, which costs a few small
    /// objects and no read.
    ///
    /// - Parameter snapshot: The commit to read.
    init(reading snapshot: Snapshot) {
        let storage = BuiltInStorage.snapshot(snapshot.storage)
        self.storage = storage
        identity = DatabaseIdentity(header: snapshot.header)
        reader = DatabaseReader(
            storage: storage,
            identity: identity,
            pinnedRoot: RootHeader(root: snapshot.root, fileSize: snapshot.committedSize),
            pinnedCommitRoot: snapshot.commitRoot
        )
        transactionStart = nil
        random = RandomSource(SystemRandomNumberGenerator())
        hasher = snapshot.hasher
    }

    /// The hash of a key's bytes, by the hasher the database was given.
    ///
    /// - Throws: `noKeyHashing` if the database was given none.
    func keyHash(of bytes: [UInt8]) throws(XitDBError) -> KeyHash {
        guard let hasher else { throw .noKeyHashing }
        return hasher.hash(bytes)
    }

    /// The number of bytes that belong to committed transactions.
    ///
    /// Bytes beyond this, if the storage has any, are what an unfinished
    /// transaction left. They are discarded when the next one starts.
    ///
    /// - Throws: ``XitDBError/invalidDatabase``,
    ///   ``XitDBError/truncatedDatabase`` or
    ///   ``XitDBError/storageFailure(errno:)`` if the storage no longer
    ///   holds a database that checks out.
    public var committedSize: UInt64 {
        get throws(XitDBError) {
            try reader.committedSize
        }
    }

    /// Writes the root header again and asks the storage for the sync that
    /// ends a commit: when it returns, the commit this database reads is
    /// on the disk as far as the storage's durability calls for. It
    /// commits nothing, and changes nothing that the database goes by.
    ///
    /// A call that committed and returned has made this sync. It is for
    /// the commit that is not known to be synced: the one whose call threw
    /// ``XitDBError/commitNotSynced(_:)``. The next commit that passes
    /// makes the sync good; a program with nothing more to commit calls
    /// this. ``hasUnsyncedCommit`` says whether this database knows of a
    /// sync that is owed. It cannot know of one that the process before it
    /// left owing, or of the one after a creation or a recovery that threw
    /// ``XitDBError/commitNotSynced(_:)`` and handed out no database: so
    /// this call does the same whether it knows of one or not, and a
    /// program may make it on a database it has just opened.
    ///
    /// The root header's eight bytes are written first, every time. A
    /// sync that failed can leave the system holding those bytes in memory
    /// and taking them for written, or giving back the ones from before,
    /// on Linux and on macOS; a sync asked again with nothing written then
    /// passes with the commit not on the disk. Written again, the bytes
    /// are the sync's to write. They are the committed size this database
    /// holds for the last commit it knows, from that commit until a sync
    /// passes, which after a commit in doubt that follows one not synced
    /// is the earlier commit's, and after a full copy onto a file whose
    /// directory could not be synced the copy's. Where it holds none, as
    /// on a database just opened, they are the bytes the storage reads,
    /// read and written back. Ask the database for this sync, and not the
    /// storage, which writes nothing before its own.
    ///
    /// It is a call of the database that writes, as a transaction is. A
    /// second ``Database`` on a storage that another one writes to must
    /// not make it: between its read of the root header and its write of
    /// the same bytes, the writer may have committed, and that commit's
    /// root header would be put back. A reader is a ``ReadOnlyDatabase``,
    /// which has no sync.
    ///
    /// What is asked is the storage's ``WritableStorage/sync(_:)`` after a
    /// root header. A ``FileStorage`` makes the sync its durability names,
    /// and then the sync of its directory, where a full copy onto the file
    /// has left that owed. A ``BufferedFileStorage`` flushes first, which
    /// writes a root header its buffer still holds. A ``MemoryStorage``
    /// does nothing but take the eight bytes. At ``Durability/unsynced``
    /// no sync call is made: the root header is written, and a
    /// ``BufferedFileStorage`` flushes. It promises what a commit that
    /// returned promises at the storage's durability, and no more.
    ///
    /// When it throws, it has changed nothing that the database goes by, and
    /// the error says which of two it was. Where the database holds a commit that
    /// is not synced, the error is ``XitDBError/commitNotSynced(_:)``, with the
    /// storage's error inside: the commit stands, and is still not known to
    /// be on the disk. That is what a write that waits on this sync is to be
    /// told, and a handler that goes by an error's kind tells it unaided; for
    /// the caller of this method it means that the sync is still owed, to be
    /// asked for again or made by the next commit. Where the database holds
    /// none when the call is made, as on a database just opened, or after a
    /// commit in doubt or a root header's write that committed nothing while
    /// no earlier commit was owed its sync, the error is the storage's as it
    /// came: a ``XitDBError/storageFailure(errno:)`` there is of the kind
    /// ``XitDBError/Kind/storage`` and means what that kind says, that asking
    /// again later is the right answer.
    ///
    /// A call that throws once it has tried to write the root header leaves
    /// the sync owed, whatever was owed before: ``hasUnsyncedCommit`` is
    /// `true` from then until a sync passes. Nothing else changes. The
    /// database holds no commit that it did not hold and reads as it read,
    /// by the size it holds or, holding none, what the storage reads; and
    /// this call made again, if it fails again, throws in the same form:
    /// ``XitDBError/commitNotSynced(_:)`` where a commit is held, the
    /// storage's error as it came where none is. A call that throws before
    /// that write (inside a transaction, on a storage that is closed, on a
    /// root header that cannot be read) leaves everything as it was.
    ///
    /// **Where the promise does not hold.** It holds for every commit this
    /// library made with its syncs: such a commit has its bytes on the disk
    /// before the root header names them, by the commit's first sync, so
    /// only the root header's eight bytes can be owed, and this call writes
    /// those again. A file whose bytes were never synced by whoever wrote
    /// them is another matter: one written at ``Durability/unsynced``, or
    /// put there by a tool that made no sync. Where a sync of such a file
    /// fails, this call's, a commit's or one in a process before, the
    /// system can take the bytes it could not write for written, or give
    /// back the bytes from before, with no crash; this call made later
    /// writes only the root header again, passes, and does not show that
    /// the commit's own bytes are on the disk. The library writes again
    /// only what it knows it wrote. So once a sync has failed on such a
    /// file, a later sync that passes is no proof. What puts the database
    /// on the disk then is a full copy into another file, every byte
    /// written again and synced: a replica filled from zero, or a
    /// compaction. The copy holds what the database reads when it is made;
    /// bytes the system has already given up are not brought back by it.
    ///
    /// After ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` it
    /// does not say whether the commit stands: ask ``committedSize`` for
    /// that first.
    ///
    /// - Throws: ``XitDBError/nestedTopLevelWrite`` inside a transaction,
    ///   before the storage is asked: the sync says that a commit is
    ///   complete, and a transaction's bytes are not one. Where the
    ///   database holds a commit that is not synced,
    ///   ``XitDBError/commitNotSynced(_:)`` with what the storage threw
    ///   inside. Where it holds none, what the storage threw, as it came:
    ///   ``XitDBError/storageFailure(errno:)`` if its sync or its flush
    ///   fails, or the read or the write of the root header;
    ///   ``XitDBError/endOfStream`` if the storage ends before the root
    ///   header does; ``XitDBError/storageClosed`` if a file storage has
    ///   been closed; and whatever a storage of the caller's own throws.
    public func sync() throws(XitDBError) {
        guard transactionStart == nil else { throw .nestedTopLevelWrite }
        do throws(XitDBError) {
            try writeTheRootHeaderAgain()
            try storage.sync(.afterRootHeader)
        } catch {
            // A commit this database holds stands, whatever failed here,
            // and is still not known to be on the disk: the error says so.
            // Where none is held, no commit of this database's is known to
            // be unsynced, and the storage's error is its own.
            //
            // Nothing is held because of this call. The engine holds a
            // commit's size where it knows that the bytes under it went to
            // the disk, as far as the durability calls for, in a sync that
            // passed before the root header named
            // them. Of a root header it has only written again it knows no
            // such thing: the file may be one whose writer made no sync, and
            // then the sync that failed here was the first to cover those
            // bytes, which the system may give back with the root header. A
            // size held there would name bytes that are gone, and the next
            // sync would write it over a root header that was sound. So the
            // database goes on reading what the storage reads.
            throw heldCommittedSize != nil ? .commitNotSynced(error) : error
        }
        nothingIsOwedASync()
    }

    /// Writes the committed size in the root header again, so that a sync
    /// after it has those eight bytes to write: after a sync that failed,
    /// a system may hold them in memory and take them for written, or
    /// give back the ones from before.
    ///
    /// Where the engine holds the size of a commit it made, that size is
    /// written, from memory: the storage is given again what it was given.
    /// Where it holds none, as on a database just opened or after a commit in
    /// doubt with no earlier commit owed its sync, the eight bytes are
    /// written as the storage reads them now, so that nothing is decided here
    /// that the engine does not know. Nothing the database reads changes
    /// either way. A write that fails leaves the size held; the storage's own
    /// bytes may then be the old ones, the new or torn, which is a crash's
    /// concern and another opener's, as after any commit in doubt.
    ///
    /// From the write being tried the storage is owed a sync after a root
    /// header (``hasUnsyncedCommit``), as from a commit's write of it.
    ///
    /// - Throws: The storage's error as it came; `endOfStream` if the
    ///   storage ends before the root header does.
    private func writeTheRootHeaderAgain() throws(XitDBError) {
        if let held = heldCommittedSize {
            // A size is held only while a sync is owed: the flag is set.
            try writeCommittedSize(held)
        } else {
            var bytes = InlineArray<8, UInt8>(repeating: 0)
            var span = bytes.mutableSpan
            let read = try storage.read(into: &span, at: header.fileSizePosition)
            guard read == 8 else { throw .endOfStream }
            // From here a root header's write is tried, and what the disk
            // has of it is not known until a sync has passed, as from a
            // commit's.
            hasUnsyncedCommit = true
            try storage.write(bytes.span, at: header.fileSizePosition)
        }
    }

    /// Makes everything the transaction in progress has written so far
    /// immutable, as if it had been committed: later writes copy it instead
    /// of changing it in place.
    ///
    /// Within a transaction, data the transaction created is changed in place,
    /// because nothing committed can refer to it. That stops being safe once a
    /// slot has been copied to a second place: both places then name the same
    /// data, and a change through one shows through the other. Freezing after
    /// the copy protects what the copy points at from writes through the
    /// original; the article on cloning, freeze and stale handles says what
    /// it does not protect.
    ///
    /// The caller's part: finish any ``Cursor/writeBytes(formatTag:_:)`` before
    /// freezing, since a byte array grows only while it is the last thing
    /// written. Afterwards every cursor and collection made before the freeze
    /// is stale: it still points into data that is now frozen, so a write
    /// through it is refused with ``XitDBError/staleCursor`` before anything is
    /// written, while its reads go on working. To go on writing, use the
    /// transaction's cursor, the one ``withTransaction(_:)`` or a history
    /// append handed the body, or any cursor at the same slot, such as the
    /// cursor of a collection made from it: making a collection from it is
    /// allowed, so a collection made again from it is fresh, and so is every
    /// cursor taken from it, and so is writing a value through it, with
    /// ``Cursor/write(_:)-(WritableData)`` or ``Cursor/writeIfEmpty(_:)``; its slot is the
    /// engine's own record, which nothing inside
    /// the transaction can copy, and every write re-reads it. A byte writer
    /// through it is refused, and so is every other cursor from before the
    /// freeze for every write, inits included: a held handle's init would
    /// rewrite its slot in a record that a copy may have left behind, which
    /// lost writes silently.
    /// ``LinkedArrayList/append(contentsOf:)-(Slot)`` freezes the same way and
    /// stales its own list too. Finish any ``Cursor/writeBytes(formatTag:_:)``
    /// first: a freeze while a byte writer's body runs is refused.
    ///
    /// - Throws: ``XitDBError/expectedTxStart`` outside a transaction,
    ///   ``XitDBError/byteWriterOpen`` while a byte writer's body is
    ///   running.
    public func freeze() throws(XitDBError) {
        guard transactionStart != nil else { throw .expectedTxStart }
        guard openByteWriters == 0 else { throw .byteWriterOpen }
        transactionStart = try storage.length
        noteFreeze()
    }

    // MARK: Transactions and the cursors made in them

    /// The transaction number a cursor made now records: the transaction in
    /// progress, or zero outside any.
    var cursorTransaction: UInt64 {
        transactionStart == nil ? 0 : transactionNumber
    }

    /// Counts a freeze of the transaction in progress: ``freeze()`` or a
    /// concat.
    func noteFreeze() {
        freezeNumber &+= 1
    }

    /// Starts the next transaction: numbers it and clears the poison.
    func beginTransaction() {
        transactionNumber &+= 1
        poisoned = false
    }

    /// Records that the transaction in progress did not commit.
    func recordFailedTransaction() {
        let number = transactionNumber
        if let last = failedTransactions.last, last.upperBound &+ 1 == number {
            failedTransactions[failedTransactions.count - 1] = last.lowerBound...number
        } else {
            failedTransactions.append(number...number)
        }
    }

    /// Whether the transaction with this number ended without committing.
    func transactionFailed(_ number: UInt64) -> Bool {
        var low = 0
        var high = failedTransactions.count
        while low < high {
            let middle = (low + high) / 2
            let range = failedTransactions[middle]
            if number < range.lowerBound {
                high = middle
            } else if number > range.upperBound {
                low = middle + 1
            } else {
                return true
            }
        }
        return false
    }

    /// Marks the transaction in progress as poisoned: an operation failed
    /// after writing.
    func poison() {
        if transactionStart != nil { poisoned = true }
    }

    /// Counts a write the engine issued to the storage.
    func noteWrite() {
        writesIssued &+= 1
    }

    /// Records the transaction's cursor: the first callback cursor made in
    /// the transaction. Later callbacks' cursors are ordinary handles.
    func noteBody(_ position: UInt64?) {
        if bodyPosition == nil { bodyPosition = position }
    }

    /// Refuses a write below the transaction's frozen point before it is
    /// made: every byte there is committed or frozen, and a
    /// write into it in place would change what another handle, a clone or
    /// an earlier moment refers to. The transaction's own slot is the
    /// exception, the engine's own record that nothing else reaches; a
    /// write that leaves the bytes unchanged is exempted by its caller. A
    /// position inside the file's headers is not frozen data but a damaged
    /// pointer, which the reads that follow report as a damaged file.
    func checkPosition(_ position: UInt64) throws(XitDBError) {
        guard let start = transactionStart, position >= header.dataStart else { return }
        if position < start, position != bodyPosition { throw .immutableBytes }
    }

    /// Writes a slot back from an init part, which always writes its slot:
    /// one that is unchanged does not count as a write of the transaction's.
    func writeSlot(_ slot: Slot, at position: UInt64, unchangedFrom old: Slot) throws(XitDBError) {
        if slot != old { try checkPosition(position) }
        let bytes = InlineArray<9, UInt8> { (output: inout OutputSpan<UInt8>) in slot.encode(into: &output) }
        try storage.write(bytes.span, at: position)
        if slot != old { noteWrite() }
    }

    // MARK: Commit and rollback

    /// The next value from the random source: a commit ID.
    func nextCommitID() -> UInt64 {
        random.next()
    }

    /// Writes the root header of a database that has no commit yet: zeros
    /// from the end of the database header to where the data starts, as
    /// many as the format's version has there. The committed size among
    /// them is zero until the first commit, or a full copy, has finished.
    func writeEmptyRootHeader() throws(XitDBError) {
        // Version 1's root header is the longest: seventeen bytes.
        let zeros = InlineArray<17, UInt8>(repeating: 0)
        let count = Int(header.dataStart - RootHeader.position)
        try storage.write(zeros.span.extracting(0..<count), at: RootHeader.position)
    }

    /// Points the root header at the trailer that ends the storage, by
    /// writing the storage's length as the committed size: Zig's
    /// `writeRootHeader`. Those eight bytes are all a commit rewrites; in a
    /// version 1 file the copy of the root slot before them is left as it
    /// is.
    ///
    /// This is the commit, in place: the storage's bytes are the database
    /// a reader sees. From here on the storage is owed its sync after a
    /// root header (``hasUnsyncedCommit``), whether the write passes or
    /// fails, and where it passes the engine holds the size it wrote.
    ///
    /// A write that throws may have written none of the eight bytes, all
    /// or some. The engine does not leave that to its caller where it can
    /// say: it reads the eight bytes back at once
    /// (``errorAfterAFailedWrite(ofTheRootHeaderFor:over:_:)``).
    ///
    /// - Parameter before: The committed size the root header has if this
    ///   write does not land: the size a transaction began from, zero for a
    ///   creation and for a full copy in place, whose root header is empty
    ///   until now, and a replica's committed size for a sync at it.
    /// - Throws: The storage's error if its length cannot be asked, before
    ///   anything is written. If the write itself fails: `commitNotSynced`
    ///   where the storage reads the size written, and the commit stands; the
    ///   storage's error as it came where it reads the size from before, and
    ///   nothing was committed; `commitInDoubt`, with the size written and
    ///   the storage's error, where it cannot be read or reads neither,
    ///   unless the engine holds an earlier commit's size and writes it back,
    ///   when the storage's error is thrown as it came.
    func writeRootHeader(over before: UInt64) throws(XitDBError) {
        let fileSize = try storage.length
        hasUnsyncedCommit = true
        do throws(XitDBError) {
            try writeCommittedSize(fileSize)
        } catch {
            throw errorAfterAFailedWrite(ofTheRootHeaderFor: fileSize, over: before, error)
        }
        // The commit is made. Until a sync after it passes the engine
        // holds its size and does not ask the storage for it.
        heldCommittedSize = fileSize
    }

    /// The root header of a file that a full copy is being written into
    /// and that has no name yet: the storage's length as the committed
    /// size, as ``writeRootHeader(over:)`` writes it. It commits nothing:
    /// the old file is the database until the new one is given its name,
    /// so nothing is owed for it and nothing held, and whoever gives the
    /// file its name says what is.
    ///
    /// - Returns: The committed size written, which is held if the file
    ///   is given its name and its directory cannot be synced.
    /// - Throws: The storage's error as it came.
    func writeRootHeaderOfANewFile() throws(XitDBError) -> UInt64 {
        let size = try storage.length
        try writeCommittedSize(size)
        return size
    }

    /// Writes a committed size into the root header: eight bytes.
    private func writeCommittedSize(_ size: UInt64) throws(XitDBError) {
        let bytes = InlineArray<8, UInt8> { (output: inout OutputSpan<UInt8>) in
            output.appendBigEndian(size)
        }
        try storage.write(bytes.span, at: header.fileSizePosition)
    }

    /// The committed size as the storage reads the root header's eight
    /// bytes now, with nothing checked, or `nil` where it cannot be read
    /// whole.
    private func committedSizeTheStorageReads() -> UInt64? {
        var bytes = InlineArray<8, UInt8>(repeating: 0)
        var span = bytes.mutableSpan
        guard let read = try? storage.read(into: &span, at: header.fileSizePosition), read == 8 else { return nil }
        return bytes.span.bigEndian(at: 0)
    }

    /// What a commit throws whose root header's write threw, decided by
    /// reading the eight bytes back at once. A transaction's path reads
    /// the committed size at this point in any case, to cut what the
    /// transaction left, and acts on what it reads: so the engine says
    /// what it has read, for every commit in place, and leaves its caller
    /// to ask only where the storage cannot say.
    ///
    /// - The bytes are the size written: the commit stands. The engine
    ///   holds the size, as after a write that returned, and the error is
    ///   `commitNotSynced`: no sync followed.
    /// - The bytes are the size from before: nothing was committed, and
    ///   the storage's error is thrown as it came, whatever follows. What
    ///   the call wrote past that size is a leftover. A transaction's
    ///   path cuts it as the failed transaction ends; where the engine
    ///   holds a size, which is then this one, that cut writes it into
    ///   the root header first
    ///   (``truncate(toCommitted:rootHeaderWritten:)``), and if that write
    ///   fails nothing is cut and the error stays the storage's:
    ///   `commitInDoubt` does not come of it. A replica's sync from its
    ///   source cuts nothing as it ends: its next sync at its committed
    ///   size writes the held size and cuts as it begins, as does the next
    ///   transaction; a sync from 0 empties the storage instead.
    /// - The read fails, or gives other bytes, as a torn write leaves:
    ///   where the engine holds no size, the commit is in doubt, and
    ///   nothing is cut here; the failed transaction's cut as it ends
    ///   reads the root header anew, and cuts only if the storage then
    ///   reads the earlier size. Where it holds the size of an earlier commit
    ///   that is not synced, it goes by that size whatever the root header
    ///   holds, and the later commit was not made; so it writes the held
    ///   size back before anything is cut. If that write passes, what the
    ///   call wrote is cut and the storage's error thrown as it came; if
    ///   it fails, nothing is cut, since the root header may name those
    ///   bytes, and the commit is in doubt for whoever else reads the
    ///   storage. The next cut writes the held size first
    ///   (``truncate(toCommitted:rootHeaderWritten:)``).
    ///
    /// What a read back gives is what every reader of the storage sees
    /// now. What a crash leaves is not known until a sync has passed,
    /// which ``hasUnsyncedCommit`` says in all three.
    private func errorAfterAFailedWrite(
        ofTheRootHeaderFor size: UInt64, over before: UInt64, _ failure: XitDBError
    ) -> XitDBError {
        let read = committedSizeTheStorageReads()
        if read == size {
            heldCommittedSize = size
            commitCount &+= 1
            return .commitNotSynced(failure)
        }
        if read == before { return failure }
        guard let held = heldCommittedSize else {
            return .commitInDoubt(committedSizeIfItStands: size, failure)
        }
        do throws(XitDBError) {
            try writeCommittedSize(held)
        } catch {
            return .commitInDoubt(committedSizeIfItStands: size, failure)
        }
        _ = try? truncate(toCommitted: held, rootHeaderWritten: true)
        return failure
    }

    /// The second sync of a commit, which makes the root header durable.
    /// The commit is made by then, so a failure here does not undo it.
    ///
    /// - Throws: `commitNotSynced`, with the storage's error.
    func syncAfterTheRootHeader() throws(XitDBError) {
        do throws(XitDBError) {
            try storage.sync(.afterRootHeader)
        } catch {
            throw .commitNotSynced(error)
        }
        nothingIsOwedASync()
    }

    /// A sync after a root header has passed, or a new file with its
    /// directory is synced: the storage holds what the engine committed,
    /// and is asked for it again.
    func nothingIsOwedASync() {
        heldCommittedSize = nil
        hasUnsyncedCommit = false
    }

    /// The committed size the engine holds for a commit that is not known
    /// to be synced, in the box its reader shares
    /// (``DatabaseIdentity/heldCommittedSize``).
    var heldCommittedSize: UInt64? {
        get { identity.heldCommittedSize }
        set { identity.heldCommittedSize = newValue }
    }

    /// Completes a transaction by appending a trailer for `root` and
    /// rewriting the root header to point at it. The caller syncs afterwards
    /// to make the header itself durable, with ``syncAfterTheRootHeader()``.
    ///
    /// - Parameter before: The committed size before this commit
    ///   (``writeRootHeader(over:)``).
    /// - Throws: The storage's error as it came for a failure before the
    ///   root header's write, which commits nothing; for a failure of that
    ///   write, what ``writeRootHeader(over:)`` throws.
    func commitRoot(_ root: Slot, commitID: UInt64, over before: UInt64) throws(XitDBError) {
        let trailerPosition = try storage.length
        let trailer = RootTrailer(fileID: header.fileID, position: trailerPosition, root: root, commitID: commitID)
        let trailerBytes = InlineArray<25, UInt8> { (output: inout OutputSpan<UInt8>) in
            trailer.encode(into: &output)
        }
        try storage.write(trailerBytes.span, at: trailerPosition)
        noteWrite()

        // Rewriting the header is what completes the transaction. The data
        // must be on the disk first: otherwise a crash could leave a header
        // that points at data which never arrived.
        try storage.sync(.beforeRootHeader)

        try writeRootHeader(over: before)
        noteWrite()
        commitCount &+= 1
    }

    /// Makes this object the database its storage now holds, after a
    /// replication from zero replaced the bytes: the header and the reader
    /// take the new file ID.
    func become(_ newHeader: DatabaseHeader) {
        identity.header = newHeader
        // Where data starts follows the format's version, which the new
        // header may have changed.
        reader.headerChanged()
    }

    /// Discards whatever lies beyond the committed size: what a transaction
    /// that failed, or a process that died, left behind.
    func truncate() throws(XitDBError) {
        _ = try truncate(toCommitted: try reader.committedSize)
    }

    /// Discards whatever lies beyond a committed size that the caller has
    /// just read from the root header, and gives the storage's length
    /// afterwards: where a transaction that begins now starts.
    ///
    /// The storage is asked for its length once where nothing is to be
    /// cut, which is every time but after a failure or a crash: that
    /// length is then the answer. After a cut it is asked again, as Zig
    /// asks, and not taken to be the committed size, so that a storage of
    /// the caller's own whose cut left it longer is written to where it
    /// ends, as it was.
    ///
    /// This never cuts the storage below a size the root header may name. (A
    /// full copy in place, which empties the storage, and a recovery, which
    /// cuts before it mends the root header, cut by themselves.) Where the
    /// size it cuts to is one the engine holds, for a commit that is not
    /// known to be synced, it has not read the root header from the storage,
    /// which may name more: a later commit's size, where that commit's write
    /// of the root header threw, could not be read back, and could not be
    /// written over. So it writes the held size into the root header first,
    /// and cuts only if that write passes. Whoever else reads the storage
    /// then finds a root header that names what the storage holds. Where
    /// nothing is held the size was read from the storage a moment ago, and
    /// nothing is written.
    ///
    /// - Parameter rootHeaderWritten: Whether the caller has just written
    ///   the held size into the root header itself.
    /// - Throws: The storage's error; where the held size's write throws
    ///   it, nothing was cut.
    func truncate(toCommitted committedSize: UInt64, rootHeaderWritten: Bool = false) throws(XitDBError) -> UInt64 {
        let length = try storage.length
        guard length > committedSize else { return length }
        if heldCommittedSize != nil, !rootHeaderWritten {
            try writeCommittedSize(committedSize)
        }
        try storage.truncate(to: committedSize)
        reader.lengthChanged()
        return try storage.length
    }

    // MARK: Copy-on-write

    /// Whether the data at `position` must be copied before it is changed:
    /// it was written before this transaction, or before the writing
    /// cursor's freeze point.
    ///
    /// - Throws: `expectedTxStart` outside a transaction.
    func isOld(_ position: UInt64, frozenAt: UInt64) throws(XitDBError) -> Bool {
        guard let transactionStart else { throw .expectedTxStart }
        return position < max(transactionStart, frozenAt)
    }

    /// Copies an index block to the end of the storage, unless this
    /// transaction made it, and returns where the block now is.
    func copyIndexBlockIfOld(_ position: UInt64, frozenAt: UInt64) throws(XitDBError) -> UInt64 {
        if !(try isOld(position, frozenAt: frozenAt)) { return position }
        let block = try reader.indexBlockBytes(at: position)
        let copyPosition = try storage.length
        try storage.write(block.span, at: copyPosition)
        noteWrite()
        return copyPosition
    }

    // MARK: Writing records

    // The engine writes only inside the storage or at its end. Every
    // position it writes at is either the storage's current length or a
    // position at which it has just read the record it is about to replace,
    // so no content of a file can send a write somewhere else. (The one
    // exception is the byte writer's seek, which is the caller's own
    // request.) This matters because a memory storage without a size limit
    // has to allocate all the way to wherever it is asked to write.

    func write(_ slot: Slot, at position: UInt64) throws(XitDBError) {
        try checkPosition(position)
        let bytes = InlineArray<9, UInt8> { (output: inout OutputSpan<UInt8>) in
            slot.encode(into: &output)
        }
        try storage.write(bytes.span, at: position)
        noteWrite()
    }

    func write(_ value: UInt64, at position: UInt64) throws(XitDBError) {
        try checkPosition(position)
        let bytes = InlineArray<8, UInt8> { (output: inout OutputSpan<UInt8>) in
            output.appendBigEndian(value)
        }
        try storage.write(bytes.span, at: position)
        noteWrite()
    }

    func write(_ header: ArrayListHeader, at position: UInt64) throws(XitDBError) {
        try checkPosition(position)
        let bytes = InlineArray<16, UInt8> { (output: inout OutputSpan<UInt8>) in
            header.encode(into: &output)
        }
        try storage.write(bytes.span, at: position)
        noteWrite()
    }

    /// Writes an index block of empty slots.
    func writeEmptyIndexBlock(at position: UInt64) throws(XitDBError) {
        try checkPosition(position)
        let block = InlineArray<144, UInt8>(repeating: 0)
        try storage.write(block.span, at: position)
        noteWrite()
    }

    /// Writes a hashed key-value pair record: the hash, the key slot, the
    /// value slot.
    func write(_ pair: KeyValuePair, hash: KeyHash, at position: UInt64) throws(XitDBError) {
        try checkPosition(position)
        let size = hash.count + 18
        if size <= 82 {
            // The record is built in the buffer it is written from, with a
            // copy for the hash and one store for each slot's value. Filled
            // a byte at a time and then moved, it was the slowest line of an
            // insert.
            var record = InlineArray<82, UInt8>(repeating: 0)
            var bytes = record.mutableSpan
            hash.copyBytes(into: &bytes)
            pair.keySlot.encode(into: &bytes, at: hash.count)
            pair.valueSlot.encode(into: &bytes, at: hash.count + 9)
            try storage.write(record.span.extracting(0..<size), at: position)
            noteWrite()
        } else {
            let record = hash.withBytes { (hashBytes: Span<UInt8>) in
                [UInt8](capacity: size) { (output: inout OutputSpan<UInt8>) in
                    pair.encodeHashed(hash: hashBytes, into: &output)
                }
            }
            try storage.write(record.span, at: position)
            noteWrite()
        }
    }
}

/// The source of a database's file ID and commit IDs, which the target of
/// a compaction shares with its source, as Zig's target is opened with the
/// source's `io`: the target draws its file ID, when none is given, and
/// then its commit IDs from the same generator, continuing where it is.
/// A box, so that a generator with state advances for both.
package final class RandomSource {
    private var generator: any RandomNumberGenerator

    /// A source over a generator of the caller's, or the system's.
    package init(_ generator: any RandomNumberGenerator) {
        self.generator = generator
    }

    /// The next value.
    package func next() -> UInt64 {
        generator.next()
    }
}

@available(*, unavailable, message: "a database is used from one thread or task at a time; send a snapshot of it")
extension Database: Sendable {}
