import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// What a call that commits says when it fails (brief 40, point 4; the
/// first client's finding 5 of 0.7.0; the user's ruling of 2026-12-02,
/// option A): a failed transaction did not say whether its commit took
/// effect, and a service found out by reading the committed size before
/// and after.
///
/// The engine knows which of three it is when it throws, and the error now
/// says it. A failure before the root header's write is asked of the
/// storage is the error as it came: nothing was committed, and the database
/// is as it was. The failure of the sync after it is
/// ``XitDBError/commitNotSynced(_:)``: the commit stands. Both errors of a
/// commit's end are of the kind ``XitDBError/Kind/commit``.
///
/// The failure of the root header's own write was
/// ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` whatever the
/// storage then held, and the caller asked. Since brief 43 the engine
/// reads the eight bytes back at once and says what it reads: the size
/// written, and the commit stands, ``XitDBError/commitNotSynced(_:)``; the
/// size from before, and nothing was committed, the storage's error as it
/// came; neither, or no answer, and the commit is in doubt as before.
@Suite struct CommitOutcomeTests {
    typealias Fault = FaultInjectingStorage.Fault
    static let failure = FaultInjectingStorage.failure

    /// A database over a faulty memory storage, with a map at its root
    /// that holds 1 under "n".
    private static func database() throws -> (database: Database, storage: FaultInjectingStorage) {
        let storage = FaultInjectingStorage(MemoryStorage())
        let database = try Database(creating: storage, hashing: SHA256.self)
        try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
        return (database, storage)
    }

    /// The transaction every test here runs: 2 under "n".
    private static func transaction(_ database: Database) throws {
        try database.withTransaction { root in try HashMap(root).put(UInt64(2), forKey: "n") }
    }

    /// The number under "n", read by the database.
    private static func number(in database: Database) throws -> UInt64? {
        try HashMap(database.rootCursor.readOnly).value(forKey: "n", as: UInt64.self)
    }

    /// What the transaction costs a storage and leaves: its writes, the
    /// last of which is the root header's, its two syncs, and the
    /// committed size after it. Counted on a twin, with no fault.
    private static func measured() throws -> (writes: Int, syncs: Int, before: UInt64, after: UInt64) {
        let (database, storage) = try database()
        let before = try database.committedSize
        let (writes, syncs) = (storage.writeCount, storage.syncCount)
        try transaction(database)
        return (storage.writeCount - writes, storage.syncCount - syncs, before, try database.committedSize)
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

    /// The transaction is a handful of writes and two syncs, and the last
    /// write is the root header's eight bytes: what the other tests count
    /// from.
    @Test func theTransactionEndsWithTheRootHeadersWriteBetweenTwoSyncs() throws {
        let cost = try Self.measured()
        #expect(cost.writes > 2)
        #expect(cost.syncs == 2)
        #expect(cost.after > cost.before)
    }

    /// A failure before the root header's write is asked of the storage
    /// commits nothing, and is thrown as it came: every write of the
    /// transaction but the last, in turn, and the sync before the header.
    /// The database is as it was, and the same transaction then commits.
    @Test func aFailureBeforeTheRootHeadersWriteCommitsNothingAndIsThrownAsItCame() throws {
        let cost = try Self.measured()
        var faults: [(String, (FaultInjectingStorage) -> Fault)] = (1..<cost.writes).map { number in
            ("write \(number) of \(cost.writes)", { .failWrite($0.writeCount + number) })
        }
        faults.append(("the sync before the root header", { .failSync($0.syncCount + 1) }))
        for (what, fault) in faults {
            let (database, storage) = try Self.database()
            storage.faults = [fault(storage)]
            #expect(Self.error { try Self.transaction(database) } == Self.failure, "\(what)")
            #expect(try database.committedSize == cost.before, "\(what)")
            #expect(try storage.length == cost.before, "\(what)")
            #expect(try Self.number(in: database) == 1, "\(what)")
            storage.faults = []
            try Self.transaction(database)
            #expect(try Self.number(in: database) == 2, "\(what)")
            #expect(try database.committedSize == cost.after, "\(what)")
        }
    }

    /// Neither is a body's own error or a poisoned transaction a commit's:
    /// each is thrown as itself, and nothing is committed.
    @Test func aBodysErrorAndAPoisonedTransactionCommitNothing() throws {
        struct Refused: Error, Equatable {}
        let cost = try Self.measured()
        let (database, _) = try Self.database()
        #expect(throws: Refused()) {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(2), forKey: "n")
                throw Refused()
            }
        }
        #expect(try database.committedSize == cost.before)

