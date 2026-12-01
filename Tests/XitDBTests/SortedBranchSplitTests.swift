import Testing

@testable import XitDB

/// The bytes a sorted branch's split writes (brief 39, entry 1). When a
/// branch of a sorted map or set takes its 17th child it becomes two, and
/// the separator between them moves up. Since `88c63db` the original
/// leaves the new right-hand branch's first separator slot empty, where it
/// wrote a copy of the separator that moves up, and the port writes what
/// the original writes. Nothing reads that slot, so each reads the other's
/// files; the bytes are the file's, which is why they are held here by
/// value, beside the suite's own fixtures.
///
/// A leaf splits at its 17th entry into eight and nine, so with keys in
/// ascending order a branch has its 17th child at the 137th key: the first
/// split of a branch there is, on a map and on a set alike.
@Suite struct SortedBranchSplitTests {
    /// The key at a place, short enough to be held in a slot: `k00064`.
    private static func key(_ index: Int) -> [UInt8] {
        Array("k\(String(repeating: "0", count: 5 - String(index).count))\(index)".utf8)
    }

    /// A key's slot as a separator holds it: the short bytes' tag, the
    /// key, and zeros to nine bytes.
    private static func separatorBytes(_ index: Int) -> [UInt8] {
        let key = key(index)
        return [0x07] + key + zeros(8 - key.count)
    }

