import Testing

@testable import XitDB

@Suite struct NewDatabaseTests {
    /// The bytes of a new database with a fixed file ID, as pinned in the
    /// Zig test `testReplication` (test.zig lines 3999 to 4012): the header,
    /// which ends with the file ID, the root header, and the trailer for the
    /// empty root.
    @Test(arguments: StorageKind.allCases)
    func aNewDatabaseHasTheBytesZigPins(kind: StorageKind) throws {
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage,
            hashSize: 20,
            hashID: nil,
            fileID: 0x0102_0304_0506_0708,
            random: FixedRandom()
        )
        try subject.storage.flush()
        let bytes = try subject.stored()

        // test.zig at 89da8e7, in testReplication: 57 bytes, the file ID at
        // 12, and the trailer of the first commit from 32
        #expect(bytes.count == 57)
        #expect(Array(bytes[12..<20]) == [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        #expect(
            Array(bytes[32...]) == [
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x00, 0x95, 0xd4, 0x94, 0xc3, 0x4d, 0xf8, 0x07,
                0xe5,
            ]
        )
        // the rest: magic, padding, version 2, hash size 20, no hash ID, and
        // a root header of four bytes of padding and the committed size 57
        #expect(Array(bytes[..<12]) == [0x78, 0x69, 0x74, 0x00, 0x00, 0x02, 0x00, 0x14, 0, 0, 0, 0])
        #expect(Array(bytes[20..<32]) == zeros(4) + [0, 0, 0, 0, 0, 0, 0, 57])

        #expect(database.header.version == 2)
        #expect(database.header.hashSize == 20)
        #expect(database.header.hashID == HashID(rawValue: 0))
        #expect(database.header.fileID == 0x0102_0304_0506_0708)
        #expect(try database.committedSize == 57)
        #expect(try database.rootCursor.slot.isEmpty)
        #expect(try database.rootCursor.count == 0)
    }

    /// Creating a database asks the random source for nothing when the file
    /// ID is given, and for exactly the file ID when it is not.
    @Test func theFileIDComesFromTheRandomSourceOnlyWhenNotGiven() throws {
        let unused = FixedRandom([99])
        _ = try Database(storage: MemoryStorage(), hashSize: 20, hashID: nil, fileID: 5, random: unused)
        #expect(unused.remaining == 1)

        let used = FixedRandom([0xAABB_CCDD_0011_2233])
        let database = try Database(storage: MemoryStorage(), hashSize: 20, hashID: nil, fileID: nil, random: used)
        #expect(used.remaining == 0)
        #expect(database.header.fileID == 0xAABB_CCDD_0011_2233)

        // the public initialiser draws a file ID of its own
        let first = try Database(storage: MemoryStorage(), hashSize: 20)
        let second = try Database(storage: MemoryStorage(), hashSize: 20)
        #expect(first.header.fileID != second.header.fileID)
    }

    /// R15: a new database needs a hash size; an existing one is opened with
    /// the size in its header unless one is stated, and a disagreement is an
    /// error. Opening never creates: an empty storage is not a database.
    @Test func theHashSizeIsRequiredToCreateAndCheckedToOpen() throws {
        #expect(throws: XitDBError.invalidDatabase) { try Database(opening: MemoryStorage()) }
        #expect(throws: XitDBError.invalidDatabase) { try Database(opening: MemoryStorage(), hashSize: 20) }

        let storage = MemoryStorage()
        _ = try Database(creating: storage, hashSize: 32, hashID: "sha2")
        let reopened = try Database(opening: storage)
        #expect(reopened.header.hashSize == 32)
        #expect(reopened.header.hashID == "sha2")
        #expect(try Database(opening: storage, hashSize: 32).header.hashSize == 32)
        #expect(throws: XitDBError.invalidHashSize) { try Database(opening: storage, hashSize: 20) }
        #expect(storage.bytes.count == 57)
        // creating never opens: a storage with bytes is refused, whatever
        // they are, and so is a hash size the header cannot hold
        #expect(throws: XitDBError.storageNotEmpty) { try Database(creating: storage, hashSize: 32) }
        #expect(throws: XitDBError.storageNotEmpty) {
            try Database(creating: MemoryStorage(bytes: [1]), hashSize: 20)
        }
        #expect(throws: XitDBError.invalidHashSize) { try Database(creating: MemoryStorage(), hashSize: 0) }
        #expect(throws: XitDBError.invalidHashSize) { try Database(creating: MemoryStorage(), hashSize: 65536) }
        #expect(throws: XitDBError.invalidHashSize) { try Database(creating: MemoryStorage(), hashSize: -1) }
        #expect(try Database(creating: MemoryStorage(), hashSize: 65535).header.hashSize == 65535)
        // the Zig-shaped init of the ported tests opens or creates
        #expect(throws: XitDBError.invalidHashSize) { try Database(storage: MemoryStorage(), hashSize: nil) }
        let ignored = try Database(storage: storage, hashSize: nil, hashID: HashID(rawValue: 1), fileID: 2)
        #expect(ignored.header.hashID == reopened.header.hashID)
        #expect(ignored.header.fileID == reopened.header.fileID)
        #expect(storage.bytes.count == 57)
    }

    @Test func aStorageThatIsNotADatabaseIsRejected() throws {
        #expect(throws: XitDBError.endOfStream) { try Database(opening: MemoryStorage(bytes: [1, 2, 3])) }
        #expect(throws: XitDBError.invalidDatabase) {
            try Database(opening: MemoryStorage(bytes: [UInt8](repeating: 0, count: 62)))
        }

        let good = MemoryStorage()
        _ = try Database(creating: good, hashSize: 20)
        // a header and no root header
        #expect(throws: XitDBError.endOfStream) {
            try Database(opening: MemoryStorage(bytes: Array(good.bytes[..<30])))
        }
        // the last byte of the trailer is missing: the root header cannot
        // be trusted, and no trailer verifies, so there is no commit at all
        #expect(throws: XitDBError.invalidDatabase) {
            try Database(opening: MemoryStorage(bytes: Array(good.bytes.dropLast())))
        }
        // a trailer that does not check out: the same
        var corrupt = good.bytes
        corrupt[corrupt.count - 1] ^= 0x01
        #expect(throws: XitDBError.invalidDatabase) { try Database(opening: MemoryStorage(bytes: corrupt)) }
    }
}

/// The shared fixture `test.db`, written by another implementation with
/// SHA-1 keys, read through the engine: every moment of it. It holds the two
/// transactions of the Zig test "high level api" (test.zig lines 221 to 500).
@Suite struct FixtureDatabaseTests {
    let database: Database

    init() throws {
        database = try Database(storage: MemoryStorage(bytes: try FixtureTests.load()), hashSize: 20)
    }

    private func moment(_ index: Int64) throws -> Cursor<ReadOnly> {
        try #require(try database.rootCursor.readPath([.arrayListGet(index)]))
    }

    private func value(_ cursor: Cursor<ReadOnly>, _ key: String) throws -> Cursor<ReadOnly> {
        try #require(try cursor.readPath([.hashMapGet(.value, sha1(key))]))
    }

