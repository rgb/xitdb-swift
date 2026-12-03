import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A storage of the caller's own, over memory, that keeps what it was
/// asked in order and can be made to fail its sync after a root header or
/// its write of one.
final class AskRecordingStorage: WritableStorage {
    static let failure = XitDBError.storageFailure(errno: EIO)

    /// One ask of the storage.
    enum Asked: Equatable {
        case read, length, cut, flush
        case write(at: UInt64, count: Int)
        case sync(SyncPoint)
    }

    let memory = MemoryStorage()
    var asked: [Asked] = []
    /// Whether a sync after a root header fails.
    var failsTheSyncAfterARootHeader = false
    /// The offset at which a write fails, having written nothing.
    var failsWritesAt: UInt64?

    var syncs: [Asked] {
        asked.filter { if case .sync = $0 { true } else { false } }
    }

    func read(into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at offset: UInt64) throws(XitDBError) -> Int {
        asked.append(.read)
        return try memory.read(into: &buffer, range: range, at: offset)
    }

    var length: UInt64 {
        get throws(XitDBError) {
            asked.append(.length)
            return try memory.length
        }
    }

    func write(_ bytes: Span<UInt8>, at offset: UInt64) throws(XitDBError) {
        asked.append(.write(at: offset, count: bytes.count))
        if offset == failsWritesAt { throw Self.failure }
        try memory.write(bytes, at: offset)
    }

    func truncate(to length: UInt64) throws(XitDBError) {
        asked.append(.cut)
        try memory.truncate(to: length)
    }

    func flush() throws(XitDBError) {
        asked.append(.flush)
        try memory.flush()
    }

    func sync(_ point: SyncPoint) throws(XitDBError) {
        asked.append(.sync(point))
        if point == .afterRootHeader, failsTheSyncAfterARootHeader { throw Self.failure }
        try memory.sync(point)
    }
}

/// `Database.sync()` and `Database.hasUnsyncedCommit` (brief 42).
///
/// A client that is handed a database and not its storage could not follow
/// 0.8.0's advice for a commit that was not synced, "ask the storage for
/// that sync itself": it had no storage to ask, and made an empty commit
/// instead. The database now has the sync itself, and says whether one is
/// owed.
///
/// What is held: what the call asks of each storage and at each
/// durability; that it makes the sync a commit lacked, through a file
/// storage and through a buffered one whose buffer still holds the root
/// header; what its error is, by whether the database held a commit when
/// the call was made; where it is refused; and every change of
/// `hasUnsyncedCommit`, which is `true` from a root header's write, a
/// commit's or the sync's own, until a sync after one passes. What a sync
/// that failed leaves behind is in `ASyncThatFailedIsOwedTests`.
@Suite struct DatabaseSyncTests {
    typealias Record = TheNextCommitAfterOneNotSyncedTests.Record
    typealias FileAsked = TheNextCommitAfterOneNotSyncedTests.Asked
    typealias Failure = TheNextCommitAfterOneNotSyncedTests.Failure

    static let failure = XitDBError.storageFailure(errno: EIO)

    /// The error of a transaction that puts a number under "n".
    private static func error(ofPutting number: UInt64, in database: Database) -> XitDBError? {
        do {
            try database.withTransaction { root in try HashMap(root).put(number, forKey: "n") }
            return nil
        } catch let error as XitDBError {
            return error
        } catch {
            Issue.record("not the library's error: \(error)")
            return nil
        }
    }

    /// What is under "n" in a database.
    private static func number(in database: Database) throws -> UInt64? {
        try HashMap(database.rootCursor.readOnly).value(forKey: "n", as: UInt64.self)
    }