    /// A sorted map, or set, of the first `count` keys in ascending order,
    /// in a storage of a kind, with where its tree's header is.
    private static func sorted(
        _ count: Int, asSet: Bool, _ kind: StorageKind
    ) throws -> (subject: StorageUnderTest, database: Database, header: UInt64) {
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...50).map { UInt64($0) }))
        try database.withTransaction { cursor in
            let slot = try HashMap(cursor).putCursor(forHash: sha1("sorted").bytes)
            if asSet {
                let set = try SortedSet(slot)
                for index in 0..<count { try set.insert(key(index)) }
            } else {
                let map = try SortedMap(slot)
                for index in 0..<count { try map.put(.uint(UInt64(index)), forKey: key(index)) }
            }
        }
        let header = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("sorted"))])).value
        return (subject, database, header)
    }

    /// With 136 keys the root is one branch of sixteen leaves and no branch
    /// has split. The 137th key splits it: the root has two children, a
    /// branch of eight and a branch of nine, with `k00064` between them in
    /// the root; and the right-hand branch's first separator slot is nine
    /// zero bytes, where the old rule had the bytes of `k00064` again. Its
    /// other separators are its children's first keys, as before.
    @Test(arguments: StorageKind.allCases, [false, true])
    func theRightHalfsFirstSeparatorIsLeftEmpty(kind: StorageKind, asSet: Bool) throws {
        let before = try Self.sorted(136, asSet: asSet, kind)
        let oneBranch = try before.database.reader.sortedNode(
            at: try before.database.reader.bTreeHeader(at: before.header).rootPtr)
        #expect(oneBranch.kind == .branch)
        #expect(oneBranch.num == 16)

        let (subject, database, header) = try Self.sorted(137, asSet: asSet, kind)
        let rootPtr = try database.reader.bTreeHeader(at: header).rootPtr
        let root = try database.reader.sortedNode(at: rootPtr)
        #expect(root.kind == .branch)
        #expect(root.num == 2)
        let left = try database.reader.sortedNode(at: root.child(0).value)
        let right = try database.reader.sortedNode(at: root.child(1).value)
        #expect(left.kind == .branch && left.num == 8)
        #expect(right.kind == .branch && right.num == 9)

        // The separator that moved up, in the root.
        #expect(try readBytes(subject.storage, at: rootPtr + 146 + 9, count: 9) == Self.separatorBytes(64))
        // The right half's first separator slot: 146 bytes into its block.
        let rightPtr = root.child(1).value
        #expect(try readBytes(subject.storage, at: rightPtr + 146, count: 9) == zeros(9))
        #expect(right.separator(0).isEmpty)
        // Its other eight are its children's first keys: every eighth key.
        for index in 1..<9 {
            #expect(
                try readBytes(subject.storage, at: rightPtr + 146 + 9 * UInt64(index), count: 9)
                    == Self.separatorBytes(64 + 8 * index), "separator \(index)")
        }
        // The left half's first slot is empty as it was: a root's first
        // separator always was.
        #expect(try readBytes(subject.storage, at: root.child(0).value + 146, count: 9) == zeros(9))
        #expect(try readBytes(subject.storage, at: rootPtr + 146, count: 9) == zeros(9))
    }

    /// Every later split of a branch does the same: with five hundred keys
    /// no branch of the tree but those that were never a right half has
    /// anything in its first separator slot, and every key is found, by
    /// its place and by itself.
    @Test(arguments: [false, true])
    func everyLaterSplitLeavesItEmptyAndEveryKeyIsFound(asSet: Bool) throws {
        let (_, database, header) = try Self.sorted(500, asSet: asSet, .memory)
        var branches = 0
        var pending = [try database.reader.bTreeHeader(at: header).rootPtr]
        while let position = pending.popLast() {
            let node = try database.reader.sortedNode(at: position)
            guard node.kind == .branch else { continue }
            branches += 1
            #expect(node.separator(0).isEmpty)
            for index in 0..<Int(node.num) { pending.append(node.child(index).value) }
        }
        #expect(branches >= 5)

        let cursor = try #require(try HashMap(database.rootCursor.readOnly).cursor(forHash: sha1("sorted").bytes))
        if asSet {
            let set = try SortedSet(cursor)
            #expect(try set.count == 500)
            for index in 0..<500 {
                #expect(try set.contains(Self.key(index)))
                #expect(try set.rank(of: Self.key(index)) == UInt64(index))
            }
        } else {
            let map = try SortedMap(cursor)
            #expect(try map.count == 500)
            for index in 0..<500 {
                #expect(try #require(try map.cursor(forKey: Self.key(index))).readUInt64() == UInt64(index))
                #expect(try map.rank(of: Self.key(index)) == UInt64(index))
            }
        }
    }

    /// A file written under the old rule has a key in that slot, and stays
    /// a sound file: every key is read, the map takes a put and a remove,
    /// and the compactor copies the slot as it finds it, so the copy has
    /// the old bytes there too. The slot is put back by hand to what the
    /// original wrote before `88c63db`.
    @Test(arguments: StorageKind.allCases)
    func aFileOfTheOldRuleIsReadAndItsSlotIsCopied(kind: StorageKind) throws {
        let (subject, sound, header) = try Self.sorted(137, asSet: false, kind)
        let rootPtr = try sound.reader.bTreeHeader(at: header).rootPtr
        let rightPtr = try sound.reader.sortedNode(at: rootPtr).child(1).value
        try writeBytes(subject.storage, Self.separatorBytes(64), at: rightPtr + 146)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil,
            random: FixedRandom((100...150).map { UInt64($0) }))

        let map = try SortedMap(
            try #require(try HashMap(database.rootCursor.readOnly).cursor(forHash: sha1("sorted").bytes)))
        for index in 0..<137 {
            #expect(try #require(try map.cursor(forKey: Self.key(index))).readUInt64() == UInt64(index))
            #expect(try map.rank(of: Self.key(index)) == UInt64(index))
        }
        var walked = 0
        var iterator = try map.iterator(fromKey: Self.key(64))
        while try iterator.next() != nil { walked += 1 }
        #expect(walked == 73)

        // The compactor copies all sixteen separator slots as they are.
        var offsets = MemoryOffsetMap()
        let targetSubject = try StorageUnderTest(kind)
        let target = try database.compact(into: targetSubject.storage, fileID: 9, offsetMap: &offsets)
        let copySlot = try #require(try target.rootCursor.readPathSlot([.hashMapGet(.value, sha1("sorted"))]))
        let copyRoot = try target.reader.bTreeHeader(at: copySlot.value).rootPtr
        let copyRight = try target.reader.sortedNode(at: copyRoot).child(1).value
        #expect(try readBytes(targetSubject.storage, at: copyRight + 146, count: 9) == Self.separatorBytes(64))

        // And the file goes on being written: a put into the right half
        // and a remove from it, each found afterwards.
        try database.withTransaction { cursor in
            let writable = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("sorted").bytes))
            try writable.put(.uint(1000), forKey: Array("k00100x".utf8))
            #expect(try writable.remove(forKey: Self.key(70)))
        }
        let after = try SortedMap(
            try #require(try HashMap(database.rootCursor.readOnly).cursor(forHash: sha1("sorted").bytes)))
        #expect(try after.count == 137)
        #expect(try #require(try after.cursor(forKey: Array("k00100x".utf8))).readUInt64() == 1000)
        #expect(try after.cursor(forKey: Self.key(70)) == nil)
    }
}
