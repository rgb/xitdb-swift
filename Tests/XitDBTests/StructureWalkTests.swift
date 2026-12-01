import Testing

@testable import XitDB

/// What the structural walk says of a linked array list whose header counts
/// positions its tree does not have, which is what the freeze hazard
/// leaves: the snapshot proof walks the hazard's fixtures, and holds the
/// words pinned here to those fixtures alone. And what it says, where it is
/// asked to, of a read that damage made by hand has refused, which the
/// proof asks of the fixtures that hold such damage and of no other.
@Suite struct StructureWalkTests {
    /// A linked array list of the numbers 0 to 39 under "original", and
    /// under "copy" a copy of it made by its slot and a frozen cursor;
    /// then, in the same transaction, ten removed from the original's
    /// front and 999 appended to the copy. The copy's append runs into the
    /// difference and throws; what it leaves is committed.
    private func hazard() throws -> Database {
        let database = try Database(creating: MemoryStorage(), hashSize: 20)
        try database.withTransaction { cursor in
            let root = try HashMap(cursor)
            let original = try LinkedArrayList(try root.putCursor(forHash: sha1("original").bytes))
            for number in 0..<40 {
                try original.append(.uint(UInt64(number)))
            }
            var copyCursor = try root.putCursor(forHash: sha1("copy").bytes)
            try copyCursor.write(.slot(try original.slot))
            try copyCursor.freeze()
            let copy = try LinkedArrayList(copyCursor)
            for _ in 0..<10 {
                try original.remove(at: 0)
            }
            #expect(throws: XitDBError.invalidBTreeNode) { try copy.append(.uint(999)) }
        }
        return database
    }

    private func copy(in database: Database) throws -> Cursor<ReadOnly> {
        try #require(try database.rootCursor.readPath([.hashMapGet(.value, sha1("copy"))]))
    }

    /// The copy's positions that its tree has are described by their
    /// elements and the others as "no position", each in its place: the
    /// copy's header still counts forty, and the tree it shares with its
    /// original has the thirty that were not removed. A snapshot walks to
    /// the same words, and the original, which is sound, to none of them.
    @Test func aPositionTheTreeDoesNotHaveIsDescribedAsThat() throws {
        let database = try hazard()
        let walk = try StructureWalk.describe(try copy(in: database))
        let elements = (10..<40).map { "uint(\($0))" } + Array(repeating: "no position", count: 10)
        #expect(walk == "linked[" + elements.joined(separator: ", ") + "](40)")
        #expect(walk.ranges(of: StructureWalk.noPosition).count == 10)

        let snapshot = try database.snapshot()
        let inSnapshot = try #require(try snapshot.rootCursor.readPath([.hashMapGet(.value, sha1("copy"))]))
        #expect(try StructureWalk.describe(inSnapshot) == walk)

        let original = try #require(try database.rootCursor.readPath([.hashMapGet(.value, sha1("original"))]))
        let sound = try StructureWalk.describe(original)
        #expect(sound == "linked[" + (10..<40).map { "uint(\($0))" }.joined(separator: ", ") + "](30)")
        #expect(sound.ranges(of: StructureWalk.noPosition).isEmpty)
    }