    /// What is under "n" for an opener of a path.
    private static func number(at path: String) throws -> UInt64? {
        let database = try ReadOnlyDatabase(path: path, hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// The file's bytes as they are once the database's root header is in
    /// it: the file as it is, with the eight bytes of the committed size
    /// the database reads at their place.
    private static func fileWithTheRootHeader(_ database: Database, at path: String) throws -> [UInt8] {
        var bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
        let size = try database.committedSize
        let position = Int(database.header.fileSizePosition)
        for index in 0..<8 {
            bytes[position + index] = UInt8(truncatingIfNeeded: size >> UInt64(8 * (7 - index)))
        }
        return bytes
    }

    /// A database with 1 under "n" in a storage of the caller's own, whose
    /// record starts anew.
    private static func databaseInAStorageOfTheCallersOwn() throws -> (Database, AskRecordingStorage) {
        let storage = AskRecordingStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(error(ofPutting: 1, in: database) == nil)
        storage.asked = []
        return (database, storage)
    }

    /// A file storage whose calls are recorded, alone or under a buffered
    /// storage, and the database created in it with 1 under "n".
    private static func database(
        buffered: Bool, _ durability: Durability, at path: String, _ record: Record
    ) throws -> (database: Database, storage: any WritableStorage, file: FileStorage) {
        let file = try FileStorage(
            path: path, access: .create, durability: durability, reading: .fileCalls,
            segmentSize: FileStorage.defaultSegmentSize, calls: record.calls())
        let storage: any WritableStorage = buffered ? BufferedFileStorage(file) : file
        let database = try Database(creating: storage, hashing: SHA256.self)
        record.rootHeaderPosition = database.header.fileSizePosition
        #expect(error(ofPutting: 1, in: database) == nil)
        record.startAnew()
        return (database, storage, file)
    }

    // MARK: What the call asks of its storage

    /// Of a storage of the caller's own, where nothing is owed: the root
    /// header's eight bytes read and written back, the same bytes, and one
    /// sync after a root header; no length, no flush of its own, and
    /// nothing else. Every time it is called. It commits nothing.
    @Test func itAsksAStorageOfTheCallersOwnToTakeTheRootHeaderAgainAndSync() throws {
        let (database, storage) = try Self.databaseInAStorageOfTheCallersOwn()
        let size = try database.committedSize
        let bytes = storage.memory.bytes
        let once: [AskRecordingStorage.Asked] = [
            .read, .write(at: database.header.fileSizePosition, count: 8), .sync(.afterRootHeader),
        ]
        storage.asked = []

        try database.sync()
        #expect(storage.asked == once)
        try database.sync()
        #expect(storage.asked == once + once)

        #expect(try database.committedSize == size)
        #expect(storage.memory.bytes == bytes)
        #expect(try Self.number(in: database) == 1)
    }

    /// Of a file storage: the root header's eight bytes written to the
    /// file, and then the call its durability names after a root header,
    /// the full sync, a barrier, or none at all; through a buffered
    /// storage the same, the eight bytes by its flush. The file's bytes
    /// are the same before and after.
    @Test(arguments: [false, true], Durability.allCases)
    func itAsksAFileForTheRootHeaderAndTheSyncItsDurabilityNames(buffered: Bool, durability: Durability) throws {
        let directory = try TemporaryDirectory()
        let record = Record()
        let (database, _, _) = try Self.database(buffered: buffered, durability, at: directory.path(), record)
        let before = try directory.contents()
        let rootHeader = FileAsked.write(at: record.rootHeaderPosition, count: 8)

        try database.sync()
        switch durability {
        case .full: #expect(record.asked == [rootHeader, .sync(.full, returned: 0)])
        case .ordered: #expect(record.asked == [rootHeader, .sync(.barrier, returned: 0)])
        case .unsynced: #expect(record.asked == [rootHeader])
        }
        #expect(try directory.contents() == before)
        #expect(!database.hasUnsyncedCommit)
    }

    /// In memory it does nothing, and returns.
    @Test func inMemoryItDoesNothing() throws {
        let storage = MemoryStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: database) == nil)
        let length = try storage.length
        try database.sync()
        #expect(try storage.length == length)
        #expect(try Self.number(in: database) == 1)
        #expect(!database.hasUnsyncedCommit)
    }

    // MARK: The sync a commit lacked