        // A byte writer whose body throws after it has written, in a
        // transaction's body that goes on: the commit is refused.
        struct Cancelled: Error {}
        let poisoned = Self.error {
            try database.withTransaction { root in
                var blob = try HashMap(root).putCursor(forKey: "blob")
                do {
                    try blob.writeBytes { writer in
                        try writer.write([1, 2, 3])
                        throw Cancelled()
                    }
                } catch is Cancelled {
                }
            }
        }
        #expect(poisoned == .poisonedTransaction)
        #expect(poisoned?.kind == .program)
        #expect(try database.committedSize == cost.before)
        #expect(try Self.number(in: database) == 1)
    }

    /// The root header's write fails having written none of the eight
    /// bytes. The engine reads them back, finds the size from before, and
    /// throws the storage's error as it came: nothing was committed, the
    /// database is as it was, and the transaction then commits. A sync is
    /// owed all the same, since a write of the root header was tried, and
    /// what it costs is a call.
    @Test func aFailedWriteOfTheRootHeaderThatWroteNothingCommitsNothingAndIsThrownAsItCame() throws {
        let cost = try Self.measured()
        let (database, storage) = try Self.database()
        storage.faults = [.failWrite(storage.writeCount + cost.writes)]
        let error = Self.error { try Self.transaction(database) }
        #expect(error == Self.failure)
        #expect(error?.kind == .storage)

        // Nothing is left for the caller to settle.
        storage.faults = []
        #expect(try database.committedSize == cost.before)
        #expect(try Self.number(in: database) == 1)
        #expect(try storage.length == cost.before)
        #expect(database.hasUnsyncedCommit)
        let bytes = try readBytes(storage, at: 0, count: Int(cost.before))
        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try readBytes(storage, at: 0, count: Int(cost.before)) == bytes)
        try Self.transaction(database)
        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize == cost.after)
    }

    /// The same failure where the storage wrote all eight bytes before it
    /// threw: the engine reads the size it wrote, and the commit stands.
    /// The error says so, as after a sync that failed: no sync followed.
    /// The database holds the commit and builds the next transaction on
    /// it, and a cursor made in the transaction reads, as one of a
    /// transaction that committed does.
    @Test func aRootHeaderWrittenWholeByAWriteThatThrewStands() throws {
        let cost = try Self.measured()
        let (database, storage) = try Self.database()
        storage.faults = [.cutWriteShort(storage.writeCount + cost.writes, keeping: 8)]
        var kept: Cursor<ReadOnly>?
        let error = Self.error {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(2), forKey: "n")
                kept = root.readOnly
            }
        }
        #expect(error == .commitNotSynced(Self.failure))
        #expect(error?.kind == .commit)

        storage.faults = []
        #expect(try database.committedSize == cost.after)
        #expect(try Self.number(in: database) == 2)
        #expect(try storage.length == cost.after)
        #expect(database.hasUnsyncedCommit)
        // A cursor made in the transaction reads: a refusal, as of a cursor
        // from a transaction that did not commit, is a failed expectation.
        let cursor = try #require(kept)
        #expect((try? HashMap(cursor).value(forKey: "n", as: UInt64.self)) == 2)
        // The next transaction builds on it, and syncs it with itself.
        try database.withTransaction { root in try HashMap(root).put(UInt64(3), forKey: "m") }
        #expect(try Self.number(in: database) == 2)
        #expect(!database.hasUnsyncedCommit)
    }

    /// And where the storage wrote some of the eight bytes, the root
    /// header is torn: the engine reads neither size back, and the commit
    /// is in doubt, as it was before the engine read. The committed size
    /// is neither the one before nor the one the error carried, the
    /// database refuses to read, and a recovery brings it back to a
    /// commit that verifies. Nothing is written back where no size is
    /// held, so that a torn header stays one to recover.
    @Test func aTornRootHeaderIsNeitherAndIsRecovered() throws {
        let cost = try Self.measured()
        let (database, storage) = try Self.database()
        // The sizes differ in their low bytes, the last of the eight
        // written: the first seven leave the header naming neither.
        storage.faults = [.cutWriteShort(storage.writeCount + cost.writes, keeping: 7)]
        let error = Self.error { try Self.transaction(database) }
        #expect(error == .commitInDoubt(committedSizeIfItStands: cost.after, Self.failure))

        storage.faults = []
        let size = try? database.committedSize
        #expect(size != cost.after)
        let recovered = try Database.recover(storage, hashing: SHA256.self)
        #expect([cost.before, cost.after].contains(try recovered.committedSize))
    }

    /// The sync after the root header fails: the commit stands, and the
    /// error says so, carrying the storage's own. The database reads what
    /// the transaction wrote, the next transaction builds on it, and it
    /// is not run again.
    @Test func aFailedSyncAfterTheRootHeaderIsACommitThatStands() throws {
        let cost = try Self.measured()
        let (database, storage) = try Self.database()
        storage.faults = [.failSync(storage.syncCount + 2)]
        let error = Self.error { try Self.transaction(database) }
        #expect(error == .commitNotSynced(Self.failure))
        #expect(error?.kind == .commit)
        #expect(error?.code == .commitNotSynced)

        storage.faults = []
        #expect(try database.committedSize == cost.after)
        #expect(try Self.number(in: database) == 2)
        try database.withTransaction { root in try HashMap(root).put(UInt64(3), forKey: "m") }
        #expect(try Self.number(in: database) == 2)
        // Another database over the same bytes reads the commit.
        #expect(try Self.number(in: try Database(opening: storage, hashing: SHA256.self)) == 2)
    }

    /// A write through a root cursor is a transaction of its own and says
    /// the same, and so does a collection's own transaction at the root.
    @Test func aRootCursorsWriteAndACollectionsOwnTransactionSayTheSame() throws {
        // A value written at the root.
        do {
            let storage = FaultInjectingStorage(MemoryStorage())
            let database = try Database(creating: storage, hashing: SHA256.self)
            var root = database.rootCursor
            try root.write(.uint(1))
            let (writes, syncs) = (storage.writeCount, storage.syncCount)
            try root.write(.uint(2))
            let cost = (writes: storage.writeCount - writes, syncs: storage.syncCount - syncs)
            #expect(cost.syncs == 2)

            storage.faults = [.failSync(storage.syncCount + 2)]
            #expect(Self.error { try root.write(.uint(3)) } == .commitNotSynced(Self.failure))
            storage.faults = []
            #expect(try database.rootCursor.readOnly.read(UInt64.self) == 3)

            // The root header's write fails having written nothing: the
            // storage's error as it came.
            let size = try database.committedSize
            storage.faults = [.failWrite(storage.writeCount + cost.writes)]
            #expect(Self.error { try root.write(.uint(4)) } == Self.failure)
            storage.faults = []
            #expect(try database.committedSize == size)
            #expect(try database.rootCursor.readOnly.read(UInt64.self) == 3)

            // It fails having written all of it: the commit stands.
            storage.faults = [.cutWriteShort(storage.writeCount + cost.writes, keeping: 8)]
            #expect(Self.error { try root.write(.uint(5)) } == .commitNotSynced(Self.failure))
            storage.faults = []
            #expect(try database.committedSize > size)
            #expect(try database.rootCursor.readOnly.read(UInt64.self) == 5)
        }
        // A history's append, which is a transaction.
        do {
            let storage = FaultInjectingStorage(MemoryStorage())
            let database = try Database(creating: storage, hashing: SHA256.self)
            let history = try ArrayList<ReadWrite>(database.rootCursor)
            try history.append(UInt64(1))
            storage.faults = [.failSync(storage.syncCount + 2)]
            #expect(Self.error { try history.append(UInt64(2)) } == .commitNotSynced(Self.failure))
            storage.faults = []
            #expect(try ArrayList(database.rootCursor.readOnly).count == 2)
        }
    }

    /// Creating a database is its first commit, of an empty root, and says
    /// the same: after a failed sync at its end the storage holds the new
    /// database, which opens; after a write of its root header that failed
    /// having written nothing, the engine reads the empty root header
    /// back and throws the storage's error as it came: the storage holds
    /// a creation that did not finish, which the next creation creates
    /// over.
    @Test func creatingADatabaseSaysTheSame() throws {
        // The header, the empty root header, the trailer and the root
        // header are a creation's four writes; its syncs are two.
        let clean = FaultInjectingStorage(MemoryStorage())
        let made = try Database(creating: clean, hashing: SHA256.self)
        #expect(clean.writeCount == 4)
        #expect(clean.syncCount == 2)
        let size = try made.committedSize

        let unsynced = FaultInjectingStorage(MemoryStorage(), faults: [.failSync(2)])
        #expect(
            Self.error { _ = try Database(creating: unsynced, hashing: SHA256.self) } == .commitNotSynced(Self.failure))
        unsynced.faults = []
        #expect(try Database(opening: unsynced, hashing: SHA256.self).committedSize == size)

        let doubted = FaultInjectingStorage(MemoryStorage(), faults: [.failWrite(4)])
        #expect(Self.error { _ = try Database(creating: doubted, hashing: SHA256.self) } == Self.failure)
        doubted.faults = []
        #expect(throws: XitDBError.self) { _ = try Database(opening: doubted, hashing: SHA256.self) }
        #expect(try Database(creating: doubted, hashing: SHA256.self).committedSize == size)

        // A failure before the root header's write is thrown as it came.
        for write in 1...3 {
            let early = FaultInjectingStorage(MemoryStorage(), faults: [.failWrite(write)])
            #expect(Self.error { _ = try Database(creating: early, hashing: SHA256.self) } == Self.failure, "\(write)")
        }
        let first = FaultInjectingStorage(MemoryStorage(), faults: [.failSync(1)])
        #expect(Self.error { _ = try Database(creating: first, hashing: SHA256.self) } == Self.failure)
    }

    /// A creation whose root header's write is cut short, after none of
    /// its eight bytes or after any number of them but all: the storage
    /// holds a creation that did not finish, with its size still zero,
    /// since a new database's committed size has only its last byte other
    /// than zero. Opening refuses it and names the first commit's trailer,
    /// which is whole; a recovery finishes it; and the next creation
    /// creates over it. With all eight bytes written the database is
    /// there: it opens, and creating refuses it. Run because the comment
    /// of `init(creating:)` was first written from a reading that had a
    /// write cut short leave a torn header, which here it cannot.
    ///
    /// The engine reads the root header back and says which: the storage's
    /// error as it came where the size is still zero, and
    /// `commitNotSynced` where it is whole. A creation is never in doubt
    /// by a write cut short.
    @Test(arguments: 0...8)
    func aCreationCutShortAtItsRootHeader(keeping: Int) throws {
        let size = try Database(creating: MemoryStorage(), hashing: SHA256.self).committedSize
        let fault: Fault = keeping == 0 ? .failWrite(4) : .cutWriteShort(4, keeping: keeping)
        let storage = FaultInjectingStorage(MemoryStorage(), faults: [fault])
        #expect(
            Self.error { _ = try Database(creating: storage, hashing: SHA256.self) }
                == (keeping == 8 ? .commitNotSynced(Self.failure) : Self.failure))
        storage.faults = []

        // What the storage holds: a whole file of a new database's length,
        // whose root header's size is zero, or whole.
        let bytes = try readBytes(storage, at: 0, count: Int(try storage.length))
        let header = try DatabaseHeader(reading: storage)
        let position = Int(header.fileSizePosition)
        #expect(UInt64(bytes.count) == size)
        let whole = withUnsafeBytes(of: size.bigEndian) { Array($0) }
        #expect(Array(bytes[position..<position + 8]) == (keeping == 8 ? whole : [UInt8](repeating: 0, count: 8)))

        if keeping == 8 {
            // The commit stands: the database opens, and is no storage to create in.
            #expect(try Database(opening: storage, hashing: SHA256.self).committedSize == size)
            #expect(throws: XitDBError.storageNotEmpty) { _ = try Database(creating: storage, hashing: SHA256.self) }
        } else {
            #expect(throws: XitDBError.untrustedRootHeader(lastVerified: size)) {
                _ = try Database(opening: storage, hashing: SHA256.self)
            }
            // A recovery finishes the creation, here on a copy of the bytes.
            let copy = MemoryStorage(bytes: bytes)
            #expect(try Database.recover(copy, hashing: SHA256.self).committedSize == size)
            #expect(try Database(opening: copy, hashing: SHA256.self).committedSize == size)
            // And the next creation creates over it.
            #expect(try Database(creating: storage, hashing: SHA256.self).committedSize == size)
        }
    }

    /// A root header of a creation that is neither empty nor whole, which
    /// a write cut short cannot leave and a storage that wrote the size's
    /// bytes in another order, or other bytes, could: opening refuses it
    /// as it refuses a creation that did not finish, creating refuses it
    /// with `storageNotEmpty`, since what did not finish has a size of
    /// zero, and a recovery finishes it.
    @Test(arguments: [UInt64(1), 56, 58, 0x3900, .max])
    func aCreationsRootHeaderThatIsNeitherEmptyNorWhole(recorded: UInt64) throws {
        let clean = MemoryStorage()
        let size = try Database(creating: clean, hashing: SHA256.self).committedSize
        var bytes = clean.bytes
        let position = Int(try DatabaseHeader(reading: clean).fileSizePosition)
        withUnsafeBytes(of: recorded.bigEndian) { bytes.replaceSubrange(position..<position + 8, with: $0) }
        let storage = MemoryStorage(bytes: bytes)

        #expect(throws: XitDBError.untrustedRootHeader(lastVerified: size)) {
            _ = try Database(opening: storage, hashing: SHA256.self)
        }
        #expect(throws: XitDBError.storageNotEmpty) { _ = try Database(creating: storage, hashing: SHA256.self) }
        #expect(storage.bytes == bytes)
        #expect(try Database.recover(storage, hashing: SHA256.self).committedSize == size)
        #expect(try Database(opening: storage, hashing: SHA256.self).committedSize == size)
        #expect(storage.bytes == clean.bytes)
    }

    /// A recovery that rewrites the root header says the same of that
    /// write and of the sync after it.
    @Test func aRecoveryThatRewritesTheRootHeaderSaysTheSame() throws {
        /// A database of two commits whose root header is damaged, over a
        /// faulty storage, and the size its last commit ends at.
        func damaged() throws -> (storage: FaultInjectingStorage, size: UInt64) {
            let (database, storage) = try Self.database()
            let size = try database.committedSize
            try writeBytes(storage.base, [UInt8](repeating: 0xFF, count: 8), at: database.header.fileSizePosition)
            return (storage, size)
        }

        let (unsynced, size) = try damaged()
        unsynced.faults = [.failSync(unsynced.syncCount + 1)]
        #expect(
            Self.error { _ = try Database.recover(unsynced, hashing: SHA256.self) } == .commitNotSynced(Self.failure))
        unsynced.faults = []
        #expect(try Database(opening: unsynced, hashing: SHA256.self).committedSize == size)

        let (doubted, sameSize) = try damaged()
        doubted.faults = [.failWrite(doubted.writeCount + 1)]
        #expect(
            Self.error { _ = try Database.recover(doubted, hashing: SHA256.self) }
                == .commitInDoubt(committedSizeIfItStands: sameSize, Self.failure))
        doubted.faults = []
        #expect(throws: XitDBError.self) { _ = try Database(opening: doubted, hashing: SHA256.self) }
        #expect(try Database.recover(doubted, hashing: SHA256.self).committedSize == sameSize)
    }

    /// The typed adapter hands the two on as they are.
    @Test func theAdapterForADeclaredErrorHandsThemOn() throws {
        let (database, storage) = try Self.database()
        storage.faults = [.failSync(storage.syncCount + 2)]
        func typed() throws(XitDBError) {
            try XitDBError.carrying { try Self.transaction(database) }
        }
        #expect(throws: XitDBError.commitNotSynced(Self.failure)) { try typed() }
    }

    /// The wart, held so that it is known: an error is a value and
    /// travels. A body that runs another database's transaction and lets
    /// its error through hands that database's `commitNotSynced` to the
    /// caller of its own, whose transaction did not commit, since its body
    /// threw. The case is about the database whose call threw it.
    @Test func anotherDatabasesErrorLetThroughABodyIsThatDatabases() throws {
        let (outer, _) = try Self.database()
        let (inner, innerStorage) = try Self.database()
        let outerSize = try outer.committedSize
        innerStorage.faults = [.failSync(innerStorage.syncCount + 2)]

        let error = Self.error {
            try outer.withTransaction { root in
                try HashMap(root).put(UInt64(9), forKey: "n")
                try Self.transaction(inner)
            }
        }
        #expect(error == .commitNotSynced(Self.failure))
        // The inner database committed; the outer did not.
        #expect(try Self.number(in: inner) == 2)
        #expect(try Self.number(in: outer) == 1)
        #expect(try outer.committedSize == outerSize)
    }

    /// What the two say of themselves: a code and a kind of their own, the
    /// storage's error inside, equal when the same case holds the same,
    /// and no name of the original's.
    @Test func whatTheTwoSayOfThemselves() {
        let inner = XitDBError.storageFailure(errno: EIO)
        let unsynced = XitDBError.commitNotSynced(inner)
        let doubted = XitDBError.commitInDoubt(committedSizeIfItStands: 4096, inner)
        #expect(unsynced.code.rawValue == "commitNotSynced")
        #expect(doubted.code.rawValue == "commitInDoubt")
        #expect(unsynced.kind == .commit)
        #expect(doubted.kind == .commit)
        #expect(XitDBError.Code.allCases.filter { $0.kind == .commit } == [.commitNotSynced, .commitInDoubt])
        #expect(unsynced.code.originalName == nil)
        #expect(doubted.code.originalName == nil)

        #expect(unsynced == .commitNotSynced(.storageFailure(errno: EIO)))
        #expect(unsynced != .commitNotSynced(.storageFailure(errno: ENOSPC)))
        #expect(unsynced != .commitNotSynced(.storageClosed))
        #expect(unsynced != inner)
        #expect(unsynced != doubted)
        #expect(doubted == .commitInDoubt(committedSizeIfItStands: 4096, .storageFailure(errno: EIO)))
        #expect(doubted != .commitInDoubt(committedSizeIfItStands: 4097, .storageFailure(errno: EIO)))
        #expect(doubted != .commitInDoubt(committedSizeIfItStands: 4096, .storageClosed))

        #expect("\(unsynced)" == "the commit stands, and is not known to be on the disk: \(inner)")
        #expect(
            "\(doubted)"
                == "the storage failed while the commit's root header was written, so the commit may stand, "
                + "with a committed size of 4096, or not: \(inner)")
        #expect(String(reflecting: unsynced) == "commitNotSynced(storageFailure(errno: \(EIO)))")
        #expect(
            String(reflecting: doubted) == "commitInDoubt(committedSizeIfItStands: 4096, storageFailure(errno: \(EIO)))"
        )
    }
}

