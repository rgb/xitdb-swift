import Testing

@testable import XitDB

/// A walk that met a structure it cannot describe: an index block where a
/// value should be.
struct WalkFailure: Error, CustomStringConvertible {
    let description: String
}

/// A structural walk of everything reachable from a cursor: every
/// collection with its count and its elements in order, every entry's key
/// and value, every value, written as one string, so that two walks can be
/// compared. Two databases holding the same data walk to the same string,
/// whatever their bytes; the same bytes walk to the same string however
/// they are read. M11's model-based tests need the same walk.
///
/// The walk keeps its own stack rather than recursing: the nesting of the
/// data is bounded by nothing but the file. A slot copied into a collection
/// it belongs to makes a cycle, which XitDB allows; the walk names it
/// instead of following it.
enum StructureWalk {
    /// What is left to do, on the walk's own stack.
    private enum Step {
        /// Describe what the cursor points at.
        case value(Cursor<ReadOnly>)
        /// Append this text.
        case text(String)
        /// The collection whose position is last on the path is done.
        case leave
    }

    /// The walk from `cursor`, following every collection to its leaves.
    ///
    /// - Throws: Whatever reading throws, or a `WalkFailure` for a
    ///   structure that is not a value; damage is reported, never described.
    ///   The two disagreements of a header with its tree that the freeze
    ///   hazard leaves are not damage and are described: a count beside
    ///   the elements given, and a linked array list's position that the
    ///   tree does not have (``noPosition``).
    ///
    /// - Parameter describingRefusedReads: Whether two reads that damage
    ///   made by hand has refused are described too, in place, and the walk
    ///   goes on (``refusedRead``): a sorted map's or set's walk that ends
    ///   with `invalidBTreeNode`, after the elements it gave, and a hashed
    ///   entry whose slots have a tag no version knows. The snapshot proof
    ///   asks for it on the fixtures that hold such trees and entries by
    ///   design, and holds each to how many it has; nothing else does, and
    ///   without it either read ends the walk.
    /// - Parameter bound: Where it is given, a linked array list of more
    ///   elements than this is described by a sample of its positions and
    ///   its count (``sampledList``) and not by every position: a list
    ///   joined to itself holds its nodes many times over, and one of 2^63
    ///   elements is a few kilobytes that no walk comes to the end of. The
    ///   snapshot proof asks for it on the one fixture that makes such a
    ///   list; nothing else does, and without it every position is read.
    static func describe(
        _ cursor: Cursor<ReadOnly>, describingRefusedReads: Bool = false,
        samplingLinkedListsLongerThan bound: UInt64? = nil
    ) throws -> String {
        let asked = Asked(refusedReads: describingRefusedReads, sampleBound: bound)
        var output = ""
        // The positions of the collections being walked, root first.
        var path: [UInt64] = []
        var stack: [Step] = [.value(cursor)]
        while let step = stack.popLast() {
            switch step {
            case .text(let text):
                output += text
            case .leave:
                path.removeLast()
            case .value(let cursor):
                try describe(cursor, into: &output, path: &path, stack: &stack, asked: asked)
            }
        }
        return output
    }

    /// What a walk was asked to describe beyond what it always does.
    private struct Asked {
        /// Whether a refused read is described and gone past.
        var refusedReads: Bool
        /// The most elements a linked array list is walked whole with.
        var sampleBound: UInt64?
    }

