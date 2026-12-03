import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A sync of the database's own that failed once the root header was given
/// to the storage again (brief 45, a client's finding on 0.8.2).
///
/// `Database.sync()` writes the root header again and then asks the
/// storage for its sync. Up to 0.8.2 a call that failed changed nothing for
/// the database: one that held no commit, as a database just opened holds
/// none, said `false` with `hasUnsyncedCommit` before the call and after
/// it, with a root header written and not known to be on the disk; and
/// where the system then gave back the root header from before, the
/// database went back with it.
///
/// Now such a call leaves the database as a commit's failed sync leaves
/// it. From the write being tried a sync is owed, and `hasUnsyncedCommit`
/// says so. Where the write passed and the storage's sync failed, the
/// engine holds the size it wrote, where that size is a commit's, and goes
/// by it until a sync passes. The call that failed throws the storage's
/// error as it came, as before: nothing was held when it was made.
///
/// What is held here, against the storage that plays a system
/// (`SystemLikeStorage`): the flag and the size after each way the call can
/// fail; that a size which names no commit is not held; and every later
/// call that behaves otherwise because a size is held, each beside what it
/// did before.
@Suite struct ASyncThatFailedIsOwedTests {
    static let failure = SystemLikeStorage.failure
    typealias Asked = SystemLikeStorage.Asked

    private static func put(_ number: UInt64, in database: Database) throws {
        try database.withTransaction { root in try HashMap(root).put(number, forKey: "n") }
    }

    /// The later transaction of `ACommitInDoubtSettledTests`: its
    /// committed size differs from the one before above its last byte.
    private static func putLater(in database: Database) throws {
        try database.withTransaction { root in
            let map = try HashMap(root)
            try map.put(UInt64(3), forKey: "n")
            try map.put(String(repeating: "x", count: 300), forKey: "m")
        }
    }

