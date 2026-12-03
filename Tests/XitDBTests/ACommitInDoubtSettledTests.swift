import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A commit whose root header's write threw is settled where the engine
/// can read (brief 43; the first client's finding of 0.8.0).
///
/// Up to 0.8.1 every such commit was `commitInDoubt`, and the caller
/// asked the committed size. But a transaction's path read that size
/// itself a moment later, to cut what the transaction had left, and acted
/// on it. So the engine now reads the root header's eight bytes back at
/// once, for every commit in place, and says what it reads: the size it
/// wrote, and the commit stands, `commitNotSynced`; the size from before,
/// and nothing was committed, the storage's error as it came; neither, or
/// no answer, and the commit is in doubt as before. A recovery has no
/// size from before, and is settled only where its size is read.
///
/// Where the engine holds an earlier commit that is not synced, it goes
/// by that commit. In 0.8.1 it cut a later commit's bytes at once,
/// whatever the root header held, and a header that had landed then named
/// a size past the storage's end. Now a later commit whose header is read
/// back stands; otherwise the held size is written back before anything
/// is cut, and the engine never cuts below a size the root header may
/// name: a cut to a held size writes that size first.
///
/// All of it is held against a storage that plays a system: what it
/// reads is the system's memory, and nothing here shows what a disk has
/// after a write that failed.
@Suite struct ACommitInDoubtSettledTests {
    static let failure = SystemLikeStorage.failure
    typealias Asked = SystemLikeStorage.Asked

    /// What a root header's write that throws has done.
    enum Outcome: String, CaseIterable, CustomTestStringConvertible {
        /// It wrote all eight bytes.
        case wroteAll
        /// It wrote none.
        case wroteNothing
        /// It wrote seven of them.
        case wroteSome
        /// It wrote none, and the storage's reads there fail from then on.
        case cannotBeReadBack

        var testDescription: String { rawValue }
    }

    /// Makes the next write at the watched offset fail as an outcome says.
    private static func arrange(_ outcome: Outcome, _ storage: SystemLikeStorage, at position: UInt64) {
        storage.watchedOffset = position
        storage.asked = []
        switch outcome {
        case .wroteAll: storage.failuresOfWritesThere = [8]
        case .wroteNothing: storage.failuresOfWritesThere = [0]
        case .wroteSome: storage.failuresOfWritesThere = [7]
        case .cannotBeReadBack:
            storage.failuresOfWritesThere = [0]
            storage.readsThereFailAfterAFailedWrite = true
        }
    }

    /// The storage reads again.
    private static func readsAgain(_ storage: SystemLikeStorage) {
        storage.readsThereFailAfterAFailedWrite = false
        storage.failsReadsAt = nil
    }

