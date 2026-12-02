import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// The file storage a database that only reads hands out (brief 40, point
/// 3; the first client's finding 2 of 0.7.0): a reader opened by its path
/// took `reading:` and could not say whether the map was had, so the one
/// line served only the reader that asked for none.
///
/// What is held: opened by a path, the database has a file storage, which
/// says how it was asked to read, whether the map was had and whether the
/// path still leads to its file; it is the object the engine reads through,
/// the same at every asking, and the one a caller gave where the database
/// was opened over a storage; a database made again from a cursor hands out
/// the same one; closing it closes the database's file and lets its lock
/// go; and over any other storage there is none.
@Suite struct ReaderFileStorageTests {
    /// A database with one commit, the number 7 under "n", in a new file.
    private static func write(at path: String) throws {
        let writer = try Database(
            creating: BufferedFileStorage(path: path, access: .create, durability: .unsynced), hashing: SHA256.self)
        try writer.withTransaction { root in try HashMap(root).put(UInt64(7), forKey: "n") }
    }

    /// The number under "n" as a database reads it now, by the key's hash,
    /// so that a database opened with no hasher reads it too.
    private static func number(in database: ReadOnlyDatabase) throws(XitDBError) -> UInt64? {
        try HashMap(database.rootCursor).cursor(forHash: SHA256.keyHash(of: "n"))?.read(UInt64.self)
    }

    /// Opened by its path, in each way of reading and with each form of the
    /// hash, the database hands out the storage it opened, which answers
    /// what the reader could not ask: how it was asked to read, whether the
    /// map was had, and whether the path still leads to its file.
    @Test(arguments: ReaderByPathTests.readings, ReaderByPathTests.HashForm.allCases)
    func aReaderByPathAsksItsStorage(reading: FileReading, form: ReaderByPathTests.HashForm) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        let database = try form.byPath(path, reading: reading)
        let storage = try #require(database.fileStorage)
        #expect(storage.requestedReading == reading)
        // A scratch folder is on this machine's own volume, which is mapped.
        #expect(storage.isMemoryMapped == reading.isThroughAMap)
        #expect((database.fileStorage?.isMemoryMapped ?? false) == reading.isThroughAMap)
        #expect(try storage.isStillAtPath)

        // It is the storage the engine reads through, and the same object
        // at every asking.
        guard case .file(let underneath) = database.engine.storage else {
            Issue.record("the engine holds no file storage")
            return
        }
        #expect(storage.file === underneath)
        #expect(database.fileStorage === storage)