    /// A list is described while it lacks no more positions than the walk
    /// allows, 1,024, and one more ends the walk in the error the read
    /// gives: a size gone wild is damage and is reported, not described.
    /// The list is a sound one of forty whose size, the first eight bytes
    /// of its header, is written over.
    @Test func aListThatLacksMoreThanTheWalkAllowsEndsIt() throws {
        let storage = MemoryStorage()
        let database = try Database(creating: storage, hashSize: 20)
        try database.withTransaction { cursor in
            let list = try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("copy").bytes))
            for number in 0..<40 {
                try list.append(.uint(UInt64(number)))
            }
        }
        let sizePtr = try copy(in: database).slot.value
        let most = UInt64(StructureWalk.mostPositionsLacking)

        try writeBytes(storage, bigEndianBytes(40 + most), at: sizePtr)
        let allowed = try StructureWalk.describe(try copy(in: try Database(opening: storage, hashSize: 20)))
        #expect(allowed.ranges(of: StructureWalk.noPosition).count == 1024)
        #expect(allowed.hasSuffix("no position](1064)"))

        try writeBytes(storage, bigEndianBytes(40 + most + 1), at: sizePtr)
        let wild = try copy(in: try Database(opening: storage, hashSize: 20))
        #expect(throws: XitDBError.invalidBTreeNode) { try StructureWalk.describe(wild) }
    }

    // MARK: A read that is refused, described where the walk is asked to

    /// The cursor at what the root map has under a name.
    private func value(_ name: String, in database: Database) throws -> Cursor<ReadOnly> {
        try #require(try database.rootCursor.readPath([.hashMapGet(.value, sha1(name))]))
    }

    /// A sorted set whose walk is refused, made by hand: a sound set of the
    /// keys a, b and c, and beside it room for two branch nodes. The first
    /// is its own child, which no walk gets to the bottom of. The second
    /// has the set's own leaf as its first child and the first node as its
    /// second, so that a walk gives three keys and is then refused.
    ///
    /// Without being asked, the walk ends in the error, as it always did.
    /// Asked, it describes the refusal in place, after the elements it was
    /// given, and the count beside them says how many the header has; a
    /// snapshot walks to the same words; and a sound set is described the
    /// same whether the walk is asked or not.
    @Test func aSortedWalkThatIsRefusedIsDescribedWhereAsked() throws {
        let storage = MemoryStorage()
        let database = try Database(creating: storage, hashSize: 20)
        try database.withTransaction { cursor in
            let root = try HashMap(cursor)
            let set = try SortedSet(try root.putCursor(forHash: sha1("set").bytes))
            for key in ["a", "b", "c"] {
                try set.insert(Array(key.utf8))
            }
            try root.put(.bytes(zeros(2 * 418)), forHash: sha1("room").bytes)
        }
        let sound = "sorted set[bytes(1: 61), bytes(1: 62), bytes(1: 63)](3)"
        #expect(try StructureWalk.describe(try value("set", in: database)) == sound)
        #expect(try StructureWalk.describe(try value("set", in: database), describingRefusedReads: true) == sound)

        let header = try value("set", in: database).slot.value
        let leaf = try database.reader.bTreeHeader(at: header).rootPtr
        // past the eight bytes of the room's length
        let itsOwnChild = try value("room", in: database).slot.value + 8
        let leafThenThat = itsOwnChild + 418
        // A sorted branch: its kind and how many children, sixteen child
        // slots, sixteen separators from byte 146, sixteen counts from 290.
        var first = zeros(418)
        first[0] = 1
        first[1] = 1
        first.replaceSubrange(2..<11, with: slotBytes(Slot(value: itsOwnChild, tag: .index)))
        first.replaceSubrange(290..<298, with: bigEndianBytes(3))
        try writeBytes(storage, first, at: itsOwnChild)
        var second = zeros(418)
        second[0] = 1
        second[1] = 2
        second.replaceSubrange(2..<11, with: slotBytes(Slot(value: leaf, tag: .index)))
        second.replaceSubrange(11..<20, with: slotBytes(Slot(value: itsOwnChild, tag: .index)))
        // the second child's separator: the short key d
        second.replaceSubrange(155..<164, with: [0x07, 0x64] + zeros(7))
        second.replaceSubrange(290..<298, with: bigEndianBytes(3))
        second.replaceSubrange(298..<306, with: bigEndianBytes(3))
        try writeBytes(storage, second, at: leafThenThat)

        // The set's header: its size, then where its root is.
        try writeBytes(storage, bigEndianBytes(3) + bigEndianBytes(itsOwnChild), at: header)
        var damaged = try Database(opening: storage, hashSize: 20)
        #expect(throws: XitDBError.invalidBTreeNode) { try StructureWalk.describe(try value("set", in: damaged)) }
        var walk = try StructureWalk.describe(try value("set", in: damaged), describingRefusedReads: true)
        #expect(walk == "sorted set[refused: invalidBTreeNode](3 counted, 0 given)")
        #expect(walk.ranges(of: StructureWalk.refusedRead).count == 1)
        #expect(walk.ranges(of: StructureWalk.countedAndGiven).count == 1)

        try writeBytes(storage, bigEndianBytes(6) + bigEndianBytes(leafThenThat), at: header)
        damaged = try Database(opening: storage, hashSize: 20)
        #expect(throws: XitDBError.invalidBTreeNode) { try StructureWalk.describe(try value("set", in: damaged)) }
        walk = try StructureWalk.describe(try value("set", in: damaged), describingRefusedReads: true)
        #expect(
            walk
                == "sorted set[bytes(1: 61), bytes(1: 62), bytes(1: 63), refused: invalidBTreeNode](6 counted, 3 given)"
        )
        #expect(walk.ranges(of: StructureWalk.refusedRead).count == 1)

        let inSnapshot = try #require(
            try damaged.snapshot().rootCursor.readPath([.hashMapGet(.value, sha1("set"))]))
        #expect(try StructureWalk.describe(inSnapshot, describingRefusedReads: true) == walk)
        // Everything around it is walked as before: the room's bytes after
        // the set, in the root map's own walk.
        let whole = try StructureWalk.describe(damaged.rootCursor.readOnly, describingRefusedReads: true)
        #expect(whole.ranges(of: StructureWalk.refusedRead).count == 1)
        #expect(whole.contains("bytes(836: "))
    }

    /// A hashed entry whose value slot has a tag no version knows, the byte
    /// 7f written over the tag in the pair, which is the hash, the key slot
    /// and the value slot. Without being asked, the walk ends in the error.
    /// Asked, it describes that entry as refused and the other one as it
    /// is, and a snapshot walks to the same words.
    @Test func aHashedEntryWithATagNoVersionKnowsIsDescribedWhereAsked() throws {
        let storage = MemoryStorage()
        let database = try Database(creating: storage, hashSize: 20)
        try database.withTransaction { cursor in
            let root = try HashMap(cursor)
            try root.put(.uint(1), forHash: sha1("one").bytes)
            try root.put(.uint(2), forHash: sha1("two").bytes)
        }
        let soundWalk = try StructureWalk.describe(database.rootCursor.readOnly)
        #expect(soundWalk.contains("entry(empty => uint(1))"))
        #expect(try StructureWalk.describe(database.rootCursor.readOnly, describingRefusedReads: true) == soundWalk)

        let pair = try #require(try database.rootCursor.readPath([.hashMapGet(.kvPair, sha1("one"))])).slot.value
        try writeBytes(storage, [0x7f], at: pair + 20 + 9)
        let damaged = try Database(opening: storage, hashSize: 20)
        #expect(throws: XitDBError.invalidEnumTag) { try StructureWalk.describe(damaged.rootCursor.readOnly) }
        let walk = try StructureWalk.describe(damaged.rootCursor.readOnly, describingRefusedReads: true)
        #expect(walk == soundWalk.replacing("entry(empty => uint(1))", with: "entry(refused: invalidEnumTag)"))
        #expect(walk.ranges(of: StructureWalk.refusedRead).count == 1)
        #expect(walk.contains("entry(empty => uint(2))"))
        #expect(
            try StructureWalk.describe(try damaged.snapshot().rootCursor, describingRefusedReads: true) == walk)
    }
}