/// A commit through a ``BufferedFileStorage`` whose second sync fails in
/// its flush (found while reading for brief 40, point 4, and run here at
/// the director's word). The root header's eight bytes go into the
/// storage's window, which the first sync has just emptied, and reach the
/// file only in the second sync's flush. If that flush's write fails the
/// bytes stay in the window: the commit stands for the database that made
/// it, which reads the window, and is not in the file, where a reader in
/// another process goes on seeing the commit before it, until a later
/// flush writes the eight bytes. If the process ends first, the commit is
/// lost with the window.
@Suite struct BufferedCommitTests {
    /// Whether the file's writes at the root header fail, and where the
    /// root header's committed size is.
    private final class Switch {
        var failsTheRootHeader = false
        var rootHeaderPosition: UInt64 = .max
    }

    /// A buffered storage on a new file whose writes of the root header
    /// can be made to fail, the database created in it with 1 under "n",
    /// and the switch.
    private static func database(
        at path: String, reading: FileReading
    ) throws -> (database: Database, storage: BufferedFileStorage, failing: Switch) {
        let failing = Switch()
        var calls = FileCalls()
        calls.write = { (descriptor: Int32, bytes: Span<UInt8>, offset: UInt64) throws(XitDBError) in
            if failing.failsTheRootHeader, offset == failing.rootHeaderPosition { throw .storageFailure(errno: EIO) }
            try Platform.writeFile(descriptor, bytes, at: offset)
        }
        let file = try FileStorage(
            path: path, access: .create, durability: .unsynced, lock: reading.isThroughAMap ? .exclusive : .unlocked,
            reading: reading, segmentSize: FileStorage.defaultSegmentSize, calls: calls)
        let storage = BufferedFileStorage(file)
        let database = try Database(creating: storage, hashing: SHA256.self)
        failing.rootHeaderPosition = database.header.fileSizePosition
        try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
        return (database, storage, failing)
    }

