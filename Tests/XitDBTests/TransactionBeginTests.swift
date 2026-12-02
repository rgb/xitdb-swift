import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A storage over memory that counts what it is asked and can be told which
/// of its reads fail, for the tests of how often a transaction's begin asks
/// its storage. A failed read is `storageFailure(errno: EIO)` and reads
/// nothing.
final class AskCountingStorage: WritableStorage {
    static let failure = XitDBError.storageFailure(errno: EIO)

    let memory = MemoryStorage()
    private(set) var reads = 0
    private(set) var lengths = 0
    private(set) var cuts = 0
    private(set) var writes = 0
    private(set) var syncs = 0
    /// Whether the read with this number, counted from one since the counts
    /// were last put back, fails.
    var failsRead: (Int) -> Bool = { _ in false }
    /// Whether a cut is counted and not made: a storage that is asked to
    /// be shorter and stays as long as it was.
    var ignoresCuts = false

    /// Puts the five counts back to nothing.
    func countAnew() {
        (reads, lengths, cuts, writes, syncs) = (0, 0, 0, 0, 0)
    }

    func read(into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at offset: UInt64) throws(XitDBError) -> Int {
        reads += 1
        if failsRead(reads) { throw Self.failure }
        return try memory.read(into: &buffer, range: range, at: offset)
    }

    var length: UInt64 {
        get throws(XitDBError) {
            lengths += 1
            return try memory.length
        }
    }

    func write(_ bytes: Span<UInt8>, at offset: UInt64) throws(XitDBError) {
        writes += 1
        try memory.write(bytes, at: offset)
    }

    func truncate(to length: UInt64) throws(XitDBError) {
        cuts += 1
        if !ignoresCuts { try memory.truncate(to: length) }
    }

    func flush() throws(XitDBError) {
        try memory.flush()
    }

    func sync(_ point: SyncPoint) throws(XitDBError) {
        syncs += 1
        try memory.sync(point)
    }
}