    /// After a commit that was not synced, the database's sync writes the
    /// root header's eight bytes to the file again, and then makes the
    /// call that the commit's second sync makes: through a file storage
    /// the bytes that were written before, through a buffered storage
    /// those its buffer still holds or those it reads from the file. The
    /// commit is then in the file for any opener, and synced. While the
    /// storage still fails, the call throws the storage's error as it
    /// came, the commit stands, and the sync stays owed. Where nothing is
    /// owed nothing is written.
    @Test(arguments: Failure.allCases)
    func itMakesTheSyncACommitLacked(failure: Failure) throws {
        let directory = try TemporaryDirectory()
        let record = Record()
        let (database, _, _) = try Self.database(
            buffered: failure != .theSyncOfAFileStorage, .full, at: directory.path(), record)
        let rootHeader = FileAsked.write(at: record.rootHeaderPosition, count: 8)
        #expect(!database.hasUnsyncedCommit)

        // The commit that is not synced.
        if failure == .theFlushOfABufferedStorage {
            record.failsTheRootHeadersWrite = true
        } else {
            record.failsTheSyncsAfterTheRootHeader = true
        }
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(Self.failure))
        #expect(database.hasUnsyncedCommit)
        let size = try database.committedSize

        // While the storage still fails: the database holds the commit,
        // so the error says that it stands and is not synced, with the
        // storage's own inside, of the commit's kind; and nothing changed.
        if failure != .theFlushOfABufferedStorage {
            record.asked = []
            #expect(throws: XitDBError.commitNotSynced(Self.failure)) { try database.sync() }
            #expect(XitDBError.commitNotSynced(Self.failure).kind == .commit)
            #expect(record.asked == [rootHeader, .sync(.full, returned: EIO)])
            #expect(database.hasUnsyncedCommit)
            #expect(try database.committedSize == size)
            #expect(try Self.number(in: database) == 2)
        }

        // The storage passes again. What the database reads is what an
        // opener reads once the header is in the file.
        record.startAnew()
        let before = try Self.fileWithTheRootHeader(database, at: directory.path())
        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(record.asked.last == .sync(.full, returned: 0))
        // The root header is written again before the sync, in all three:
        // eight bytes at its place, and no other write.
        #expect(record.asked == [rootHeader, .sync(.full, returned: 0)])
        #expect(try directory.contents() == before)
        #expect(try database.committedSize == size)
        #expect(try Self.number(at: directory.path()) == 2)

