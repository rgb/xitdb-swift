import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A storage that plays a system as the pages on a failed `fsync`
/// describe one (Linux, and macOS by its source): it keeps two images of
/// its bytes, what a read gives, which is the system's memory, and what
/// is on the disk, which is what a crash leaves.
///
/// A write goes into memory and is owed to the disk. A sync that passes
/// puts everything that is owed on the disk. A sync that FAILS puts
/// nothing there and forgets what was owed: the bytes stay in memory,
/// taken for written, so that a later sync has nothing of them to write
/// and passes. If the storage is set to, a failed sync also throws those
/// bytes away, and memory gives the disk's again: the bytes from before.
///
/// It is a model for the engine's part. No test here can make a system
/// fail a sync, and nothing in it shows what a system does.
final class SystemLikeStorage: WritableStorage {
    static let failure = XitDBError.storageFailure(errno: EIO)

    /// What a read gives.
    private(set) var memory: [UInt8] = []
    /// What a crash leaves.
    private(set) var disk: [UInt8] = []
    /// The bytes of memory that are owed to the disk.
    private var owed: [Range<Int>] = []

    /// Whether a sync after a root header fails.
    var failsTheSyncAfterARootHeader = false
    /// Whether a sync that fails also throws away what it could not
    /// write, so that memory gives the disk's bytes again.
    var throwsAwayWhatAFailedSyncCouldNotWrite = false
    /// How many syncs were asked.
    private(set) var syncs = 0

    func read(into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at offset: UInt64) throws(XitDBError) -> Int {
        guard offset < UInt64(memory.count) else { return 0 }
        let start = Int(offset)
        let count = min(range.count, memory.count - start)
        for index in 0..<count {
            buffer[range.lowerBound + index] = memory[start + index]
        }
        return count
    }

    var length: UInt64 { UInt64(memory.count) }

    func write(_ bytes: Span<UInt8>, at offset: UInt64) throws(XitDBError) {
        guard bytes.count > 0 else { return }
        let start = Int(offset)
        let end = start + bytes.count
        if end > memory.count {
            memory.append(contentsOf: [UInt8](repeating: 0, count: end - memory.count))
        }
        for index in 0..<bytes.count {
            memory[start + index] = bytes[index]
        }
        owed.append(start..<end)
    }

    func truncate(to length: UInt64) throws(XitDBError) {
        guard length <= UInt64(memory.count) else { throw .invalidLength }
        memory.removeLast(memory.count - Int(length))
        owed = owed.compactMap { range in
            let clamped = range.clamped(to: 0..<memory.count)
            return clamped.isEmpty ? nil : clamped
        }
    }

    func flush() throws(XitDBError) {}

    func sync(_ point: SyncPoint) throws(XitDBError) {
        syncs += 1
        if point == .afterRootHeader, failsTheSyncAfterARootHeader {
            let lost = owed
            owed = []
            if throwsAwayWhatAFailedSyncCouldNotWrite {
                for range in lost {
                    // What was never on the disk at all has nothing to go
                    // back to; the tests here lose a root header, which was.
                    precondition(range.upperBound <= disk.count, "a lost write past what the disk has")
                    memory.replaceSubrange(range, with: disk[range])
                }
            }
            throw Self.failure
        }
        if disk.count > memory.count {
            disk.removeLast(disk.count - memory.count)
        } else {
            disk.append(contentsOf: [UInt8](repeating: 0, count: memory.count - disk.count))
        }
        for range in owed {
            disk.replaceSubrange(range, with: memory[range])
        }
        owed = []
    }
}

/// A sync asked again after one that failed (brief 42, the client's
/// finding).
///
/// After a sync that failed, a system may keep the bytes it could not
/// write in memory and take them for written; it says so once, in that
/// sync's error. A sync asked again with nothing written since then has
/// nothing to write, and passes with the bytes not on the disk. For a
/// commit whose last sync failed those bytes are the root header's eight,
/// which are the commit: its data went to the disk with the first sync.
/// So `Database.sync()` writes the root header again before it syncs,
/// where a sync is owed, and a program asks the database for that sync and
/// not the storage.
///
/// What is held, against a storage that plays such a system: that the
/// storage's own sync asked again passes and leaves the disk without the
/// commit, which is the hole; that the database's puts it there; that the
/// next commit that passes does too; and the limit, a system that also
/// throws the bytes away, where the database no longer reads its commit
/// and its sync returns all the same.
@Suite struct SyncAfterAFailedSyncTests {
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

