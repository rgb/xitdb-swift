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
/// A test can also have it throw them away later, as a system does that
/// keeps such bytes only until it wants the memory
/// (``givesBackWhatAFailedSyncLost()``). Where the disk never had a byte,
/// because the file was shorter there, memory gives a zero.
///
/// It can also play the file of a writer that made no sync, as a database
/// at no durability makes none: a sync asked of it then does nothing, and
/// what was written stays owed (``makesNoSync``).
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
    /// The bytes of memory that a failed sync could not write and forgot,
    /// and that nothing has written since: memory has them, the disk does
    /// not, and no later sync writes them.
    private var lost: [Range<Int>] = []

    /// A storage that starts with these bytes, in memory and on the disk.
    init(bytes: [UInt8] = []) {
        memory = bytes
        disk = bytes
    }

    /// A write at the offset this storage watches, which a test sets to
    /// where a root header's committed size is, or a cut, in the order
    /// they were asked for.
    enum Asked: Equatable {
        /// A write of eight bytes there, as the number they are, and how
        /// many of them it wrote if it failed, or `nil` if it passed.
        case headerWrite(UInt64, kept: Int?)
        case cut(to: UInt64)
    }

    /// The offset whose writes are recorded and can be made to fail.
    var watchedOffset: UInt64?
    /// What was asked there, and every cut.
    var asked: [Asked] = []
    /// The writes at the watched offset that pass before any fails.
    var passingWritesThereFirst = 0
    /// What becomes of the writes there after those, in order: each fails
    /// having written this many of its bytes. Once the list is empty,
    /// writes there pass again.
    var failuresOfWritesThere: [Int] = []
    /// The offset at which a read fails.
    var failsReadsAt: UInt64?
    /// Whether reads at the watched offset fail from the first write there
    /// that fails: a storage that cannot say what such a write left.
    var readsThereFailAfterAFailedWrite = false
    /// How many reads at the watched offset fail after a write there that
    /// fails, and no more: a storage that cannot say for a moment what
    /// such a write left, and then can.
    var readsThereThatFailAfterAFailedWrite = 0
    /// How many of those are still to fail.
    private var failingReadsLeft = 0

    /// Whether a sync after a root header fails.
    var failsTheSyncAfterARootHeader = false
    /// Whether a sync that fails also throws away what it could not
    /// write, so that memory gives the disk's bytes again.
    var throwsAwayWhatAFailedSyncCouldNotWrite = false
    /// The offset at which a write fails, having written nothing.
    var failsWritesAt: UInt64?
    /// Whether a sync does nothing at all, as for a writer that asks for
    /// none: what was written stays in memory and owed to the disk.
    var makesNoSync = false
    /// How many syncs were asked.
    private(set) var syncs = 0

    /// The system throws away, now, what a failed sync could not write and
    /// nothing has written since: memory gives the disk's bytes there
    /// again, and zeros where the disk's file was shorter.
    func givesBackWhatAFailedSyncLost() {
        for range in lost {
            for index in range where index < memory.count {
                memory[index] = index < disk.count ? disk[index] : 0
            }
        }
        lost = []
    }

    /// Takes a range of bytes out of a list of ranges.
    private static func removing(_ written: Range<Int>, from ranges: [Range<Int>]) -> [Range<Int>] {
        ranges.flatMap { range -> [Range<Int>] in
            guard range.overlaps(written) else { return [range] }
            var left: [Range<Int>] = []
            if range.lowerBound < written.lowerBound { left.append(range.lowerBound..<written.lowerBound) }
            if written.upperBound < range.upperBound { left.append(written.upperBound..<range.upperBound) }
            return left
        }
    }

    func read(into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at offset: UInt64) throws(XitDBError) -> Int {
        if offset == failsReadsAt { throw Self.failure }
        if offset == watchedOffset, failingReadsLeft > 0 {
            failingReadsLeft -= 1
            throw Self.failure
        }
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
        if offset == failsWritesAt { throw Self.failure }
        // A write at the watched offset: recorded, and, if its turn has
        // come, cut short after so many bytes.
        var kept: Int?
        if offset == watchedOffset {
            if passingWritesThereFirst > 0 {
                passingWritesThereFirst -= 1
            } else if !failuresOfWritesThere.isEmpty {
                kept = min(failuresOfWritesThere.removeFirst(), bytes.count)
            }
            var number: UInt64 = 0
            for index in 0..<bytes.count {
                number = number << 8 | UInt64(bytes[index])
            }
            asked.append(.headerWrite(number, kept: kept))
        }
        let count = kept ?? bytes.count
        let start = Int(offset)
        let end = start + count
        if end > memory.count {
            memory.append(contentsOf: [UInt8](repeating: 0, count: end - memory.count))
        }
        for index in 0..<count {
            memory[start + index] = bytes[index]
        }
        if count > 0 {
            owed.append(start..<end)
            // written again: the system owes these bytes to the disk anew
            lost = Self.removing(start..<end, from: lost)
        }
        if kept != nil {
            if readsThereFailAfterAFailedWrite { failsReadsAt = offset }
            failingReadsLeft = readsThereThatFailAfterAFailedWrite
            throw Self.failure
        }
    }

    func truncate(to length: UInt64) throws(XitDBError) {
        guard length <= UInt64(memory.count) else { throw .invalidLength }
        asked.append(.cut(to: length))
        memory.removeLast(memory.count - Int(length))
        owed = owed.compactMap { range in
            let clamped = range.clamped(to: 0..<memory.count)
            return clamped.isEmpty ? nil : clamped
        }
        lost = lost.compactMap { range in
            let clamped = range.clamped(to: 0..<memory.count)
            return clamped.isEmpty ? nil : clamped
        }
    }

    func flush() throws(XitDBError) {}

    func sync(_ point: SyncPoint) throws(XitDBError) {
        syncs += 1
        if makesNoSync { return }
        if point == .afterRootHeader, failsTheSyncAfterARootHeader {
            lost += owed
            owed = []
            if throwsAwayWhatAFailedSyncCouldNotWrite { givesBackWhatAFailedSyncLost() }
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
/// A system may also throw those bytes away, and give back the ones from
/// before. So the engine holds the committed size it wrote, from the root
/// header's write returning until a sync after one passes, and does not
/// ask the storage for it meanwhile: the database that made a commit goes
/// on reading it, building on it and cutting to it, whatever the system
/// has done with the header's page, and its sync writes the size it holds.
///
/// What is held, against a storage that plays such a system: that the
/// storage's own sync asked again passes and leaves the disk without the
/// commit, which is the hole; that the database's puts it there; that the
/// next commit that passes does too; and, where the system gives the old
/// bytes back, that the database keeps its commit through reads, a
/// snapshot, a transaction, a transaction that fails, a commit in doubt
/// after it and a full copy, while another opener of the storage sees the
/// commit before until the header is written again.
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
        let notSynced = XitDBError.commitNotSynced(SystemLikeStorage.failure)
        #expect(throws: notSynced) { try database.sync() }
        #expect(throws: notSynced) { try database.sync() }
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

    /// Where nothing is owed the database's sync writes the root header as
    /// the storage reads it: the disk and memory are the same before and
    /// after, and one sync is asked.
    @Test func whereNothingIsOwedTheSameBytesAreWritten() throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: database) == nil)
        let (memory, disk, syncs) = (storage.memory, storage.disk, storage.syncs)
        storage.watchedOffset = database.header.fileSizePosition
        try database.sync()
        #expect(storage.asked == [.headerWrite(try database.committedSize, kept: nil)])
        #expect(storage.memory == memory)
        #expect(storage.disk == disk)
        #expect(storage.syncs == syncs + 1)
    }

    /// After a restart nothing says that the last commit of the process
    /// before was not synced: the database opened then reads the commit
    /// from the system's memory, and owes nothing that it knows of. Its
    /// sync writes the root header again all the same, so that when it
    /// returns the commit it reads is on the disk. (Up to 0.8.1 that sync
    /// wrote nothing first, and passed with the commit not on the disk.)
    @Test func afterARestartTheDatabasesSyncPutsTheCommitItReadsOnTheDisk() throws {
        let storage = SystemLikeStorage()
        do {
            let database = try Database(creating: storage, hashing: SHA256.self)
            #expect(Self.error(ofPutting: 1, in: database) == nil)
            storage.failsTheSyncAfterARootHeader = true
            #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(SystemLikeStorage.failure))
            storage.failsTheSyncAfterARootHeader = false
            // The process ends with the sync owed.
        }
        #expect(try Self.numberOnTheDisk(storage) == 1)

        let reopened = try Database(opening: storage, hashing: SHA256.self)
        #expect(!reopened.hasUnsyncedCommit)
        #expect(try Self.number(in: reopened) == 2)
        // The storage's own sync has nothing to write, and passes.
        try storage.sync(.afterRootHeader)
        #expect(try Self.numberOnTheDisk(storage) == 1)

        try reopened.sync()
        #expect(try Self.numberOnTheDisk(storage) == 2)
        #expect(storage.disk == storage.memory)
    }

    /// The same after a creation whose last sync failed, which hands out
    /// no database to hold what is owed: the storage is opened, and the
    /// database's sync puts the new database on the disk.
    @Test func afterACreationThatWasNotSyncedTheOpenedDatabasesSyncPutsItOnTheDisk() throws {
        let storage = SystemLikeStorage()
        storage.failsTheSyncAfterARootHeader = true
        #expect(throws: XitDBError.commitNotSynced(SystemLikeStorage.failure)) {
            _ = try Database(creating: storage, hashing: SHA256.self)
        }
        storage.failsTheSyncAfterARootHeader = false
        // On the disk the creation did not finish: its root header is empty.
        #expect(throws: XitDBError.self) {
            _ = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.disk), hashing: SHA256.self).committedSize
        }

        let opened = try Database(opening: storage, hashing: SHA256.self)
        #expect(!opened.hasUnsyncedCommit)
        try opened.sync()
        #expect(storage.disk == storage.memory)
        let onTheDisk = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.disk), hashing: SHA256.self)
        #expect(try onTheDisk.committedSize == (try opened.committedSize))
    }

    // MARK: Where the system gives back the bytes from before

    /// What is under "n" for another opener of the storage: a database
    /// opened over what the storage reads now.
    private static func numberForAnotherOpener(_ storage: SystemLikeStorage) throws -> UInt64? {
        let database = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.memory), hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// A system that throws away what the failed sync could not write
    /// gives the root header from before. The database that made the
    /// commit goes on reading it: by its root, by its committed size and
    /// by a snapshot. Another opener of the storage reads the commit
    /// before. The database's sync writes the size it holds, and then the
    /// disk and every opener have the commit.
    @Test func theDatabaseKeepsACommitTheSystemGaveBack() throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: database) == nil)
        let before = try database.committedSize

        storage.throwsAwayWhatAFailedSyncCouldNotWrite = true
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(SystemLikeStorage.failure))
        storage.failsTheSyncAfterARootHeader = false

        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize > before)
        let size = try database.committedSize
        let snapshot = try SnapshotDatabase(database.snapshot())
        #expect(try HashMap(snapshot.rootCursor).value(forKey: "n", as: UInt64.self) == 2)
        #expect(snapshot.committedSize == size)
        // The storage itself has the header from before.
        #expect(try Self.numberForAnotherOpener(storage) == 1)
        #expect(try Self.numberOnTheDisk(storage) == 1)
        #expect(database.hasUnsyncedCommit)

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize == size)
        #expect(try Self.numberForAnotherOpener(storage) == 2)
        #expect(try Self.numberOnTheDisk(storage) == 2)
        #expect(storage.disk == storage.memory)
    }

    /// The next transaction builds on the commit and does not cut it
    /// away, and when it has returned both are on the disk. A transaction
    /// that fails in between cuts to the commit, not below it.
    @Test func theNextTransactionBuildsOnACommitTheSystemGaveBack() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced(throwingAway: true)
        let size = try database.committedSize
        #expect(try Self.numberForAnotherOpener(storage) == 1)

        struct Stop: Error {}
        #expect(throws: Stop.self) {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(5), forKey: "n")
                throw Stop()
            }
        }
        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize == size)
        #expect(storage.length == size)
        #expect(database.hasUnsyncedCommit)

        try database.withTransaction { root in try HashMap(root).put(UInt64(7), forKey: "m") }
        #expect(!database.hasUnsyncedCommit)
        let onTheDisk = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.disk), hashing: SHA256.self)
        let map = try HashMap(onTheDisk.rootCursor)
        #expect(try map.value(forKey: "n", as: UInt64.self) == 2)
        #expect(try map.value(forKey: "m", as: UInt64.self) == 7)
    }

    /// A sync of the database's whose write of the header fails throws
    /// the storage's error, and the commit is held as before; the next
    /// call writes it.
    @Test func aFailedWriteOfTheHeaderLeavesTheCommitHeld() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced(throwingAway: true)
        let size = try database.committedSize

        storage.failsWritesAt = database.header.fileSizePosition
        #expect(throws: XitDBError.commitNotSynced(SystemLikeStorage.failure)) { try database.sync() }
        storage.failsWritesAt = nil
        #expect(database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize == size)
        #expect(try Self.numberOnTheDisk(storage) == 1)

        try database.sync()
        #expect(try Self.numberOnTheDisk(storage) == 2)
    }

    /// A commit in doubt after one that is held: the engine goes on
    /// holding the commit it knows. The committed size is that commit's,
    /// which settles the doubt as "not committed", and the database's
    /// sync puts the held commit on the disk.
    @Test func aCommitInDoubtAfterOneThatIsHeld() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced(throwingAway: true)
        let size = try database.committedSize

        storage.failsWritesAt = database.header.fileSizePosition
        let thrown = Self.error(ofPutting: 3, in: database)
        storage.failsWritesAt = nil
        guard case .commitInDoubt(let sizeIfItStands, SystemLikeStorage.failure) = thrown else {
            Issue.record("not a commit in doubt: \(String(describing: thrown))")
            return
        }
        #expect(sizeIfItStands > size)
        #expect(try database.committedSize == size)
        #expect(try Self.number(in: database) == 2)
        #expect(database.hasUnsyncedCommit)

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 2)
        #expect(try Self.numberOnTheDisk(storage) == 2)
        #expect(Self.error(ofPutting: 4, in: database) == nil)
        #expect(try Self.numberOnTheDisk(storage) == 4)
    }

    /// A full copy in place, as a storage of the caller's own takes one,
    /// ends what was held: the database is the copied one from the copy's
    /// first byte, and reads it by the storage's own header.
    @Test func aFullCopyInPlaceEndsWhatWasHeld() throws {
        let (database, storage) = try Self.databaseWithACommitNotSynced(throwingAway: true)
        let other = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try other.withTransaction { root in try HashMap(root).put(UInt64(9), forKey: "n") }
        let bytes = try other.readCommitted(from: 0, to: try other.committedSize)

        try database.applyReplicated(at: 0, bytes: bytes)
        #expect(!database.hasUnsyncedCommit)
        #expect(try database.committedSize == UInt64(bytes.count))
        #expect(try Self.number(in: database) == 9)
        #expect(storage.disk == bytes)
    }

    /// The bytes of another database, with 9 under "n".
    private static func other() throws -> [UInt8] {
        let other = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try other.withTransaction { root in try HashMap(root).put(UInt64(9), forKey: "n") }
        return try other.readCommitted(from: 0, to: try other.committedSize)
    }

    /// A full copy in place whose last sync fails is held as any commit
    /// is. Here the system gives back the empty root header the copy began
    /// with, so that the storage reads a copy that did not finish: the
    /// database is the copied one all the same, by its root, its committed
    /// size and its account of itself as a replica, and its sync puts the
    /// copy on the disk.
    @Test func aFullCopyInPlaceThatWasNotSyncedIsHeld() throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        #expect(Self.error(ofPutting: 1, in: database) == nil)
        let bytes = try Self.other()

        storage.throwsAwayWhatAFailedSyncCouldNotWrite = true
        storage.failsTheSyncAfterARootHeader = true
        #expect(throws: XitDBError.commitNotSynced(SystemLikeStorage.failure)) {
            try database.applyReplicated(at: 0, bytes: bytes)
        }
        storage.failsTheSyncAfterARootHeader = false

        #expect(database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 9)
        #expect(try database.committedSize == UInt64(bytes.count))
        #expect(try database.replicaState.committedSize == UInt64(bytes.count))
        // The storage itself reads a copy without its committed size.
        #expect(storage.memory != bytes)

        try database.sync()
        #expect(storage.disk == bytes)
        #expect(try database.replicaState.committedSize == UInt64(bytes.count))
    }

    /// A full copy in place that fails ends what was held with the
    /// database it replaced: the storage holds a copy that did not finish,
    /// and the database says so, by the storage's own bytes.
    @Test func aFullCopyInPlaceThatFailsEndsWhatWasHeld() throws {
        let (database, _) = try Self.databaseWithACommitNotSynced(throwingAway: true)
        let bytes = try Self.other()

        #expect(throws: XitDBError.self) { try database.applyReplicated(at: 0, bytes: Array(bytes.dropLast(3))) }
        #expect(try database.replicaState == ReplicaState(committedSize: 0, checksum: 0))
        #expect(throws: XitDBError.invalidDatabase) { try database.committedSize }

        // and a copy that ends puts it right
        try database.applyReplicated(at: 0, bytes: bytes)
        #expect(try Self.number(in: database) == 9)
        #expect(!database.hasUnsyncedCommit)
    }
}
