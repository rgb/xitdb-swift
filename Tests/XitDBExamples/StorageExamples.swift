import Testing
import XitDB
import XitDBHashing

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

@Suite("Storage") struct StorageExamples {
    @Test func theStorages() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        // A file, through a buffer: the one to use for a file.
        let buffered = try BufferedFileStorage(path: scratch.path("main.db"), access: .create)
        _ = try Database(creating: buffered, hashSize: 32)

        // A file, with a system call for every read and write.
        let plain = try FileStorage(path: scratch.path("main.db"), access: .readWrite)
        _ = try Database(opening: plain)

        // A file opened to be read: what a reader of the file opens.
        let reader = try ReadOnlyFileStorage(path: scratch.path("main.db"))
        _ = try ReadOnlyDatabase(opening: reader)

        // Memory.
        let memory = MemoryStorage()
        _ = try Database(creating: memory, hashSize: 32)
    }

    @Test func accessModes() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        // A path that does not exist is an error, unless you ask for a new file.
        #expect(throws: XitDBError.self) {
            try BufferedFileStorage(path: scratch.path("mistyped.db"), access: .readWrite)
        }
        #expect(throws: XitDBError.self) {
            try ReadOnlyFileStorage(path: scratch.path("mistyped.db"))
        }
        _ = try BufferedFileStorage(path: scratch.path("new.db"), access: .create)
        _ = try BufferedFileStorage(path: scratch.path("new.db"), access: .readWrite)

        let existing = try BufferedFileStorage(path: scratch.path("new.db"), access: .create)
        let database = try Database(creating: existing, hashSize: 32)
        #expect(try database.committedSize == 57)

        // `.truncate` empties it.
        let emptied = try BufferedFileStorage(path: scratch.path("new.db"), access: .truncate)
        #expect(try emptied.length == 0)
    }

    @Test func aPathWithANulByteIsRefused() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }
        #expect(throws: XitDBError.storageFailure(errno: EINVAL)) {
            try FileStorage(path: scratch.path("main.db") + "\0.txt", access: .create)
        }
    }

    @Test func openingAndCreatingAreDifferent() throws {
        let storage = MemoryStorage()
        #expect(throws: XitDBError.invalidDatabase) {
            try Database(opening: storage)
        }
        #expect(throws: XitDBError.invalidDatabase) {
            try Database(opening: storage, hashing: SHA256.self)
        }
        _ = try Database(creating: storage, hashing: SHA256.self)
        #expect(throws: XitDBError.storageNotEmpty) {
            try Database(creating: storage, hashing: SHA256.self)
        }
        #expect(throws: XitDBError.storageNotEmpty) {
            try Database(creating: storage, hashSize: 32)
        }
    }

    @Test func openOrCreate() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        let storage = try BufferedFileStorage(path: scratch.path("main.db"), access: .create)
        let database =
            try storage.length == 0
            ? Database(creating: storage, hashing: SHA256.self, hashID: "sha2")
            : Database(opening: storage, hashing: SHA256.self)
        #expect(database.header.hashSize == 32)
    }

    @Test func theReaderPattern() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        // The writer.
        let writerStorage = try BufferedFileStorage(path: scratch.path("main.db"), access: .create)
        let writer = try Database(creating: writerStorage, hashSize: 32)
        let history = try ArrayList<ReadWrite>(writer.rootCursor)
        try history.append(.slot(nil))

        // The reader: the file opened to be read, under a database that only reads.
        let database = try ReadOnlyDatabase(path: scratch.path("main.db"), hashing: SHA256.self)
        let list = try ArrayList(database.rootCursor)
        #expect(try list.count == 1)

        // A read through the root sees the writer's later commits.
        try history.append(.slot(nil))
        #expect(try list.count == 2)

        // It serves what a database serves a reader: here a snapshot, for another task.
        let snapshot = try database.snapshot()
        try history.append(.slot(nil))
        #expect(try ArrayList(snapshot.rootCursor).count == 2)
        #expect(try list.count == 3)
    }

    /// A word of a program's configuration that names no case.
    private struct UnknownWord: Error, Equatable {
        let word: String
    }

    /// The storage a server opens with its lock and its way of reading
    /// named by words.
    private static func storage(
        lockNamed lockWord: String, readingNamed readingWord: String, in scratch: ScratchDirectory
    ) throws -> BufferedFileStorage {
        // A server's lock and way of reading its file, from its configuration.
        guard let lock = FileLock(rawValue: lockWord) else { throw UnknownWord(word: lockWord) }
        guard let reading = FileReading(rawValue: readingWord) else { throw UnknownWord(word: readingWord) }
        let storage = try BufferedFileStorage(
            path: scratch.path("main.db"), access: .create, lock: lock, reading: reading)
        return storage
    }

    @Test func aChoiceReadFromText() throws {
        for (lockWord, readingWord) in [
            ("exclusive", "fileCalls"),
            ("exclusive", "memoryMap"),
            ("exclusive", "memoryMapReadAhead"),
            ("none", "fileCalls"),
            ("shared", "fileCalls"),
        ] {
            let scratch = ScratchDirectory()
            defer { scratch.remove() }
            let storage = try Self.storage(lockNamed: lockWord, readingNamed: readingWord, in: scratch)
            #expect(storage.requestedReading.rawValue == readingWord)
            // A scratch folder is on this machine's own volume, which is mapped.
            #expect(storage.isMemoryMapped == (readingWord != "fileCalls"))
            // The lock is the one the word names: a second opener that asks
            // for the exclusive lock is kept out by the storage's lock, and
            // gets in where none was taken.
            if lockWord == "none" {
                _ = try ReadOnlyFileStorage(path: scratch.path("main.db"), lock: .exclusive)
            } else {
                #expect(throws: XitDBError.lockHeld) {
                    try ReadOnlyFileStorage(path: scratch.path("main.db"), lock: .exclusive)
                }
            }
            // The storage holds its lock until here.
            _ = storage
        }
        // A word that names no case is refused where it is read, as it was
        // written, before a file is opened: a misspelt lock is not "no lock".
        for (lockWord, readingWord, unknown) in [
            ("exlusive", "memoryMap", "exlusive"),
            ("None", "fileCalls", "None"),
            ("exclusive", "MemoryMap", "MemoryMap"),
        ] {
            let scratch = ScratchDirectory()
            defer { scratch.remove() }
            #expect(throws: UnknownWord(word: unknown)) {
                _ = try Self.storage(lockNamed: lockWord, readingNamed: readingWord, in: scratch)
            }
            #expect(!scratch.has("main.db"))
        }
        // A map asked for without the exclusive lock is refused when the
        // storage is opened, before the file is.
        do {
            let scratch = ScratchDirectory()
            defer { scratch.remove() }
            #expect(throws: XitDBError.memoryMapNeedsLock) {
                _ = try Self.storage(lockNamed: "none", readingNamed: "memoryMap", in: scratch)
            }
            #expect(!scratch.has("main.db"))
        }

        // The twelve words, as the page's table has them.
        #expect(FileAccess.allCases.map(\.rawValue) == ["readWrite", "create", "truncate"])
        #expect(Durability.allCases.map(\.rawValue) == ["none", "ordered", "full"])
        #expect(FileLock.allCases.map(\.rawValue) == ["none", "shared", "exclusive"])
        #expect(FileReading.allCases.map(\.rawValue) == ["fileCalls", "memoryMap", "memoryMapReadAhead"])
        // The word `none` is the two cases the page names, and beside an
        // optional `.none` asks whether a word names no case.
        #expect(FileLock(rawValue: "none") == .unlocked)
        #expect(Durability(rawValue: "none") == .unsynced)
        #expect(FileLock(rawValue: "exclusiv") == .none)
        // The way of reading that a lock follows, as the page has it.
        let locks = FileReading.allCases.map { reading in reading.isThroughAMap ? FileLock.exclusive : .unlocked }
        #expect(locks == [.unlocked, .exclusive, .exclusive])
    }

    @Test func aReaderAsksTheStorageItsDatabaseOpened() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        // The writer.
        let writerStorage = try BufferedFileStorage(path: scratch.path("main.db"), access: .create)
        let writer = try Database(creating: writerStorage, hashSize: 32)
        let history = try ArrayList<ReadWrite>(writer.rootCursor)
        try history.append(.slot(nil))

        // A reader opened by its path asks the storage its database opened.
        let database = try ReadOnlyDatabase(path: scratch.path("main.db"), reading: .memoryMap, hashing: SHA256.self)
        let mapped = database.fileStorage?.isMemoryMapped ?? false
        let current = try database.fileStorage?.isStillAtPath ?? true
        // A scratch folder is on this machine's own volume, which is mapped.
        #expect(mapped)
        #expect(current)
        #expect(database.fileStorage?.requestedReading == .memoryMap)
        #expect(try ArrayList(database.rootCursor).count == 1)

        // Closed, the storage refuses what the database comes to read.
        #expect(database.fileStorage?.close() == true)
        #expect(throws: XitDBError.storageClosed) { try ArrayList(database.rootCursor).count }

        // A reader given its storage: the database hands out that one.
        let given = try ReadOnlyFileStorage(path: scratch.path("main.db"))
        #expect(try ReadOnlyDatabase(opening: given, hashing: SHA256.self).fileStorage === given)
        // Over a storage of another kind it has none.
        #expect(try ReadOnlyDatabase(opening: writerStorage, hashing: SHA256.self).fileStorage == nil)
    }

    @Test func aProgramThatDecidesWhileItRunsWhetherItOnlyReads() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        do {
            let made = try BufferedFileStorage(path: scratch.path("main.db"), access: .create)
            let writer = try Database(creating: made, hashSize: 32)
            try ArrayList<ReadWrite>(writer.rootCursor).append(.slot(nil))
        }

        for onlyReads in [true, false] {
            // Decided while the program runs: either is a storage to read, under a database that only reads.
            let storage: any ReadableStorage =
                onlyReads
                ? try ReadOnlyFileStorage(path: scratch.path("main.db"))
                : try BufferedFileStorage(path: scratch.path("main.db"), access: .readWrite)
            let database = try ReadOnlyDatabase(opening: storage, hashing: SHA256.self)
            let list = try ArrayList(database.rootCursor)
            #expect(try list.count == 1)
        }
    }

    @Test func aLockIsNeverWaitedFor() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        // The writer holds an exclusive lock for as long as its storage lives.
        let writer = try BufferedFileStorage(
            path: scratch.path("main.db"), access: .create, lock: .exclusive)

        // A second writer does not wait: opening it fails at once.
        #expect(throws: XitDBError.lockHeld) {
            try BufferedFileStorage(path: scratch.path("main.db"), access: .readWrite, lock: .exclusive)
        }
        // So does a reader who asks for a lock.
        #expect(throws: XitDBError.lockHeld) {
            try ReadOnlyFileStorage(path: scratch.path("main.db"), lock: .shared)
        }
        // A lock is advisory: one who does not ask gets in.
        _ = try ReadOnlyFileStorage(path: scratch.path("main.db"))
        _ = writer
    }

    @Test func closingAFile() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }

        let storage = try BufferedFileStorage(path: scratch.path("main.db"), access: .create, lock: .exclusive)
        let database = try Database(creating: storage, hashing: SHA256.self)
        try HashMap<ReadWrite>(database.rootCursor).put(UInt64(42), forKey: "answer")
        let snapshot: Snapshot? = try database.snapshot()

        // Give the file up now: the lock is let go, and nothing reads or writes through the storage any more.
        let closedNow = storage.close()

        // A snapshot taken before keeps the file open and reads its commit; the storage and its database are refused.
        #expect(closedNow == false)
        #expect(try HashMap(try #require(snapshot).rootCursor).value(forKey: "answer", as: UInt64.self) == 42)
        #expect(throws: XitDBError.storageClosed) { try database.committedSize }
        #expect(throws: XitDBError.storageClosed) { try storage.length }
        // The lock went at once: the next writer has it while the snapshot lives.
        let next = try BufferedFileStorage(path: scratch.path("main.db"), access: .readWrite, lock: .exclusive)
        #expect(try Database(opening: next, hashing: SHA256.self).committedSize > 57)
        // With no snapshot left, the file is closed as `close()` returns.
        #expect(next.close())
    }

    @Test func aMemoryStorageIsBytes() throws {
        // A database as a value to send.
        let source = MemoryStorage()
        let database = try Database(creating: source, hashing: SHA256.self)
        let map = try HashMap<ReadWrite>(database.rootCursor)
        try map.put(UInt64(42), forKey: "answer")

        let bytes = source.bytes

        // On the other side there is nothing to decode.
        let received = try Database(opening: MemoryStorage(bytes: bytes), hashing: SHA256.self)
        let answers = try HashMap<ReadOnly>(received.rootCursor)
        let answer = try answers.value(forKey: "answer", as: UInt64.self)
        #expect(answer == 42)
    }

    @Test func aLimitOnAMemoryStorage() throws {
        // Writes that would pass the limit fail, and the transaction with them.
        let storage = MemoryStorage(maxSize: 1000)
        let database = try Database(creating: storage, hashSize: 32)
        #expect(storage.maxSize == 1000)
        #expect(throws: XitDBError.maxSizeExceeded) {
            try HashMap<ReadWrite>(database.rootCursor)
                .put(.bytes([UInt8](repeating: 1, count: 2000)), forHash: sha256("large"))
        }
        #expect(try database.committedSize < 1000)
    }

    @Test func theBufferLimit() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }
        let storage = try BufferedFileStorage(
            path: scratch.path("main.db"), access: .create, bufferLimit: 64 * 1024)
        #expect(storage.bufferLimit == 64 * 1024)
        #expect(BufferedFileStorage.defaultBufferLimit == 2 * 1024 * 1024)
    }

    // A storage of your own: here, bytes in an array, for all to see.
    final class ArrayStorage: WritableStorage {
        private(set) var bytes: [UInt8] = []

        func read(
            into buffer: inout MutableSpan<UInt8>,
            range: Range<Int>,
            at offset: UInt64
        ) throws(XitDBError) -> Int {
            guard offset < UInt64(bytes.count) else { return 0 }
            let start = Int(offset)
            let count = min(range.count, bytes.count - start)
            for index in 0..<count {
                buffer[range.lowerBound + index] = bytes[start + index]
            }
            return count
        }

        var length: UInt64 {
            UInt64(bytes.count)
        }

        func write(_ newBytes: Span<UInt8>, at offset: UInt64) throws(XitDBError) {
            guard newBytes.count > 0 else { return }
            let end = Int(offset) + newBytes.count
            if end > bytes.count {
                bytes.append(contentsOf: repeatElement(0, count: end - bytes.count))
            }
            for index in 0..<newBytes.count {
                bytes[Int(offset) + index] = newBytes[index]
            }
        }

        func truncate(to length: UInt64) throws(XitDBError) {
            guard length <= UInt64(bytes.count) else { throw .invalidLength }
            bytes.removeLast(bytes.count - Int(length))
        }

        func flush() throws(XitDBError) {}

        func sync(_ point: SyncPoint) throws(XitDBError) {}
    }

    @Test func aStorageOfYourOwn() throws {
        let storage = ArrayStorage()
        let database = try Database(creating: storage, hashSize: 32, fileID: 1)
        let history = try ArrayList<ReadWrite>(database.rootCursor)
        try history.append(.slot(try history.slot(at: -1))) { cursor in
            try HashMap<ReadWrite>(cursor).put(.uint(42), forHash: sha256("answer"))
        }
        let moment = try HashMap<ReadOnly>(history.cursor(at: -1)!)
        #expect(try moment.cursor(forHash: sha256("answer"))!.readUInt64() == 42)

        // It holds what any storage holds, so the bytes open anywhere.
        let copy = try Database(opening: MemoryStorage(bytes: storage.bytes))
        #expect(try ArrayList<ReadOnly>(copy.rootCursor).count == 1)

        // A new database's bytes depend only on its header.
        let expected = MemoryStorage()
        _ = try Database(creating: expected, hashSize: 32, fileID: 1)
        let fresh = ArrayStorage()
        _ = try Database(creating: fresh, hashSize: 32, fileID: 1)
        #expect(fresh.bytes == expected.bytes)
    }

    @Test func truncatingOnlyEverShortens() throws {
        let storage = MemoryStorage()
        _ = try Database(creating: storage, hashSize: 32)
        #expect(throws: XitDBError.invalidLength) {
            try storage.truncate(to: 1000)
        }
    }
}