        // Where nothing is owed, the storage is asked the same: the root
        // header's bytes, as it reads them, and the sync.
        record.startAnew()
        try database.sync()
        #expect(record.asked == [rootHeader, .sync(.full, returned: 0)])
        #expect(try directory.contents() == before)
        #expect(!database.hasUnsyncedCommit)
    }

    /// A buffered storage whose flush fails in the database's sync: the
    /// error is the storage's as it came, the root header stays in the
    /// buffer, and the sync stays owed until a call passes.
    @Test func aFlushThatFailsInTheSyncLeavesItOwed() throws {
        let directory = try TemporaryDirectory()
        let record = Record()
        let (database, _, _) = try Self.database(buffered: true, .full, at: directory.path(), record)
        let rootHeader = FileAsked.write(at: record.rootHeaderPosition, count: 8)

        record.failsTheRootHeadersWrite = true
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(Self.failure))

        record.startAnew()
        record.failsTheRootHeadersWrite = true
        #expect(throws: XitDBError.commitNotSynced(Self.failure)) { try database.sync() }
        #expect(record.asked.isEmpty)
        #expect(database.hasUnsyncedCommit)
        // the commit stands for its database, and the file has the one before
        #expect(try Self.number(in: database) == 2)
        #expect(try Self.number(at: directory.path()) == 1)

        try database.sync()
        #expect(record.asked == [rootHeader, .sync(.full, returned: 0)])
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(at: directory.path()) == 2)
    }

    // MARK: Where it is refused

    /// Inside a transaction it is refused before the storage is asked, by
    /// the database and by the database a cursor of the transaction hands
    /// out; the transaction goes on, and commits.
    @Test func itIsRefusedInsideATransaction() throws {
        let (database, storage) = try Self.databaseInAStorageOfTheCallersOwn()
        try database.withTransaction { root in
            let map = try HashMap(root)
            try map.put(UInt64(2), forKey: "n")
            let syncs = storage.syncs
            #expect(throws: XitDBError.nestedTopLevelWrite) { try database.sync() }
            #expect(throws: XitDBError.nestedTopLevelWrite) { try root.database.sync() }
            #expect(storage.syncs == syncs)
            try map.put(UInt64(3), forKey: "n")
        }
        #expect(XitDBError.nestedTopLevelWrite.kind == .program)
        // the transaction's own two syncs, and no other
        #expect(storage.syncs == [.sync(.beforeRootHeader), .sync(.afterRootHeader)])
        #expect(try Self.number(in: database) == 3)
        #expect(!database.hasUnsyncedCommit)

        // and after a transaction whose body threw, it is not
        struct Stop: Error {}
        #expect(throws: Stop.self) {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(4), forKey: "n")
                throw Stop()
            }
        }
        storage.asked = []
        try database.sync()
        #expect(
            storage.asked == [
                .read, .write(at: database.header.fileSizePosition, count: 8), .sync(.afterRootHeader),
            ])
        #expect(try Self.number(in: database) == 3)
    }

    /// On a file storage that has been closed, alone or under a buffered
    /// storage, it throws that the storage is closed, as the storage does,
    /// and no call is made. Where the database held a commit that was not
    /// synced when its storage was closed, the error says of that commit
    /// that it stands and is not synced, with the closing inside.
    @Test(arguments: [false, true])
    func onAClosedStorageItThrowsThatItIsClosed(buffered: Bool) throws {
        let directory = try TemporaryDirectory()
        let record = Record()
        let (database, _, file) = try Self.database(buffered: buffered, .full, at: directory.path(), record)
        #expect(file.close())
        #expect(throws: XitDBError.storageClosed) { try database.sync() }
        #expect(record.asked.isEmpty)

        let second = try TemporaryDirectory()
        let (held, _, heldFile) = try Self.database(buffered: buffered, .full, at: second.path(), record)
        record.failsTheSyncsAfterTheRootHeader = true
        #expect(Self.error(ofPutting: 2, in: held) == .commitNotSynced(Self.failure))
        #expect(heldFile.close())
        #expect(throws: XitDBError.commitNotSynced(.storageClosed)) { try held.sync() }
    }

    // MARK: What it throws: by whether the database holds a commit

    /// Where the database holds no commit that is not synced when the call
    /// is made, a sync of its own that fails throws the storage's error as
    /// it came, of the storage's kind: on a database whose commits are
    /// synced, on one just opened, and after a root header's write that
    /// committed nothing, though a sync is owed then. Where it holds one,
    /// the error is `commitNotSynced` with the storage's inside, of the
    /// commit's kind: what a write that waits on the sync is to be told.
    ///
    /// And it holds one from a sync of its own that wrote the root header
    /// and then failed (`ASyncThatFailedIsOwedTests`), so the second of two
    /// such calls says `commitNotSynced` where the first said the storage's
    /// error. (Up to 0.8.2 the first changed nothing, and every one of them
    /// threw the storage's error.)
    @Test func aSyncThatFailsSaysWhetherACommitStandsUnsynced() throws {
        let notSynced = XitDBError.commitNotSynced(Self.failure)

        // nothing held: commits synced
        let (database, storage) = try Self.databaseInAStorageOfTheCallersOwn()
        storage.failsTheSyncAfterARootHeader = true
        #expect(throws: Self.failure) { try database.sync() }
        #expect(Self.failure.kind == .storage)
        // a sync is owed from then, and the size it wrote is held
        #expect(database.hasUnsyncedCommit)
        #expect(throws: notSynced) { try database.sync() }
        #expect(notSynced.kind == .commit)

        // nothing held: a database just opened on the same storage
        let opened = try Database(opening: storage, hashing: SHA256.self)
        #expect(!opened.hasUnsyncedCommit)
        #expect(throws: Self.failure) { try opened.sync() }
        #expect(opened.hasUnsyncedCommit)

        // nothing held, and a sync owed: a root header's write that wrote
        // nothing and committed nothing; and the sync's own write of it,
        // which fails the same way and holds nothing either
        let (owing, owingStorage) = try Self.databaseInAStorageOfTheCallersOwn()
        owingStorage.failsWritesAt = owing.header.fileSizePosition
        #expect(Self.error(ofPutting: 2, in: owing) == Self.failure)
        #expect(owing.hasUnsyncedCommit)
        #expect(throws: Self.failure) { try owing.sync() }
        #expect(throws: Self.failure) { try owing.sync() }
        owingStorage.failsWritesAt = nil
        owingStorage.failsTheSyncAfterARootHeader = true
        #expect(throws: Self.failure) { try owing.sync() }
        #expect(owing.hasUnsyncedCommit)

        // a commit held: the sync after it failed
        let (holding, holdingStorage) = try Self.databaseInAStorageOfTheCallersOwn()
        holdingStorage.failsTheSyncAfterARootHeader = true
        #expect(Self.error(ofPutting: 2, in: holding) == notSynced)
        #expect(throws: notSynced) { try holding.sync() }
        // and made good, nothing is held again
        holdingStorage.failsTheSyncAfterARootHeader = false
        try holding.sync()
        #expect(!holding.hasUnsyncedCommit)
        holdingStorage.failsTheSyncAfterARootHeader = true
        #expect(throws: Self.failure) { try holding.sync() }
    }

    // MARK: Whether a sync is owed

    /// A new database owes nothing, and neither does one that was opened,
    /// nor one whose commits returned: by a transaction, and by a write
    /// through a root cursor.
    @Test func nothingIsOwedAfterCommitsThatReturned() throws {
        let storage = AskRecordingStorage()
        let created = try Database(creating: storage, hashing: SHA256.self)
        #expect(!created.hasUnsyncedCommit)
        #expect(Self.error(ofPutting: 1, in: created) == nil)
        #expect(!created.hasUnsyncedCommit)
        try HashMap<ReadWrite>(created.rootCursor).put(UInt64(5), forKey: "m")
        #expect(!created.hasUnsyncedCommit)

        let opened = try Database(opening: storage.memory, hashing: SHA256.self)
        #expect(!opened.hasUnsyncedCommit)
    }

    /// Inside a transaction nothing is owed that was not owed before it:
    /// the root header is written when the body has returned.
    @Test func insideATransactionItIsAsItWasBefore() throws {
        let (database, storage) = try Self.databaseInAStorageOfTheCallersOwn()
        try database.withTransaction { root in
            try HashMap(root).put(UInt64(2), forKey: "n")
            #expect(!database.hasUnsyncedCommit)
        }
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error(ofPutting: 3, in: database) == .commitNotSynced(Self.failure))
        storage.failsTheSyncAfterARootHeader = false
        try database.withTransaction { root in
            try HashMap(root).put(UInt64(4), forKey: "n")
            #expect(database.hasUnsyncedCommit)
        }
        #expect(!database.hasUnsyncedCommit)
    }

    /// A commit that was not synced owes its sync until a sync after a
    /// root header passes: the database's own, or the one that ends the
    /// next commit that returns. A commit that fails before its root
    /// header is written changes nothing of it.
    @Test(arguments: [false, true])
    func aCommitThatWasNotSyncedOwesItsSyncUntilOnePasses(madeGoodByACommit: Bool) throws {
        let (database, storage) = try Self.databaseInAStorageOfTheCallersOwn()
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(Self.failure))
        #expect(database.hasUnsyncedCommit)

        // again not synced
        #expect(Self.error(ofPutting: 3, in: database) == .commitNotSynced(Self.failure))
        #expect(database.hasUnsyncedCommit)
        #expect(throws: XitDBError.commitNotSynced(Self.failure)) { try database.sync() }
        #expect(database.hasUnsyncedCommit)

        // a transaction whose body throws commits nothing and syncs nothing
        struct Stop: Error {}
        #expect(throws: Stop.self) { try database.withTransaction { _ in throw Stop() } }
        #expect(database.hasUnsyncedCommit)

        storage.failsTheSyncAfterARootHeader = false
        if madeGoodByACommit {
            #expect(Self.error(ofPutting: 4, in: database) == nil)
        } else {
            try database.sync()
        }
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == (madeGoodByACommit ? 4 : 3))
    }

    /// A root header's write that failed owes a sync, whatever became of
    /// the commit: here it wrote nothing, the engine read the size from
    /// before back and threw the storage's error as it came, and nothing
    /// was committed. The sync that is owed writes the header that is
    /// there again and changes nothing. (A commit that is in doubt, or
    /// that stands though its write threw, owes its sync too:
    /// `ACommitInDoubtSettledTests`.)
    @Test func aFailedWriteOfTheRootHeaderOwesASync() throws {
        let (database, storage) = try Self.databaseInAStorageOfTheCallersOwn()
        let size = try database.committedSize
        storage.failsWritesAt = database.header.fileSizePosition
        #expect(Self.error(ofPutting: 2, in: database) == Self.failure)
        #expect(database.hasUnsyncedCommit)
        storage.failsWritesAt = nil
        #expect(try database.committedSize == size)
        #expect(database.hasUnsyncedCommit)

        // The sync that is owed: the root header's eight bytes read and
        // written back, the same bytes, then the sync.
        let bytes = storage.memory.bytes
        storage.asked = []
        try database.sync()
        #expect(
            storage.asked == [
                .read, .write(at: database.header.fileSizePosition, count: 8), .sync(.afterRootHeader),
            ])
        #expect(storage.memory.bytes == bytes)
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 1)
    }

    /// A commit that fails before its root header is written owes
    /// nothing: the sync before the root header fails, and the
    /// transaction is rolled back.
    @Test func aCommitThatFailsBeforeItsRootHeaderOwesNothing() throws {
        let storage = FaultInjectingStorage(MemoryStorage())
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: database) == nil)
        storage.faults = [.failSync(storage.syncCount + 1)]
        let thrown = Self.error(ofPutting: 2, in: database)
        #expect(thrown?.kind == .storage)
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 1)
    }

    /// A sync the program asks of the storage itself is not seen by the
    /// database, which goes on saying that one is owed until its own call
    /// or a commit's passes.
    @Test func aSyncAskedOfTheStorageItselfIsNotSeen() throws {
        let (database, storage) = try Self.databaseInAStorageOfTheCallersOwn()
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(Self.failure))
        storage.failsTheSyncAfterARootHeader = false

        try storage.sync(.afterRootHeader)
        #expect(database.hasUnsyncedCommit)
        try database.sync()
        #expect(!database.hasUnsyncedCommit)
    }

    /// A replication applied in place whose last sync fails owes it, as a
    /// transaction's commit does.
    @Test func aReplicationNotSyncedOwesItsSync() throws {
        let source = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: source) == nil)
        let first = try source.readCommitted(from: 0, to: try source.committedSize)
        #expect(Self.error(ofPutting: 2, in: source) == nil)
        let size = try source.committedSize
        let tail = try source.readCommitted(from: UInt64(first.count), to: size)

        let storage = AskRecordingStorage()
        let replica = try Database(creating: storage, hashing: SHA256.self)
        try replica.applyReplicated(at: 0, bytes: first)
        #expect(!replica.hasUnsyncedCommit)

        storage.failsTheSyncAfterARootHeader = true
        #expect(throws: XitDBError.commitNotSynced(Self.failure)) {
            try replica.applyReplicated(at: UInt64(first.count), bytes: tail)
        }
        #expect(replica.hasUnsyncedCommit)
        #expect(try replica.committedSize == size)

        storage.failsTheSyncAfterARootHeader = false
        try replica.sync()
        #expect(!replica.hasUnsyncedCommit)
        #expect(try Self.number(in: replica) == 2)
    }
}
