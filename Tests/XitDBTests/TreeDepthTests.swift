import Testing

@testable import XitDB

/// How deep a tree is followed (brief 39, entry 2): 64 nodes, the root the
/// first of them, as the original follows one since `88c63db`
/// (`MAX_BTREE_DEPTH`). A tree whose leaf is the 64th node down is read
/// and written; one whose 64th node is still a branch is refused with
/// ``XitDBError/invalidBTreeNode`` by every read, write and walk. Until
/// then the port read one node more.
///
/// Neither the original nor the port writes a tree this deep, so the two
/// trees here are made by hand: above the one leaf of a small list, and of
/// a small sorted map, a chain of branches of one child each, written into
/// bytes that are committed, with the collection's header led to the top
/// of the chain.
@Suite struct TreeDepthTests {
    /// The two trees a depth is held on.
    enum Tree: String, CaseIterable, CustomTestStringConvertible {
        case linkedArrayList, sortedMap

        var testDescription: String { rawValue }

        /// Where a branch's counts begin: after the two bytes of its kind
        /// and number and its sixteen children, and in a sorted branch
        /// after its sixteen separators too.
        var countsOffset: Int { self == .linkedArrayList ? 146 : 290 }
    }

    /// The five keys of the sorted map, and the numbers under them.
    private static let keys = ["k1", "k2", "k3", "k4", "k5"]

