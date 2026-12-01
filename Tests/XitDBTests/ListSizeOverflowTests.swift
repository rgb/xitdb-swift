import Testing

@testable import XitDB

/// A linked array list's size that would pass 2^64 − 1 (brief 39, entry 4):
/// the original returns `Overflow` there since `88c63db`, before anything
/// is written, and the port's error has the case since then. Before, the
/// port refused at the same places with ``XitDBError/invalidBTreeNode``.
///
/// It needs no damaged file, since a list joined to itself doubles: a list
/// of one element is 2^63 long after 63 such joins, and the 64th is the
/// one that does not fit. What is held: the error, at the join, the append
/// and the insert; that nothing is written for it, so the list, the
/// storage's length and the transaction are as they were; and that the
/// other collections keep their own errors at the same limit.
@Suite struct ListSizeOverflowTests {
    /// A list of one element joined to itself `joins` times, each join a
    /// transaction of its own, under "list" in the root's map.
    private static func doubled(_ joins: Int, in subject: StorageUnderTest) throws -> Database {
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...200).map { UInt64($0) }))
        try database.withTransaction { cursor in
            try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes)).append(.uint(7))
        }
        for _ in 0..<joins {
            try database.withTransaction { cursor in
                let list = try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes))
                try list.append(contentsOf: try list.slot)
            }
        }
        return database
    }

    /// The count of the list under "list", as a reader has it.
    private static func count(in database: Database) throws -> UInt64 {
        let slot = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("list"))]))
        return try database.reader.bTreeHeader(at: slot.value).size
    }

    /// The 64th join of a list with itself is `overflow`: the list still
    /// counts 2^63, no byte of the storage is written for it, and a
    /// transaction that met it goes on and commits what it writes after.
    @Test(arguments: StorageKind.allCases)
    func theSixtyFourthJoinOfAListWithItselfIsOverflow(kind: StorageKind) throws {
        let subject = try StorageUnderTest(kind)
        let database = try Self.doubled(63, in: subject)
        #expect(try Self.count(in: database) == 1 << 63)

        let before = try subject.storage.length
        #expect(throws: XitDBError.overflow) {
            try database.withTransaction { cursor in
                let list = try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes))
                try list.append(contentsOf: try list.slot)
            }
        }
        #expect(try subject.storage.length == before)
        #expect(try Self.count(in: database) == 1 << 63)

        // Inside one transaction: the join is refused, nothing was written
        // by it, so the transaction is not poisoned and what it writes
        // afterwards is committed.
        try database.withTransaction { cursor in
            let list = try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes))
            #expect(throws: XitDBError.overflow) { try list.append(contentsOf: try list.slot) }
            #expect(try list.count == 1 << 63)
            try list.append(.uint(8))
        }
        #expect(try Self.count(in: database) == (1 << 63) + 1)
        let committed = try #require(try HashMap(database.rootCursor.readOnly).cursor(forHash: sha1("list").bytes))
        let last = try #require(try LinkedArrayList(committed).cursor(at: -1))
        #expect(try last.readUInt64() == 8)

        // A list one element longer than half the limit, joined with
        // itself, does not fit either.
        #expect(throws: XitDBError.overflow) {
            try database.withTransaction { cursor in
                let list = try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes))
                try list.append(contentsOf: try list.slot)
            }
        }
    }

    /// At a size of 2^64 − 1, which a header has only from a damaged file,
    /// an append and an insert are `overflow` too, on every kind of
    /// storage, and nothing is written; a read answers from the size as it
    /// is, as before.
    @Test(arguments: StorageKind.allCases)
    func anAppendAndAnInsertAtTheLargestSizeAreOverflow(kind: StorageKind) throws {
        let subject = try StorageUnderTest(kind)
        let sound = try Self.doubled(4, in: subject)
        #expect(try Self.count(in: sound) == 16)
        let slot = try #require(try sound.rootCursor.readPathSlot([.hashMapGet(.value, sha1("list"))]))
        try writeBytes(subject.storage, bigEndianBytes(UInt64.max), at: slot.value)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
        #expect(try Self.count(in: database) == .max)

        let before = try subject.storage.length
        for (what, write) in [
            ("append", { (list: LinkedArrayList<ReadWrite>) throws(XitDBError) in try list.append(.uint(1)) }),
            (
                "insert at 0",
                { (list: LinkedArrayList<ReadWrite>) throws(XitDBError) in try list.insert(.uint(1), at: 0) }
            ),
            (
                "insert at 5",
                { (list: LinkedArrayList<ReadWrite>) throws(XitDBError) in try list.insert(.uint(1), at: 5) }
            ),
            (
                "join with itself",
                { (list: LinkedArrayList<ReadWrite>) throws(XitDBError) in try list.append(contentsOf: try list.slot) }
            ),
        ] as [(String, (LinkedArrayList<ReadWrite>) throws(XitDBError) -> Void)] {
            #expect(throws: XitDBError.overflow, "\(what)") {
                try database.withTransaction { cursor in
                    try write(try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes)))
                }
            }
            #expect(try subject.storage.length == before, "\(what)")
        }
        #expect(try Self.count(in: database) == .max)
        // What the tree holds is still read.
        let committed = try #require(try HashMap(database.rootCursor.readOnly).cursor(forHash: sha1("list").bytes))
        let element = try #require(try LinkedArrayList(committed).cursor(at: 15))
        #expect(try element.readUInt64() == 7)
    }

    /// An array list has no such check in the original, and keeps its own
    /// error here: a size that cannot grow comes from a damaged file, and an
    /// append to it is ``XitDBError/invalidDatabase``, before the trie is
    /// written to. The size, the first eight bytes of the list's header, is
    /// written over by hand with the largest number. (A sorted put and a
    /// counted map's put at their limits are held in
    /// `DamagedSortedTreeTests` and `DamagedCountedMapTests`.)
    @Test(arguments: StorageKind.allCases)
    func anArrayListAtTheLargestSizeKeepsItsOwnError(kind: StorageKind) throws {
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...20).map { UInt64($0) }))
        try database.withTransaction { cursor in
            let list = try ArrayList(try HashMap(cursor).putCursor(forHash: sha1("array").bytes))
            for number: UInt64 in 0..<3 {
                try list.append(.uint(number))
            }
        }
        let header = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("array"))])).value
        try writeBytes(subject.storage, bigEndianBytes(UInt64.max), at: header)
        let damaged = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil,
            random: FixedRandom((30...60).map { UInt64($0) }))
        #expect(try damaged.reader.uint64(at: header) == UInt64.max)
        let committed = try damaged.committedSize

        struct Refused: Error {}
        #expect(throws: Refused.self) {
            try damaged.withTransaction { cursor in
                let list = try ArrayList(try HashMap(cursor).putCursor(forHash: sha1("array").bytes))
                let length = try subject.storage.length
                #expect(throws: XitDBError.invalidDatabase) { try list.append(.uint(9)) }
                #expect(throws: XitDBError.invalidDatabase) { try list.appendCursor() }
                #expect(try subject.storage.length == length, "the append wrote before it refused")
                throw Refused()
            }
        }
        #expect(try damaged.committedSize == committed)
        #expect(try damaged.reader.uint64(at: header) == UInt64.max)
    }

    /// The error says what it is: its code's word, the original's name,
    /// and that it is the program's.
    @Test func itIsTheOriginalsOverflowAndTheProgramsError() {
        #expect(XitDBError.overflow.code == .overflow)
        #expect(XitDBError.overflow.code.rawValue == "overflow")
        #expect(XitDBError.Code.overflow.originalName == "Overflow")
        #expect(XitDBError.overflow.kind == .program)
        #expect(XitDBError.overflow != .invalidBTreeNode)
    }
}