    /// The number under "n" as a database reads it.
    private static func number(in database: Database) throws -> UInt64? {
        try HashMap(database.rootCursor.readOnly).value(forKey: "n", as: UInt64.self)
    }

    /// The number under "n", and the committed size, as a reader that
    /// opens the file now sees them.
    private static func inTheFile(at path: String) throws -> (number: UInt64?, committedSize: UInt64) {
        let reader = try ReadOnlyDatabase(path: path, hashing: SHA256.self)
        return (try HashMap(reader.rootCursor).value(forKey: "n", as: UInt64.self), try reader.committedSize)
    }

    /// The error of the transaction that puts 2 under "n".
    private static func errorOfTheTransaction(_ database: Database) -> XitDBError? {
        do {
            try database.withTransaction { root in try HashMap(root).put(UInt64(2), forKey: "n") }
            return nil
        } catch let error as XitDBError {
            return error
        } catch {
            Issue.record("not the library's error: \(error)")
            return nil
        }
    }

    /// The second sync's flush fails at the root header: the error is a
    /// commit that stands and is not synced. This database reads the
    /// commit, and so does a snapshot taken of it; a second reader of the
    /// file sees the commit before it, though the file holds the
    /// transaction's bytes, which the first sync flushed; and the next
    /// flush writes the eight bytes, after which the reader sees the
    /// commit.
    @Test(arguments: [FileReading.fileCalls, .memoryMap])
    func aFailedFlushOfTheRootHeaderLeavesTheCommitInTheWindow(reading: FileReading) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let (database, storage, failing) = try Self.database(at: path, reading: reading)
        let before = try database.committedSize
        #expect(try Self.inTheFile(at: path) == (1, before))

