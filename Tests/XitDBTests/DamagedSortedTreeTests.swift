import Testing

@testable import XitDB

/// A sorted map whose tree does not hold what its header or its branches
/// say, through every operation and the three iterators, on every storage.
/// Each must end in ``XitDBError/invalidBTreeNode`` where a count, a rank or
/// an index is used against a node that cannot satisfy it, in
/// ``XitDBError/endOfStream`` where a key record reaches past the file, and
/// never trap. The companion of `DamagedTreeTests` for the sorted tree.
@Suite struct DamagedSortedTreeTests {
    /// Forty keys "k00" to "k39", put in order: a root branch over four
    /// leaves of 8, 8, 8 and 16, in key order.
    private struct Subject {
        let subject: StorageUnderTest
        let database: Database
        let headerPtr: UInt64
        let rootPtr: UInt64

        init(_ kind: StorageKind, keys: [[UInt8]] = (0..<40).map { Subject.key($0) }) throws {
            subject = try StorageUnderTest(kind)
            database = try Database(
                storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
                random: FixedRandom((1...50).map { UInt64($0) }))
            try database.withTransaction { cursor in
                let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
                for (index, key) in keys.enumerated() {
                    try map.put(.uint(UInt64(index)), forKey: key)
                }
            }
            let slot = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("map"))]))
            headerPtr = slot.value
            rootPtr = try database.reader.bTreeHeader(at: headerPtr).rootPtr
        }

        static func key(_ index: Int) -> [UInt8] {
            Array("k\(index < 10 ? "0" : "")\(index)".utf8)
        }

        /// Damages the file and opens the database again on it.
        func damaged(_ bytes: [UInt8], at position: UInt64) throws -> Database {
            try writeBytes(subject.storage, bytes, at: position)
            return try Database(
                storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
        }
    }

    /// A sentinel that rolls a transaction back after one operation.
    private struct Rollback: Error {}

    /// Runs every operation of the map, each in a transaction of its own
    /// that is rolled back afterwards, so that each meets the same damage,
    /// and returns which of them failed and how. A key or an index that is
    /// not there is `keyNotFound`, which is not damage.
    private func failing(_ database: Database) throws -> [String: XitDBError] {
        var failed: [String: XitDBError] = [:]
        func attempt(_ name: String, _ body: (SortedMap<ReadWrite>) throws -> Void) {
            do {
                try database.withTransaction { cursor in
                    let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
                    try body(map)
                    throw Rollback()
                }
            } catch is Rollback {
                // the operation went through
            } catch let error as XitDBError where error == .keyNotFound {
                // a key or an index that is not there: not damage
            } catch let error as XitDBError {
                failed[name] = error
            } catch {
                Issue.record("\(name) raised \(error)")
            }
        }
        func walk(_ iterator: inout CollectionIterator) throws {
            while let entry = try iterator.next() {
                _ = try entry.readEntry()
            }
        }
        let first = Subject.key(5)
        let last = Subject.key(35)
        let missing = Array("k99".utf8)
        attempt("get first") { _ = try $0.cursor(forKey: first) }
        attempt("get last") { _ = try $0.cursor(forKey: last) }
        attempt("get missing") { _ = try $0.cursor(forKey: missing) }
        attempt("put first") { try $0.put(.uint(1), forKey: first) }
        attempt("put last") { try $0.put(.uint(1), forKey: last) }
        attempt("put new first") { try $0.put(.uint(1), forKey: Array("k005".utf8)) }
        attempt("put new last") { try $0.put(.uint(1), forKey: missing) }
        attempt("get index 0") { _ = try $0.entry(at: 0) }
        attempt("get index 24") { _ = try $0.entry(at: 24) }
        attempt("get index -1") { _ = try $0.entry(at: -1) }
        attempt("get index 50") { _ = try $0.entry(at: 50) }
        attempt("remove first") { try $0.remove(forKey: first) }
        attempt("remove last") { try $0.remove(forKey: last) }
        attempt("remove missing") { try $0.remove(forKey: missing) }
        attempt("rank first") { _ = try $0.rank(of: first) }
        attempt("rank last") { _ = try $0.rank(of: last) }
        attempt("rank missing") { _ = try $0.rank(of: missing) }
        attempt("iterate") {
            var iterator = try $0.iterator()
            try walk(&iterator)
        }
        attempt("iterate from index 0") {
            var iterator = try $0.iterator(fromIndex: 0)
            try walk(&iterator)
        }
        attempt("iterate from index 24") {
            var iterator = try $0.iterator(fromIndex: 24)
            try walk(&iterator)
        }
        attempt("iterate from index -1") {
            var iterator = try $0.iterator(fromIndex: -1)
            try walk(&iterator)
        }
        attempt("iterate from index 50") {
            var iterator = try $0.iterator(fromIndex: 50)
            try walk(&iterator)
        }
        attempt("iterate from first") {
            var iterator = try $0.iterator(fromKey: first)
            try walk(&iterator)
        }
        attempt("iterate from last") {
            var iterator = try $0.iterator(fromKey: last)
            try walk(&iterator)
        }
        attempt("iterate from missing") {
            var iterator = try $0.iterator(fromKey: missing)
            try walk(&iterator)
        }
        return failed
    }

    /// The same names with every error `invalidBTreeNode`.
    private func invalid(_ names: Set<String>) -> [String: XitDBError] {
        Dictionary(uniqueKeysWithValues: names.map { ($0, XitDBError.invalidBTreeNode) })
    }

    /// A sound map raises nothing but `keyNotFound` for what is not there,
    /// which `failing` does not count, and its leaves are as described.
    @Test(arguments: StorageKind.allCases)
    func theSoundMapRaisesNothing(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let root = try subject.database.reader.sortedNode(at: subject.rootPtr)
        #expect(root.kind == .branch)
        #expect(root.num == 4)
        #expect((0..<4).map { root.counts[$0] } == [8, 8, 8, 16])
        #expect(try failing(subject.database).isEmpty)
        var count = 0
        try subject.database.withTransaction { cursor in
            let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
            #expect(try map.count == 40)
            #expect(try map.entry(at: 40) == nil)
            #expect(try map.entry(at: -41) == nil)
            var iterator = try map.iterator()
            while let entry = try iterator.next() {
                #expect(try entry.readEntry().value.readUInt64() == UInt64(count))
                count += 1
            }
        }
        #expect(count == 40)
    }

    /// The root is a branch that says it has no children.
    @Test(arguments: StorageKind.allCases)
    func aBranchWithNoChildren(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged([0], at: subject.rootPtr + 1)
        // Every search and every descent by rank meets the root first. The
        // plain walk goes by the slots, not the count, as Zig's does; the
        // four leaves are still there.
        let failed = try failing(database)
        #expect(
            failed
                == invalid([
                    "get first", "get last", "get missing", "put first", "put last", "put new first", "put new last",
                    "get index 0", "get index 24", "get index -1", "remove first", "remove last", "remove missing",
                    "rank first", "rank last", "rank missing", "iterate from index 0", "iterate from index 24",
                    "iterate from index -1", "iterate from first", "iterate from last", "iterate from missing",
                ]))
    }

    /// The compactor refuses a branch with no children, the root or a node
    /// below it, as the original's does since `88c63db`; until then both
    /// copied one as they found it. The node below is a leaf turned into
    /// such a branch by its two header bytes.
    @Test(arguments: StorageKind.allCases)
    func theCompactorRefusesABranchWithNoChildren(kind: StorageKind) throws {
        for index in [nil, 0, 2] {
            let subject = try Subject(kind)
            var position = subject.rootPtr
            if let index {
                position = try subject.database.reader.sortedNode(at: subject.rootPtr).child(index).value
            }
            let database = try subject.damaged([1, 0], at: position)
            var offsets = MemoryOffsetMap()
            #expect(throws: XitDBError.invalidBTreeNode, "child \(index.map(String.init) ?? "none: the root")") {
                _ = try database.compact(into: MemoryStorage(), fileID: 9, offsetMap: &offsets)
            }
        }
    }

    /// The header says the map has a hundred entries; the tree has forty.
    @Test(arguments: StorageKind.allCases)
    func aHeaderLargerThanItsTree(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(bigEndianBytes(100), at: subject.headerPtr)
        // Everything by key works; everything by rank beyond the forty is
        // reported where the leaf runs out. The plain walk and the walk from
        // a key end when the blocks do.
        let failed = try failing(database)
        #expect(failed == invalid(["get index -1", "get index 50", "iterate from index -1", "iterate from index 50"]))
    }

    /// The header says the map is empty; the tree has forty entries.
    @Test(arguments: StorageKind.allCases)
    func aHeaderSmallerThanItsTree(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(bigEndianBytes(0), at: subject.headerPtr)
        // A remove finds the key and cannot count it off the header. An
        // index names nothing, which is not damage, and the walks give
        // nothing.
        let failed = try failing(database)
        #expect(failed == invalid(["remove first", "remove last"]))
    }

    /// The header says the map has as many entries as a number can hold.
    @Test(arguments: StorageKind.allCases)
    func aHeaderAtTheLargestSize(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(bigEndianBytes(UInt64.max), at: subject.headerPtr)
        // A size that cannot grow is damage whatever the key: every put is
        // reported, before the tree is written to (C4). No file has room
        // for that many entries, so every read is refused by the size, as
        // `invalidCount`, before it reads the tree. The removes work,
        // counting down: a write reads the header as it did.
        let failed = try failing(database)
        var expected = invalid(["put first", "put last", "put new first", "put new last"])
        for read in [
            "get first", "get last", "get missing", "get index 0", "get index 24", "get index -1", "get index 50",
            "rank first", "rank last", "rank missing", "iterate", "iterate from index 0", "iterate from index 24",
            "iterate from index -1", "iterate from index 50", "iterate from first", "iterate from last",
            "iterate from missing",
        ] {
            expected[read] = .invalidCount
        }
        #expect(failed == expected)
        // nothing is written by a put that is reported
        do {
            try database.withTransaction { cursor in
                let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
                let length = try subject.subject.storage.length
                #expect(throws: XitDBError.invalidBTreeNode) { try map.put(.uint(1), forKey: Subject.key(5)) }
                #expect(throws: XitDBError.invalidBTreeNode) { try map.put(.uint(1), forKey: Array("k99".utf8)) }
                #expect(throws: XitDBError.invalidBTreeNode) { try map.putCursor(forKey: Subject.key(5)) }
                #expect(try subject.subject.storage.length == length)
                throw Rollback()
            }
        } catch is Rollback {}
    }

    /// The root's counts add up past what a number holds: its first is the
    /// largest number. A put that writes the root again with that count
    /// kept, one into the last child, sums it and is reported; a put into
    /// the first child writes the child's own count in its place and goes
    /// through, as does a remove, which counts down. Every rank falls in
    /// the first child by that count, and is reported by the leaf's bound
    /// unless it is one the leaf has. The rank of a key beyond the first
    /// child, and the walk from such a key, sum the counts before it and
    /// are reported by the call itself rather than giving a rank that
    /// wrapped (C3).
    @Test(arguments: StorageKind.allCases)
    func countsThatAddUpPastTheLargestNumber(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(bigEndianBytes(UInt64.max), at: subject.rootPtr + 290)
        let failed = try failing(database)
        #expect(
            failed
                == invalid([
                    "put last", "put new last", "get index 24", "get index -1", "iterate from index 24",
                    "iterate from index -1", "rank last", "rank missing", "iterate from last", "iterate from missing",
                ]))
        // A key in the first child sums nothing; one in the second child
        // sums the first count and its own place in the leaf, which is one
        // too many. The error comes from the call, not from a later read.
        let root = try HashMap(database.rootCursor.readOnly)
        let map = try SortedMap(try #require(try root.cursor(forHash: sha1("map").bytes)))
        #expect(try map.rank(of: Subject.key(5)) == 5)
        #expect(throws: XitDBError.invalidBTreeNode) { try map.rank(of: Subject.key(10)) }
        #expect(throws: XitDBError.invalidBTreeNode) { try map.rank(of: Array("k1".utf8)) }
        #expect(throws: XitDBError.invalidBTreeNode) { try map.iterator(fromKey: Subject.key(10)) }
        var fromFirst = try map.iterator(fromKey: Subject.key(5))
        #expect(try fromFirst.next()?.readEntry().value.readUInt64() == 5)
    }

    /// The root's count for its first child is zero.
    @Test(arguments: StorageKind.allCases)
    func aCountOfZeroForAChildWithEntries(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(bigEndianBytes(0), at: subject.rootPtr + 290)
        // Removing from that child cannot count it down. The ranks of the
        // other children are off by eight, which the last leaf's own count
        // catches at the end: the counts now add up to thirty-two. An index
        // beyond the header's forty names nothing before any descent.
        let failed = try failing(database)
        #expect(failed == invalid(["remove first", "get index -1", "iterate from index -1"]))
        // a search by key does not use the counts
        try database.withTransaction { cursor in
            let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
            #expect(try map.rank(of: Subject.key(10)) == 2)
            #expect(try #require(try map.cursor(forKey: Subject.key(10))).readUInt64() == 10)
        }
    }

    /// The root's last child is not a node but a number, which happens to
    /// be where the first leaf is, so that taking it for a node would read a
    /// sound leaf and go on. Whatever a search or a descent by rank leads
    /// to the last child is reported, a rank that the first leaf could
    /// satisfy included. A walk that reaches it gives the number as an
    /// entry, as Zig's does, which reads as no pair.
    @Test(arguments: StorageKind.allCases)
    func aChildThatIsNotANode(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let firstLeaf = try subject.database.reader.sortedNode(at: subject.rootPtr).children[0].value
        let database = try subject.damaged(
            slotBytes(Slot(value: firstLeaf, tag: .uint)), at: subject.rootPtr + 2 + 3 * 9)
        let failed = try failing(database)
        var expected = invalid([
            "get last", "get missing", "put last", "put new last", "get index 24", "get index -1", "remove last",
            "remove missing", "rank last", "rank missing", "iterate from index 24", "iterate from index -1",
            "iterate from last", "iterate from missing",
        ])
        for walk in ["iterate", "iterate from index 0", "iterate from first"] {
            expected[walk] = .unexpectedTag
        }
        #expect(failed == expected)
    }

    /// The root's first child points back at the root.
    @Test(arguments: StorageKind.allCases)
    func aBranchPointingAtItsAncestor(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(
            slotBytes(Slot(value: subject.rootPtr, tag: .index)), at: subject.rootPtr + 2)
        // Whatever goes through the first child goes round until the
        // height a tree can have is passed. The other children are fine.
        let failed = try failing(database)
        #expect(
            failed
                == invalid([
                    "get first", "put first", "put new first", "get index 0", "remove first", "rank first", "iterate",
                    "iterate from index 0", "iterate from first",
                ]))
    }

    /// A separator that is not a key: the root's third separator, which
    /// the binary search over four compares first for every key, is a
    /// number.
    @Test(arguments: StorageKind.allCases)
    func aSeparatorThatIsNotAKey(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(
            slotBytes(Slot(value: 7, tag: .uint)), at: subject.rootPtr + 146 + 2 * 9)
        let failed = try failing(database)
        let expected = Dictionary(
            uniqueKeysWithValues: [
                "get first", "get last", "get missing", "put first", "put last", "put new first", "put new last",
                "remove first", "remove last", "remove missing", "rank first", "rank last", "rank missing",
                "iterate from first", "iterate from last", "iterate from missing",
            ].map { ($0, XitDBError.unexpectedTag) })
        #expect(failed == expected)
    }

    /// A key record whose length reaches past the end of the file is
    /// reported before any of it is compared. The map's keys are long
    /// enough to be records; the length of the one in the middle of the
    /// first leaf is damaged.
    @Test(arguments: StorageKind.allCases)
    func aKeyRecordPastTheFile(kind: StorageKind) throws {
        let keys = (0..<40).map { Array("a long key that is a record \($0 < 10 ? "0" : "")\($0)".utf8) }
        let subject = try Subject(kind, keys: keys)
        let firstLeaf = try subject.database.reader.sortedNode(at: subject.rootPtr).children[0].value
        let leaf = try subject.database.reader.sortedNode(at: firstLeaf)
        let entry = try subject.database.reader.sortedEntryPair(leaf.entries[4])
        #expect(entry.keySlot.tag == .bytes)
        let database = try subject.damaged(bigEndianBytes(UInt64.max - 8), at: entry.keySlot.value)

        // The leaf search of the first leaf meets the fourth entry for a key
        // below it or at it; a key beyond the first leaf never reads it.
        try database.withTransaction { cursor in
            let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
            #expect(throws: XitDBError.endOfStream) { try map.cursor(forKey: keys[4]) }
            #expect(throws: XitDBError.endOfStream) { try map.cursor(forKey: keys[0]) }
            #expect(throws: XitDBError.endOfStream) { try map.rank(of: keys[4]) }
            #expect(throws: XitDBError.endOfStream) { try map.put(.uint(1), forKey: keys[4]) }
            #expect(throws: XitDBError.endOfStream) { try map.remove(forKey: keys[4]) }
            #expect(throws: XitDBError.endOfStream) { try map.iterator(fromKey: keys[4]) }
            #expect(try #require(try map.cursor(forKey: keys[20])).readUInt64() == 20)
            // the walks read the key itself only through its cursor, which
            // refuses the length before reading
            var iterator = try map.iterator()
            var count = 0
            while let entry = try iterator.next() {
                let pair = try entry.readEntry()
                if count == 4 {
                    #expect(throws: XitDBError.streamTooLong) { try pair.key.readBytes(maxCount: 100) }
                } else {
                    #expect(try pair.key.readBytes(maxCount: 100) == keys[count])
                }
                count += 1
            }
            #expect(count == 40)
        }
    }

    /// A key slot that points so close to the end of the file that the
    /// record's length is cut: the fourth entry of the first leaf, which
    /// every search of that leaf compares first. The reads go without a
    /// transaction, which would append to the file and lengthen it.
    @Test(arguments: StorageKind.allCases)
    func aKeySlotAtTheEndOfTheFile(kind: StorageKind) throws {
        let keys = (0..<40).map { Array("a long key that is a record \($0 < 10 ? "0" : "")\($0)".utf8) }
        let subject = try Subject(kind, keys: keys)
        let firstLeaf = try subject.database.reader.sortedNode(at: subject.rootPtr).children[0].value
        let leaf = try subject.database.reader.sortedNode(at: firstLeaf)
        let entry = leaf.entries[4]
        #expect(entry.tag == .sortedKvPair)
        let length = try subject.subject.storage.length
        // the pair record starts with its key slot
        let database = try subject.damaged(slotBytes(Slot(value: length - 4, tag: .bytes)), at: entry.value)
        let root = try HashMap(database.rootCursor.readOnly)
        let map = try SortedMap(try #require(try root.cursor(forHash: sha1("map").bytes)))
        #expect(throws: XitDBError.endOfStream) { try map.cursor(forKey: keys[0]) }
        #expect(throws: XitDBError.endOfStream) { try map.rank(of: keys[4]) }
        #expect(throws: XitDBError.endOfStream) { try map.iterator(fromKey: keys[7]) }
        #expect(try #require(try map.cursor(forKey: keys[20])).readUInt64() == 20)
    }

    /// A storage that gives nothing for the second chunk of a long key, or
    /// for its first read, while its length still promises the whole
    /// record: the comparison reports the end of the stream rather than
    /// reading on, or taking the length from an empty buffer.
    @Test(arguments: StorageKind.allCases)
    func aStorageThatEndsBeforeItsLength(kind: StorageKind) throws {
        let long = [UInt8](repeating: 0x61, count: 300)
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...50).map { UInt64($0) }))
        var keyPtr: UInt64 = 0
        try database.withTransaction { cursor in
            let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
            try map.put(.uint(1), forKey: long)
            keyPtr = try #require(try map.entry(forKey: long)).key.slot.value
        }
        // the first chunk, the length and 248 bytes of the key, is there;
        // the second is not
        let faulty = FaultInjectingStorage(subject.storage, faults: [.readNothing((keyPtr + 256)..<(keyPtr + 308))])
        let damaged = try Database(storage: faulty, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
        let root = try HashMap(damaged.rootCursor.readOnly)
        let map = try SortedMap(try #require(try root.cursor(forHash: sha1("map").bytes)))
        #expect(throws: XitDBError.endOfStream) { try map.cursor(forKey: long) }
        #expect(throws: XitDBError.endOfStream) { try map.rank(of: long) }
        // a key that differs within the first chunk is placed without the rest
        #expect(try map.rank(of: [0x60]) == 0)
        #expect(try map.rank(of: [0x62]) == 1)

        // nothing at all for the first read, which holds the length
        let silent = FaultInjectingStorage(subject.storage, faults: [.readNothing(keyPtr..<(keyPtr + 1))])
        let unread = try Database(storage: silent, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
        let unreadMap = try SortedMap(
            try #require(try HashMap(unread.rootCursor.readOnly).cursor(forHash: sha1("map").bytes)))
        #expect(throws: XitDBError.endOfStream) { try unreadMap.cursor(forKey: long) }
        #expect(throws: XitDBError.endOfStream) { try unreadMap.rank(of: [0x60]) }
    }

    /// A crafted file where a sorted leaf's entry is a hashed pair, the
    /// kind a hash map holds: a put of its key in a later transaction copies
    /// the pair, as it does any pair from a past moment, and the copy keeps
    /// the pair's hash, as Zig's does.
    @Test(arguments: StorageKind.allCases)
    func aHashedPairInASortedLeafKeepsItsHash(kind: StorageKind) throws {
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...50).map { UInt64($0) }))
        let key = Array("k".utf8)
        try database.withTransaction { cursor in
            let root = try HashMap(cursor)
            // a hash map's pair whose key slot holds the key's bytes
            let map = try HashMap(try root.putCursor(forHash: sha1("map").bytes))
            try map.put(.uint(1), forHash: sha1("k").bytes)
            try map.putKey(.bytes(key), forHash: sha1("k").bytes)
            let sorted = try SortedMap(try root.putCursor(forHash: sha1("sorted").bytes))
            try sorted.put(.uint(2), forKey: key)
        }
        let pair = try #require(
            try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("map")), .hashMapGet(.kvPair, sha1("k"))]))
        #expect(pair.tag == .kvPair)
        let header = try database.reader.bTreeHeader(
            at: try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("sorted"))])).value)
        // the sorted leaf's one entry becomes that pair
        try writeBytes(subject.storage, slotBytes(pair), at: header.rootPtr + 2)

        let crafted = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
        try crafted.withTransaction { cursor in
            let sorted = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("sorted").bytes))
            try sorted.put(.uint(3), forKey: key)
        }
        let copied = try #require(
            try crafted.rootCursor.readPathSlot([
                .hashMapGet(.value, sha1("sorted")), .sortedMapGet(.kvPair, SortedKey(key)),
            ]))
        #expect(copied.tag == .kvPair)
        #expect(copied.value != pair.value)
        let hashed = try crafted.reader.hashedPair(at: copied.value)
        #expect(hashed.hash == sha1("k"))
        #expect(
            try #require(
                try crafted.rootCursor.readPath([
                    .hashMapGet(.value, sha1("sorted")), .sortedMapGet(.value, SortedKey(key)),
                ])
            ).readUInt64() == 3)
    }

    /// A key record whose length fits the file but reaches past its end by
    /// one byte, through the chunked comparison of a long key.
    @Test(arguments: StorageKind.allCases)
    func aLongKeyRecordCutShort(kind: StorageKind) throws {
        let long = [UInt8](repeating: 0x61, count: 300)
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...50).map { UInt64($0) }))
        var keyPtr: UInt64 = 0
        try database.withTransaction { cursor in
            let map = try SortedMap(try HashMap(cursor).putCursor(forHash: sha1("map").bytes))
            try map.put(.uint(1), forKey: long)
            let pair = try #require(try map.entry(forKey: long))
            keyPtr = try pair.key.slot.value
        }
        // claim one byte more than the file has after the record's length,
        // and read without a transaction, which would append to the file
        let length = try subject.storage.length
        try writeBytes(subject.storage, bigEndianBytes(length - keyPtr - 8 + 1), at: keyPtr)
        let damaged = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
        let root = try HashMap(damaged.rootCursor.readOnly)
        let map = try SortedMap(try #require(try root.cursor(forHash: sha1("map").bytes)))
        #expect(throws: XitDBError.endOfStream) { try map.cursor(forKey: long) }
        #expect(throws: XitDBError.endOfStream) { try map.rank(of: long + [0x61]) }
        // with the length it had, the key is read in two chunks and found
        try writeBytes(subject.storage, bigEndianBytes(300), at: keyPtr)
        #expect(try #require(try map.cursor(forKey: long)).readUInt64() == 1)
        #expect(try map.rank(of: long + [0x61]) == 1)
        #expect(try map.rank(of: long.dropLast()) == 0)
    }
}
