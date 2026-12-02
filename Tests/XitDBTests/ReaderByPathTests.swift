import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A database that only reads, opened by its file's path (brief 38, point
/// 1; the first client's review of 0.6.0, section 2, item 2): the short
/// form of a ``ReadOnlyFileStorage`` and a ``ReadOnlyDatabase`` over it, for
/// a reader that reads and goes.
///
/// What is held: it reads what the two lines read, by each way of reading
/// and with each form of the hash; its arguments reach the storage it opens,
/// which is a file opened to be read; left out, the lock is none and the
/// reading by file calls; it follows a writer; its lock is held while the
/// database or anything made from it lives, and no longer; a database that
/// is refused lets the file it opened go before the error comes, a lock
/// with it; and it refuses what the two lines refuse, with their errors.
///
/// These tests reach the storage such a database opened through the
/// engine, as they did while it was not handed out; that it is handed out
/// since 0.8.0, and what it then answers, is `ReaderFileStorageTests`.
@Suite struct ReaderByPathTests {
    /// The three ways a file is read.
    static let readings: [FileReading] = [.fileCalls, .memoryMap, .memoryMapReadAhead]

    /// How an opening is told the hash: not at all, by its size, or by the
    /// hasher. Each is a form of both the path's initialisers and the
    /// storage's.
    enum HashForm: String, CaseIterable, CustomTestStringConvertible {
        case none, size, hasher

        var testDescription: String { rawValue }

        /// The database in the file at a path, opened by the path.
        func byPath(
            _ path: String, lock: FileLock = .unlocked, reading: FileReading = .fileCalls
        ) throws(XitDBError) -> ReadOnlyDatabase {
            switch self {
            case .none: try ReadOnlyDatabase(path: path, lock: lock, reading: reading)
            case .size: try ReadOnlyDatabase(path: path, lock: lock, reading: reading, hashSize: 32)
            case .hasher: try ReadOnlyDatabase(path: path, lock: lock, reading: reading, hashing: SHA256.self)
            }
        }

        /// The same database by the two lines the path's form stands for.
        func byStorage(
            _ path: String, lock: FileLock = .unlocked, reading: FileReading = .fileCalls
        ) throws(XitDBError) -> ReadOnlyDatabase {
            let storage = try ReadOnlyFileStorage(path: path, lock: lock, reading: reading)
            switch self {
            case .none: return try ReadOnlyDatabase(opening: storage)
            case .size: return try ReadOnlyDatabase(opening: storage, hashSize: 32)
            case .hasher: return try ReadOnlyDatabase(opening: storage, hashing: SHA256.self)
            }
        }
    }

    /// The error of an opener that is refused the lock.
    private static let busy = XitDBError.lockHeld

    /// The bytes under "blob" after a round's commit: long enough that a
    /// few commits pass a page.
    private static func blob(_ round: Int) -> [UInt8] {
        [UInt8](repeating: UInt8(truncatingIfNeeded: round), count: 3000)
    }

    /// One commit of a writer: the round's number under "n" and bytes under
    /// "blob", in the map at the root.
    private static func commit(_ round: Int, through writer: Database) throws {
        try writer.withTransaction { root in
            let map = try HashMap(root)
            try map.put(UInt64(round), forKey: "n")
            try map.put(blob(round), forKey: "blob")
        }
    }

    /// A database of three commits in a new file at a path, its writer gone.
    private static func write(at path: String) throws {
        let writer = try Database(
            creating: BufferedFileStorage(path: path, access: .create, durability: .unsynced), hashing: SHA256.self)
        for round in 1...3 { try commit(round, through: writer) }
    }

    /// What a reader sees at a root, read by the keys' hashes, so that a
    /// database opened with no hasher reads it too.
    private struct State: Equatable {
        var n: UInt64?
        var blob: [UInt8]?

        init(round: Int) {
            n = UInt64(round)
            blob = ReaderByPathTests.blob(round)
        }

        init(at root: Cursor<ReadOnly>) throws {
            let map = try HashMap(root)
            n = try map.cursor(forHash: SHA256.keyHash(of: "n"))?.read(UInt64.self)
            blob = try map.cursor(forHash: SHA256.keyHash(of: "blob"))?.read([UInt8].self)
        }
    }

    /// The file storage a database opened by a path keeps to itself.
    private struct NoFileStorageUnderTheDatabase: Error {}

    private static func fileStorage(under database: ReadOnlyDatabase) throws -> FileStorage {
        guard case .file(let storage) = database.engine.storage else { throw NoFileStorageUnderTheDatabase() }
        return storage
    }