        failing.failsTheRootHeader = true
        #expect(Self.errorOfTheTransaction(database) == .commitNotSynced(.storageFailure(errno: EIO)))

        // What this database reads: the commit.
        let after = try database.committedSize
        #expect(after > before)
        #expect(try Self.number(in: database) == 2)
        let snapshot = try database.snapshot()
        #expect(snapshot.committedSize == after)
        #expect(try HashMap(snapshot.rootCursor).value(forKey: "n", as: UInt64.self) == 2)

        // What a second reader of the file sees: the commit before it. The
        // transaction's bytes are in the file, beyond what its root header
        // names.
        #expect(try Self.inTheFile(at: path) == (1, before))
        #expect(UInt64(try directory.contents().count) == after)

        // What the next flush does: it writes the root header.
        failing.failsTheRootHeader = false
        try storage.flush()
        #expect(try Self.inTheFile(at: path) == (2, after))
        #expect(try Self.number(in: database) == 2)
    }

    /// Where no flush is asked for, the next commit's is the one: the
    /// commit that was not synced reaches the file with the one after it.
    @Test func theNextCommitsFlushWritesItToo() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let (database, _, failing) = try Self.database(at: path, reading: .fileCalls)
        let before = try database.committedSize

        failing.failsTheRootHeader = true
        #expect(Self.errorOfTheTransaction(database) == .commitNotSynced(.storageFailure(errno: EIO)))
        #expect(try Self.inTheFile(at: path) == (1, before))

        failing.failsTheRootHeader = false
        try database.withTransaction { root in try HashMap(root).put(UInt64(3), forKey: "m") }
        let reader = try ReadOnlyDatabase(path: path, hashing: SHA256.self)
        #expect(try HashMap(reader.rootCursor).value(forKey: "n", as: UInt64.self) == 2)
        #expect(try HashMap(reader.rootCursor).value(forKey: "m", as: UInt64.self) == 3)
        #expect(try reader.committedSize == (try database.committedSize))
    }

    /// And where the process ends before any flush passes, the commit is
    /// lost with the window, with no crash of the system: the file is the
    /// database of the commit before it, with the transaction's bytes
    /// left beyond it for the next transaction to cut.
    @Test func whereNoFlushPassesTheCommitIsLostWithTheWindow() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        var before: UInt64 = 0
        var after: UInt64 = 0
        do {
            let (database, _, failing) = try Self.database(at: path, reading: .fileCalls)
            before = try database.committedSize
            failing.failsTheRootHeader = true
            #expect(Self.errorOfTheTransaction(database) == .commitNotSynced(.storageFailure(errno: EIO)))
            after = try database.committedSize
            #expect(try Self.number(in: database) == 2)
            // The storage goes with what its window holds, as when the
            // process ends.
        }
        #expect(try Self.inTheFile(at: path) == (1, before))
        #expect(UInt64(try directory.contents().count) == after)
        let reopened = try Database(
            opening: BufferedFileStorage(path: path, access: .readWrite, durability: .unsynced), hashing: SHA256.self)
        #expect(try Self.number(in: reopened) == 1)
        try reopened.withTransaction { root in try HashMap(root).put(UInt64(4), forKey: "n") }
        #expect(try Self.number(in: reopened) == 4)
    }

    /// A buffered storage's write of the root header can throw in two
    /// ways, though it takes the eight bytes into its window. The first:
    /// once the bytes are in the window its write asks the file's length,
    /// and if that fails the write throws, with the header in the window.
    /// The engine reads the eight bytes back, from the window, and they
    /// are the ones it wrote: the commit stands for the database that
    /// made it, and the error says so, where up to 0.8.1 it was a commit
    /// in doubt that the caller settled the same way. Another opener of
    /// the file sees the commit before it until a flush.
    @Test func aBufferedCommitStandsWhereTheFilesLengthFailsAfterTheBytesAreInTheWindow() throws {
        final class Lengths {
            var asked = 0
            var failsAt = 0
        }
        /// A buffered storage on a new file whose asks of the file's length
        /// are counted and can be made to fail, and its database with 1
        /// under "n".
        func database(at path: String, _ lengths: Lengths) throws -> (Database, BufferedFileStorage) {
            var calls = FileCalls()
            calls.length = { (descriptor: Int32) throws(XitDBError) -> UInt64 in
                lengths.asked += 1
                if lengths.asked == lengths.failsAt { throw .storageFailure(errno: EIO) }
                return try Platform.fileLength(descriptor)
            }
            let file = try FileStorage(
                path: path, access: .create, durability: .unsynced, reading: .fileCalls,
                segmentSize: FileStorage.defaultSegmentSize, calls: calls)
            let storage = BufferedFileStorage(file)
            let database = try Database(creating: storage, hashing: SHA256.self)
            try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
            return (database, storage)
        }

        // The asks of a transaction that passes, on a twin: the last is the
        // one a write makes once the root header's bytes are in the window.
        let twinDirectory = try TemporaryDirectory()
        let twinLengths = Lengths()
        let (twin, _) = try database(at: twinDirectory.path(), twinLengths)
        twinLengths.asked = 0
        #expect(Self.errorOfTheTransaction(twin) == nil)
        let asks = twinLengths.asked
        try #require(asks > 1)
        let after = try twin.committedSize

        let directory = try TemporaryDirectory()
        let path = directory.path()
        let lengths = Lengths()
        let (subject, storage) = try database(at: path, lengths)
        let before = try subject.committedSize
        (lengths.asked, lengths.failsAt) = (0, asks)
        #expect(Self.errorOfTheTransaction(subject) == .commitNotSynced(.storageFailure(errno: EIO)))
        lengths.failsAt = 0

        // It stands, for this database, which holds it.
        #expect(subject.hasUnsyncedCommit)
        #expect(try subject.committedSize == after)
        #expect(try Self.number(in: subject) == 2)
        // The file does not have it yet, and has it after a flush.
        #expect(try Self.inTheFile(at: path) == (1, before))
        try storage.flush()
        #expect(try Self.inTheFile(at: path) == (2, after))
    }

    /// The second: with a buffer limit below eight bytes the root header
    /// does not fit the window and is written straight to the file, as a
    /// plain file storage writes it, so a failure of that write is
    /// answered by what the file then reads: here the write wrote nothing,
    /// the engine reads the size from before, and the error is the
    /// storage's as it came.
    @Test func aBufferedCommitWrittenStraightToTheFileIsSettledByTheFile() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let failing = Switch()
        var calls = FileCalls()
        calls.write = { (descriptor: Int32, bytes: Span<UInt8>, offset: UInt64) throws(XitDBError) in
            if failing.failsTheRootHeader, offset == failing.rootHeaderPosition { throw .storageFailure(errno: EIO) }
            try Platform.writeFile(descriptor, bytes, at: offset)
        }
        let file = try FileStorage(
            path: path, access: .create, durability: .unsynced, reading: .fileCalls,
            segmentSize: FileStorage.defaultSegmentSize, calls: calls)
        let database = try Database(creating: BufferedFileStorage(file, bufferLimit: 7), hashing: SHA256.self)
        failing.rootHeaderPosition = database.header.fileSizePosition
        try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
        let before = try database.committedSize

        failing.failsTheRootHeader = true
        #expect(Self.errorOfTheTransaction(database) == .storageFailure(errno: EIO))
        failing.failsTheRootHeader = false
        // None of the eight bytes was written: nothing was committed.
        #expect(try database.committedSize == before)
        #expect(try Self.number(in: database) == 1)
        #expect(try Self.inTheFile(at: path) == (1, before))
        #expect(Self.errorOfTheTransaction(database) == nil)
        #expect(try Self.inTheFile(at: path).number == 2)
    }

    /// Through a plain file storage the root header's write goes to the
    /// file, so its failure is the file's to answer for: here it wrote
    /// nothing, the engine reads the size from before back from the file,
    /// and the error is the storage's as it came. The second sync's
    /// failure finds the header in the file: a second reader sees the
    /// commit at once.
    @Test func throughAPlainFileStorageTheRootHeaderIsInTheFile() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let failing = Switch()
        var calls = FileCalls()
        calls.write = { (descriptor: Int32, bytes: Span<UInt8>, offset: UInt64) throws(XitDBError) in
            if failing.failsTheRootHeader, offset == failing.rootHeaderPosition { throw .storageFailure(errno: EIO) }
            try Platform.writeFile(descriptor, bytes, at: offset)
        }
        let syncs = SyncSwitch()
        calls.sync = { (descriptor: Int32, call: SyncCall) in
            syncs.failsFrom > 0 && syncs.count() >= syncs.failsFrom ? EIO : Platform.syncFile(descriptor, call)
        }
        let storage = try FileStorage(
            path: path, access: .create, durability: .full, reading: .fileCalls,
            segmentSize: FileStorage.defaultSegmentSize, calls: calls)
        let database = try Database(creating: storage, hashing: SHA256.self)
        failing.rootHeaderPosition = database.header.fileSizePosition
        try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
        let before = try database.committedSize

        // The root header's write fails, and here it wrote nothing: the
        // storage's error as it came, and the file and the database are
        // as they were.
        failing.failsTheRootHeader = true
        #expect(Self.errorOfTheTransaction(database) == .storageFailure(errno: EIO))
        failing.failsTheRootHeader = false
        #expect(try database.committedSize == before)
        #expect(try Self.inTheFile(at: path) == (1, before))

        // The sync after the root header fails: the commit stands, and
        // the file has it.
        syncs.failFromTheSecondOfTheNextCommit()
        #expect(Self.errorOfTheTransaction(database) == .commitNotSynced(.storageFailure(errno: EIO)))
        syncs.failsFrom = 0
        let after = try database.committedSize
        #expect(after > before)
        #expect(try Self.inTheFile(at: path) == (2, after))
    }

    /// Which of a file's sync calls fail: from a count on, the calls
    /// counted from one since the count was last put back.
    private final class SyncSwitch {
        var failsFrom = 0
        private var made = 0

        func count() -> Int {
            made += 1
            return made
        }

        /// A commit at full durability syncs before the root header and
        /// after it; the calls of the first are let through and those of
        /// the second fail.
        func failFromTheSecondOfTheNextCommit() {
            made = 0
            failsFrom = 2
        }
    }
}