    private static func describe(
        _ cursor: Cursor<ReadOnly>, into output: inout String, path: inout [UInt64], stack: inout [Step],
        asked: Asked
    ) throws {
        let refusedReads = asked.refusedReads
        let slot = try cursor.slot
        if slot.tag.pointsAtCollection {
            if path.contains(slot.value) {
                output += "cycle(\(slot.tag) at \(slot.value))"
                return
            }
            path.append(slot.value)
            stack.append(.leave)
        }
        switch slot.tag {
        case .none:
            output += slot.full ? "nothing" : "empty"
        case .uint:
            output += "uint(\(try cursor.readUInt64()))"
        case .int:
            output += "int(\(try cursor.readInt64()))"
        case .float:
            output += "float(\(try cursor.readDouble().bitPattern))"
        case .bytes, .shortBytes:
            let bytes = try cursor.readBytesWithFormatTag()
            output += "bytes("
            if let tag = bytes.formatTag { output += "tag \(tag.description) " }
            output += "\(bytes.value.count): \(hex(bytes.value)))"
        case .kvPair, .sortedKvPair:
            do {
                let entry = try cursor.readEntry()
                output += "entry("
                stack.append(.text(")"))
                stack.append(.value(entry.value))
                stack.append(.text(" => "))
                stack.append(.value(entry.key))
            } catch XitDBError.invalidEnumTag where refusedReads {
                // An entry whose key or value slot has a tag no version
                // knows: neither is read.
                output += "entry(\(refusedRead)invalidEnumTag)"
            }
        case .arrayList:
            // By index, not by the iterator, which passes over an element
            // that was appended and never written; here it is "empty".
            let list = try ArrayList<ReadOnly>(cursor)
            let count = try list.count
            var elements: [Cursor<ReadOnly>?] = []
            for index in 0..<count {
                elements.append(try list.cursor(at: index))
            }
            push("list", elements, count: count, onto: &stack, into: &output)
        case .linkedArrayList:
            // By position, as the array list is. A position the header
            // counts and the tree does not have is described as that, "no
            // position": a copy made by a slot and a frozen cursor and then
            // written beside its original (the freeze hazard) is such a
            // list, and the read of such a position throws
            // `invalidBTreeNode`. Nothing else is described so: any other
            // error ends the walk, and so does a list that lacks more
            // positions than a hazard's copy in a test has, since a size
            // gone wild lacks all but a few of 2^64.
            let list = try LinkedArrayList<ReadOnly>(cursor)
            let count = try list.count
            if let bound = asked.sampleBound, count > bound {
                try pushSample(of: list, count: count, onto: &stack, into: &output)
                return
            }
            var elements: [Cursor<ReadOnly>?] = []
            var lacking: Set<Int> = []
            for index in 0..<count {
                do {
                    elements.append(try list.cursor(at: index))
                } catch XitDBError.invalidBTreeNode {
                    guard lacking.count < mostPositionsLacking else { throw XitDBError.invalidBTreeNode }
                    lacking.insert(elements.count)
                    elements.append(nil)
                }
            }
            push("linked", elements, count: count, lacking: lacking, onto: &stack, into: &output)
        case .hashMap:
            push("map", try all(HashMap<ReadOnly>(cursor).iterator()), count: nil, onto: &stack, into: &output)
        case .hashSet:
            push("set", try all(HashSet<ReadOnly>(cursor).iterator()), count: nil, onto: &stack, into: &output)
        case .countedHashMap:
            let map = try CountedHashMap<ReadOnly>(cursor)
            push("counted map", try all(map.iterator()), count: try map.count, onto: &stack, into: &output)
        case .countedHashSet:
            let set = try CountedHashSet<ReadOnly>(cursor)
            push("counted set", try all(set.iterator()), count: try set.count, onto: &stack, into: &output)
        case .sortedMap:
            let map = try SortedMap<ReadOnly>(cursor)
            let walked = try sorted(refusedReads: refusedReads) { try map.iterator() }
            push(
                "sorted map", walked.elements, count: try map.count, refused: walked.refused, onto: &stack,
                into: &output)
        case .sortedSet:
            let set = try SortedSet<ReadOnly>(cursor)
            let walked = try sorted(refusedReads: refusedReads) { try set.iterator() }
            push(
                "sorted set", walked.elements, count: try set.count, refused: walked.refused, onto: &stack,
                into: &output)
        case .index:
            // An index block is never a value; a slot that says so is damage.
            throw WalkFailure(description: "an index slot where a value should be")
        }
    }

    /// Every element an iterator gives.
    private static func all(_ iterator: CollectionIterator) throws -> [Cursor<ReadOnly>?] {
        var iterator = iterator
        var elements: [Cursor<ReadOnly>?] = []
        while let element = try iterator.next() {
            elements.append(element)
        }
        return elements
    }

    /// Every element a sorted map's or set's iterator gives, and whether
    /// the walk ended by being refused with `invalidBTreeNode`, at its
    /// start or at an element: a tree deeper than a read follows, or a node
    /// that is its own child. Where refused reads are not described, that
    /// error is thrown, as every other is.
    private static func sorted(
        refusedReads: Bool, _ start: () throws -> CollectionIterator
    ) throws -> (elements: [Cursor<ReadOnly>?], refused: Bool) {
        var elements: [Cursor<ReadOnly>?] = []
        do {
            var iterator = try start()
            while let element = try iterator.next() {
                elements.append(element)
            }
            return (elements, false)
        } catch XitDBError.invalidBTreeNode where refusedReads {
            return (elements, true)
        }
    }

