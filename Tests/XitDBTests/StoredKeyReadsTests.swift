import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// What storing a key with its entry asks a storage to read (brief 41).
///
/// `Cursor.writeIfEmpty` reads the slot again before it decides, because a
/// caller's other cursor may have written it since the cursor was made. The
/// library called it for the key that is stored with an entry, on a cursor
/// it had made a moment before from the pair its walk had just read or
/// written, or by reading the slot on the line before: there the read told
/// it what it knew. Those ten calls now decide by the cursor's own copy.
/// The public method is as it was, and so is what every call writes.
///
/// What is held: the reads a storage of the caller's own is asked for by
/// each of the five ways a key is stored, in a plain and in a counted
/// collection, for a new key and for one that is there; each is one read
/// fewer than at 0.8.0, whose counts stand beside them.
@Suite struct StoredKeyReadsTests {
    /// A way a key is stored with its entry.
    enum Way: String, CaseIterable, CustomTestStringConvertible {
        /// `put(_:forKey:storingKey: true)` with a value of a Swift type.
        case typedPut
        /// `put(_:forKey:storingKey: true)` with the format's own data.
        case put
        /// `putCursor(forKey:storingKey: true)`.
        case putCursor
        /// `putKey(_:)`.
        case putKey
        /// A set's `insert(_:)`.
        case insert

        var testDescription: String { rawValue }
    }

    /// The storing of "k" in this way, through the collection made on a
    /// root: the collection is made here, and the call that stores is what
    /// comes back, so that it can be counted alone.
    private static func storing(
        _ way: Way, counted: Bool, at root: Cursor<ReadWrite>
    ) throws(XitDBError) -> () throws(XitDBError) -> Void {
        if way == .insert {
            if counted {
                let set = try CountedHashSet(root)
                return { () throws(XitDBError) in try set.insert("k") }
            }
            let set = try HashSet(root)
            return { () throws(XitDBError) in try set.insert("k") }
        }
        if counted {
            let map = try CountedHashMap(root)
            switch way {
            case .typedPut: return { () throws(XitDBError) in try map.put(UInt64(7), forKey: "k", storingKey: true) }
            case .put: return { () throws(XitDBError) in try map.put(.uint(7), forKey: "k", storingKey: true) }
            case .putCursor:
                return { () throws(XitDBError) in _ = try map.putCursor(forKey: "k", storingKey: true) }
            case .putKey, .insert: return { () throws(XitDBError) in try map.putKey("k") }
            }
        }
        let map = try HashMap(root)
        switch way {
        case .typedPut: return { () throws(XitDBError) in try map.put(UInt64(7), forKey: "k", storingKey: true) }
        case .put: return { () throws(XitDBError) in try map.put(.uint(7), forKey: "k", storingKey: true) }
        case .putCursor: return { () throws(XitDBError) in _ = try map.putCursor(forKey: "k", storingKey: true) }
        case .putKey, .insert: return { () throws(XitDBError) in try map.putKey("k") }
        }
    }

    /// The collection of a way at a new database's root, with another key
    /// in it, so that the collection is there before anything is counted.
    private static func database(_ way: Way, counted: Bool) throws -> (Database, AskCountingStorage) {
        let storage = AskCountingStorage()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try database.withTransaction { root in
            switch (way == .insert, counted) {
            case (false, false): try HashMap(root).put(UInt64(1), forKey: "other")
            case (false, true): try CountedHashMap(root).put(UInt64(1), forKey: "other")
            case (true, false): try HashSet(root).insert("other")
            case (true, true): try CountedHashSet(root).insert("other")
            }
        }
        return (database, storage)
    }

    /// The reads one storing of "k" asks of the storage, inside a
    /// transaction of its own: the transaction's begin and commit are not
    /// counted, and neither is the making of the collection on its root,
    /// which a program that holds the collection has made before.
    private static func reads(
        _ way: Way, counted: Bool, in database: Database, _ storage: AskCountingStorage
    ) throws -> Int {
        var reads = 0
        try database.withTransaction { root in
            let store = try Self.storing(way, counted: counted, at: root)
            storage.countAnew()
            try store()
            reads = storage.reads
        }
        return reads
    }

    /// The reads each way asks for at this release, for a new key and for
    /// one that is there. At 0.8.0 each was one more: the slot of the key,
    /// read once again by `writeIfEmpty` on a cursor made a moment before.
    /// A counted collection reads its count as well, which is the one
    /// more in its rows.
    private static func expected(_ way: Way, counted: Bool) -> (new: Int, there: Int) {
        let plain: (new: Int, there: Int) =
            switch way {
            case .typedPut, .put: (6, 7)
            case .putCursor: (5, 6)
            case .putKey, .insert: (4, 5)
            }
        return counted ? (plain.new + 1, plain.there + 1) : plain
    }

    /// The reads of each way, for a new key and then for the key that is
    /// there, in a transaction after the one that stored it: counted on a
    /// storage of the caller's own, the call alone, with the collection
    /// made before.
    @Test(arguments: Way.allCases, [false, true])
    func whatStoringAKeyAsksTheStorageToRead(way: Way, counted: Bool) throws {
        let (database, storage) = try Self.database(way, counted: counted)
        let new = try Self.reads(way, counted: counted, in: database, storage)
        let there = try Self.reads(way, counted: counted, in: database, storage)
        #expect(new == Self.expected(way, counted: counted).new)
        #expect(there == Self.expected(way, counted: counted).there)
    }

    /// What the stored key is, read back, after each way has stored it
    /// twice: the key once, and the value where the way writes one. The
    /// second storing leaves the key that is there.
    @Test(arguments: Way.allCases, [false, true])
    func theKeyIsStoredOnceAndKept(way: Way, counted: Bool) throws {
        let (database, storage) = try Self.database(way, counted: counted)
        _ = try Self.reads(way, counted: counted, in: database, storage)
        let size = try database.committedSize
        _ = try Self.reads(way, counted: counted, in: database, storage)
        let root = database.rootCursor.readOnly
        let hash = SHA256.keyHash(of: "k")
        switch (way == .insert, counted) {
        case (false, false):
            #expect(try HashMap(root).keyCursor(forHash: hash)?.read(String.self) == "k")
        case (false, true):
            #expect(try CountedHashMap(root).keyCursor(forHash: hash)?.read(String.self) == "k")
            #expect(try CountedHashMap(root).count == 2)
        case (true, false):
            #expect(try HashSet(root).cursor(forHash: hash)?.read(String.self) == "k")
        case (true, true):
            #expect(try CountedHashSet(root).cursor(forHash: hash)?.read(String.self) == "k")
            #expect(try CountedHashSet(root).count == 2)
        }
        #expect(try database.committedSize > size)
    }
}