    /// The error an opening throws, or `nil` where it opens.
    private static func refusal(_ open: () throws(XitDBError) -> ReadOnlyDatabase) -> XitDBError? {
        do {
            _ = try open()
            return nil
        } catch {
            return error
        }
    }

    /// The short form is the two lines: the same state at the root, the
    /// same header and committed size, a hasher where one was given and
    /// only there, over a file opened to be read in the way that was asked.
    @Test(arguments: readings, HashForm.allCases)
    func aReaderByPathReadsWhatTheTwoLinesRead(reading: FileReading, form: HashForm) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        let byPath = try form.byPath(path, reading: reading)
        let byStorage = try form.byStorage(path, reading: reading)
        #expect(try State(at: byPath.rootCursor) == State(round: 3))
        #expect(try State(at: byStorage.rootCursor) == State(round: 3))
        #expect(byPath.header == byStorage.header)
        #expect(byPath.header.hashSize == 32)
        #expect(try byPath.committedSize == byStorage.committedSize)
        #expect(try byPath.replicaState == byStorage.replicaState)

        // The hasher is the database's where the opening was given one.
        let keyed = Result { () throws(XitDBError) in try HashMap(byPath.rootCursor).value(forKey: "n", as: UInt64.self)
        }
        switch form {
        case .hasher: #expect(keyed == .success(3))
        case .none, .size: #expect(keyed == .failure(.noKeyHashing))
        }