    /// The error a call throws, which must be the library's.
    private static func error(of body: () throws -> Void) -> XitDBError? {
        do {
            try body()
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

    /// What is under "n" for another opener of the storage: in a database
    /// opened over what the storage reads now.
    private static func numberAnOpenerReads(_ storage: SystemLikeStorage) throws -> UInt64? {
        let database = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.memory), hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// What is under "n" after a crash: in a database opened over the
    /// bytes the disk has.
    private static func numberOnTheDisk(_ storage: SystemLikeStorage) throws -> UInt64? {
        let database = try ReadOnlyDatabase(opening: MemoryStorage(bytes: storage.disk), hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// The committed size as the storage's memory has the root header.
    private static func header(_ storage: SystemLikeStorage, at position: UInt64) -> UInt64 {
        storage.memory[Int(position)..<Int(position) + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// A database with 1 under "n", its commit synced, whose storage's
    /// writes of the root header are watched from here.
    private static func aDatabaseThatOwesNothing() throws -> (Database, SystemLikeStorage, position: UInt64) {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try put(1, in: database)
        #expect(!database.hasUnsyncedCommit)
        let position = database.header.fileSizePosition
        storage.watchedOffset = position
        storage.asked = []
        return (database, storage, position)
    }

    /// A database just opened whose own sync wrote the root header and
    /// then failed.
    ///
    /// The process before it put 1 and then 2 under "n" and ended with the
    /// last sync of the second commit failed: the system's memory has that
    /// commit's root header, and the disk the one before. The database
    /// opened then reads 2 and knows of nothing owed. Its sync writes the
    /// root header it read, and the storage's sync fails; where the system
    /// is one that gives back, memory has the root header from before
    /// again.
    private static func aDatabaseJustOpenedWhoseSyncFailed(
        givingBack: Bool = false
    ) throws -> (Database, SystemLikeStorage, position: UInt64) {
        let storage = SystemLikeStorage()
        do {
            let before = try Database(creating: storage, hashing: SHA256.self)
            try put(1, in: before)
            storage.failsTheSyncAfterARootHeader = true
            #expect(error { try put(2, in: before) } == .commitNotSynced(failure))
            // The process ends with the sync owed.
        }
        let database = try Database(opening: storage, hashing: SHA256.self)
        let sizes = try ACommitInDoubtSettledTests.sizes.get()
        let position = database.header.fileSizePosition
        #expect(!database.hasUnsyncedCommit)
        try #require(try database.committedSize == sizes[1])
        #expect(try numberOnTheDisk(storage) == 1)

        storage.throwsAwayWhatAFailedSyncCouldNotWrite = givingBack
        // The call that failed: the storage's error as it came, of the
        // storage's kind, since nothing was held when it was made.
        #expect(error { try database.sync() } == failure)
        storage.failsTheSyncAfterARootHeader = false
        #expect(header(storage, at: position) == (givingBack ? sizes[0] : sizes[1]))
        storage.watchedOffset = position
        storage.asked = []
        return (database, storage, position)
    }

    // MARK: After the call that failed

    /// The write passed and the storage's sync failed: a sync is owed, and
    /// the engine holds the size it wrote. The database reads the commit it
    /// read before, by its root, its committed size and a snapshot, also
    /// where the system has given back the root header from before, which
    /// another opener then reads. The next sync that passes writes the size
    /// held, and the disk and every opener have the commit. (Up to 0.8.2
    /// the flag stayed `false`; and where the system gave back, the
    /// database read 1 again, and its next sync wrote that root header.)
    @Test(arguments: [false, true])
    func aSyncThatFailedAfterItsWriteIsOwedAndItsSizeHeld(givingBack: Bool) throws {
        let (database, storage, position) = try Self.aDatabaseJustOpenedWhoseSyncFailed(givingBack: givingBack)
        let sizes = try ACommitInDoubtSettledTests.sizes.get()

        #expect(database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == sizes[1])
        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize == sizes[1])
        let snapshot = try SnapshotDatabase(database.snapshot())
        #expect(try HashMap(snapshot.rootCursor).value(forKey: "n", as: UInt64.self) == 2)
        #expect(snapshot.committedSize == sizes[1])
        #expect(try Self.numberAnOpenerReads(storage) == (givingBack ? 1 : 2))
        #expect(try Self.numberOnTheDisk(storage) == 1)

        try database.sync()
        #expect(storage.asked == [.headerWrite(sizes[1], kept: nil)])
        #expect(!database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(Self.header(storage, at: position) == sizes[1])
        #expect(try Self.number(in: database) == 2)
        #expect(try Self.numberAnOpenerReads(storage) == 2)
        #expect(try Self.numberOnTheDisk(storage) == 2)
        #expect(storage.disk == storage.memory)
    }

    /// On a database whose commits were all synced it is the same: the
    /// first call that fails throws the storage's error, of the storage's
    /// kind, and leaves the sync owed and the size held; a second that
    /// fails says that a commit stands and is not synced, of the commit's
    /// kind, as after a commit whose last sync failed. Each wrote the root
    /// header. Once a sync has passed nothing is held, and a call that
    /// fails is the first again.
    @Test func aSecondSyncThatFailsSaysThatACommitStandsUnsynced() throws {
        let (database, storage, _) = try Self.aDatabaseThatOwesNothing()
        let size = try database.committedSize
        let notSynced = XitDBError.commitNotSynced(Self.failure)

        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(Self.failure.kind == .storage)
        #expect(database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == size)
        #expect(Self.error { try database.sync() } == notSynced)
        #expect(notSynced.kind == .commit)
        #expect(storage.asked == [.headerWrite(size, kept: nil), .headerWrite(size, kept: nil)])
        #expect(database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 1)

        storage.failsTheSyncAfterARootHeader = false
        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(storage.disk == storage.memory)

        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(Self.error { try database.sync() } == notSynced)
    }

    /// The call's own write of the root header fails: the write was tried,
    /// so a sync is owed (up to 0.8.2 the flag stayed as it was, `false`
    /// here). Nothing is held: no write passed, and the storage has the
    /// bytes it had. So a call that fails again throws the storage's error
    /// again. A read of the root header that fails comes before any write:
    /// nothing was tried, and nothing is owed.
    @Test func whereItsOwnWriteFailsASyncIsOwedAndNothingIsHeld() throws {
        let (database, storage, position) = try Self.aDatabaseThatOwesNothing()
        let size = try database.committedSize

        storage.failsReadsAt = position
        #expect(Self.error { try database.sync() } == Self.failure)
        storage.failsReadsAt = nil
        #expect(storage.asked.isEmpty)
        #expect(!database.hasUnsyncedCommit)

        storage.failuresOfWritesThere = [0, 0]
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(storage.asked == [.headerWrite(size, kept: 0), .headerWrite(size, kept: 0)])
        #expect(database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 1)

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(storage.disk == storage.memory)
    }

    // MARK: A size that names no commit is not held

    /// A database without a first commit, as a full copy in place that
    /// failed leaves one: its root header is empty. A sync of its own that
    /// fails after writing those bytes back owes a sync and holds nothing,
    /// since zero is no commit's size; a second that fails throws the
    /// storage's error too, and says of no commit that it stands.
    @Test func theEmptyRootHeaderOfACopyThatDidNotFinishIsNotHeld() throws {
        let (database, storage, position) = try Self.aDatabaseThatOwesNothing()
        let other = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try Self.put(9, in: other)
        let bytes = try other.readCommitted(from: 0, to: try other.committedSize)
        #expect(throws: XitDBError.self) { try database.applyReplicated(at: 0, bytes: Array(bytes.dropLast(3))) }
        #expect(throws: XitDBError.invalidDatabase) { try database.committedSize }
        try #require(Self.header(storage, at: position) == 0)

        storage.asked = []
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(storage.asked == [.headerWrite(0, kept: nil), .headerWrite(0, kept: nil)])
        storage.failsTheSyncAfterARootHeader = false

        // and a copy that ends puts it right
        try database.applyReplicated(at: 0, bytes: bytes)
        #expect(try Self.number(in: database) == 9)
        #expect(!database.hasUnsyncedCommit)
    }

    /// After a commit in doubt with nothing held, the root header can hold
    /// torn bytes, which the database's sync writes back as it read them.
    /// If that sync fails, they are not held: they name no commit, and a
    /// system that gave back the root header from before would leave the
    /// database on bytes no storage has.
    @Test func aTornRootHeaderIsNotHeld() throws {
        let (database, storage, position) = try Self.aDatabaseThatOwesNothing()
        try Self.put(2, in: database)
        let sizes = try ACommitInDoubtSettledTests.sizes.get()
        let later = try ACommitInDoubtSettledTests.laterSize.get()
        storage.asked = []
        storage.failuresOfWritesThere = [7]
        #expect(
            Self.error { try Self.putLater(in: database) }
                == .commitInDoubt(committedSizeIfItStands: later, Self.failure))
        let torn = Self.header(storage, at: position)
        try #require(torn != sizes[1] && torn != later, "seven bytes of the later size must leave neither size")
        #expect(database.heldCommittedSize == nil)

        storage.asked = []
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(storage.asked == [.headerWrite(torn, kept: nil), .headerWrite(torn, kept: nil)])
    }

    // MARK: The later calls that behave otherwise, a size being held

    private struct Stop: Error {}

    /// A transaction whose body throws: its bytes are cut after the held
    /// size has been written into the root header, as before any cut to a
    /// held size, which on a system that gave back puts the root header
    /// right. (Up to 0.8.2 nothing was held after the sync, and the cut
    /// wrote nothing: where the system had given back, it cut to the commit
    /// before.)
    @Test(arguments: [false, true])
    func aTransactionThatFailsIsCutAfterTheHeldSizeIsWritten(givingBack: Bool) throws {
        let (database, storage, position) = try Self.aDatabaseJustOpenedWhoseSyncFailed(givingBack: givingBack)
        let held = try ACommitInDoubtSettledTests.sizes.get()[1]
        #expect(throws: Stop.self) {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(5), forKey: "n")
                throw Stop()
            }
        }
        #expect(storage.asked == [.headerWrite(held, kept: nil), .cut(to: held)])
        #expect(storage.length == held)
        #expect(Self.header(storage, at: position) == held)
        #expect(try Self.number(in: database) == 2)
        #expect(database.hasUnsyncedCommit)

        // The next transaction builds on the held commit, and when it has
        // returned both are on the disk and nothing is owed.
        try Self.put(3, in: database)
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.numberOnTheDisk(storage) == 3)
    }

    /// A later commit whose root header's write wrote nothing: it was not
    /// made, the storage's error is thrown as it came, and its bytes are
    /// cut after the held size has been written. (Up to 0.8.2: the same
    /// error, and the cut wrote nothing first.)
    @Test func aLaterCommitThatWroteNothingIsCutAfterTheHeldSizeIsWritten() throws {
        let (database, storage, position) = try Self.aDatabaseJustOpenedWhoseSyncFailed()
        let (sizes, later) = (
            try ACommitInDoubtSettledTests.sizes.get(), try ACommitInDoubtSettledTests.laterSize.get()
        )
        storage.failuresOfWritesThere = [0]
        #expect(Self.error { try Self.putLater(in: database) } == Self.failure)
        #expect(
            storage.asked == [
                .headerWrite(later, kept: 0), .headerWrite(sizes[1], kept: nil), .cut(to: sizes[1]),
            ])
        #expect(Self.header(storage, at: position) == sizes[1])
        #expect(try Self.number(in: database) == 2)
        #expect(database.hasUnsyncedCommit)
    }