    private static func put(_ number: UInt64, in database: Database) throws {
        try database.withTransaction { root in try HashMap(root).put(number, forKey: "n") }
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

    /// The committed sizes of a database after 1, 2 and 3 were put under
    /// "n", each in a transaction of its own: what the databases of these
    /// tests have, whose operations are the same.
    static let sizes = Result { () throws -> [UInt64] in
        let database = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        var sizes: [UInt64] = []
        for number in UInt64(1)...3 {
            try put(number, in: database)
            sizes.append(try database.committedSize)
        }
        return sizes
    }

    /// The later transaction of the tests that hold a commit: 3 under "n"
    /// and a text long enough that the committed size after it differs
    /// from the one before above its last byte, so that seven bytes of it
    /// leave a root header that names neither.
    private static func putLater(in database: Database) throws {
        try database.withTransaction { root in
            let map = try HashMap(root)
            try map.put(UInt64(3), forKey: "n")
            try map.put(String(repeating: "x", count: 300), forKey: "m")
        }
    }

    /// The committed size after that later transaction, on a database
    /// that had 1 and then 2 put under "n".
    static let laterSize = Result { () throws -> UInt64 in
        let database = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try put(1, in: database)
        try put(2, in: database)
        try putLater(in: database)
        return try database.committedSize
    }

    // MARK: Each outcome, for each of the four calls

    /// A transaction. The size written is read back: the commit stands,
    /// the database holds it, and its sync puts it on the disk. The size
    /// from before: the storage's error as it came, the transaction's
    /// bytes cut, and the transaction made again commits. Neither, or no
    /// answer: in doubt, with nothing written back and nothing cut.
    @Test(arguments: Outcome.allCases)
    func aTransaction(outcome: Outcome) throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try Self.put(1, in: database)
        let position = database.header.fileSizePosition
        let (before, after) = (try Self.sizes.get()[0], try Self.sizes.get()[1])
        try #require(try database.committedSize == before)

        Self.arrange(outcome, storage, at: position)
        let thrown = Self.error { try Self.put(2, in: database) }
        #expect(database.hasUnsyncedCommit)
        switch outcome {
        case .wroteAll:
            #expect(thrown == .commitNotSynced(Self.failure))
            #expect(thrown?.kind == .commit)
            #expect(storage.asked == [.headerWrite(after, kept: 8)])
            #expect(try database.committedSize == after)
            #expect(try Self.number(in: database) == 2)
            #expect(storage.length == after)
            // It is in the system's memory and not on the disk, until the
            // database's sync.
            #expect(try Self.numberAnOpenerReads(storage) == 2)
            #expect(try Self.numberOnTheDisk(storage) == 1)
            try database.sync()
            #expect(try Self.numberOnTheDisk(storage) == 2)
        case .wroteNothing:
            #expect(thrown == Self.failure)
            #expect(thrown?.kind == .storage)
            #expect(storage.asked == [.headerWrite(after, kept: 0), .cut(to: before)])
            #expect(try database.committedSize == before)
            #expect(try Self.number(in: database) == 1)
            #expect(storage.length == before)
            try Self.put(2, in: database)
            #expect(!database.hasUnsyncedCommit)
            #expect(try Self.numberOnTheDisk(storage) == 2)
        case .wroteSome:
            let torn = Self.header(storage, at: position)
            try #require(torn != before && torn != after, "seven bytes of the new size must leave neither size")
            #expect(thrown == .commitInDoubt(committedSizeIfItStands: after, Self.failure))
            #expect(storage.asked == [.headerWrite(after, kept: 7)])
            #expect(storage.length == after)
            // The header is torn, as it was left, and is one to recover.
            #expect(Self.header(storage, at: position) == torn)
            #expect(throws: XitDBError.self) { try database.committedSize }
            let recovered = try Database.recover(storage, hashing: SHA256.self)
            #expect(try Self.number(in: recovered) == 2)
        case .cannotBeReadBack:
            #expect(thrown == .commitInDoubt(committedSizeIfItStands: after, Self.failure))
            #expect(storage.asked == [.headerWrite(after, kept: 0)])
            #expect(storage.length == after)
            // The caller settles it once the storage reads again.
            Self.readsAgain(storage)
            #expect(try database.committedSize == before)
            try Self.put(2, in: database)
            #expect(try Self.number(in: database) == 2)
        }
    }

    /// A creation, which hands out no database: the error is all its
    /// caller has. The size read back: created, and to be opened. The
    /// empty root header read back: not created, the storage's error as
    /// it came, and creating again builds over what is there; a write cut
    /// short leaves that too, since a new database's size has only its
    /// last byte other than zero. No answer: in doubt.
    @Test(arguments: Outcome.allCases)
    func aCreation(outcome: Outcome) throws {
        let twin = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        let (position, size) = (twin.header.fileSizePosition, try twin.committedSize)
        let storage = SystemLikeStorage()
        Self.arrange(outcome, storage, at: position)
        let thrown = Self.error { _ = try Database(creating: storage, hashing: SHA256.self) }
        Self.readsAgain(storage)
        switch outcome {
        case .wroteAll:
            #expect(thrown == .commitNotSynced(Self.failure))
            #expect(storage.asked == [.headerWrite(size, kept: 8)])
            #expect(try Database(opening: storage, hashing: SHA256.self).committedSize == size)
        case .wroteNothing, .wroteSome:
            #expect(thrown == Self.failure)
            #expect(Self.header(storage, at: position) == 0)
            #expect(try Database(creating: storage, hashing: SHA256.self).committedSize == size)
        case .cannotBeReadBack:
            #expect(thrown == .commitInDoubt(committedSizeIfItStands: size, Self.failure))
            #expect(try Database(creating: storage, hashing: SHA256.self).committedSize == size)
        }
    }