/// Whether the next commit that passes puts an earlier commit on the disk,
/// after that one threw `commitNotSynced` (the docs session's first
/// reader's question of brief docs-13). A sync is of the file and not of
/// one commit's bytes, so the answer is in the order of the calls a storage
/// makes of its file: the earlier commit's root header is written to the
/// file before the later commit's syncs, the last of which is the call
/// that waits for the drive at full durability. What the drive then does
/// is the system's promise, which no test of this package sees.
@Suite struct TheNextCommitAfterOneNotSyncedTests {
    /// What a storage asked of its file: a write of so many bytes at an
    /// offset, or a sync call with what it returned.
    enum Asked: Equatable {
        case write(at: UInt64, count: Int)
        case sync(SyncCall, returned: Int32)
    }

    /// The calls a storage makes of its file, in order, and which fail.
    final class Record {
        var asked: [Asked] = []
        /// Where the root header's committed size is.
        var rootHeaderPosition: UInt64 = .max
        /// Whether the next write at the root header fails.
        var failsTheRootHeadersWrite = false
        /// Whether the sync calls fail that follow the next write at the
        /// root header, until this is put back.
        var failsTheSyncsAfterTheRootHeader = false
        private var syncsFail = false

        func calls() -> FileCalls {
            var calls = FileCalls()
            calls.write = { [self] (descriptor: Int32, bytes: Span<UInt8>, offset: UInt64) throws(XitDBError) in
                if offset == rootHeaderPosition {
                    if failsTheRootHeadersWrite {
                        failsTheRootHeadersWrite = false
                        throw .storageFailure(errno: EIO)
                    }
                    if failsTheSyncsAfterTheRootHeader { syncsFail = true }
                }
                try Platform.writeFile(descriptor, bytes, at: offset)
                asked.append(.write(at: offset, count: bytes.count))
            }
            calls.sync = { [self] (descriptor: Int32, call: SyncCall) in
                let returned = syncsFail ? EIO : Platform.syncFile(descriptor, call)
                asked.append(.sync(call, returned: returned))
                return returned
            }
            return calls
        }