    private func text(_ cursor: Cursor<ReadOnly>) throws -> String {
        String(decoding: try cursor.readBytes(maxCount: 1024), as: UTF8.self)
    }

    @Test func theDatabaseOpensAndHasTwoMoments() throws {
        #expect(database.header.hashSize == 20)
        #expect(database.header.fileID == 0x172A_756F_2208_A5EC)
        #expect(try database.committedSize == 8550)
        #expect(try database.rootCursor.slot == Slot(value: 4847, tag: .arrayList))
        #expect(try database.rootCursor.count == 2)
        #expect(try database.rootCursor.readPath([.arrayListGet(2)]) == nil)
        #expect(try database.rootCursor.readPath([.arrayListGet(-3)]) == nil)
        // the last moment by a negative index
        #expect(try #require(try database.rootCursor.readPath([.arrayListGet(-1)])).slot == (try moment(1).slot))
        #expect(try #require(try database.rootCursor.readPath([.arrayListGet(-2)])).slot == (try moment(0).slot))
    }

    @Test func theFirstMoment() throws {
        let moment = try moment(0)
        #expect(try moment.slot.tag == .hashMap)

        #expect(try text(try value(moment, "foo")) == "foo")
        #expect(try value(moment, "foo").slot.tag == .shortBytes)
        #expect(try text(try value(moment, "bar")) == "bar")
        #expect(try value(moment, "bar").slot.tag == .shortBytes)

        let fruits = try value(moment, "fruits")
        #expect(try fruits.count == 3)
        let names = try (0..<3).map { try text(try #require(try fruits.readPath([.arrayListGet($0)]))) }
        #expect(names == ["apple", "pear", "grape"])
        #expect(try fruits.readPath([.arrayListGet(3)]) == nil)

        let people = try value(moment, "people")
        #expect(try people.count == 2)
        let alice = try #require(try people.readPath([.arrayListGet(0)]))
        #expect(try text(try value(alice, "name")) == "Alice")
        #expect(try value(alice, "age").readUInt64() == 25)
        let bob = try #require(try people.readPath([.arrayListGet(1)]))
        #expect(try text(try value(bob, "name")) == "Bob")
        #expect(try value(bob, "age").readUInt64() == 42)
        // each person's keys were stored with their text
        for person in [alice, bob] {
            for key in ["name", "age"] {
                let keyCursor = try #require(try person.readPath([.hashMapGet(.key, sha1(key))]))
                #expect(try text(keyCursor) == key)
                let pair = try #require(try person.readPath([.hashMapGet(.kvPair, sha1(key))])).readEntry()
                #expect(pair.hash == sha1(key).bytes)
                #expect(try text(pair.key) == key)
            }
        }

        // todos was appended to twice, had "Wash the car" inserted at 1, and
        // then a map inserted at 1 and removed again
        let todos = try value(moment, "todos")
        #expect(try todos.slot.tag == .linkedArrayList)
        #expect(try todos.count == 3)
        let todoTexts = try (0..<3).map { try text(try #require(try todos.readPath([.linkedArrayListGet($0)]))) }
        #expect(todoTexts == ["Pay the bills", "Wash the car", "Get an oil change"])
        #expect(try todos.readPath([.linkedArrayListGet(3)]) == nil)
        #expect(try todos.readPath([.linkedArrayListGet(-4)]) == nil)
        #expect(try text(try #require(try todos.readPath([.linkedArrayListGet(-1)]))) == "Get an oil change")
        // each is longer than eight bytes, so none is in its slot
        for index in Int64(0)..<3 {
            #expect(try #require(try todos.readPathSlot([.linkedArrayListGet(index)])).tag == .bytes)
        }

        let countedMap = try value(moment, "letters-counted-map")
        #expect(try countedMap.slot.tag == .countedHashMap)
        #expect(try countedMap.count == 2)
        #expect(try value(countedMap, "a").readUInt64() == 2)
        #expect(try value(countedMap, "c").readUInt64() == 3)
        #expect(try countedMap.readPath([.hashMapGet(.value, sha1("b"))]) == nil)
        // a key is only written while it is empty, so "a" kept its first key
        #expect(try text(try #require(try countedMap.readPath([.hashMapGet(.key, sha1("a"))]))) == "a")

        let set = try value(moment, "letters-set")
        #expect(try set.slot.tag == .hashSet)
        let countedSet = try value(moment, "letters-counted-set")
        #expect(try countedSet.slot.tag == .countedHashSet)
        #expect(try countedSet.count == 2)
        for letters in [set, countedSet] {
            #expect(try text(try #require(try letters.readPath([.hashMapGet(.key, sha1("a"))]))) == "a")
            #expect(try text(try #require(try letters.readPath([.hashMapGet(.key, sha1("c"))]))) == "c")
            #expect(try letters.readPath([.hashMapGet(.key, sha1("b"))]) == nil)
            // a set's entries have no value
            #expect(try letters.readPath([.hashMapGet(.value, sha1("a"))]) == nil)
            let pair = try #require(try letters.readPath([.hashMapGet(.kvPair, sha1("a"))])).readEntry()
            #expect(try pair.value.slot.isEmpty)
        }

        let number = try value(moment, "random-number").readBytesWithFormatTag()
        #expect(number.value.count == 32)
        #expect(number.formatTag == "bi")
        #expect(try value(moment, "random-number").slot.tag == .bytes)

        let longText = try value(moment, "long-text")
        #expect(try longText.count == 700)
        #expect(try text(longText) == String(repeating: "hello, world!\n", count: 50))
        #expect(throws: XitDBError.streamTooLong) { try longText.readBytes(maxCount: 699) }
    }

    @Test func theSecondMoment() throws {
        let moment = try moment(1)

        #expect(try text(try value(moment, "foo")) == "foo")
        // bar was removed
        #expect(try moment.readPath([.hashMapGet(.value, sha1("bar"))]) == nil)
        #expect(try moment.readPathSlot([.hashMapGet(.value, sha1("bar"))]) == nil)

        // fruits got its key, its first element replaced and its last cut off
        let fruitsKey = try #require(try moment.readPath([.hashMapGet(.key, sha1("fruits"))]))
        #expect(try text(fruitsKey) == "fruits")
        #expect(try fruitsKey.slot.tag == .shortBytes)
        let fruits = try value(moment, "fruits")
        #expect(try fruits.count == 2)
        let names = try (0..<2).map { try text(try #require(try fruits.readPath([.arrayListGet($0)]))) }
        #expect(names == ["lemon", "pear"])
        #expect(try fruits.readPath([.arrayListGet(2)]) == nil)
        let pair = try #require(try moment.readPath([.hashMapGet(.kvPair, sha1("fruits"))])).readEntry()
        #expect(try pair.key.slot.tag == .shortBytes)
        #expect(try pair.value.slot.tag == .arrayList)

        let people = try value(moment, "people")
        #expect(try people.count == 2)
        let alice = try #require(try people.readPath([.arrayListGet(0)]))
        #expect(try value(alice, "age").readUInt64() == 26)
        #expect(try text(try value(alice, "name")) == "Alice")
        let bob = try #require(try people.readPath([.arrayListGet(1)]))
        #expect(try value(bob, "age").readUInt64() == 42)

        // todos was concatenated with itself, cut down to its second and
        // third elements, and had the second of those removed
        let todos = try value(moment, "todos")
        #expect(try todos.slot.tag == .linkedArrayList)
        #expect(try todos.count == 1)
        #expect(try text(try #require(try todos.readPath([.linkedArrayListGet(0)]))) == "Wash the car")
        #expect(try text(try #require(try todos.readPath([.linkedArrayListGet(-1)]))) == "Wash the car")
        #expect(try todos.readPath([.linkedArrayListGet(1)]) == nil)
        #expect(try todos.readPath([.linkedArrayListGet(-2)]) == nil)
        // the element's bytes are shared with the first moment
        let firstTodos = try value(try self.moment(0), "todos")
        #expect(
            try todos.readPathSlot([.linkedArrayListGet(0)]) == (try firstTodos.readPathSlot([.linkedArrayListGet(1)])))

        let countedMap = try value(moment, "letters-counted-map")
        #expect(try countedMap.count == 1)
        #expect(try value(countedMap, "a").readUInt64() == 2)
        #expect(try countedMap.readPath([.hashMapGet(.value, sha1("c"))]) == nil)
        let set = try value(moment, "letters-set")
        #expect(try set.readPath([.hashMapGet(.key, sha1("a"))]) != nil)
        #expect(try set.readPath([.hashMapGet(.key, sha1("c"))]) == nil)
        let countedSet = try value(moment, "letters-counted-set")
        #expect(try countedSet.count == 1)
        #expect(try countedSet.readPath([.hashMapGet(.key, sha1("c"))]) == nil)

        // what the second transaction did not touch is shared with the first
        let first = try self.moment(0)
        #expect(try value(moment, "random-number").slot == (try value(first, "random-number").slot))
        #expect(try value(moment, "long-text").slot == (try value(first, "long-text").slot))
    }

    /// The first moment still reads as it did before the second transaction.
    @Test func thePastIsUnchanged() throws {
        let first = try moment(0)
        #expect(try text(try value(first, "bar")) == "bar")
        #expect(try value(first, "fruits").count == 3)
        let alice = try #require(try value(first, "people").readPath([.arrayListGet(0)]))
        #expect(try value(alice, "age").readUInt64() == 25)
        #expect(try first.readPath([.hashMapGet(.key, sha1("fruits"))]) == nil)
    }

    /// The fixture is also a valid database to go on writing to: a third
    /// transaction leaves the first two moments as they were.
    @Test func aThirdMomentCanBeAppended() throws {
        let storage = MemoryStorage(bytes: try FixtureTests.load())
        let database = try Database(storage: storage, hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([7]))
        let root = database.rootCursor
        let last = try root.readPathSlot([.arrayListGet(-1)])
        _ = try root.writePath([.arrayListInit, .arrayListAppend, .write(.slot(last)), .hashMapInit(), .ctx]) {
            cursor in
            _ = try cursor.writePath([.hashMapGet(.value, sha1("foo")), .write(.bytes(Array("changed".utf8)))])
        }
        #expect(try root.count == 3)
        #expect(Array(storage.bytes[37..<8550]) == Array(try FixtureTests.load()[37...]))

        let reopened = try Database(storage: storage, hashSize: 20)
        let third = try #require(try reopened.rootCursor.readPath([.arrayListGet(2)]))
        #expect(
            try #require(try third.readPath([.hashMapGet(.value, sha1("foo"))])).readBytes()
                == Array("changed".utf8))
        let second = try #require(try reopened.rootCursor.readPath([.arrayListGet(1)]))
        #expect(
            try #require(try second.readPath([.hashMapGet(.value, sha1("foo"))])).readBytes() == Array("foo".utf8))
        #expect(try #require(try third.readPath([.hashMapGet(.value, sha1("fruits"))])).count == 2)
    }
}

/// Port of the Zig test "not using arraylist at the top level" (test.zig
/// lines 69 to 109). In the hash map half Zig uses the `HashMap` wrapper,
/// each of whose methods is one path call; the path calls are written out
/// here. The linked array list half uses the collection, as Zig does.
@Suite struct NotUsingAnArrayListAtTheTopLevelTests {
    @Test func aHashMapAtTheRoot() throws {
        let storage = MemoryStorage(maxSize: 50000)
        let database = try Database(storage: storage, hashSize: 20)

        // HashMap.init on a root cursor
        let map = try database.rootCursor.writePath([.hashMapInit(counted: false, set: false)])
        // map.put
        _ = try map.writePath([.hashMapGet(.value, sha1("foo")), .write(.bytes(Array("foo".utf8)))])
        _ = try map.writePath([.hashMapGet(.value, sha1("bar")), .write(.bytes(Array("bar".utf8)))])

        // Every write to the root is a transaction, so a nested cursor
        // cannot be written to after it was returned.
        let innerMapCursor = try map.writePath([.hashMapGet(.value, sha1("inner-map"))])
        #expect(throws: XitDBError.expectedTxStart) {
            try innerMapCursor.writePath([.hashMapInit(counted: false, set: false)])
        }

        // not in the Zig test: what was written reads back
        let root = database.rootCursor
        #expect(
            try #require(try root.readPath([.hashMapGet(.value, sha1("foo"))])).readBytes() == Array("foo".utf8))
        #expect(
            try #require(try root.readPath([.hashMapGet(.value, sha1("bar"))])).readBytes() == Array("bar".utf8))
    }

    /// test.zig 98-108: the linked array list half.
    @Test func aLinkedArrayListAtTheRoot() throws {
        let storage = MemoryStorage(maxSize: 50000)
        let database = try Database(storage: storage, hashSize: 20)

        let list = try LinkedArrayList<ReadWrite>(database.rootCursor)
        try list.append(.uint(1))
        #expect(try list.count == 1)
    }
}

/// Edges of the engine that neither the Zig tests nor the conformance
/// scripts reach.
@Suite struct EngineEdgeTests {
    private func makeDatabase(_ storage: MemoryStorage = MemoryStorage()) throws -> Database {
        try Database(
            storage: storage, hashSize: 20, hashID: nil, fileID: 3, random: FixedRandom((1...50).map { UInt64($0) }))
    }

    /// Any byte array can be read as a key on its own, which is what an
    /// entry of a sorted set is: the key is the slot itself, there is no
    /// value, no position to write through, and no hash.
    @Test func bytesReadAsAKeyOnlyEntry() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            _ = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("short")), .write(.bytes([1, 2, 3]))])
            _ = try cursor.writePath([
                .hashMapGet(.value, sha1("long")), .write(.bytes([UInt8](repeating: 9, count: 30))),
            ])
            for key in ["short", "long"] {
                let entry = try cursor.writePath([.hashMapGet(.value, sha1(key))])
                let pair = try entry.readEntry()
                #expect(pair.hash == [UInt8](repeating: 0, count: 20))
                #expect(try pair.key.slot == (try entry.slot))
                #expect(try pair.key.readBytes() == (try entry.readBytes()))
                #expect(try pair.value.slot.isEmpty)
                // neither has a position: there is no pair record to write
                // into, so a write through either, were the entry writable,
                // would be cursorNotWritable
                #expect(pair.key.slotPointer.position == nil)
                #expect(pair.value.slotPointer.position == nil)
            }
        }
    }

    /// An entry of a sorted map points at a pair with no hash: a key slot
    /// and a value slot. Sorted maps arrive with a later milestone, so the
    /// record is made by hand here.
    @Test func aSortedPairReadsWithoutAHash() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            _ = try cursor.writePath([.hashMapInit()])
            // eighteen bytes: a key slot (short bytes "k") and a value slot (uint 7)
            let record =
                slotBytes(Slot(value: 0x6B00_0000_0000_0000, tag: .shortBytes)) + slotBytes(Slot(value: 7, tag: .uint))
            var holder = try cursor.writePath([.hashMapGet(.value, sha1("record"))])
            try holder.writeBytes { writer in try writer.write(record) }
            // the record's bytes start after the byte array's length
            let pairPosition = try holder.slot.value + 8

            // a structural slot cannot be written as a value (finding 3), so the
            // entry's slot is set through the engine, as a sorted map would
            let placed = try cursor.writePath([.hashMapGet(.value, sha1("entry"))])
            #expect(throws: XitDBError.structuralSlot) {
                try cursor.writePath([
                    .hashMapGet(.value, sha1("entry")), .write(.slot(Slot(value: pairPosition, tag: .sortedKvPair))),
                ])
            }
            try database.write(
                Slot(value: pairPosition, tag: .sortedKvPair), at: try #require(placed.slotPointer.position))
            // a write path starts from the slot as it is now; the callback's
            // cursor itself still holds its snapshot of the map
            let entry = try cursor.writePath([.hashMapGet(.value, sha1("entry"))])
            let pair = try entry.readEntry()
            #expect(pair.hash == [UInt8](repeating: 0, count: 20))
            #expect(try pair.key.readBytes() == Array("k".utf8))
            #expect(try pair.value.readUInt64() == 7)

            // the value's position is right after the key's, with no hash before
            // them. The entry is read-only, and a sorted key has no position at
            // all (finding 2); a read-write cursor at the value's position, which
            // only the package can make, shows the position is the record's
            #expect(pair.key.slotPointer.position == nil)
            #expect(pair.value.slotPointer.position == pairPosition + 9)
            var value = Cursor<ReadWrite>(
                slotPointer: pair.value.slotPointer, database: pair.value.engine, frozenAt: pair.value.frozenAt)
            try value.write(.uint(8))
            #expect(try entry.readEntry().value.readUInt64() == 8)
            #expect(try holder.readBytes() == Array(record[..<9]) + slotBytes(Slot(value: 8, tag: .uint)))
        }
    }

    @Test func removingAMissingKeyLeavesACountedMapsCount() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            let map = try cursor.writePath([.hashMapInit(counted: true)])
            _ = try map.writePath([.hashMapGet(.value, sha1("a")), .write(.uint(1))])
            _ = try map.writePath([.hashMapGet(.value, sha1("b")), .write(.uint(2))])
            #expect(try map.count == 2)

            #expect(throws: XitDBError.keyNotFound) { try map.writePath([.hashMapRemove(sha1("missing"))]) }
            #expect(try map.count == 2)
            // getting an entry that exists does not count it again
            _ = try map.writePath([.hashMapGet(.value, sha1("a")), .write(.uint(3))])
            _ = try map.writePath([.hashMapGet(.key, sha1("a"))])
            #expect(try map.count == 2)

            _ = try map.writePath([.hashMapRemove(sha1("a"))])
            #expect(try map.count == 1)
            #expect(throws: XitDBError.keyNotFound) { try map.writePath([.hashMapRemove(sha1("a"))]) }
            #expect(try map.count == 1)
        }
        #expect(try database.rootCursor.count == 1)
        // an init of the other kind is refused
        #expect(throws: XitDBError.unexpectedTag) {
            try database.rootCursor.writePath([.hashMapInit(), .write(.uint(1))])
        }
        #expect(throws: XitDBError.unexpectedTag) {
            try database.rootCursor.writePath([.arrayListInit, .arrayListAppend])
        }
        #expect(try database.rootCursor.count == 1)
    }

    /// A transaction on a root that is a sorted map or set runs that
    /// collection's init part first, which copies its header into the
    /// transaction, so that earlier moments keep their tree. The root is
    /// then the same kind it was, whichever of the two it is.
    @Test(arguments: [Slot.Tag.sortedMap, .sortedSet])
    func aTransactionOnARootThatIsASortedMapCopiesItsHeader(tag: Slot.Tag) throws {
        let storage = MemoryStorage()
        let database = try makeDatabase(storage)
        _ = try database.rootCursor.writePath([
            .sortedMapInit(set: tag == .sortedSet), .sortedMapGet(.value, SortedKey([1])), .write(.uint(1)),
        ])
        let before = try database.rootCursor.slot
        #expect(before.tag == tag)
        #expect(try database.rootCursor.count == 1)

        try database.withTransaction { cursor in
            #expect(try cursor.slot.tag == tag)
            #expect(try cursor.slot.value != before.value)
            _ = try cursor.writePath([.sortedMapGet(.value, SortedKey([2])), .write(.uint(2))])
        }
        #expect(try database.rootCursor.count == 2)
        // the moment before still has its own header and one entry
        #expect(try database.reader.bTreeHeader(at: before.value).size == 1)
        // an init of the other kind is refused
        #expect(throws: XitDBError.unexpectedTag) {
            try database.rootCursor.writePath([.hashMapInit(), .write(.uint(1))])
        }
    }

    /// A slot's position is computed from offsets in the file. In a sound
    /// file no slot is at the root header's position, which is how a cursor
    /// at the root is told from any other. A file that leads a path there
    /// is corrupt, and the path is refused where it reads the slot: no
    /// record is before where data starts.
    @Test func aPathThatArrivesAtTheRootHeaderIsRefused() throws {
        let storage = MemoryStorage()
        let database = try makeDatabase(storage)
        var listPosition: UInt64 = 0
        try database.withTransaction { cursor in
            let list = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("list")), .arrayListInit])
            _ = try list.writePath([.arrayListAppend, .write(.uint(1))])
            listPosition = try list.slot.value
        }

        // the list's header now says its index block is at the root header
        var bytes = storage.bytes
        bytes.replaceSubrange(Int(listPosition + 8)..<Int(listPosition + 16), with: bigEndianBytes(RootHeader.position))
        let damaged = MemoryStorage(bytes: bytes)
        let reopened = try makeDatabase(damaged)

        // the get copied the map's block before the damage was met, so the
        // transaction is poisoned and rolls back (finding 16)
        expectPoisoned {
            try reopened.withTransaction { cursor in
                // without the init part, the element's slot is where the header says: at the root header
                #expect(throws: XitDBError.endOfStream) {
                    try cursor.writePath([.hashMapGet(.value, sha1("list")), .arrayListGet(0), .write(.uint(9))])
                }
            }
        }
        // the root header was not written to
        #expect(Array(damaged.bytes[..<32]) == Array(bytes[..<32]))
        // and a read there is refused too: the root header of a version 2
        // file holds no slot, and the nine bytes at its start, padding and
        // the first bytes of the committed size, are not read as one
        let list = try #require(try reopened.rootCursor.readPath([.hashMapGet(.value, sha1("list"))]))
        #expect(throws: XitDBError.endOfStream) { try list.readPath([.arrayListGet(0)]) }
    }

    /// A hash trie works to the full depth its hash allows: 128 levels for
    /// a hash of sixty-four bytes. Until `88c63db` Zig counted the depth in
    /// a byte that it multiplied by four, which overflowed at level 64
    /// (finding 7 of the director's list of Zig behaviours to correct), so
    /// two keys that share their low 256 bits crashed it; since then it
    /// counts in sixteen bits. Here they are stored, read and removed.
    @Test(arguments: StorageKind.allCases)
    func aTrieOfSixtyFourByteHashesGoesToItsFullDepth(kind: StorageKind) throws {
        let subject = try StorageUnderTest(kind)
        let database = try Database(
            storage: subject.storage, hashSize: 64, hashID: nil, fileID: 3,
            random: FixedRandom((1...9).map { UInt64($0) }))

        // Every level of the trie takes four bits, from the low end of the
        // hash. `differing(at:)` is the base hash with the four bits of one
        // level changed, so it shares exactly that many levels with the base.
        let base = [UInt8](repeating: 0x55, count: 64)
        func differing(at level: Int) -> KeyHash {
            var bytes = base
            let index = 63 - level / 2
            bytes[index] = level % 2 == 0 ? (bytes[index] & 0xF0) | 0x0A : (bytes[index] & 0x0F) | 0xA0
            return KeyHash(bytes)
        }
        let keys: [(hash: KeyHash, value: UInt64)] = [
            (KeyHash(base), 1), (differing(at: 0), 2), (differing(at: 63), 3), (differing(at: 64), 4),
            (differing(at: 127), 5),
        ]

        func values(_ map: Cursor<ReadWrite>) throws -> [UInt64?] {
            try keys.map { try map.readPath([.hashMapGet(.value, $0.hash)])?.readUInt64() }
        }
        /// How many index blocks lie between the map's root block and the
        /// base hash's pair.
        func depthOfBase(_ map: Cursor<ReadWrite>) throws -> Int {
            var position = try map.slot.value
            var depth = 0
            while true {
                let slot = try database.reader.slot(at: position + 9 * 5)
                if slot.tag != .index { return depth }
                position = slot.value
                depth += 1
            }
        }

        try database.withTransaction { cursor in
            let map = try cursor.writePath([.hashMapInit()])
            for key in keys {
                _ = try map.writePath([.hashMapGet(.value, key.hash), .write(.uint(key.value))])
            }
            #expect(try values(map) == [1, 2, 3, 4, 5])
            // the base hash and the one that differs in the last four bits
            // share 127 levels, and sit side by side in the block below them
            #expect(try depthOfBase(map) == 127)

            _ = try map.writePath([.hashMapRemove(keys[4].hash)])
            #expect(try values(map) == [1, 2, 3, 4, nil])
            #expect(try depthOfBase(map) == 64)
            _ = try map.writePath([.hashMapRemove(keys[3].hash)])
            #expect(try values(map) == [1, 2, 3, nil, nil])
            #expect(try depthOfBase(map) == 63)
            _ = try map.writePath([.hashMapRemove(keys[2].hash)])
            #expect(try depthOfBase(map) == 0)
            #expect(try values(map) == [1, 2, nil, nil, nil])

            // and back to the full depth, in the other order
            _ = try map.writePath([.hashMapGet(.value, keys[4].hash), .write(.uint(50))])
            _ = try map.writePath([.hashMapGet(.value, keys[3].hash), .write(.uint(40))])
            #expect(try values(map) == [1, 2, nil, 40, 50])
            #expect(try depthOfBase(map) == 127)
        }
        // committed, and read back through a new database on the same bytes
        let moment = database.rootCursor
        #expect(try moment.readPath([.hashMapGet(.value, keys[4].hash)])?.readUInt64() == 50)
        #expect(try moment.readPath([.hashMapGet(.value, keys[2].hash)]) == nil)
    }

    /// A pair's record has the same bytes for every hash size: the hash, the
    /// key slot, the value slot. Up to sixty-four bytes of hash it is built
    /// in place, beyond that in an array.
    @Test(arguments: [1, 8, 20, 32, 63, 64, 65, 100])
    func aPairRecordIsTheHashAndItsTwoSlots(hashSize: Int) throws {
        let storage = MemoryStorage()
        let database = try Database(
            storage: storage, hashSize: UInt16(hashSize), hashID: nil, fileID: 3, random: FixedRandom([1, 2]))
        let hashBytes = (0..<hashSize).map { UInt8(truncatingIfNeeded: 0xA0 &+ $0) }
        let pair = KeyValuePair(
            keySlot: Slot(value: 0x0102_0304_0506_0708, tag: .bytes, full: true),
            valueSlot: Slot(value: .max - 1, tag: .uint)
        )
        let position = try storage.length
        try database.write(pair, hash: KeyHash(hashBytes), at: position)

        let expected = encoded(capacity: hashSize + 18) { pair.encodeHashed(hash: hashBytes.span, into: &$0) }
        #expect(Array(storage.bytes[Int(position)...]) == expected)
        #expect(expected.count == hashSize + 18)
        let read = try database.reader.hashedPair(at: position)
        #expect(read.pair == pair)
        #expect(read.hash == KeyHash(hashBytes))
    }

    /// The committed size in the root header must leave room for a trailer
    /// after the two headers. A smaller one is refused even when the bytes
    /// that end there pass for a trailer.
    @Test func aCommittedSizeThatReachesIntoTheHeadersIsRefused() throws {
        let storage = MemoryStorage()
        _ = try makeDatabase(storage)
        var bytes = storage.bytes
        try #require(bytes.count == 57)

        // A size of 55 puts the trailer at 30, over the last two bytes of
        // the size itself, which is at 24 in a version 2 file. Those read
        // as the tag of an empty slot and the first byte of its value, so a
        // checksum can be made to fit.
        bytes.replaceSubrange(24..<32, with: bigEndianBytes(55))
        var crc = CRC64XZ()
        crc.updateBigEndian(3 as UInt64)
        crc.updateBigEndian(30 as UInt64)
        crc.update(bytes.span, at: 30, count: 17)
        bytes.replaceSubrange(47..<55, with: bigEndianBytes(crc.checksum))
        let trailer = try RootTrailer(decoding: bytes.span, at: 30, fileID: 3, position: 30)
        #expect(trailer.root.tag == .none)

        #expect(throws: XitDBError.invalidDatabase) {
            let database = try Database(
                storage: MemoryStorage(bytes: bytes), hashSize: 20, hashID: nil, fileID: nil, random: FixedRandom([1]))
            _ = try database.committedSize
        }
    }

    /// The engine's writer of a byte array is refused once its transaction
    /// has ended, as Zig's is. A cursor's `writer` cannot get there, because
    /// its writer does not outlive the call, but the engine does not rely
    /// on that.
    @Test func aRecordWriterKeptPastItsTransactionIsRefused() throws {
        final class Kept {
            var writer: ByteRecordWriter?
            var slotPosition: UInt64?
        }
        let storage = MemoryStorage()
        let database = try makeDatabase(storage)
        let kept = Kept()
        let first: [UInt8] = [1, 2, 3]
        try database.withTransaction { cursor in
            let slot = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("bytes"))])
            var writer = try ByteRecordWriter(database: database, at: slot.slotPointer)
            try writer.write(first.span)
            kept.slotPosition = slot.slotPointer.position
            kept.writer = consume writer
        }
        let committed = storage.bytes

        guard var writer = kept.writer.take() else {
            Issue.record("the writer was not kept")
            return
        }
        do throws(XitDBError) {
            try writer.write(first.span)
            Issue.record("a write after the transaction was accepted")
        } catch {
            #expect(error == .expectedTxStart)
        }
        do throws(XitDBError) {
            _ = try writer.finish(slotPosition: kept.slotPosition)
            Issue.record("the array was finished after the transaction")
        } catch {
            #expect(error == .expectedTxStart)
        }
        #expect(storage.bytes == committed)
    }

    /// Removing the only entry of an inner block of a map's trie leaves the
    /// block nothing to hold, and the slot above it is emptied, as in Zig.
    /// The engine never leaves a block with one entry itself; here one is
    /// made by writing to a slot of the trie.
    @Test func removingTheOnlyEntryOfAnInnerBlockEmptiesTheSlotAboveIt() throws {
        let database = try makeDatabase()
        // two hashes that share the four bits the trie looks at first, and
        // differ in the next four
        let first = KeyHash([UInt8](repeating: 0xAA, count: 19) + [0x00])
        let second = KeyHash([UInt8](repeating: 0xBB, count: 19) + [0x10])
        try database.withTransaction { cursor in
            let map = try cursor.writePath([.hashMapInit()])
            _ = try map.writePath([.hashMapGet(.value, first), .write(.uint(1))])
            _ = try map.writePath([.hashMapGet(.value, second), .write(.uint(2))])
            let rootBlock = try map.slot.value
            let inner = try database.reader.slot(at: rootBlock)
            #expect(inner.tag == .index)

            _ = try map.writePath([.hashMapGet(.kvPair, second), .write(.slot(nil))])
            let gone = try map.readPath([.hashMapGet(.value, second)])
            #expect(gone == nil)
            let kept = try map.readPath([.hashMapGet(.value, first)])
            #expect(try kept?.readUInt64() == 1)

            let size = try database.storage.length
            _ = try map.writePath([.hashMapRemove(first)])
            let emptied = try database.reader.slot(at: rootBlock)
            #expect(emptied == Slot())
            #expect(try database.storage.length == size)
        }
    }
}