    /// A sync onto a replica, in place, at its committed size. As a
    /// transaction: stands, not committed, or in doubt. Where nothing was
    /// committed, what the sync wrote stays past the committed size, and
    /// the sync made again discards it and commits.
    @Test(arguments: Outcome.allCases)
    func aSyncOntoAReplica(outcome: Outcome) throws {
        let source = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try Self.put(1, in: source)
        let first = try source.readCommitted(from: 0, to: try source.committedSize)
        try Self.put(2, in: source)
        let (before, after) = (UInt64(first.count), try source.committedSize)
        let tail = try source.readCommitted(from: before, to: after)

        let storage = SystemLikeStorage()
        let replica = try Database(creating: storage, hashing: SHA256.self)
        try replica.applyReplicated(at: 0, bytes: first)
        let position = replica.header.fileSizePosition

        Self.arrange(outcome, storage, at: position)
        let thrown = Self.error { try replica.applyReplicated(at: before, bytes: tail) }
        #expect(replica.hasUnsyncedCommit)
        switch outcome {
        case .wroteAll:
            #expect(thrown == .commitNotSynced(Self.failure))
            #expect(try replica.committedSize == after)
            #expect(try Self.number(in: replica) == 2)
            try replica.sync()
            #expect(try Self.numberOnTheDisk(storage) == 2)
        case .wroteNothing:
            #expect(thrown == Self.failure)
            #expect(storage.asked == [.headerWrite(after, kept: 0)])
            #expect(try replica.committedSize == before)
            #expect(try Self.number(in: replica) == 1)
            #expect(storage.length == after)
            try replica.applyReplicated(at: before, bytes: tail)
            #expect(try Self.numberOnTheDisk(storage) == 2)
        case .wroteSome:
            let torn = Self.header(storage, at: position)
            try #require(torn != before && torn != after, "seven bytes of the new size must leave neither size")
            #expect(thrown == .commitInDoubt(committedSizeIfItStands: after, Self.failure))
            #expect(storage.asked == [.headerWrite(after, kept: 7)])
        case .cannotBeReadBack:
            #expect(thrown == .commitInDoubt(committedSizeIfItStands: after, Self.failure))
            Self.readsAgain(storage)
            #expect(try replica.committedSize == before)
        }
    }

    /// A full copy onto a replica in place, whose root header is empty
    /// until its last write: the size read back, and the copy stands; the
    /// empty root header read back, and the storage holds a copy that did
    /// not finish, with the storage's error as it came.
    @Test(arguments: [Outcome.wroteAll, .wroteNothing, .cannotBeReadBack])
    func aFullCopyInPlace(outcome: Outcome) throws {
        let source = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try Self.put(9, in: source)
        let size = try source.committedSize
        let bytes = try source.readCommitted(from: 0, to: size)

        let storage = SystemLikeStorage()
        let replica = try Database(creating: storage, hashing: SHA256.self)
        try Self.put(1, in: replica)
        // The copy writes the empty root header at this offset first, in
        // version 2 of the format, and then the size.
        let position = replica.header.fileSizePosition
        Self.arrange(outcome, storage, at: position)
        storage.passingWritesThereFirst = replica.header.fileSizePosition == RootHeader.position ? 1 : 0
        let thrown = Self.error { try replica.applyReplicated(at: 0, bytes: bytes) }
        Self.readsAgain(storage)
        switch outcome {
        case .wroteAll:
            #expect(thrown == .commitNotSynced(Self.failure))
            #expect(try replica.committedSize == size)
            #expect(try Self.number(in: replica) == 9)
        case .wroteNothing:
            #expect(thrown == Self.failure)
            #expect(try replica.replicaState == ReplicaState(committedSize: 0, checksum: 0))
            try replica.applyReplicated(at: 0, bytes: bytes)
            #expect(try Self.number(in: replica) == 9)
        case .wroteSome, .cannotBeReadBack:
            #expect(thrown == .commitInDoubt(committedSizeIfItStands: size, Self.failure))
            #expect(try replica.replicaState == ReplicaState(committedSize: 0, checksum: 0))
        }
    }

    /// A recovery, which writes the root header of a file whose own
    /// cannot be trusted. There is no size from before to tell "not
    /// recovered" by: the size read back is recovered and to be opened;
    /// anything else, or no answer, is in doubt, and a recovery made again
    /// recovers.
    @Test(arguments: Outcome.allCases)
    func aRecovery(outcome: Outcome) throws {
        let memory = MemoryStorage()
        let made = try Database(creating: memory, hashing: SHA256.self)
        try Self.put(1, in: made)
        let (position, size) = (made.header.fileSizePosition, try made.committedSize)
        // A root header that names no commit: a size past every end.
        var bytes = memory.bytes
        for index in 0..<8 {
            bytes[Int(position) + index] = 0xFF
        }
        let storage = SystemLikeStorage(bytes: bytes)
        #expect(throws: XitDBError.untrustedRootHeader(lastVerified: size)) {
            _ = try Database(opening: storage, hashing: SHA256.self)
        }

