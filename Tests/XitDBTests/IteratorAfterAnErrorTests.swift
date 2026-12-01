import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// Committed bytes that are read as given until a number of reads have been
/// made, and then fail every read, until the number is raised again: a
/// storage of the caller's own whose reads fail for a while.
private final class FailingBytes: ReadableStorage {
    let bytes: [UInt8]
    var reads = 0
    var failAfter = Int.max

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    func read(into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at offset: UInt64) throws(XitDBError) -> Int {
        reads += 1
        if reads > failAfter { throw .storageFailure(errno: EIO) }
        guard offset < UInt64(bytes.count) else { return 0 }
        let start = Int(offset)
        let count = min(range.count, bytes.count - start)
        for index in 0..<count { buffer[range.lowerBound + index] = bytes[start + index] }
        return count
    }

    var length: UInt64 { UInt64(bytes.count) }
}

/// An iterator called again after an error (brief 39, entry 3). The
/// original's gives the same error every time since `88c63db`, where it
/// gave the error a few times and then the end; the port's never gave the
/// end or a later element, but it charged a block to the walk's allowance
/// before reading it, so a walk of a linked array list, a hash map or a
/// sorted map that was called again gave its error only until the
/// allowance was used up (6,810, 346 and 360 times in the brief's scratch
/// run) and the walk's own error from then on, for good.
///
/// What is held, for each kind of collection: after a read that fails, the
/// walk gives that same error at every further call, far past any
/// allowance; and once the reads succeed again it goes on from where it
/// was, so that every element is given once, in its order. And the port's
/// own typed iterators, which have no counterpart in the original: they
/// have gone past an element they could not read as its type.
@Suite struct IteratorAfterAnErrorTests {
    /// The four kinds of collection a walk goes through.
    enum Kind: String, CaseIterable, CustomTestStringConvertible {
        case arrayList, linkedArrayList, hashMap, sortedMap

        var testDescription: String { rawValue }

        /// The walk of the collection a cursor is at.
        func iterator(_ cursor: Cursor<ReadOnly>) throws(XitDBError) -> CollectionIterator {
            switch self {
            case .arrayList: try ArrayList(cursor).iterator()
            case .linkedArrayList: try LinkedArrayList(cursor).iterator()
            case .hashMap: try HashMap(cursor).iterator()
            case .sortedMap: try SortedMap(cursor).iterator()
            }
        }

        /// The number an element of the walk holds: a list's element is
        /// the number, and a map's is an entry whose value is.
        func number(_ element: Cursor<ReadOnly>) throws(XitDBError) -> UInt64 {
            switch self {
            case .arrayList, .linkedArrayList: try element.readUInt64()
            case .hashMap, .sortedMap: try element.readEntry().value.readUInt64()
            }
        }
    }

    /// The committed bytes of a database with one collection of each kind,
    /// of three hundred numbers, under its kind's name in the root's map.
    private static let bytes: [UInt8] = {
        do {
            let source = try Database(creating: MemoryStorage(), hashing: SHA256.self)
            try source.withTransaction { root in
                let map = try HashMap(root)
                let array = try ArrayList(try map.putCursor(forKey: Kind.arrayList.rawValue))
                let linked = try LinkedArrayList(try map.putCursor(forKey: Kind.linkedArrayList.rawValue))
                let hashed = try HashMap(try map.putCursor(forKey: Kind.hashMap.rawValue))
                let sorted = try SortedMap(try map.putCursor(forKey: Kind.sortedMap.rawValue))
                for number in 0..<300 {
                    try array.append(.uint(UInt64(number)))
                    try linked.append(.uint(UInt64(number)))
                    try hashed.put(UInt64(number), forKey: "key \(number)")
                    try sorted.put(UInt64(number), forKey: "k\(1000 + number)")
                }
            }
            return try source.readCommitted(from: 0, to: try source.committedSize)
        } catch {
            return []
        }
    }()