        // Another file renamed over the path: the storage says so, and the
        // database goes on reading the file it opened.
        let other = directory.path("other.db")
        try Self.write(at: other)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: other, toPath: path)
        #expect(try database.fileStorage?.isStillAtPath == false)
        #expect(try Self.number(in: database) == 7)
    }

    /// Opened over a storage the caller made, the database hands out that
    /// object, and what the caller asks of its own is what the database's
    /// answers.
    @Test(arguments: ReaderByPathTests.readings)
    func overAStorageThatWasGivenItIsThatStorage(reading: FileReading) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        let storage = try ReadOnlyFileStorage(path: path, reading: reading)
        let bySize = try ReadOnlyDatabase(opening: storage, hashSize: 32)
        let byHasher = try ReadOnlyDatabase(opening: storage, hashing: SHA256.self)
        #expect(bySize.fileStorage === storage)
        #expect(byHasher.fileStorage === storage)
        #expect(bySize.fileStorage?.isMemoryMapped == storage.isMemoryMapped)
        // Held as a storage to read, it is the same object still.
        let general: any ReadableStorage = storage
        #expect(try ReadOnlyDatabase(opening: general).fileStorage === storage)
    }

    /// Over any other storage there is none: memory, a storage of the
    /// caller's own, and a file storage that writes, plain or buffered,
    /// which whoever opened it has in hand.
    @Test func overAnyOtherStorageThereIsNone() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)
        let bytes = try directory.contents()

        #expect(try ReadOnlyDatabase(opening: MemoryStorage(bytes: bytes)).fileStorage == nil)
        #expect(try ReadOnlyDatabase(opening: ReadingBytes(bytes: bytes)).fileStorage == nil)
        #expect(try ReadOnlyDatabase(opening: FileStorage(path: path, access: .readWrite)).fileStorage == nil)
        #expect(try ReadOnlyDatabase(opening: BufferedFileStorage(path: path, access: .readWrite)).fileStorage == nil)
        #expect(
            try ReadOnlyDatabase(opening: MemoryStorage(bytes: bytes), hashing: SHA256.self).fileStorage == nil)
        // A class of the caller's own that reads what a writer writes.
        let window = ReadingWindow(onto: MemoryStorage(bytes: bytes))
        #expect(try ReadOnlyDatabase(opening: window).fileStorage == nil)
    }

    /// A cursor outlives the database that made it, and the database it
    /// gives back is made again over the same engine: it hands out the same
    /// storage, by a path and over one that was given.
    @Test(arguments: [false, true])
    func aDatabaseMadeAgainFromACursorHandsOutTheSameStorage(given: Bool) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        let kept = given ? try ReadOnlyFileStorage(path: path, reading: .memoryMap) : nil
        var cursor: Cursor<ReadOnly>
        let first: ReadOnlyFileStorage
        do {
            let database =
                if let kept {
                    try ReadOnlyDatabase(opening: kept, hashing: SHA256.self)
                } else {
                    try ReadOnlyDatabase(path: path, reading: .memoryMap, hashing: SHA256.self)
                }
            first = try #require(database.fileStorage)
            cursor = database.rootCursor
        }
        // The first database has gone; the cursor's is another object.
        let again = try #require(cursor.database as? ReadOnlyDatabase)
        #expect(again.fileStorage === first)
        if let kept { #expect(first === kept) }
        #expect(again.fileStorage?.requestedReading == .memoryMap)
        #expect(try Self.number(in: again) == 7)
    }

    /// Closing the storage that was handed out closes the database's file:
    /// its reads are refused as a closed storage's are, and it is still
    /// handed out, closed. A snapshot taken before holds the file open and
    /// reads its commit on, which the close says by its result; once the
    /// snapshot has gone the file is closed.
    @Test(arguments: ReaderByPathTests.readings)
    func closingItClosesTheDatabasesFile(reading: FileReading) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        let database = try ReadOnlyDatabase(path: path, reading: reading, hashing: SHA256.self)
        #expect(try Self.number(in: database) == 7)
        do {
            let snapshot = try database.snapshot()
            #expect(database.fileStorage?.close() == false)
            #expect(throws: XitDBError.storageClosed) { try Self.number(in: database) }
            #expect(throws: XitDBError.storageClosed) { try database.committedSize }
            #expect(throws: XitDBError.storageClosed) { _ = try database.fileStorage?.isStillAtPath }
            #expect(database.fileStorage?.isMemoryMapped == false)
            #expect(try HashMap(snapshot.rootCursor).value(forKey: "n", as: UInt64.self) == 7)
        }
        #expect(database.fileStorage?.close() == true)

        // With no snapshot the first close closes the file.
        let second = try ReadOnlyDatabase(path: path, reading: reading)
        #expect(second.fileStorage?.close() == true)
        #expect(throws: XitDBError.storageClosed) { try second.committedSize }
    }

    /// A lock taken by a reader opened by its path is let go at a moment
    /// of the reader's choosing, by closing the storage, while the database
    /// lives: the writer that was kept out then has its lock.
    @Test(arguments: [FileLock.shared, .exclusive])
    func aLockIsLetGoWhenTheStorageIsClosed(lock: FileLock) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        try Self.write(at: path)

        let database = try ReadOnlyDatabase(path: path, lock: lock)
        #expect(throws: XitDBError.lockHeld) { _ = try FileStorage(path: path, access: .readWrite, lock: .exclusive) }
        #expect(database.fileStorage?.close() == true)
        let writer = try FileStorage(path: path, access: .readWrite, lock: .exclusive)
        withExtendedLifetime((database, writer)) {}
    }
}