    /// A database with a list of five numbers and a sorted map of five
    /// keys, each a single leaf, and room for nodes made by hand; then the
    /// tree named given `branches` branches of one child above its leaf,
    /// so that its leaf is node `branches + 1` of a descent.
    private static func deepened(_ tree: Tree, branches: Int, _ kind: StorageKind) throws -> Database {
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...50).map { UInt64($0) }))
        try database.withTransaction { cursor in
            let root = try HashMap(cursor)
            let list = try LinkedArrayList(try root.putCursor(forHash: sha1("linkedArrayList").bytes))
            let sorted = try SortedMap(try root.putCursor(forHash: sha1("sortedMap").bytes))
            for (number, key) in keys.enumerated() {
                try list.append(.uint(UInt64(number)))
                try sorted.put(.uint(UInt64(number)), forKey: key)
            }
            // room for a hundred of the larger branch, 418 bytes each
            try root.put(.bytes(zeros(100 * 418)), forHash: sha1("room").bytes)
        }
        let header = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1(tree.rawValue))]))
            .value
        let room = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("room"))])).value
        var next = room + 8
        var below = try database.reader.bTreeHeader(at: header).rootPtr
        for _ in 0..<branches {
            // A branch of one child, which leads to everything below it.
            var node = zeros(tree.countsOffset + 128)
            node[0] = 1
            node[1] = 1
            node.replaceSubrange(2..<11, with: slotBytes(Slot(value: below, tag: .index)))
            node.replaceSubrange(tree.countsOffset..<(tree.countsOffset + 8), with: bigEndianBytes(5))
            try writeBytes(subject.storage, node, at: next)
            below = next
            next += UInt64(node.count)
        }
        try #require(next <= room + 8 + 100 * 418, "the room is too small for the nodes")
        try writeBytes(subject.storage, bigEndianBytes(below), at: header + 8)
        let deep = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
        #expect(try deep.reader.bTreeHeader(at: header).rootPtr == below)
        #expect(try deep.reader.bTreeHeader(at: header).size == 5)
        return deep
    }

    private struct Rollback: Error {}

    /// What each read, write and walk of the tree gives: the operations
    /// that ended with `invalidBTreeNode`, and those that gave another
    /// answer than the five elements have.
    private static func refusals(_ tree: Tree, in database: Database) -> (refused: Set<String>, wrong: Set<String>) {
        var refused: Set<String> = []
        var wrong: Set<String> = []
        func attempt(_ name: String, _ body: (Cursor<ReadWrite>) throws -> Bool) {
            do {
                try database.withTransaction { cursor in
                    let map = try HashMap(cursor)
                    if try !body(try map.putCursor(forHash: sha1(tree.rawValue).bytes)) { wrong.insert(name) }
                    throw Rollback()
                }
            } catch is Rollback {
                // the operation went through
            } catch let error as XitDBError where error == .invalidBTreeNode {
                refused.insert(name)
            } catch {
                wrong.insert(name)
            }
        }
        switch tree {
        case .linkedArrayList:
            attempt("get 0") { try #require(try LinkedArrayList($0).cursor(at: 0)).readUInt64() == 0 }
            attempt("get 4") { try #require(try LinkedArrayList($0).cursor(at: 4)).readUInt64() == 4 }
            attempt("put 2") {
                let list = try LinkedArrayList($0)
                try list.put(.uint(22), at: 2)
                return try #require(try list.cursor(at: 2)).readUInt64() == 22
            }
            attempt("insert 0") {
                let list = try LinkedArrayList($0)
                try list.insert(.uint(9), at: 0)
                return try list.count == 6
            }
            attempt("append") {
                let list = try LinkedArrayList($0)
                try list.append(.uint(5))
                return try #require(try list.cursor(at: 5)).readUInt64() == 5
            }
            attempt("remove 1") {
                let list = try LinkedArrayList($0)
                try list.remove(at: 1)
                return try list.count == 4
            }
            attempt("slice 1 3") {
                let list = try LinkedArrayList($0)
                try list.formSlice(offset: 1, count: 3)
                return try list.count == 3
            }
            // A join measures both trees' heights before it writes.
            attempt("join with itself") {
                let list = try LinkedArrayList($0)
                try list.append(contentsOf: try list.slot)
                return try list.count == 10
            }
            attempt("iterate") {
                var iterator = try LinkedArrayList($0).iterator()
                var numbers: [UInt64] = []
                while let element = try iterator.next() { numbers.append(try element.readUInt64()) }
                return numbers == [0, 1, 2, 3, 4]
            }
            attempt("iterate from 2") {
                var iterator = try LinkedArrayList($0).iterator(fromIndex: 2)
                var numbers: [UInt64] = []
                while let element = try iterator.next() { numbers.append(try element.readUInt64()) }
                return numbers == [2, 3, 4]
            }
        case .sortedMap:
            attempt("get k3") { try #require(try SortedMap($0).cursor(forKey: "k3")).readUInt64() == 2 }
            attempt("get index 4") { try #require(try SortedMap($0).entry(at: 4)).value.readUInt64() == 4 }
            attempt("rank k4") { try SortedMap($0).rank(of: "k4") == 3 }
            attempt("put k3") {
                let sorted = try SortedMap($0)
                try sorted.put(.uint(33), forKey: "k3")
                return try #require(try sorted.cursor(forKey: "k3")).readUInt64() == 33
            }
            attempt("put k0") {
                let sorted = try SortedMap($0)
                try sorted.put(.uint(10), forKey: "k0")
                return try sorted.count == 6
            }
            attempt("remove k2") {
                let sorted = try SortedMap($0)
                return try sorted.remove(forKey: "k2") && sorted.count == 4
            }
            attempt("iterate") {
                var iterator = try SortedMap($0).iterator()
                var count = 0
                while try iterator.next() != nil { count += 1 }
                return count == 5
            }
            attempt("iterate from index 2") {
                var iterator = try SortedMap($0).iterator(fromIndex: 2)
                var count = 0
                while try iterator.next() != nil { count += 1 }
                return count == 3
            }
            attempt("iterate from k4") {
                var iterator = try SortedMap($0).iterator(fromKey: "k4")
                var count = 0
                while try iterator.next() != nil { count += 1 }
                return count == 2
            }
        }
        return (refused, wrong)
    }

    /// Every operation the two trees are tried with.
    private static func all(_ tree: Tree) -> Set<String> {
        switch tree {
        case .linkedArrayList:
            [
                "get 0", "get 4", "put 2", "insert 0", "append", "remove 1", "slice 1 3", "join with itself",
                "iterate",
                "iterate from 2",
            ]
        case .sortedMap:
            [
                "get k3", "get index 4", "rank k4", "put k3", "put k0", "remove k2", "iterate", "iterate from index 2",
                "iterate from k4",
            ]
        }
    }

    /// A tree whose leaf is the 64th node down is as good as any: every
    /// read, write and walk goes through and answers rightly. So is one a
    /// node shallower, and the leaf alone.
    @Test(arguments: Tree.allCases, [0, 1, 62, 63])
    func aTreeOfSixtyFourNodesDownIsReadAndWritten(tree: Tree, branches: Int) throws {
        let database = try Self.deepened(tree, branches: branches, .memory)
        let (refused, wrong) = Self.refusals(tree, in: database)
        #expect(refused == [])
        #expect(wrong == [])
    }

    /// One node more, and every read, write and walk is refused with
    /// `invalidBTreeNode`: the 64th node is a branch. The same deeper
    /// still, and on every kind of storage.
    @Test(arguments: Tree.allCases, [64, 65, 100])
    func aTreeWhoseSixtyFourthNodeIsABranchIsRefused(tree: Tree, branches: Int) throws {
        for kind in StorageKind.allCases {
            let database = try Self.deepened(tree, branches: branches, kind)
            let (refused, wrong) = Self.refusals(tree, in: database)
            #expect(refused == Self.all(tree), "\(kind)")
            #expect(wrong == [], "\(kind)")
        }
    }
}