        Self.arrange(outcome, storage, at: position)
        let thrown = Self.error { _ = try Database.recover(storage, hashing: SHA256.self) }
        Self.readsAgain(storage)
        switch outcome {
        case .wroteAll:
            #expect(thrown == .commitNotSynced(Self.failure))
            #expect(try Self.number(in: try Database(opening: storage, hashing: SHA256.self)) == 1)
        case .wroteNothing, .wroteSome, .cannotBeReadBack:
            #expect(thrown == .commitInDoubt(committedSizeIfItStands: size, Self.failure))
            #expect(Self.header(storage, at: position) != size)
            #expect(throws: XitDBError.untrustedRootHeader(lastVerified: size)) {
                _ = try Database(opening: storage, hashing: SHA256.self)
            }
            #expect(try Self.number(in: try Database.recover(storage, hashing: SHA256.self)) == 1)
        }
    }

    // MARK: A later commit while an earlier one is held

    /// A database with 1 under "n" on the disk and then 2 committed and
    /// not synced, which it holds; the storage watches the root header.
    /// Where the system gives back, its memory has the root header from
    /// before the commit that is held.
    private static func databaseHoldingACommit(
        givingBack: Bool = false
    ) throws -> (database: Database, storage: SystemLikeStorage, position: UInt64) {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try put(1, in: database)
        storage.throwsAwayWhatAFailedSyncCouldNotWrite = givingBack
        storage.failsTheSyncAfterARootHeader = true
        #expect(error { try put(2, in: database) } == .commitNotSynced(failure))
        storage.failsTheSyncAfterARootHeader = false
        let position = database.header.fileSizePosition
        let sizes = try Self.sizes.get()
        try #require(try database.committedSize == sizes[1])
        #expect(header(storage, at: position) == (givingBack ? sizes[0] : sizes[1]))
        storage.watchedOffset = position
        storage.asked = []
        return (database, storage, position)
    }

    /// The later commit's root header is read back: it stands, and the
    /// database holds it in the earlier one's place. Nothing is cut and
    /// nothing written back. (0.8.1 went by the earlier commit and cut
    /// this one, with its root header in the storage.)
    @Test func aLaterCommitWhoseRootHeaderLandedIsKept() throws {
        let (database, storage, position) = try Self.databaseHoldingACommit()
        let later = try Self.laterSize.get()
        storage.failuresOfWritesThere = [8]
        #expect(Self.error { try Self.putLater(in: database) } == .commitNotSynced(Self.failure))
        #expect(storage.asked == [.headerWrite(later, kept: 8)])
        #expect(try database.committedSize == later)
        #expect(try Self.number(in: database) == 3)
        #expect(storage.length == later)
        #expect(Self.header(storage, at: position) == later)
        try database.sync()
        #expect(try Self.numberOnTheDisk(storage) == 3)
    }

    /// The later commit's write wrote nothing, and the storage reads the
    /// held size: it was not made, and the storage's error is thrown as
    /// it came. Its bytes are cut, after the held size has been written
    /// into the root header, as before any cut to a held size.
    @Test func aLaterCommitThatWroteNothingIsNotMadeAndIsCut() throws {
        let (database, storage, position) = try Self.databaseHoldingACommit()
        let (sizes, later) = (try Self.sizes.get(), try Self.laterSize.get())
        storage.failuresOfWritesThere = [0]
        #expect(Self.error { try Self.putLater(in: database) } == Self.failure)
        #expect(
            storage.asked == [
                .headerWrite(later, kept: 0), .headerWrite(sizes[1], kept: nil), .cut(to: sizes[1]),
            ])
        #expect(try database.committedSize == sizes[1])
        #expect(try Self.number(in: database) == 2)
        #expect(storage.length == sizes[1])
        #expect(Self.header(storage, at: position) == sizes[1])
        #expect(database.hasUnsyncedCommit)
    }

    /// The storage reads neither size, or cannot be read: the held size
    /// is written back before anything is cut. That write passes, so the
    /// later commit was not made: the storage's error as it came, its
    /// bytes cut, and the storage's root header naming what it holds, for
    /// any opener. The three ways it comes to that: a write torn in the
    /// middle; a system that had given back the root header from before
    /// the held commit; and a read back that fails.
    @Test(arguments: ["torn", "given back", "not read"])
    func theHeldSizeIsWrittenBackBeforeAnythingIsCut(how: String) throws {
        let (database, storage, position) = try Self.databaseHoldingACommit(givingBack: how == "given back")
        let (sizes, later) = (try Self.sizes.get(), try Self.laterSize.get())
        // What the storage reads when the later commit's write has failed:
        // neither the held size nor the later one, or nothing.
        let read = [
            "torn": (later & ~0xFF) | (sizes[1] & 0xFF), "given back": sizes[0], "not read": sizes[1],
        ][how]
        try #require(read != later && (how == "not read" || read != sizes[1]))
        storage.failuresOfWritesThere = [how == "torn" ? 7 : 0]
        storage.readsThereFailAfterAFailedWrite = how == "not read"
        var readBack: UInt64?
        let thrown = Self.error {
            do {
                try Self.putLater(in: database)
            } catch {
                readBack = Self.header(storage, at: position)
                throw error
            }
        }
        Self.readsAgain(storage)

        #expect(thrown == Self.failure)
        #expect(
            storage.asked == [
                .headerWrite(later, kept: how == "torn" ? 7 : 0), .headerWrite(sizes[1], kept: nil),
                .cut(to: sizes[1]),
            ])
        // By the time the call has thrown, the held size is back.
        #expect(readBack == sizes[1])
        #expect(Self.header(storage, at: position) == sizes[1])
        #expect(storage.length == sizes[1])
        #expect(try database.committedSize == sizes[1])
        #expect(try Self.number(in: database) == 2)
        #expect(try Self.numberAnOpenerReads(storage) == 2)
        #expect(database.hasUnsyncedCommit)
        // The held commit is synced by the database's sync, as before.
        try database.sync()
        #expect(try Self.numberOnTheDisk(storage) == 2)
        try Self.put(3, in: database)
        #expect(try Self.numberOnTheDisk(storage) == 3)
    }

    /// The write back fails too. The later commit is in doubt for whoever
    /// else reads the storage, and for this database it was not made: it
    /// goes by the commit it holds. Nothing is cut while the root header
    /// cannot be written, by the failed call or by a transaction that
    /// tries to begin, which is refused with the storage's error. Once
    /// the root header takes a write, the next transaction writes the
    /// held size first, cuts, and commits on the held commit.
    @Test func whereTheWriteBackFailsNothingIsCutUntilTheRootHeaderIsWritten() throws {
        let (database, storage, position) = try Self.databaseHoldingACommit()
        let (sizes, later) = (try Self.sizes.get(), try Self.laterSize.get())
        // The later commit's write, torn; the write back; the write the
        // call's own cut makes first; and the one a begin makes.
        storage.failuresOfWritesThere = [7, 0, 0, 0]
        let thrown = Self.error { try Self.putLater(in: database) }
        let torn = Self.header(storage, at: position)
        try #require(torn != sizes[1] && torn != later, "seven bytes of the later size must leave neither size")
        #expect(thrown == .commitInDoubt(committedSizeIfItStands: later, Self.failure))
        #expect(
            storage.asked == [
                .headerWrite(later, kept: 7), .headerWrite(sizes[1], kept: 0), .headerWrite(sizes[1], kept: 0),
            ])
        #expect(storage.length == later)
        #expect(try database.committedSize == sizes[1])
        #expect(try Self.number(in: database) == 2)

        // A transaction cannot begin: its cut would be below what the root
        // header may name, and the root header cannot be written.
        storage.asked = []
        #expect(Self.error { try Self.put(4, in: database) } == Self.failure)
        #expect(storage.asked == [.headerWrite(sizes[1], kept: 0)])
        #expect(storage.length == later)
        #expect(try Self.number(in: database) == 2)

        // The root header takes a write again.
        storage.asked = []
        try Self.put(3, in: database)
        #expect(Array(storage.asked.prefix(2)) == [.headerWrite(sizes[1], kept: nil), .cut(to: sizes[1])])
        #expect(storage.asked.last == .headerWrite(sizes[2], kept: nil))
        #expect(try Self.number(in: database) == 3)
        #expect(try Self.numberOnTheDisk(storage) == 3)
    }

    // MARK: The cut's rule

    private struct Stop: Error {}

    /// A transaction whose body throws after it has written.
    private static func aTransactionThatFails(in database: Database) {
        #expect(throws: Stop.self) {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(5), forKey: "n")
                throw Stop()
            }
        }
    }

    /// The engine never cuts the storage below a size the root header may
    /// name. A cut to a size it holds writes that size into the root
    /// header first: here after a transaction that failed, on a system
    /// that kept the held commit's root header and on one that had given
    /// back the one before it, which the write puts right.
    @Test(arguments: [false, true])
    func aCutToAHeldSizeWritesItIntoTheRootHeaderFirst(givingBack: Bool) throws {
        let (database, storage, position) = try Self.databaseHoldingACommit(givingBack: givingBack)
        let held = try Self.sizes.get()[1]
        Self.aTransactionThatFails(in: database)
        #expect(storage.asked == [.headerWrite(held, kept: nil), .cut(to: held)])
        #expect(storage.length == held)
        #expect(Self.header(storage, at: position) == held)
        #expect(try Self.number(in: database) == 2)

        // Where there is nothing to cut, nothing is written: the next
        // transaction writes its own root header and no other.
        storage.asked = []
        try Self.put(3, in: database)
        #expect(storage.asked == [.headerWrite(try Self.sizes.get()[2], kept: nil)])
    }

    /// And it cuts only if that write passes: where it fails, what the
    /// transaction left stays, the database is as it was, and the next
    /// transaction writes the held size and cuts before it begins.
    @Test func aCutWhoseWriteOfTheHeldSizeFailsCutsNothing() throws {
        let (database, storage, _) = try Self.databaseHoldingACommit()
        let held = try Self.sizes.get()[1]
        storage.failuresOfWritesThere = [0]
        Self.aTransactionThatFails(in: database)
        #expect(storage.asked == [.headerWrite(held, kept: 0)])
        #expect(storage.length > held)
        #expect(try Self.number(in: database) == 2)

        storage.asked = []
        try Self.put(3, in: database)
        #expect(Array(storage.asked.prefix(2)) == [.headerWrite(held, kept: nil), .cut(to: held)])
        #expect(try Self.number(in: database) == 3)
    }

    /// Nothing is held, and the read back fails once: the commit is in
    /// doubt, and nothing is cut where the failed write is settled. But
    /// the failed transaction reads the root header anew as it ends, to
    /// cut what it left, and the storage reads again by then and has the
    /// size from before: so the later commit's bytes are cut, while the
    /// error thrown stays `commitInDoubt`. It agrees with the rule, since
    /// the root header names the earlier size, and with what the error
    /// asks of its catcher: `committedSize` says "not committed". (Where
    /// the storage still reads neither size, as after a torn write, that
    /// cut finds no committed size to go to and cuts nothing:
    /// `ASyncThatFailedIsOwedTests.theLaterCallsAreAsWhereNothingIsHeld`.)
    @Test func whereTheReadBackFailedOnceTheTransactionsEndCutsByWhatTheStorageThenReads() throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try Self.put(1, in: database)
        try Self.put(2, in: database)
        let (sizes, later) = (try Self.sizes.get(), try Self.laterSize.get())
        storage.watchedOffset = database.header.fileSizePosition
        storage.asked = []
        storage.failuresOfWritesThere = [0]
        storage.readsThereThatFailAfterAFailedWrite = 1

        #expect(
            Self.error { try Self.putLater(in: database) }
                == .commitInDoubt(committedSizeIfItStands: later, Self.failure))
        #expect(storage.asked == [.headerWrite(later, kept: 0), .cut(to: sizes[1])])
        #expect(storage.length == sizes[1])
        #expect(try database.committedSize == sizes[1])
        #expect(try Self.number(in: database) == 2)
        #expect(database.hasUnsyncedCommit)

        // and the transaction made again commits
        try Self.putLater(in: database)
        #expect(try database.committedSize == later)
        #expect(try Self.number(in: database) == 3)
    }

    /// Where nothing is held, the size a cut goes to was read from the
    /// storage a moment before, and nothing is written.
    @Test func whereNothingIsHeldACutWritesNothing() throws {
        let storage = SystemLikeStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try Self.put(1, in: database)
        let before = try database.committedSize
        storage.watchedOffset = database.header.fileSizePosition
        storage.asked = []
        Self.aTransactionThatFails(in: database)
        #expect(storage.asked == [.cut(to: before)])
        #expect(storage.length == before)
    }
}