        // What it opened: a file opened to be read, in the way asked, and
        // through a map where that was asked, on a volume that is mapped.
        let storage = try Self.fileStorage(under: byPath)
        #expect(storage.isReadOnly)
        #expect(storage.requestedReading == reading)
        guard storage.isMemoryMapped == reading.isThroughAMap else { throw NotReadThroughTheMap(path: path) }
        // It refuses a write, which a file opened to be read does.
        let byte: [UInt8] = [0]
        #expect(throws: XitDBError.storageFailure(errno: Platform.notOpenForWriting)) {
            try storage.write(byte.span, at: 0)
        }
    }

    /// With nothing said beyond the path, the reader takes no lock and
    /// reads by file calls, as the storage's own opening does: it opens
    /// beside a writer that holds the exclusive lock, which a reader asking
    /// for a lock is refused, and it sees the writer's later commits.
    @Test(arguments: HashForm.allCases)
    func leftOutTheLockIsNoneAndTheReadingIsByFileCalls(form: HashForm) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let writerStorage = try FileStorage(path: path, access: .create, durability: .unsynced, lock: .exclusive)
        let writer = try Database(creating: writerStorage, hashing: SHA256.self)
        try Self.commit(1, through: writer)

        let reader: ReadOnlyDatabase =
            switch form {
            case .none: try ReadOnlyDatabase(path: path)
            case .size: try ReadOnlyDatabase(path: path, hashSize: 32)
            case .hasher: try ReadOnlyDatabase(path: path, hashing: SHA256.self)
            }
        #expect(throws: Self.busy) { _ = try form.byPath(path, lock: .shared) }
        let storage = try Self.fileStorage(under: reader)
        #expect(storage.requestedReading == .fileCalls)
        #expect(!storage.isMemoryMapped)

        // Each read through the root looks at the file again.
        #expect(try State(at: reader.rootCursor) == State(round: 1))
        try Self.commit(2, through: writer)
        #expect(try State(at: reader.rootCursor) == State(round: 2))
        // And a snapshot of it pins its commit.
        let snapshot = try reader.snapshot()
        try Self.commit(3, through: writer)
        #expect(try State(at: snapshot.rootCursor) == State(round: 2))
        #expect(try State(at: reader.rootCursor) == State(round: 3))
        withExtendedLifetime(writerStorage) {}
    }

    /// A lock that is asked for is the storage's lock: it keeps out whom
    /// that lock keeps out, for as long as the database lives, and the
    /// next asker has it once the database has gone.
    @Test(arguments: HashForm.allCases)
    func aLockAskedForIsTakenAndGoesWithTheDatabase(form: HashForm) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        do {
            let shared = try form.byPath(path, lock: .shared)
            // Another shared lock is had beside it, by a storage and by a path.
            #expect(throws: Never.self) { _ = try ReadOnlyFileStorage(path: path, lock: .shared) }
            #expect(Self.refusal { () throws(XitDBError) in try form.byPath(path, lock: .shared) } == nil)
            // The exclusive one is refused, a writer's and a reader's.
            #expect(throws: Self.busy) { _ = try FileStorage(path: path, access: .readWrite, lock: .exclusive) }
            #expect(throws: Self.busy) { _ = try form.byPath(path, lock: .exclusive) }
            withExtendedLifetime(shared) {}
        }
        do {
            // The shared lock went with its database: the exclusive one is had.
            let exclusive = try form.byPath(path, lock: .exclusive)
            #expect(throws: Self.busy) { _ = try ReadOnlyFileStorage(path: path, lock: .shared) }
            #expect(throws: Self.busy) { _ = try form.byPath(path, lock: .shared) }
            #expect(throws: Self.busy) { _ = try form.byPath(path, lock: .exclusive) }
            // A reader that asks for none opens beside it.
            #expect(Self.refusal { () throws(XitDBError) in try form.byPath(path) } == nil)
            withExtendedLifetime(exclusive) {}
        }
        #expect(throws: Never.self) { _ = try FileStorage(path: path, access: .readWrite, lock: .exclusive) }
    }

    /// The file is the database's alone, so what holds the database holds
    /// the file: a collection made from it keeps the lock when the database
    /// itself has gone, and the lock goes with the last of them. A snapshot
    /// holds the file open and no lock, and reads its commit on.
    @Test(arguments: readings)
    func theLockIsHeldWhileWhatWasMadeFromTheDatabaseLives(reading: FileReading) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        let snapshot: Snapshot
        var map: HashMap<ReadOnly>?
        do {
            let database = try ReadOnlyDatabase(path: path, lock: .exclusive, reading: reading, hashing: SHA256.self)
            let storage = try Self.fileStorage(under: database)
            #expect(storage.requestedReading == reading)
            guard storage.isMemoryMapped == reading.isThroughAMap else { throw NotReadThroughTheMap(path: path) }
            snapshot = try database.snapshot()
            map = try HashMap(database.rootCursor)
        }
        // The database has gone, and a collection made from it holds its
        // file and its lock.
        #expect(throws: Self.busy) { _ = try FileStorage(path: path, access: .readWrite, lock: .exclusive) }
        #expect(try map?.cursor(forHash: SHA256.keyHash(of: "n"))?.read(UInt64.self) == 3)
        map = nil
        // Nothing made from it is left but a snapshot: the lock is let go.
        do {
            let writer = try Database(
                opening: try FileStorage(path: path, access: .readWrite, durability: .unsynced, lock: .exclusive),
                hashing: SHA256.self)
            try Self.commit(4, through: writer)
        }
        // The snapshot reads its commit on, from the file it keeps open.
        #expect(try State(at: snapshot.rootCursor) == State(round: 3))
    }

    /// Where the file opens and the database in it is refused, the storage
    /// the opening made goes with the failed database, before the error
    /// comes: the lock it took is the next asker's at once.
    @Test(arguments: readings, HashForm.allCases)
    func aRefusedDatabaseLetsItsFileAndItsLockGo(reading: FileReading, form: HashForm) throws {
        let directory = try TemporaryDirectory()

        // A file that opens and holds no database.
        let noise = directory.path("noise.db")
        try Data([UInt8](repeating: 0x5A, count: 3 * 4096)).write(to: URL(fileURLWithPath: noise))
        let refused = Self.refusal { () throws(XitDBError) in try form.byPath(noise, lock: .exclusive, reading: reading)
        }
        #expect(refused == .invalidDatabase)
        #expect(throws: Never.self) { _ = try FileStorage(path: noise, access: .readWrite, lock: .exclusive) }

        // A database whose hashes are not of the size the opening names:
        // refused once its header is read, by the forms that name a size.
        let other = directory.path("sha1.db")
        do {
            let writer = try Database(
                creating: FileStorage(path: other, access: .create, durability: .unsynced), hashing: Insecure.SHA1.self)
            try writer.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
        }
        let mismatch = Self.refusal { () throws(XitDBError) in
            try form.byPath(other, lock: .exclusive, reading: reading)
        }
        #expect(mismatch == (form == .none ? nil : .invalidHashSize))
        #expect(throws: Never.self) { _ = try FileStorage(path: other, access: .readWrite, lock: .exclusive) }
    }

    /// The short form refuses what the two lines refuse, with the same
    /// error: a file that is not there, which it does not make; an empty
    /// one; one that is no database; one cut short; a database with other
    /// hashes; a path that no file can have.
    @Test(arguments: HashForm.allCases)
    func itRefusesWhatTheTwoLinesRefuseWithTheirErrors(form: HashForm) throws {
        let directory = try TemporaryDirectory()
        try Self.write(at: directory.path("whole.db"))
        let whole = try directory.contents("whole.db")
        do {
            let writer = try Database(
                creating: FileStorage(path: directory.path("sha1.db"), access: .create, durability: .unsynced),
                hashing: Insecure.SHA1.self)
            try writer.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
        }
        let made: [(name: String, bytes: [UInt8])] = [
            ("empty.db", []),
            ("noise.db", [UInt8](repeating: 0x5A, count: 3 * 4096)),
            ("headers.db", Array(whole.prefix(20))),
            ("cut.db", Array(whole.dropLast(1))),
        ]
        for file in made {
            try Data(file.bytes).write(to: URL(fileURLWithPath: directory.path(file.name)))
        }

        var refusals: [String: XitDBError?] = [:]
        for name in made.map(\.name) + ["whole.db", "sha1.db", "missing.db", "nul\0.db"] {
            // Put together as text: a URL does not carry a NUL byte.
            let path = directory.url.path + "/" + name
            let byPath = Self.refusal { () throws(XitDBError) in try form.byPath(path) }
            let byStorage = Self.refusal { () throws(XitDBError) in try form.byStorage(path) }
            #expect(byPath == byStorage, "\(name.debugDescription)")
            refusals[name] = byPath
        }
        // What they are, of the ones whose error is plain.
        #expect(refusals["whole.db"] == .some(nil))
        #expect(refusals["missing.db"] == .some(.storageFailure(errno: ENOENT)))
        #expect(!FileManager.default.fileExists(atPath: directory.path("missing.db")))
        #expect(refusals["nul\0.db"] == .some(.storageFailure(errno: EINVAL)))
        #expect(refusals["noise.db"] == .some(.invalidDatabase))
        #expect(refusals["sha1.db"] == .some(form == .none ? nil : .invalidHashSize))
        // And each of the others is refused.
        for name in ["empty.db", "headers.db", "cut.db"] {
            #expect(refusals[name] != .some(nil), "\(name)")
        }
    }
}