    /// What is under "n" after a crash: in a database opened over the
    /// bytes the disk has.
    private static func numberOnTheDisk(_ storage: SystemLikeStorage) throws -> UInt64? {
        let database = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.disk), hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// A database with 1 under "n", on the disk, and then a commit of 2
    /// whose last sync failed: the database reads 2, and the disk has 1.
    private static func databaseWithACommitNotSynced(
        throwingAway: Bool = false
    ) throws -> (Database, SystemLikeStorage) {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(error(ofPutting: 1, in: database) == nil)
        #expect(try numberOnTheDisk(storage) == 1)

        storage.throwsAwayWhatAFailedSyncCouldNotWrite = throwingAway
        storage.failsTheSyncAfterARootHeader = true
        #expect(error(ofPutting: 2, in: database) == .commitNotSynced(SystemLikeStorage.failure))
        storage.failsTheSyncAfterARootHeader = false
        #expect(database.hasUnsyncedCommit)
        #expect(try numberOnTheDisk(storage) == 1)
        return (database, storage)
    }

    /// The hole: the storage's own sync, asked again with nothing written,
    /// passes, and the disk does not have the commit. The database, which
    /// was not told of that sync, still says that one is owed.
    @Test func theStoragesOwnSyncAskedAgainPassesWithTheCommitNotOnTheDisk() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced()
        #expect(try Self.number(in: database) == 2)

        try storage.sync(.afterRootHeader)
        #expect(try Self.numberOnTheDisk(storage) == 1)
        #expect(database.hasUnsyncedCommit)
    }

    /// The database's sync writes the root header again first, so that the
    /// sync has it to write: when it returns the disk has the commit. The
    /// rest of the commit was there since its first sync.
    @Test func theDatabasesSyncPutsTheCommitOnTheDisk() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced()
        #expect(try Self.number(in: database) == 2)

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.numberOnTheDisk(storage) == 2)
        #expect(storage.disk == storage.memory)
    }

    /// A sync of the database's that fails again leaves the disk as it
    /// was and the sync owed; the next one that passes puts the commit
    /// there, since each writes the root header again.
    @Test func aSyncOfTheDatabasesThatFailsAgainIsMadeGoodByTheNext() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced()

        storage.failsTheSyncAfterARootHeader = true
        #expect(throws: SystemLikeStorage.failure) { try database.sync() }
        #expect(throws: SystemLikeStorage.failure) { try database.sync() }
        storage.failsTheSyncAfterARootHeader = false
        #expect(database.hasUnsyncedCommit)
        #expect(try Self.numberOnTheDisk(storage) == 1)
        #expect(try Self.number(in: database) == 2)

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.numberOnTheDisk(storage) == 2)
    }

    /// The next commit that passes puts both on the disk: it writes the
    /// root header anew before its own last sync.
    @Test func theNextCommitThatPassesPutsBothOnTheDisk() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced()

        try database.withTransaction { root in try HashMap(root).put(UInt64(7), forKey: "m") }
        #expect(!database.hasUnsyncedCommit)
        let onTheDisk = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.disk), hashing: SHA256.self)
        let map = try HashMap(onTheDisk.rootCursor)
        #expect(try map.value(forKey: "n", as: UInt64.self) == 2)
        #expect(try map.value(forKey: "m", as: UInt64.self) == 7)
    }

    /// Where nothing is owed the database's sync writes nothing: the disk
    /// and memory are the same before and after, and one sync is asked.
    @Test func whereNothingIsOwedNothingIsWritten() throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: database) == nil)
        let (memory, disk, syncs) = (storage.memory, storage.disk, storage.syncs)
        try database.sync()
        #expect(storage.memory == memory)
        #expect(storage.disk == disk)
        #expect(storage.syncs == syncs + 1)
    }

    /// The limit, stated: a system that throws away what the failed sync
    /// could not write gives the root header from before, and the
    /// database no longer reads the commit it was told stands. Its sync
    /// writes the header that is there, which is the old one, and
    /// returns; the commit is on no disk. A program that must know
    /// compares the committed size with the one it read when it caught
    /// the commit's error.
    @Test func whereTheSystemGivesBackTheBytesFromBeforeTheCommitIsGone() throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: database) == nil)
        let before = try database.committedSize

        storage.throwsAwayWhatAFailedSyncCouldNotWrite = true
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(SystemLikeStorage.failure))
        storage.failsTheSyncAfterARootHeader = false

        // The commit the error said stands is not what the database reads.
        #expect(try Self.number(in: database) == 1)
        #expect(try database.committedSize == before)
        #expect(database.hasUnsyncedCommit)

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 1)
        #expect(try Self.numberOnTheDisk(storage) == 1)
    }
}