/// How often a transaction's begin asks its storage (brief 40, point 5; the
/// first client's finding 6 of 0.7.0): on a storage that had stopped
/// reading, a transaction asked three times, each a read of the root
/// header, for one refusal, as the original does: once for the root cursor
/// it was begun from, once for the transaction itself, and once more to cut
/// what the failed write might have left. On a storage whose reads fail
/// slowly that is three waits.
///
/// What is held: `withTransaction` asks such a storage once, and throws
/// what that one read threw; a write through a root cursor the caller made
/// asks twice, the caller's own cursor and the refusal; nothing is cut
/// where no transaction began, and what an earlier failure left is cut by
/// the next transaction that begins, before it writes; and a transaction
/// that began and then failed is cut back as it always was.
@Suite struct TransactionBeginTests {
    /// A database over a counting storage, with a map at its root that
    /// holds 1 under "n", and the counts put back to nothing.
    private static func database() throws -> (database: Database, storage: AskCountingStorage) {
        let storage = AskCountingStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "n") }
        storage.countAnew()
        return (database, storage)
    }

    /// The number under "n", read by the database.
    private static func number(in database: Database) throws -> UInt64? {
        try HashMap(database.rootCursor.readOnly).value(forKey: "n", as: UInt64.self)
    }

    /// A transaction on a storage that has stopped reading asks it once:
    /// the read of the root header's committed size, whose error is the
    /// one thrown. The body does not run, and nothing else is asked: no
    /// length, no cut, no write, no sync.
    @Test func aTransactionOnAStorageThatHasStoppedReadingAsksOnce() throws {
        let (database, storage) = try Self.database()
        storage.failsRead = { _ in true }

        var bodyRan = false
        #expect(throws: AskCountingStorage.failure) {
            try database.withTransaction { _ in bodyRan = true }
        }
        #expect(!bodyRan)
        #expect(storage.reads == 1)
        #expect(storage.lengths == 0)
        #expect(storage.cuts == 0)
        #expect(storage.writes == 0)
        #expect(storage.syncs == 0)

        // Asked again, it is asked once again; and when the storage reads,
        // the transaction runs.
        storage.countAnew()
        #expect(throws: AskCountingStorage.failure) { try database.withTransaction { _ in bodyRan = true } }
        #expect(storage.reads == 1)
        storage.failsRead = { _ in false }
        try database.withTransaction { root in try HashMap(root).put(UInt64(2), forKey: "n") }
        #expect(try Self.number(in: database) == 2)
    }

    /// A write through a root cursor the caller made asks twice: the
    /// cursor's own read of the root, whose failure it keeps to itself as
    /// the original's does, and the write's, which is the refusal. No third
    /// ask follows the refusal.
    @Test func aWriteThroughARootCursorOfTheCallersAsksTwice() throws {
        let (database, storage) = try Self.database()
        storage.failsRead = { _ in true }

        var root = database.rootCursor
        #expect(storage.reads == 1)
        #expect(throws: AskCountingStorage.failure) { try root.write(.uint(5)) }
        #expect(storage.reads == 2)
        #expect(storage.cuts == 0)
        #expect(storage.writes == 0)

        // A collection made on the root, which is there already: the same two.
        storage.countAnew()
        #expect(throws: AskCountingStorage.failure) { _ = try HashMap<ReadWrite>(database.rootCursor) }
        #expect(storage.reads == 2)
        #expect(storage.cuts == 0)
    }

    /// Nothing is cut where no transaction began. A storage that fails the
    /// one read of a transaction's begin and reads again after it keeps
    /// what an earlier failure left beyond the committed size, since the
    /// begin wrote nothing; the next transaction that begins cuts it before
    /// it writes, and commits on the committed bytes.
    @Test func whatWasLeftIsCutByTheNextTransactionThatBegins() throws {
        let (database, storage) = try Self.database()
        let committed = try database.committedSize
        let before = storage.memory.bytes
        #expect(UInt64(before.count) == committed)
        // What a process that died in a transaction leaves: bytes beyond
        // the committed size.
        try writeBytes(storage.memory, [UInt8](repeating: 0xEE, count: 100), at: committed)
        storage.countAnew()

        storage.failsRead = { $0 == 1 }
        #expect(throws: AskCountingStorage.failure) {
            try database.withTransaction { root in try HashMap(root).put(UInt64(2), forKey: "n") }
        }
        #expect(storage.reads == 1)
        #expect(storage.cuts == 0)
        #expect(storage.writes == 0)
        #expect(try storage.memory.length == committed + 100)
        #expect(try Self.number(in: database) == 1)

        // The storage reads again.
        storage.failsRead = { _ in false }
        storage.countAnew()
        try database.withTransaction { root in try HashMap(root).put(UInt64(2), forKey: "n") }
        #expect(storage.cuts == 1)
        #expect(try Self.number(in: database) == 2)
        // The committed bytes are as they were, but for the root header,
        // and the storage ends where the new commit ends: the transaction
        // was written from where the committed bytes ended.
        let after = storage.memory.bytes
        let dataStart = Int(database.header.dataStart)
        #expect(Array(after[dataStart..<Int(committed)]) == Array(before[dataStart...]))
        #expect(try database.committedSize == UInt64(after.count))
        #expect(try database.committedSize > committed)
    }

    /// What a transaction that passes asks of its storage (brief 40, point
    /// 5, the passing path). Its begin reads the root header once, two
    /// reads and an ask of the length, and asks the length once more to
    /// see whether anything is to be cut; it read the root header three
    /// times, as the original does, for the root cursor, for the root and
    /// for the cut, and asked the length twice more. The counts are those
    /// of a storage of the caller's own, which is asked through the
    /// protocol; on a file read by file calls each read and each ask of
    /// the length is a system call.
    @Test func whatATransactionThatPassesAsksOfItsStorage() throws {
        let (database, storage) = try Self.database()

        // A transaction whose body does nothing: the begin, and the commit
        // of the root as it was. Eight reads and eight asks of the length
        // at 0.7.0.
        try database.withTransaction { _ in }
        #expect(storage.reads == 4)
        #expect(storage.lengths == 5)
        #expect(storage.cuts == 0)
        #expect(storage.writes == 5)
        #expect(storage.syncs == 2)

        // One small transaction: a number put under a key that is there.
        // Twelve reads and nine asks of the length at 0.7.0.
        storage.countAnew()
        try database.withTransaction { root in try HashMap(root).put(UInt64(2), forKey: "n") }
        #expect(storage.reads == 8)
        #expect(storage.lengths == 6)
        #expect(storage.cuts == 0)
        #expect(storage.writes == 9)
        #expect(storage.syncs == 2)
        #expect(try Self.number(in: database) == 2)

        // A collection made on a root that holds it already, which is no
        // transaction: the caller's root cursor reads the root header, and
        // the making reads it once, where it read it twice.
        storage.countAnew()
        _ = try HashMap<ReadWrite>(database.rootCursor)
        #expect(storage.reads == 4)
        #expect(storage.lengths == 3)
        #expect(storage.cuts == 0)
        #expect(storage.writes == 0)
        #expect(storage.syncs == 0)
    }

    /// A storage of the caller's own whose cut leaves it longer than it
    /// was asked to be is written to where it ends, as it always was: the
    /// transaction starts at the storage's length after the cut, asked for
    /// again as the original asks, and not at the committed size, where
    /// it would write into what the cut left. What was left stays, between
    /// the commit before and the transaction, and nothing reads it.
    @Test func aStorageWhoseCutLeavesItLongerIsWrittenToWhereItEnds() throws {
        let (database, storage) = try Self.database()
        let committed = try database.committedSize
        let left = [UInt8](repeating: 0xEE, count: 100)
        try writeBytes(storage.memory, left, at: committed)
        storage.ignoresCuts = true
        storage.countAnew()

        try database.withTransaction { root in try HashMap(root).put(UInt64(2), forKey: "n") }
        #expect(storage.cuts == 1)
        // The length was asked once more, after the cut.
        #expect(storage.lengths == 7)
        let after = storage.memory.bytes
        #expect(Array(after[Int(committed)..<Int(committed) + 100]) == left)
        #expect(try database.committedSize == UInt64(after.count))
        #expect(try Self.number(in: database) == 2)
    }

    /// After the cut of a transaction's begin the storage is shorter than
    /// the reader last knew it, and a count is held against the storage as
    /// it is now, not as it was before the cut. A list whose header was
    /// damaged to count fifty thousand elements has room for them while
    /// half a megabyte left by a process that died lies beyond the
    /// committed size, and is taken at its word; inside the next
    /// transaction, whose begin has cut that away, the count has no room
    /// and is refused. (A hand mutant that left the reader its old length
    /// after the cut passed every test before this one.)
    @Test func aCountIsHeldAgainstTheStorageAsItIsAfterTheCut() throws {
        let storage = AskCountingStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try database.withTransaction { root in
            let list = try ArrayList<ReadWrite>(HashMap(root).putCursor(forKey: "list"))
            for number in 0..<3 as Range<UInt64> { try list.append(number) }
        }
        let committed = try database.committedSize

        /// The list's count, read at a root.
        func count(at root: Cursor<ReadOnly>) throws(XitDBError) -> UInt64 {
            guard let list = try HashMap(root).cursor(forKey: "list") else { throw .keyNotFound }
            return try ArrayList(list).count
        }
        #expect(try count(at: database.rootCursor.readOnly) == 3)

        // The damage: the header's size, fifty thousand, whose slots alone
        // would be 450,000 bytes.
        let slot = try #require(try HashMap(database.rootCursor.readOnly).cursor(forKey: "list")).slot
        let header = try database.reader.arrayListHeader(at: slot.value)
        let damaged = ArrayListHeader(size: 50_000, ptr: header.ptr)
        let bytes = InlineArray<16, UInt8> { (output: inout OutputSpan<UInt8>) in damaged.encode(into: &output) }
        try storage.memory.write(bytes.span, at: slot.value)
        // What a process that died left beyond the committed size.
        try writeBytes(storage.memory, [UInt8](repeating: 0, count: 500_000), at: committed)

        // Held against the storage as long as it is, the count has room.
        #expect(try count(at: database.rootCursor.readOnly) == 50_000)

        // The next transaction's begin cuts what was left, and inside it
        // the count is held against what is there.
        storage.countAnew()
        var inside: Result<UInt64, XitDBError>?
        try database.withTransaction { root in
            inside = Result { () throws(XitDBError) in try count(at: root.readOnly) }
        }
        #expect(storage.cuts == 1)
        #expect(inside == .failure(.invalidCount))
    }

    /// A transaction that began and then failed is cut back as it always
    /// was: the storage is as long as what is committed, and the next
    /// transaction has nothing to cut.
    @Test func aTransactionThatBeganAndFailedIsCutBack() throws {
        struct Refused: Error {}
        let (database, storage) = try Self.database()
        let committed = try database.committedSize

        #expect(throws: Refused.self) {
            try database.withTransaction { root in
                try HashMap(root).put([UInt8](repeating: 9, count: 500), forKey: "blob")
                throw Refused()
            }
        }
        #expect(storage.cuts == 1)
        #expect(try storage.memory.length == committed)
        #expect(try Self.number(in: database) == 1)

        storage.countAnew()
        try database.withTransaction { root in try HashMap(root).put(UInt64(3), forKey: "n") }
        #expect(storage.cuts == 0)
        #expect(try Self.number(in: database) == 3)
    }
}