    /// A walk of the kind's collection over a storage of its own, the
    /// storage's reads counted from the walk's making.
    private static func walk(_ kind: Kind) throws -> (CollectionIterator, FailingBytes) {
        let storage = FailingBytes(bytes)
        let database = try ReadOnlyDatabase(opening: storage, hashing: SHA256.self)
        let cursor = try #require(try HashMap(database.rootCursor).cursor(forKey: kind.rawValue))
        let iterator = try kind.iterator(cursor)
        storage.reads = 0
        return (iterator, storage)
    }

    /// A walk whose storage fails gives that failure at every call, and
    /// picks up where it was when the storage reads again: every element
    /// once, in the walk's own order.
    @Test(arguments: Kind.allCases)
    func aWalkGivesItsErrorEveryTimeAndGoesOnWhenTheReadSucceeds(kind: Kind) throws {
        try #require(!Self.bytes.isEmpty)
        // The walk with nothing failing: its elements, and how many reads
        // of the storage had been made when each was given.
        var (iterator, storage) = try Self.walk(kind)
        var whole: [UInt64] = []
        var readsAt: [Int] = []
        while let element = try iterator.next() {
            whole.append(try kind.number(element))
            readsAt.append(storage.reads)
        }
        #expect(whole.count == 300)
        if kind == .arrayList || kind == .linkedArrayList { #expect(whole == Array(0..<300)) }
        #expect(Set(whole) == Set(0..<300))

        // Again, every read failing once the hundredth element is given.
        (iterator, storage) = try Self.walk(kind)
        storage.failAfter = readsAt[99]
        var given: [UInt64] = []
        var failure: XitDBError?
        while failure == nil {
            do throws(XitDBError) {
                guard let element = try iterator.next() else { break }
                storage.failAfter = Int.max
                given.append(try kind.number(element))
                storage.failAfter = readsAt[99]
            } catch {
                failure = error
            }
        }
        #expect(failure == .storageFailure(errno: EIO))
        #expect(given.count >= 100 && given.count < 300)
        #expect(given == Array(whole[..<given.count]))

        // Called again, far more often than any walk is allowed blocks:
        // the same error each time, never the end, never an element.
        var others = 0
        for _ in 0..<20_000 {
            do throws(XitDBError) {
                _ = try iterator.next()
                others += 1
            } catch {
                if error != .storageFailure(errno: EIO) { others += 1 }
            }
        }
        #expect(others == 0)

        // The storage reads again: the walk goes on from where it was.
        storage.failAfter = Int.max
        while let element = try iterator.next() { given.append(try kind.number(element)) }
        #expect(given == whole)
    }

    /// The port's own typed walks have gone past an element they could not
    /// read as its type when they report it: called again, they give the
    /// one after. A plain walk of the same list gives every element.
    @Test func aTypedWalkHasGonePastTheElementItCouldNotRead() throws {
        let database = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try database.withTransaction { root in
            let list = try ArrayList(try HashMap(root).putCursor(forKey: "mixed"))
            try list.append(UInt64(1))
            try list.append("two")
            try list.append(UInt64(3))
            let map = try SortedMap(try HashMap(root).putCursor(forKey: "numbers"))
            try map.put(UInt64(1), forKey: "a")
            try map.put(UInt64(2), forKey: "b")
        }
        let root = try HashMap(database.rootCursor.readOnly)
        let list = try ArrayList(try #require(try root.cursor(forKey: "mixed")))

        var numbers = try list.elements(as: UInt64.self)
        #expect(try numbers.next() == 1)
        #expect(throws: XitDBError.unexpectedTag) { _ = try numbers.next() }
        #expect(try numbers.next() == 3)
        #expect(try numbers.next() == nil)

        // The plain walk gives all three, and each is read as what it is.
        var cursors = try list.iterator()
        var plain = 0
        while try cursors.next() != nil { plain += 1 }
        #expect(plain == 3)

        // A map's entries, which only a damaged file makes unreadable, are
        // read whole.
        var entries = try SortedMap(try #require(try root.cursor(forKey: "numbers"))).entries()
        var count = 0
        while try entries.next() != nil { count += 1 }
        #expect(count == 2)
    }
}
