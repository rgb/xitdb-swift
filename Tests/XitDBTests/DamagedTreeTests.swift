import Testing

@testable import XitDB

/// A linked array list whose tree does not hold what its header or its
/// branches say, through every operation and the iterator, on every
/// storage. Each must end in ``XitDBError/invalidBTreeNode`` where a count
/// or a rank is used against a node that cannot satisfy it, and never trap.
/// Zig catches the same cases: upstream checks a leaf's bounds in every
/// descent by rank since `274418f`, and the branch with the port's fixes,
/// `fix-findings-v4` as `-v3` before it, returns an error where a count
/// disagrees with its tree (`6551395`). A damaged file produces each, and
/// so can documented operations (finding 23).
@Suite struct DamagedTreeTests {
    /// Forty elements: a root branch over four leaves of 8, 8, 8 and 16.
    private struct Subject {
        let subject: StorageUnderTest
        let database: Database
        let headerPtr: UInt64
        let rootPtr: UInt64

        init(_ kind: StorageKind) throws {
            subject = try StorageUnderTest(kind)
            database = try Database(
                storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
                random: FixedRandom((1...50).map { UInt64($0) }))
            try database.withTransaction { cursor in
                let map = try HashMap(cursor)
                let list = try LinkedArrayList(try map.putCursor(forHash: sha1("list").bytes))
                for index in 0..<40 {
                    try list.append(.uint(UInt64(index)))
                }
                let short = try LinkedArrayList(try map.putCursor(forHash: sha1("short").bytes))
                try short.append(.uint(100))
            }
            let slot = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("list"))]))
            headerPtr = slot.value
            rootPtr = try database.reader.bTreeHeader(at: headerPtr).rootPtr
            #expect(try database.reader.bTreeNode(at: rootPtr).num == 4)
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

    /// Runs every operation of the list, each in a transaction of its own
    /// that is rolled back afterwards, so that each meets the same damage,
    /// and returns which of them raised `invalidBTreeNode`. An index beyond
    /// the header's size is `indexOutOfRange`, which is not damage.
    private func failing(_ database: Database) throws -> Set<String> {
        var failed: Set<String> = []
        func attempt(
            _ name: String, _ body: (inout LinkedArrayList<ReadWrite>, inout LinkedArrayList<ReadWrite>) throws -> Void
        ) {
            do {
                try database.withTransaction { cursor in
                    let map = try HashMap(cursor)
                    var list = try LinkedArrayList(try map.putCursor(forHash: sha1("list").bytes))
                    var short = try LinkedArrayList(try map.putCursor(forHash: sha1("short").bytes))
                    try body(&list, &short)
                    throw Rollback()
                }
            } catch is Rollback {
                // the operation went through
            } catch let error as XitDBError where error == .invalidBTreeNode {
                failed.insert(name)
            } catch let error as XitDBError where error == .indexOutOfRange {
                // an index beyond what the header says: not damage
            } catch {
                Issue.record("\(name) raised \(error)")
            }
        }
        attempt("get 0") { list, _ in _ = try list.cursor(at: 0) }
        attempt("get 24") { list, _ in _ = try list.cursor(at: 24) }
        attempt("get -1") { list, _ in _ = try list.cursor(at: -1) }
        attempt("get 50") { list, _ in _ = try list.cursor(at: 50) }
        attempt("put 0") { list, _ in try list.put(.uint(1), at: 0) }
        attempt("put 50") { list, _ in try list.put(.uint(1), at: 50) }
        attempt("insert 0") { list, _ in try list.insert(.uint(1), at: 0) }
        attempt("insert 50") { list, _ in try list.insert(.uint(1), at: 50) }
        attempt("append") { list, _ in try list.append(.uint(1)) }
        attempt("remove 0") { list, _ in try list.remove(at: 0) }
        attempt("remove 50") { list, _ in try list.remove(at: 50) }
        attempt("slice 0 5") { list, _ in try list.formSlice(offset: 0, count: 5) }
        attempt("slice 45 2") { list, _ in try list.formSlice(offset: 45, count: 2) }
        attempt("slice 20 5") { list, _ in try list.formSlice(offset: 20, count: 5) }
        attempt("concat onto") { list, short in try short.append(contentsOf: try list.slot) }
        attempt("concat") { list, short in try list.append(contentsOf: try short.slot) }
        attempt("iterate") { list, _ in
            var iterator = try list.iterator()
            while try iterator.next() != nil {}
        }
        attempt("iterate from 0") { list, _ in
            var iterator = try list.iterator(fromIndex: 0)
            while try iterator.next() != nil {}
        }
        attempt("iterate from 50") { list, _ in
            var iterator = try list.iterator(fromIndex: 50)
            while try iterator.next() != nil {}
        }
        return failed
    }

    /// A sound list raises nothing but `indexOutOfRange` for the indexes that
    /// do not exist, which `failing` does not count.
    @Test(arguments: StorageKind.allCases)
    func theSoundListRaisesNothing(kind: StorageKind) throws {
        let subject = try Subject(kind)
        var count = 0
        try subject.database.withTransaction { cursor in
            let list = try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes))
            #expect(try list.count == 40)
            #expect(throws: XitDBError.indexOutOfRange) { try list.put(.uint(1), at: 50) }
            #expect(throws: XitDBError.indexOutOfRange) { try list.formSlice(offset: 45, count: 2) }
            var iterator = try list.iterator()
            while let element = try iterator.next() {
                #expect(try element.readUInt64() == UInt64(count))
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
        let failed = try failing(database)
        // The walk of the iterator goes by the slots, not the count, as
        // Zig's does; the four leaves are still there.
        #expect(
            failed == [
                "get 0", "get 24", "get -1", "put 0", "insert 0", "append", "remove 0", "slice 0 5", "slice 20 5",
                "concat onto", "concat", "iterate from 0",
            ])
    }

    /// A branch with no children is refused where a node is read to be
    /// copied or merged and not followed, as the original refuses one
    /// wherever it reads a node since `88c63db`: by the compactor, which
    /// until then copied it as it found it; by a remove, which reads the
    /// neighbour of a leaf it has made thin; and by a join, which reads the
    /// node at the bottom of the taller tree's spine. Each is the root's
    /// leaf turned into such a branch by its two header bytes; nothing is
    /// written by the remove or the join that meets it.
    @Test(arguments: StorageKind.allCases)
    func aBranchWithNoChildrenIsRefusedWhereANodeIsRead(kind: StorageKind) throws {
        /// The list with the root, or the root's child at an index, turned
        /// into a branch with no children.
        func emptied(child index: Int?) throws -> (Subject, Database) {
            let subject = try Subject(kind)
            var position = subject.rootPtr
            if let index {
                position = try subject.database.reader.bTreeNode(at: subject.rootPtr).child(index).value
            }
            return (subject, try subject.damaged([1, 0], at: position))
        }

        // The compactor: the root, and a node below it.
        for index in [nil, 1, 3] {
            let (_, database) = try emptied(child: index)
            var offsets = MemoryOffsetMap()
            #expect(
                throws: XitDBError.invalidBTreeNode,
                "the compactor, child \(index.map(String.init) ?? "none: the root")"
            ) {
                _ = try database.compact(into: MemoryStorage(), fileID: 9, offsetMap: &offsets)
            }
        }

        // A remove from the first leaf, which has eight and is thin with
        // seven: its neighbour is the second child.
        do {
            let (subject, database) = try emptied(child: 1)
            let before = try subject.subject.storage.length
            #expect(throws: XitDBError.invalidBTreeNode) {
                try database.withTransaction { cursor in
                    try LinkedArrayList(try HashMap(cursor).putCursor(forHash: sha1("list").bytes)).remove(at: 0)
                }
            }
            #expect(try subject.subject.storage.length == before)
        }

        // A join of a short list onto the list: the bottom of the list's
        // right spine is its last child.
        do {
            let (subject, database) = try emptied(child: 3)
            let before = try subject.subject.storage.length
            #expect(throws: XitDBError.invalidBTreeNode) {
                try database.withTransaction { cursor in
                    let map = try HashMap(cursor)
                    let list = try LinkedArrayList(try map.putCursor(forHash: sha1("list").bytes))
                    let short = try LinkedArrayList(try map.putCursor(forHash: sha1("short").bytes))
                    try list.append(contentsOf: try short.slot)
                }
            }
            #expect(try subject.subject.storage.length == before)
        }
    }

    /// The header says the list has a hundred elements; the tree has forty.
    @Test(arguments: StorageKind.allCases)
    func aHeaderLargerThanItsTree(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(bigEndianBytes(100), at: subject.headerPtr)
        let failed = try failing(database)
        // Everything within the forty works; everything beyond them is
        // reported where the leaf runs out. A concat does not count.
        #expect(
            failed == [
                "get -1", "get 50", "put 50", "insert 50", "append", "remove 50", "slice 45 2", "iterate from 50",
            ])
    }

    /// The root's last child is not a node but a number, which happens to
    /// be where the first leaf is, so that taking it for a node would read a
    /// sound leaf and go on. Whatever goes through the last child is
    /// reported: its first element, which the first leaf could give, the
    /// last element, an append, a slice whose right part is that child
    /// alone, and joining another list onto the right spine.
    @Test(arguments: StorageKind.allCases)
    func aChildThatIsNotANode(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let firstLeaf = try subject.database.reader.bTreeNode(at: subject.rootPtr).children[0].value
        let database = try subject.damaged(
            slotBytes(Slot(value: firstLeaf, tag: .uint)), at: subject.rootPtr + 2 + 3 * 9)
        let failed = try failing(database)
        #expect(failed == ["get 24", "get -1", "append", "slice 20 5", "concat"])
    }

    /// The root's counts add up past what a number holds: its first is the
    /// largest number. An operation that writes the root again with that
    /// count kept sums it and is reported: an append, a slice or a join
    /// that keeps the first child. One that goes through the first child
    /// writes the child's own count in its place, so it goes through. Every
    /// rank falls in the first child by that count, and is reported by the
    /// leaf's bound unless it is one the leaf has.
    @Test(arguments: StorageKind.allCases)
    func countsThatAddUpPastTheLargestNumber(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(bigEndianBytes(UInt64.max), at: subject.rootPtr + 146)
        let failed = try failing(database)
        #expect(failed == ["get 24", "get -1", "append", "slice 20 5", "concat"])
    }

    /// The root's first child points back at the root.
    @Test(arguments: StorageKind.allCases)
    func aBranchPointingAtItsAncestor(kind: StorageKind) throws {
        let subject = try Subject(kind)
        let database = try subject.damaged(
            slotBytes(Slot(value: subject.rootPtr, tag: .index)), at: subject.rootPtr + 2)
        let failed = try failing(database)
        // Whatever goes through the first child goes round until the
        // height a tree can have is passed. The other children are fine.
        #expect(
            failed == [
                "get 0", "put 0", "insert 0", "remove 0", "slice 0 5", "slice 20 5", "concat onto", "concat", "iterate",
                "iterate from 0",
            ])
    }

    /// Fifteen hundred elements: a tree three branches high, so that a join
    /// descends a spine of the taller tree through a branch it reads on the
    /// way. A spine node that says it has no children, or whose child is
    /// not a node, is reported where the join meets it. The tree's height is
    /// found by following first children, so damage on the left spine stops
    /// a join from either side.
    @Test(arguments: StorageKind.allCases)
    func aDamagedSpineEndsAJoin(kind: StorageKind) throws {
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 20, hashID: nil, fileID: 6,
            random: FixedRandom((1...50).map { UInt64($0) }))
        try database.withTransaction { cursor in
            let map = try HashMap(cursor)
            let list = try LinkedArrayList(try map.putCursor(forHash: sha1("list").bytes))
            for index in 0..<1500 {
                try list.append(.uint(UInt64(index)))
            }
            let short = try LinkedArrayList(try map.putCursor(forHash: sha1("short").bytes))
            try short.append(.uint(100))
        }
        let slot = try #require(try database.rootCursor.readPathSlot([.hashMapGet(.value, sha1("list"))]))
        let rootPtr = try database.reader.bTreeHeader(at: slot.value).rootPtr
        #expect(try database.reader.bTreeHeight(rootPtr: rootPtr) == 3)
        let root = try database.reader.bTreeNode(at: rootPtr)
        let firstChild = root.children[0].value
        let lastChild = root.children[Int(root.num) - 1].value
        let lastBranch = try database.reader.bTreeNode(at: lastChild)
        let sound = try readBytes(subject.storage, at: 0, count: Int(try subject.storage.length))

        /// Whether a concat in one direction, on the file damaged by
        /// `damage`, is reported as `invalidBTreeNode`.
        func concat(listOnto: Bool, _ damage: () throws -> Void) throws -> Bool {
            try writeBytes(subject.storage, sound, at: 0)
            try damage()
            let damaged = try Database(
                storage: subject.storage, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([9]))
            var reported = false
            try damaged.withTransaction { cursor in
                let map = try HashMap(cursor)
                let list = try LinkedArrayList(try map.putCursor(forHash: sha1("list").bytes))
                let short = try LinkedArrayList(try map.putCursor(forHash: sha1("short").bytes))
                do {
                    if listOnto {
                        try short.append(contentsOf: try list.slot)
                    } else {
                        try list.append(contentsOf: try short.slot)
                    }
                } catch XitDBError.invalidBTreeNode {
                    reported = true
                }
            }
            return reported
        }

        // the root's last branch says it has no children: a join on the
        // right spine reads it on the way down; the left spine is fine
        let lastBranchEmpty = { try writeBytes(subject.storage, [0], at: lastChild + 1) }
        #expect(try concat(listOnto: false, lastBranchEmpty))
        #expect(try !concat(listOnto: true, lastBranchEmpty))
        // the last branch's last child is not a node
        let lastChildNotANode = {
            try writeBytes(
                subject.storage, slotBytes(Slot(value: 7, tag: .uint)),
                at: lastChild + 2 + 9 * UInt64(lastBranch.num - 1))
        }
        #expect(try concat(listOnto: false, lastChildNotANode))
        #expect(try !concat(listOnto: true, lastChildNotANode))
        // the root's first branch says it has no children: the height of the
        // tree cannot be found, so neither join starts
        let firstBranchEmpty = { try writeBytes(subject.storage, [0], at: firstChild + 1) }
        #expect(try concat(listOnto: false, firstBranchEmpty))
        #expect(try concat(listOnto: true, firstBranchEmpty))
        // the first branch's first child is not a node: the same
        let firstChildNotANode = {
            try writeBytes(subject.storage, slotBytes(Slot(value: 7, tag: .uint)), at: firstChild + 2)
        }
        #expect(try concat(listOnto: false, firstChildNotANode))
        #expect(try concat(listOnto: true, firstChildNotANode))
        // and with the file as it was, both joins work
        #expect(try !concat(listOnto: false) {})
        #expect(try !concat(listOnto: true) {})
    }
}