/// ``FileReading/isThroughAMap`` (brief 38, point 4; the first client's
/// review of 0.6.0, section 2, item 1): what a storage's opening goes by,
/// public so that a client writes the lock's rule as the library has it.
@Suite struct FileReadingIsThroughAMapTests {
    @Test func theTwoMapsAreThroughAMapAndFileCallsAreNot() {
        #expect(!FileReading.fileCalls.isThroughAMap)
        #expect(FileReading.memoryMap.isThroughAMap)
        #expect(FileReading.memoryMapReadAhead.isThroughAMap)
    }

    /// The rule written with it is the library's own: a storage that
    /// writes is refused for the lack of the exclusive lock exactly where
    /// the reading is through a map, before its file is made; with the
    /// lock the rule gives it opens, and reads as it was asked; and a
    /// reader needs no lock for either.
    @Test(arguments: ReaderByPathTests.readings, [false, true])
    func aWriterNeedsTheExclusiveLockExactlyWhereTheReadingIsThroughAMap(reading: FileReading, buffered: Bool) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()

        /// The writer's storage on the file, which is made if it is not
        /// there, with what it says of how it reads.
        func open(lock: FileLock) throws(XitDBError) -> (
            storage: any WritableStorage, asked: FileReading, mapped: Bool
        ) {
            if buffered {
                let storage = try BufferedFileStorage(
                    path: path, access: .create, durability: .unsynced, lock: lock, reading: reading)
                return (storage, storage.requestedReading, storage.isMemoryMapped)
            }
            let storage = try FileStorage(
                path: path, access: .create, durability: .unsynced, lock: lock, reading: reading)
            return (storage, storage.requestedReading, storage.isMemoryMapped)
        }
        /// The error of an opening, or `nil` where it opens.
        func refusal(lock: FileLock) -> XitDBError? {
            do {
                _ = try open(lock: lock)
                return nil
            } catch {
                return error
            }
        }

        // The rule's other side first, while no file is there: no lock, or
        // the shared one, is refused exactly where a map was asked for,
        // and the refusal comes before the file is made.
        let expected: XitDBError? = reading.isThroughAMap ? .memoryMapNeedsLock : nil
        #expect(refusal(lock: .unlocked) == expected)
        #expect(FileManager.default.fileExists(atPath: path) == !reading.isThroughAMap)
        #expect(refusal(lock: .shared) == expected)
        #expect(FileManager.default.fileExists(atPath: path) == !reading.isThroughAMap)

        // The rule as a client writes it.
        let lock: FileLock = reading.isThroughAMap ? .exclusive : .unlocked
        let writer = try open(lock: lock)
        #expect(writer.asked == reading)
        guard writer.mapped == reading.isThroughAMap else { throw NotReadThroughTheMap(path: path) }

        // A reader needs no lock, by file calls or through either map.
        let reader = try ReadOnlyFileStorage(path: path, reading: reading)
        #expect(reader.requestedReading == reading)
        #expect(reader.isMemoryMapped == reading.isThroughAMap)
        withExtendedLifetime(writer.storage) {}
    }
}