/// What is copied and what is changed in place, and what a transaction
/// commits: the parts of the engine where a mistake leaves every value
/// reading back right and only the file different. Each of these was a gap
/// found by changing the engine's source and seeing no test fail.
@Suite struct CopyOnWriteTests {
    let storage = MemoryStorage()
    let random = FixedRandom((1...50).map { UInt64($0) })

    private func makeDatabase() throws -> Database {
        try Database(storage: storage, hashSize: 20, hashID: nil, fileID: 4, random: random)
    }

    /// Data the transaction makes right at a cursor's freeze point is newer
    /// than the freeze, and is changed in place.
    @Test func dataMadeRightAtACursorsFreezePointIsNotCopied() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            var slot = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("list"))])
            try slot.freeze()
            let frozenAt = UInt64(storage.bytes.count)

            let list = try slot.writePath([.arrayListInit])
            #expect(try list.slot.value == frozenAt)
            let again = try slot.writePath([.arrayListInit])
            #expect(try again.slot.value == frozenAt)
            #expect(UInt64(storage.bytes.count) == frozenAt + 16 + 144)
        }
    }

    /// A collection keeps its own copy of the cursor, freeze point
    /// included: freezing the cursor after wrapping it changes nothing the
    /// collection does, which goes on writing in place. Freeze first, then
    /// wrap (D1).
    @Test func freezingACursorAfterWrappingItHasNoEffect() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            var slot = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("list"))])
            let list = try ArrayList(slot)
            try list.append(.uint(1))
            let header = try list.slot.value
            let length = storage.bytes.count

            try slot.freeze()
            try list.append(.uint(2))
            // in place: the slot still points at the header, which stays
            // where it was, and nothing was appended to the storage
            let position = try #require(slot.slotPointer.position)
            #expect(try database.reader.slot(at: position) == Slot(value: header, tag: .arrayList))
            #expect(storage.bytes.count == length)
            #expect(try list.count == 2)

            // a collection made from the frozen cursor copies the header
            // and the root block, and writes to the copy
            let frozen = try ArrayList(slot)
            #expect(try frozen.slot.value != header)
            #expect(storage.bytes.count == length + 16 + 144)
            try frozen.append(.uint(3))
            #expect(try frozen.count == 3)
            #expect(try list.count == 2, "the list wrapped before the freeze is left as it was")
        }
    }

    /// The same for the database's freeze: what is made right after it
    /// belongs to the transaction.
    @Test func dataMadeRightAfterTheDatabaseIsFrozenIsNotCopied() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            let slot = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("list"))])
            let before = try slot.writePath([.arrayListInit])
            try database.freeze()
            let frozenAt = UInt64(storage.bytes.count)

            // the list made before the freeze is copied now, through the
            // transaction's cursor (D24): the map's init copies its block
            // (144 bytes) to the freeze point, the get copies the entry's
            // pair record (20 + 18 bytes), then the list's init copies the
            // header and the root block after them
            let path: [PathPart] = [.hashMapInit(), .hashMapGet(.value, sha1("list")), .arrayListInit]
            let copied = try cursor.writePath(path)
            #expect(try copied.slot.value == frozenAt + 144 + 38)
            #expect(try copied.slot.value != (try before.slot.value))
            // and the copy is the transaction's own: the same path copies
            // nothing more
            let again = try cursor.writePath(path)
            #expect(try again.slot.value == frozenAt + 144 + 38)
            #expect(UInt64(storage.bytes.count) == frozenAt + 144 + 38 + 16 + 144)
        }
    }

    /// The cursor a callback is given has the freeze point of the cursor the
    /// path was called on: what that cursor froze is copied by writes in the
    /// callback too.
    @Test func aCallbacksCursorInheritsTheFreezePoint() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            var slot = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("list"))])
            let original = try slot.writePath([.arrayListInit])
            try slot.freeze()

            _ = try slot.writePath([.ctx]) { inner in
                let copy = try inner.writePath([.arrayListInit])
                #expect(try copy.slot.value != (try original.slot.value))
            }

            // a cursor that did not freeze still changes the list in place
            let unfrozen = try cursor.writePath([.hashMapGet(.value, sha1("list"))])
            let current = try unfrozen.slot.value
            _ = try unfrozen.writePath([.ctx]) { inner in
                let inPlace = try inner.writePath([.arrayListInit])
                #expect(try inPlace.slot.value == current)
            }
        }
    }

    /// Cutting a list down across a change of depth makes one of its lower
    /// blocks the new root. That block may belong to an earlier moment, and
    /// roots are written to directly, so it is copied first.
    @Test func aSliceThatMakesTheListShallowerLeavesThePastAlone() throws {
        let database = try makeDatabase()
        let root = database.rootCursor
        _ = try root.writePath([.arrayListInit, .arrayListAppend, .arrayListInit, .ctx]) { list in
            for index in 0..<20 {
                _ = try list.writePath([.arrayListAppend, .write(.uint(UInt64(index)))])
            }
        }
        let first = try root.readPathSlot([.arrayListGet(-1)])
        _ = try root.writePath([.arrayListInit, .arrayListAppend, .write(.slot(first)), .arrayListInit, .ctx]) { list in
            _ = try list.writePath([.arrayListSlice(size: 5)])
            _ = try list.writePath([.arrayListGet(0), .write(.uint(99))])
            _ = try list.writePath([.arrayListAppend, .write(.uint(100))])
        }

        let past = try #require(try root.readPath([.arrayListGet(0)]))
        #expect(try past.count == 20)
        for index in 0..<20 {
            #expect(try #require(try past.readPath([.arrayListGet(Int64(index))])).readUInt64() == UInt64(index))
        }
        let present = try #require(try root.readPath([.arrayListGet(1)]))
        #expect(try present.count == 6)
        let values = try (0..<6).map { try #require(try present.readPath([.arrayListGet($0)])).readUInt64() }
        #expect(values == [99, 1, 2, 3, 4, 100])
    }

    @Test func aSliceToTheCurrentSizeChangesNothingAndALargerOneFails() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            let list = try cursor.writePath([.arrayListInit])
            for index in 0..<3 {
                _ = try list.writePath([.arrayListAppend, .write(.uint(UInt64(index)))])
            }
            _ = try list.writePath([.arrayListSlice(size: 3)])
            #expect(try list.count == 3)
            #expect(throws: XitDBError.indexOutOfRange) { try list.writePath([.arrayListSlice(size: 4)]) }
            #expect(try list.count == 3)
            _ = try list.writePath([.arrayListSlice(size: 0)])
            #expect(try list.count == 0)
            #expect(try list.readPath([.arrayListGet(0)]) == nil)
        }
    }

    // MARK: What a transaction commits

    /// A transaction that writes nothing still commits, and the root it
    /// commits is the one it started from.
    @Test func aTransactionThatWritesNothingKeepsTheRoot() throws {
        let database = try makeDatabase()
        // on an empty root
        try database.withTransaction { _ in }
        #expect(try database.rootCursor.slot.isEmpty)
        #expect(try database.committedSize == 57 + 9 + 25)

        // on a root that is a plain value
        var root = database.rootCursor
        try root.write(.uint(5))
        let size = try database.committedSize
        try database.withTransaction { _ in }
        #expect(try database.rootCursor.readUInt64() == 5)
        #expect(try database.committedSize == size + 9 + 25)
    }

    static let initParts: [PathPart] = [
        .arrayListInit,
        .hashMapInit(counted: false, set: false),
        .hashMapInit(counted: false, set: true),
        .hashMapInit(counted: true, set: false),
        .hashMapInit(counted: true, set: true),
    ]

    /// For every kind of collection: initialising a root that already is
    /// that collection commits nothing and draws no commit ID, and a
    /// transaction on such a root leaves it the kind it was.
    @Test(arguments: 0..<5)
    func initialisingAnInitialisedRootIsFreeForEveryCollection(partIndex: Int) throws {
        let part = Self.initParts[partIndex]
        let database = try makeDatabase()
        let created = try database.rootCursor.writePath([part])
        let tag = try created.slot.tag
        #expect(tag == part.initTag)
        let size = try database.committedSize
        let drawn = random.remaining

        let again = try database.rootCursor.writePath([part])
        #expect(try again.slot == (try created.slot))
        #expect(try database.committedSize == size)
        #expect(random.remaining == drawn)

        // a transaction on it: the root is copied by its own init part, and
        // stays the kind of collection it was
        try database.withTransaction { cursor in
            if tag == .arrayList {
                _ = try cursor.writePath([.arrayListAppend, .write(.uint(1))])
            } else {
                _ = try cursor.writePath([.hashMapGet(.key, sha1("k")), .write(.uint(1))])
            }
        }
        #expect(try database.rootCursor.slot.tag == tag)
        #expect(random.remaining == drawn - 1)
        if tag != .hashMap && tag != .hashSet {
            #expect(try database.rootCursor.count == 1)
        }

        // any other init is a transaction, and is refused or changes the root
        let other = Self.initParts[(partIndex + 1) % 5]
        let before = try database.committedSize
        _ = try? database.rootCursor.writePath([other])
        if try database.committedSize != before {
            #expect(try database.rootCursor.slot.tag == other.initTag)
        }
    }

    /// Initialising an initialised root also discards what an unfinished
    /// transaction left after the committed size, without committing.
    @Test func aFreeInitDiscardsLeftoverBytes() throws {
        let database = try makeDatabase()
        _ = try database.rootCursor.writePath([.arrayListInit, .arrayListAppend, .write(.uint(1))])
        let committed = storage.bytes

        let leftover = MemoryStorage(bytes: committed + [UInt8](repeating: 0xAB, count: 40))
        let reopened = try Database(storage: leftover, hashSize: 20, hashID: nil, fileID: nil, random: random)
        let drawn = random.remaining
        #expect(leftover.bytes.count == committed.count + 40)

        _ = try reopened.rootCursor.writePath([.arrayListInit])
        #expect(leftover.bytes == committed)
        #expect(random.remaining == drawn)
    }

    // MARK: Cursors

    /// Reading from the root gives a cursor pinned to the root slot in the
    /// trailer of the commit it was read from.
    @Test func aCursorReadFromTheRootIsAtTheTrailersSlot() throws {
        let database = try makeDatabase()
        _ = try database.rootCursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("a")), .write(.uint(1))])
        let pinned = try #require(try database.rootCursor.readPath([]))
        let position = try #require(pinned.slotPointer.position)
        #expect(position == (try database.committedSize) - 25)
        #expect(try database.reader.slot(at: position) == (try pinned.slot))

        // a later commit does not move it
        _ = try database.rootCursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("b")), .write(.uint(2))])
        #expect(try pinned.readPath([.hashMapGet(.value, sha1("b"))]) == nil)
        #expect(try database.rootCursor.readPath([.hashMapGet(.value, sha1("b"))]) != nil)
    }

    /// A cursor at an entry of a map is at the slot of the map's trie that
    /// points at the entry, in a read path and in a write path.
    @Test func aCursorAtAnEntryIsAtTheTriesSlot() throws {
        let database = try makeDatabase()
        try database.withTransaction { cursor in
            _ = try cursor.writePath([.hashMapInit(), .hashMapGet(.value, sha1("a")), .write(.uint(1))])
            let written = try cursor.writePath([.hashMapGet(.kvPair, sha1("a"))])
            let writtenPosition = try #require(written.slotPointer.position)
            #expect(try database.reader.slot(at: writtenPosition) == (try written.slot))
            #expect(try written.slot.tag == .kvPair)
        }
        let read = try #require(try database.rootCursor.readPath([.hashMapGet(.kvPair, sha1("a"))]))
        let readPosition = try #require(read.slotPointer.position)
        #expect(try database.reader.slot(at: readPosition) == (try read.slot))
    }

    /// `writeIfEmpty` on a root cursor looks at the root as it is now, not
    /// at what the cursor saw when it was made.
    @Test func writeIfEmptyOnARootCursorSeesTheCurrentRoot() throws {
        let database = try makeDatabase()
        var kept = database.rootCursor
        var other = database.rootCursor
        try other.write(.uint(1))

        try kept.writeIfEmpty(.uint(2))
        #expect(try database.rootCursor.readUInt64() == 1)
    }

    @Test func aHashOfTheWrongSizeIsRefused() throws {
        let database = try makeDatabase()
        let short = KeyHash([1, 2, 3])
        let long = KeyHash([UInt8](repeating: 1, count: 21))
        _ = try database.rootCursor.writePath([.hashMapInit(counted: true)])
        for hash in [short, long] {
            #expect(throws: XitDBError.invalidHashSize) {
                try database.rootCursor.readPath([.hashMapGet(.value, hash)])
            }
            #expect(throws: XitDBError.invalidHashSize) {
                try database.rootCursor.writePath([.hashMapGet(.value, hash), .write(.uint(1))])
            }
            #expect(throws: XitDBError.invalidHashSize) { try database.rootCursor.writePath([.hashMapRemove(hash)]) }
        }
        #expect(try database.rootCursor.count == 0)
    }

    // MARK: Counts that cannot be right

    /// A count that would overflow or go below zero comes from a damaged
    /// file. It is reported, and nothing is changed.
    @Test func aCountThatCannotChangeIsReported() throws {
        let database = try makeDatabase()
        var mapPosition = 0
        var listPosition = 0
        try database.withTransaction { cursor in
            let map = try cursor.writePath([
                .hashMapInit(), .hashMapGet(.value, sha1("map")), .hashMapInit(counted: true),
            ])
            _ = try map.writePath([.hashMapGet(.value, sha1("a")), .write(.uint(1))])
            mapPosition = Int(try map.slot.value)
            let list = try cursor.writePath([.hashMapGet(.value, sha1("list")), .arrayListInit])
            _ = try list.writePath([.arrayListAppend, .write(.uint(1))])
            listPosition = Int(try list.slot.value)
        }

        func damaged(at position: Int, _ value: UInt64) throws -> Database {
            var bytes = storage.bytes
            bytes.replaceSubrange(position..<(position + 8), with: bigEndianBytes(value))
            return try Database(
                storage: MemoryStorage(bytes: bytes), hashSize: 20, hashID: nil, fileID: nil, random: random)
        }
        let countedMap: [PathPart] = [.hashMapGet(.value, sha1("map")), .hashMapInit(counted: true)]

        // a counted map that says it is full to the last number. The init
        // copied its block before the count was checked, which poisons the
        // transaction (finding 16); it rolls back, and so do the two below
        let full = try damaged(at: mapPosition, .max)
        expectPoisoned {
            try full.withTransaction { cursor in
                #expect(throws: XitDBError.invalidCount) {
                    try cursor.writePath(countedMap + [.hashMapGet(.value, sha1("new")), .write(.uint(2))])
                }
            }
        }
        // and one that says it is empty, with an entry in it
        let empty = try damaged(at: mapPosition, 0)
        expectPoisoned {
            try empty.withTransaction { cursor in
                #expect(throws: XitDBError.invalidCount) {
                    try cursor.writePath(countedMap + [.hashMapRemove(sha1("a"))])
                }
            }
        }
        // a list that says it has as many elements as there are numbers
        let endless = try damaged(at: listPosition, .max)
        expectPoisoned {
            try endless.withTransaction { cursor in
                #expect(throws: XitDBError.self) {
                    try cursor.writePath([.hashMapGet(.value, sha1("list")), .arrayListInit, .arrayListAppend])
                }
            }
        }
    }

    /// A hash longer than the sixty-four bytes `KeyHash` keeps inline takes
    /// its other path, an array behind the inline storage, which only the
    /// fuzzer exercised before this: a map of hundred-byte hashes puts,
    /// reads back, iterates and removes, an entry gives its hash back whole,
    /// and the hash type itself compares and copies the long form.
    @Test func aHashLongerThanTheInlineCapacityWorks() throws {
        let database = try Database(creating: MemoryStorage(), hashSize: 100)
        func hash(_ byte: UInt8) -> [UInt8] { [UInt8](repeating: byte, count: 100) }
        let map = try HashMap<ReadWrite>(database.rootCursor)
        for byte: UInt8 in 1...3 {
            try map.put(.uint(UInt64(byte)), forHash: hash(byte))
        }
        #expect(try map.cursor(forHash: hash(2))?.readUInt64() == 2)
        #expect(try map.entry(forHash: hash(3))?.hash == hash(3))
        var seen: Set<UInt64> = []
        var iterator = try map.iterator()
        while let entry = try iterator.next() {
            let pair = try entry.readEntry()
            #expect(pair.hash == hash(UInt8(try pair.value.readUInt64())))
            seen.insert(try pair.value.readUInt64())
        }
        #expect(seen == [1, 2, 3])
        try map.remove(forHash: hash(1))
        #expect(try map.cursor(forHash: hash(1)) == nil)
        #expect(try map.cursor(forHash: hash(2))?.readUInt64() == 2)
        #expect(throws: XitDBError.invalidHashSize) { try map.put(.uint(9), forHash: [UInt8](repeating: 9, count: 64)) }

        let long = KeyHash(hash(7))
        #expect(long.count == 100)
        #expect(long.bytes == hash(7))
        #expect(long == KeyHash(hash(7)))
        #expect(long != KeyHash(hash(8)))
        #expect(long != KeyHash([UInt8](repeating: 7, count: 64)))
        var copy = [UInt8](repeating: 0, count: 100)
        var span = copy.mutableSpan
        long.copyBytes(into: &span)
        #expect(copy == hash(7))
    }
}