        /// The storage's syncs pass again, and the record starts anew.
        func startAnew() {
            (failsTheRootHeadersWrite, failsTheSyncsAfterTheRootHeader, syncsFail) = (false, false, false)
            asked = []
        }
    }

    /// How the earlier commit fails to be synced.
    enum Failure: String, CaseIterable, CustomTestStringConvertible {
        /// Through a file storage: the root header is written, and the
        /// sync after it fails.
        case theSyncOfAFileStorage
        /// Through a buffered storage: the flush writes the root header,
        /// and the sync after it fails.
        case theSyncOfABufferedStorage
        /// Through a buffered storage: the flush's write of the root
        /// header fails, and the header stays in the window.
        case theFlushOfABufferedStorage

        var testDescription: String { rawValue }
    }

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

    /// A storage at full durability whose calls are recorded, and the
    /// database created in it with 1 under "n".
    private static func database(
        _ failure: Failure, at path: String, _ record: Record
    ) throws -> (database: Database, storage: any WritableStorage) {
        let file = try FileStorage(
            path: path, access: .create, durability: .full, reading: .fileCalls,
            segmentSize: FileStorage.defaultSegmentSize, calls: record.calls())
        let storage: any WritableStorage = failure == .theSyncOfAFileStorage ? file : BufferedFileStorage(file)
        let database = try Database(creating: storage, hashing: SHA256.self)
        record.rootHeaderPosition = database.header.fileSizePosition
        #expect(error(ofPutting: 1, in: database) == nil)
        return (database, storage)
    }