    /// The positions a linked array list too long to walk is described by:
    /// its first eight and its last eight, and the two on either side of
    /// each power of two between, where a tree of sixteen children to a
    /// node goes from one shape to the next. Fewer than 140 for any count.
    static func sampledPositions(count: UInt64) -> [UInt64] {
        var positions = Set<UInt64>()
        for position in 0..<min(8, count) {
            positions.insert(position)
        }
        for position in (max(count, 8) - 8)..<count {
            positions.insert(position)
        }
        for power in 3..<64 {
            let position = UInt64(1) << UInt64(power)
            guard position < count else { break }
            positions.insert(position - 1)
            positions.insert(position)
        }
        return positions.sorted()
    }

    /// Queues the description of a linked array list by a sample: each
    /// sampled position with its number before it, and the count after. A
    /// position the tree does not have is described as that, as in a list
    /// walked whole.
    private static func pushSample(
        of list: LinkedArrayList<ReadOnly>, count: UInt64, onto stack: inout [Step], into output: inout String
    ) throws {
        output += "linked[\(sampledList)"
        stack.append(.text("](\(count))"))
        let positions = sampledPositions(count: count)
        // Pushed last to first, so that they pop in order.
        for (index, position) in positions.enumerated().reversed() {
            do {
                if let element = try list.cursor(at: position) {
                    stack.append(.value(element))
                } else {
                    stack.append(.text("empty"))
                }
            } catch XitDBError.invalidBTreeNode {
                stack.append(.text(noPosition))
            }
            stack.append(.text("\(index > 0 ? ", " : "")\(position): "))
        }
    }

    /// What the walk writes for a position of a linked array list that its
    /// header counts and its tree does not have.
    static let noPosition = "no position"

    /// What the walk writes at the start of a linked array list that it was
    /// asked to describe by a sample of its positions, each then written
    /// with its number: "linked[sampled 0: uint(7), 1: uint(7), ...](8192)".
    static let sampledList = "sampled "

    /// The most elements the snapshot proof has a linked array list walked
    /// whole with, where it asks for longer ones to be sampled.
    static let longestListWalkedWhole: UInt64 = 4096

    /// What the walk writes, before the error's name, where it was asked to
    /// describe a read that was refused: after the elements a sorted map's
    /// or set's walk gave before `invalidBTreeNode` ended it, and for a
    /// hashed entry whose slots have a tag no version knows.
    static let refusedRead = "refused: "

    /// What the walk writes after a collection whose count is not the
    /// number of elements it gave: "](41 counted, 31 given)".
    static let countedAndGiven = " counted, "

    /// The most positions a linked array list may lack and still be
    /// described.
    static let mostPositionsLacking = 1024

    /// Queues a collection's opening, its elements in order with their
    /// separators, and its closing with the count, which the description
    /// shows beside the number of elements where they differ. The elements
    /// at the indexes in `lacking` are positions the tree does not have,
    /// and a walk that was `refused` says so after the elements it gave.
    private static func push(
        _ kind: String, _ elements: [Cursor<ReadOnly>?], count: UInt64?, lacking: Set<Int> = [],
        refused: Bool = false, onto stack: inout [Step], into output: inout String
    ) {
        output += "\(kind)["
        if let count, count != UInt64(elements.count) {
            stack.append(.text("](\(count)\(countedAndGiven)\(elements.count) given)"))
        } else {
            stack.append(.text(count.map { "](\($0))" } ?? "]"))
        }
        if refused {
            stack.append(.text("\(elements.isEmpty ? "" : ", ")\(refusedRead)invalidBTreeNode"))
        }
        // Pushed last to first, so that they pop in order.
        for (index, element) in elements.enumerated().reversed() {
            if let element {
                stack.append(.value(element))
            } else {
                stack.append(.text(lacking.contains(index) ? noPosition : "empty"))
            }
            if index > 0 { stack.append(.text(", ")) }
        }
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { byte in
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
    }
}

extension Slot.Tag {
    /// Whether a slot with this tag points at a collection, whose position
    /// the walk remembers against cycles.
    fileprivate var pointsAtCollection: Bool {
        switch self {
        case .arrayList, .linkedArrayList, .hashMap, .hashSet, .countedHashMap, .countedHashSet, .sortedMap, .sortedSet:
            true
        default:
            false
        }
    }

    /// Whether a slot with this tag is read from the storage: a value kept
    /// in the slot itself is not.
    var pointsIntoStorage: Bool {
        switch self {
        case .none, .uint, .int, .float, .shortBytes: false
        default: true
        }
    }
}
