import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A sync of the database's own that failed once the root header was given
/// to the storage again (brief 45, a client's finding on 0.8.2).
///
/// `Database.sync()` writes the root header again and then asks the
/// storage for its sync. Up to 0.8.2 a call that failed changed nothing for
/// the database: one that owed nothing, as a database just opened owes
/// nothing it knows of, said `false` with `hasUnsyncedCommit` before the
/// call and after it, with a root header written and not known to be on
/// the disk.
///
/// Now a sync is owed from the write being tried, and `hasUnsyncedCommit`
/// says so until a sync passes. That is all that changes. The engine does
/// NOT hold the size it wrote, as it holds a commit's whose last sync
/// failed, and the first form of this change did. It holds a commit's size
/// because it knows of the bytes under it that they went to the disk in a
/// sync that passed before the root header named them. Of a root header it
/// only wrote again it knows no such thing: the file may be one whose
/// writer made no sync, and then the sync that failed was the first to
/// cover those bytes, and the system may give them back with the root
/// header. A size held there names bytes that are gone, and the next sync
/// would write it over a root header that was sound. So the database goes
/// on reading what the storage reads, and writes that back.
///
/// What is held here, against the storage that plays a system
/// (`SystemLikeStorage`): the flag after each way the call can fail; that
/// nothing is held and the later calls are as they were; the file whose
/// bytes were never synced, which shows why; and what a later sync that
/// passes does not show of such a file, where a full copy does.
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

    /// What is under "n" in a database opened over some bytes.
    private static func number(in bytes: [UInt8]) throws -> UInt64? {
        let database = try ReadOnlyDatabase(opening: MemoryStorage(bytes: bytes), hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// What is under "n" for another opener of the storage: in a database
    /// opened over what the storage reads now.
    private static func numberAnOpenerReads(_ storage: SystemLikeStorage) throws -> UInt64? {
        try number(in: storage.memory)
    }

    /// What is under "n" after a crash: in a database opened over the
    /// bytes the disk has.
    private static func numberOnTheDisk(_ storage: SystemLikeStorage) throws -> UInt64? {
        try number(in: storage.disk)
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
    /// then failed, on a file whose last commit's bytes are on the disk and
    /// whose last root header is not.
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

    // MARK: The flag

    /// The write passed and the storage's sync failed, on a database whose
    /// commits were all synced: a sync is owed from then, and nothing is
    /// held. The call throws the storage's error, of the storage's kind,
    /// and so does a second that fails: this database cannot say of a
    /// commit that it stands and is not synced. Each wrote the root header.
    /// Once a sync has passed nothing is owed. (Up to 0.8.2 the flag stayed
    /// `false` throughout.)
    @Test func aSyncThatFailedAfterItsWriteIsOwedAndNothingIsHeld() throws {
        let (database, storage, _) = try Self.aDatabaseThatOwesNothing()
        let size = try database.committedSize

        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(Self.failure.kind == .storage)
        #expect(database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(Self.error { try database.sync() } == Self.failure)
        #expect(storage.asked == [.headerWrite(size, kept: nil), .headerWrite(size, kept: nil)])
        #expect(database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 1)
        #expect(try database.committedSize == size)

        storage.failsTheSyncAfterARootHeader = false
        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(storage.disk == storage.memory)
    }

    /// The call's own write of the root header fails: the write was tried,
    /// so a sync is owed (up to 0.8.2 the flag stayed as it was, `false`
    /// here). A read of the root header that fails comes before any write:
    /// nothing was tried, and nothing is owed.
    @Test func whereItsOwnWriteFailsASyncIsOwed() throws {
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

    /// A storage that ends inside the root header: the eight bytes cannot
    /// be read whole, the call throws `endOfStream` before any write, and
    /// nothing is owed, as where the read itself fails.
    @Test func whereTheStorageEndsInsideTheRootHeaderNothingIsOwed() throws {
        let (database, storage, position) = try Self.aDatabaseThatOwesNothing()
        try storage.truncate(to: position + 4)
        storage.asked = []

        #expect(Self.error { try database.sync() } == .endOfStream)
        #expect(storage.asked.isEmpty)
        #expect(!database.hasUnsyncedCommit)
    }

    /// Where a commit was held when the call was made, nothing is new: the
    /// error is `commitNotSynced`, the commit stays held and the sync owed.
    /// A second call that fails throws in the same form, also where it
    /// fails at another step: here the first in the storage's sync and the
    /// second in the write of the root header.
    @Test func whereACommitWasHeldItStaysHeld() throws {
        let (database, storage, _) = try Self.aDatabaseThatOwesNothing()
        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try Self.put(2, in: database) } == .commitNotSynced(Self.failure))
        let held = try #require(database.heldCommittedSize)
        #expect(Self.error { try database.sync() } == .commitNotSynced(Self.failure))
        #expect(database.heldCommittedSize == held)
        #expect(database.hasUnsyncedCommit)
        storage.failsTheSyncAfterARootHeader = false
        storage.asked = []
        storage.failuresOfWritesThere = [0]
        #expect(Self.error { try database.sync() } == .commitNotSynced(Self.failure))
        #expect(storage.asked == [.headerWrite(held, kept: 0)])
        #expect(database.heldCommittedSize == held)
        #expect(database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 2)
        try database.sync()
        #expect(database.heldCommittedSize == nil)
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.numberOnTheDisk(storage) == 2)
    }

    // MARK: Nothing is held, and the database reads what the storage reads

    /// A database just opened on a file whose last root header was not
    /// synced, its own sync failed: a sync is owed, nothing is held, and
    /// the database reads what the storage reads, as before the call. Where
    /// the system kept the root header, that is the commit it read, and
    /// the next sync that passes puts it on the disk. Where the system gave
    /// back the root header from before, it is the commit before, for this
    /// database as for any opener, and the next sync writes that root
    /// header: the later commit, which no process was ever told is on the
    /// disk, is not this database's to keep.
    @Test(arguments: [false, true])
    func aDatabaseJustOpenedGoesOnReadingWhatTheStorageReads(givingBack: Bool) throws {
        let (database, storage, position) = try Self.aDatabaseJustOpenedWhoseSyncFailed(givingBack: givingBack)
        let sizes = try ACommitInDoubtSettledTests.sizes.get()
        let read = givingBack ? sizes[0] : sizes[1]
        let number: UInt64 = givingBack ? 1 : 2

        #expect(database.hasUnsyncedCommit)
        #expect(database.heldCommittedSize == nil)
        #expect(try database.committedSize == read)
        #expect(try Self.number(in: database) == number)
        #expect(try Self.numberAnOpenerReads(storage) == number)
        #expect(try Self.numberOnTheDisk(storage) == 1)

        try database.sync()
        #expect(storage.asked == [.headerWrite(read, kept: nil)])
        #expect(!database.hasUnsyncedCommit)
        #expect(Self.header(storage, at: position) == read)
        #expect(try Self.number(in: database) == number)
        #expect(try Self.numberOnTheDisk(storage) == number)
    }

    private struct Stop: Error {}

    /// The later calls are as on a database that holds nothing. A
    /// transaction that fails is cut with nothing written first; a later
    /// commit whose root header's write tears is in doubt, and nothing of
    /// it is cut.
    @Test func theLaterCallsAreAsWhereNothingIsHeld() throws {
        let (database, storage, position) = try Self.aDatabaseJustOpenedWhoseSyncFailed()
        let (sizes, later) = (
            try ACommitInDoubtSettledTests.sizes.get(), try ACommitInDoubtSettledTests.laterSize.get()
        )
        #expect(throws: Stop.self) {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(5), forKey: "n")
                throw Stop()
            }
        }
        #expect(storage.asked == [.cut(to: sizes[1])])
        #expect(try Self.number(in: database) == 2)

        storage.asked = []
        storage.failuresOfWritesThere = [7]
        #expect(
            Self.error { try Self.putLater(in: database) }
                == .commitInDoubt(committedSizeIfItStands: later, Self.failure))
        #expect(storage.asked == [.headerWrite(later, kept: 7)])
        let torn = Self.header(storage, at: position)
        try #require(torn != sizes[1] && torn != later, "seven bytes of the later size must leave neither size")
        #expect(storage.length == later)
        #expect(database.hasUnsyncedCommit)
    }

    // MARK: Why nothing is held: a file whose bytes were never synced

    /// A database just opened on a file whose last commit was written with
    /// no sync at all: the disk has the commit before, whole, and nothing
    /// of the last one, neither its bytes nor its root header.
    private static func aDatabaseOpenedOnAFileNeverSynced() throws -> (Database, SystemLikeStorage, position: UInt64) {
        let storage = SystemLikeStorage()
        do {
            let writer = try Database(creating: storage, hashing: SHA256.self)
            try put(1, in: writer)
            // The writer goes on with no sync, as at no durability, and ends.
            storage.makesNoSync = true
            try put(2, in: writer)
            storage.makesNoSync = false
        }
        #expect(try numberOnTheDisk(storage) == 1)
        let database = try Database(opening: storage, hashing: SHA256.self)
        #expect(try number(in: database) == 2)
        #expect(!database.hasUnsyncedCommit)
        return (database, storage, database.header.fileSizePosition)
    }

    /// The sync that fails is the first to cover the last commit's bytes.
    /// The system takes them for written, and later gives back what it
    /// could not write: the root header from before, and under the last
    /// commit's size nothing. The database, which holds nothing, reads the
    /// commit before, which is sound; its next sync writes that root
    /// header, the disk has a database, and the next transaction builds on
    /// it.
    ///
    /// With the size held, as this change first had it, the same steps left
    /// a database that threw on every read, and whose next sync wrote the
    /// root header of the commit whose bytes were gone, and passed: the
    /// disk then had a file that no opener could read without a recovery.
    @Test func aCommitWhoseBytesWereNeverSyncedIsNotKeptWhenTheSystemGivesItBack() throws {
        let (database, storage, position) = try Self.aDatabaseOpenedOnAFileNeverSynced()
        let sizes = try ACommitInDoubtSettledTests.sizes.get()

        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try database.sync() } == Self.failure)
        storage.failsTheSyncAfterARootHeader = false
        #expect(database.hasUnsyncedCommit)
        // The system still has the bytes in memory, and the database reads them.
        #expect(try Self.number(in: database) == 2)

        storage.givesBackWhatAFailedSyncLost()
        #expect(Self.header(storage, at: position) == sizes[0])
        #expect(storage.memory[Int(sizes[0])...].allSatisfy { $0 == 0 })

        #expect(try Self.number(in: database) == 1)
        #expect(try database.committedSize == sizes[0])
        #expect(try Self.numberAnOpenerReads(storage) == 1)

        storage.watchedOffset = position
        storage.asked = []
        try database.sync()
        #expect(storage.asked == [.headerWrite(sizes[0], kept: nil)])
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.numberOnTheDisk(storage) == 1)

        try Self.put(3, in: database)
        #expect(try Self.numberOnTheDisk(storage) == 3)
        #expect(storage.disk == storage.memory)
    }

    /// What a later sync that passes does not show, on such a file. The
    /// system took the last commit's bytes for written when the first sync
    /// failed, and keeps them in memory. The database's sync, made again,
    /// writes the root header's eight bytes and passes: the disk then has
    /// that root header and not the bytes under it, though the database
    /// owes nothing it knows of and reads the commit. The library writes
    /// again only what it wrote itself. A full copy into another storage
    /// writes every byte again and syncs it: that one is on the disk.
    ///
    /// This is so in 0.8.2 as well, and is no change of this brief: the
    /// test holds what the pages say of it.
    @Test func afterASyncFailedOnAFileNeverSyncedALaterPassDoesNotShowItOnTheDisk() throws {
        let (database, storage, _) = try Self.aDatabaseOpenedOnAFileNeverSynced()

        storage.failsTheSyncAfterARootHeader = true
        #expect(Self.error { try database.sync() } == Self.failure)
        storage.failsTheSyncAfterARootHeader = false

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(in: database) == 2)
        // The disk: the last commit's root header, over bytes that never came.
        #expect(storage.disk != storage.memory)
        #expect(throws: XitDBError.self) { try Self.numberOnTheDisk(storage) }

        // A full copy into another storage: every byte written again, and synced.
        let copy = SystemLikeStorage()
        let target = try Database(creating: copy, hashing: SHA256.self)
        try target.applyReplicated(at: 0, bytes: try database.readCommitted(from: 0, to: try database.committedSize))
        #expect(try Self.numberOnTheDisk(copy) == 2)
        #expect(copy.disk == copy.memory)
    }
}