    /// A later commit whose root header's write left bytes that name
    /// neither size, or that cannot be read back: the engine goes by the
    /// size it holds, writes it back, cuts, and throws the storage's error
    /// as it came. (Up to 0.8.2 nothing was held after the sync, and this
    /// was a commit in doubt, with nothing cut.)
    @Test(arguments: ["torn", "given back", "not read"])
    func aLaterCommitThatCannotBeReadBackIsNotInDoubt(how: String) throws {
        let (database, storage, position) = try Self.aDatabaseJustOpenedWhoseSyncFailed(givingBack: how == "given back")
        let (sizes, later) = (
            try ACommitInDoubtSettledTests.sizes.get(), try ACommitInDoubtSettledTests.laterSize.get()
        )
        storage.failuresOfWritesThere = [how == "torn" ? 7 : 0]
        storage.readsThereFailAfterAFailedWrite = how == "not read"
        let thrown = Self.error { try Self.putLater(in: database) }
        storage.readsThereFailAfterAFailedWrite = false
        storage.failsReadsAt = nil

        #expect(thrown == Self.failure)
        #expect(
            storage.asked == [
                .headerWrite(later, kept: how == "torn" ? 7 : 0), .headerWrite(sizes[1], kept: nil),
                .cut(to: sizes[1]),
            ])
        #expect(Self.header(storage, at: position) == sizes[1])
        #expect(storage.length == sizes[1])
        #expect(try database.committedSize == sizes[1])
        #expect(try Self.number(in: database) == 2)
        #expect(try Self.numberAnOpenerReads(storage) == 2)
        #expect(database.hasUnsyncedCommit)
    }

    /// A replica's sync from its source goes on from the size held: the
    /// bytes after it are taken, and the commit they end is synced with
    /// the one held. (Up to 0.8.2, where the system had given back, the
    /// replica's committed size was the commit before's, and the same
    /// bytes were refused as out of range.)
    @Test(arguments: [false, true])
    func aReplicasSyncFromItsSourceGoesOnFromTheHeldSize(givingBack: Bool) throws {
        let (database, storage, position) = try Self.aDatabaseJustOpenedWhoseSyncFailed(givingBack: givingBack)
        let sizes = try ACommitInDoubtSettledTests.sizes.get()
        // The source: the same database with its second commit, and a third.
        var image = storage.memory
        for index in 0..<8 {
            image[Int(position) + index] = UInt8(truncatingIfNeeded: sizes[1] >> UInt64(8 * (7 - index)))
        }
        let source = try Database(opening: MemoryStorage(bytes: image), hashing: SHA256.self)
        try Self.put(3, in: source)
        let more = try source.readCommitted(from: sizes[1], to: try source.committedSize)

        #expect(try database.replicaState.committedSize == sizes[1])
        try database.applyReplicated(at: sizes[1], bytes: more)
        #expect(storage.asked == [.headerWrite(sizes[2], kept: nil)])
        #expect(try Self.number(in: database) == 3)
        #expect(!database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(try Self.numberOnTheDisk(storage) == 3)
    }

    /// A full copy ends what was held, as it ends a commit's: the database
    /// is the copied one, and owes nothing once the copy is synced.
    @Test func aFullCopyEndsWhatWasHeld() throws {
        let (database, storage, _) = try Self.aDatabaseJustOpenedWhoseSyncFailed(givingBack: true)
        let other = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try Self.put(9, in: other)
        let bytes = try other.readCommitted(from: 0, to: try other.committedSize)

        try database.applyReplicated(at: 0, bytes: bytes)
        #expect(!database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(try Self.number(in: database) == 9)
        #expect(storage.disk == bytes)
    }
}