    /// What a commit's last sync asks of the file at full durability: the
    /// full sync. The storage asks for that kind on every system; on
    /// Apple's it is the call that waits for the drive, and elsewhere the
    /// platform makes the plain one for every kind, which is all there is.
    private static let lastSyncOfACommit = SyncCall.full

    /// After a commit that was not synced, the next commit that passes
    /// makes its two syncs of the file, the second the one that waits for
    /// the drive, and by then the earlier commit's root header has been
    /// written to the file: by that commit itself, or, where its flush
    /// failed, as the next transaction begins to write. So when the later
    /// commit has returned, the earlier one is on the disk as far as the
    /// later one is.
    @Test(arguments: Failure.allCases)
    func theNextCommitThatPassesSyncsTheFileWithTheEarlierCommitInIt(failure: Failure) throws {
        let directory = try TemporaryDirectory()
        let record = Record()
        let (database, _) = try Self.database(failure, at: directory.path(), record)
        let rootHeader = Asked.write(at: record.rootHeaderPosition, count: 8)

        // The commit that is not synced.
        record.startAnew()
        if failure == .theFlushOfABufferedStorage {
            record.failsTheRootHeadersWrite = true
        } else {
            record.failsTheSyncsAfterTheRootHeader = true
        }
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(.storageFailure(errno: EIO)))
        let earlier = record.asked
        let size = try database.committedSize
        // Its root header is in the file where the write passed, and no
        // sync call passed after it.
        #expect(earlier.contains(rootHeader) == (failure != .theFlushOfABufferedStorage))
        if let written = earlier.lastIndex(of: rootHeader) {
            #expect(!earlier[written...].contains { if case .sync(_, returned: 0) = $0 { true } else { false } })
        }

        // The next commit, which passes.
        record.startAnew()
        #expect(Self.error(ofPutting: 3, in: database) == nil)
        let later = record.asked
        // Its last call is the sync that ends a commit at full durability,
        // and it passed.
        #expect(later.last == .sync(Self.lastSyncOfACommit, returned: 0))
        // Where the earlier commit's root header had stayed in the window,
        // it was written to the file first, with that commit's size, before
        // any sync of this one; and this commit's own root header after it.
        let headers = later.indices.filter { later[$0] == rootHeader }
        #expect(headers.count == (failure == .theFlushOfABufferedStorage ? 2 : 1))
        let firstSync = try #require(later.firstIndex { if case .sync = $0 { true } else { false } })
        if failure == .theFlushOfABufferedStorage {
            #expect(headers.first.map { $0 < firstSync } == true)
        }
        // Every write this storage made of the earlier commit came before
        // this commit's last sync, which is of the whole file.
        #expect(try database.committedSize > size)
        let reader = try ReadOnlyDatabase(path: directory.path(), hashing: SHA256.self)
        #expect(try HashMap(reader.rootCursor).value(forKey: "n", as: UInt64.self) == 3)
    }

    /// A program with nothing more to commit asks the storage for the
    /// sync itself: `sync(.afterRootHeader)` flushes what a buffered
    /// storage still holds and makes the call that the commit's second
    /// sync makes, which the commit that was not synced lacked.
    @Test(arguments: Failure.allCases)
    func aProgramWithNothingMoreToCommitSyncsTheStorageItself(failure: Failure) throws {
        let directory = try TemporaryDirectory()
        let record = Record()
        let (database, storage) = try Self.database(failure, at: directory.path(), record)
        let rootHeader = Asked.write(at: record.rootHeaderPosition, count: 8)

        record.startAnew()
        if failure == .theFlushOfABufferedStorage {
            record.failsTheRootHeadersWrite = true
        } else {
            record.failsTheSyncsAfterTheRootHeader = true
        }
        #expect(Self.error(ofPutting: 2, in: database) == .commitNotSynced(.storageFailure(errno: EIO)))

        record.startAnew()
        try storage.sync(.afterRootHeader)
        let asked = record.asked
        #expect(asked.last == .sync(Self.lastSyncOfACommit, returned: 0))
        // The root header that had stayed in the window is written first.
        #expect(asked.contains(rootHeader) == (failure == .theFlushOfABufferedStorage))
        let reader = try ReadOnlyDatabase(path: directory.path(), hashing: SHA256.self)
        #expect(try HashMap(reader.rootCursor).value(forKey: "n", as: UInt64.self) == 2)
    }
}
