# Compaction

Getting space back: a new database holding only what the latest moment reaches.

## Overview

A database only grows. A transaction appends what it changes, and nothing committed is ever removed, because an earlier
moment may still refer to it. So a file holds every earlier state of the database, whether or not you still want them.

Compaction writes a new database holding what the latest moment reaches, and nothing else. The source is not touched. In
one test, a history of 1,000 small moments took 1,025,627 bytes, and its compacted copy 10,629.

The examples are in a database given `SHA256` as the hasher of its keys: see <doc:Hashing>. They force-unwrap a lookup
where the value was just written; real code handles the `nil` that means it is not there. Where they use `database`, it is a
database with a history, as in <doc:MomentsAndHistory>.

### Compacting

``Database/compact(into:hashID:fileID:offsetMap:)`` takes a storage for the new database, and returns it:

```swift
// A new file, for the compacted database.
let target = try BufferedFileStorage(path: "compact.db", access: .truncate)

// Where the copy remembers what went where.
var offsets = MemoryOffsetMap()

let compacted = try database.compact(into: target, offsetMap: &offsets)

// The history is one moment long, and it is the latest.
let history = try ArrayList<ReadOnly>(compacted.rootCursor)
```

The new database takes this one's hash size and the hasher this one was given, and its hash ID unless you give another.
It gets a new random file ID unless you give one, so it is a new file as far as replicas are concerned: see
<doc:Replication>. In an empty storage, or one that holds only what a creation that did not finish left, it is created
at format version 2, whatever this one's version is: see <doc:Storage>.

A compaction ends with the target's commit, and a failure of the storage there is the target's, thrown as a
transaction's is (<doc:Errors>): after ``XitDBError/commitNotSynced(_:)`` the target holds the compacted database,
committed, though the call threw; the storage's own error from the root header's write says that it does not; and after
``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` it may, which its committed size settles, the storage opened
again where the call handed out no database. Into an empty storage the compaction first creates the target, with a
commit of its own that can fail the same way: what a failure leaves from then until the compaction's commit is an empty
database, or a creation that did not finish, and a compaction into it can be run again.

The source can be a ``SnapshotDatabase``, made over a ``Snapshot``, so that another task compacts the snapshot's commit
while the writer goes on committing. A snapshot of one collection, made with ``Snapshot/init(_:)``, is not a whole
commit, and compacting a ``SnapshotDatabase`` over one is refused with ``XitDBError/subCollectionSnapshot``.

A compaction from a snapshot reads through the map of the storage the snapshot was taken from, as that storage was
opened, so a snapshot of a storage opened with ``FileReading/memoryMap``, the writer's way for reads by key, brings a
cold file in a page at a time (<doc:HowAFileIsRead>). The task that compacts opens the file itself, to be read, with
``FileReading/memoryMapReadAhead``, which tells the system nothing of how the file is read, and compacts a snapshot of
that, beside the writer's storage in the same process. Neither the storage nor the database is `Sendable`, so it opens
both itself, by the path, and asks the storage the database hands out, ``ReadOnlyDatabase/fileStorage``, what the list
below asks:

```swift
// The task that compacts: the file opened to be read, through a map that reads ahead,
// and the commit a snapshot pins.
let reader = try ReadOnlyDatabase(
    path: "main.db", reading: .memoryMapReadAhead, hashing: SHA256.self)
let pinned = SnapshotDatabase(try reader.snapshot())
let target = try BufferedFileStorage(path: "compact.db", access: .truncate)
var offsets = MemoryOffsetMap()
let compacted = try pinned.compact(into: target, offsetMap: &offsets)
```

The snapshot pins the commit, so the task knows which one it compacted; `reader.compact(into:offsetMap:)` reads ahead as
well, and takes whichever commit is last when it begins. A file lock is `flock`'s, which belongs to the open file and
not to the process, so a reader that asked for ``FileLock/shared`` would be refused beside the writer's
``FileLock/exclusive`` even in the same process: it asks for none, which nothing refuses, and its going does not let the
writer's lock go. The reader's map takes the file's length in address space a second time, in segments of 64 MB. What
can go wrong:

- **A full copy onto the file by the writer meanwhile.** The compaction finishes on the old database, whole, and a
  program that then gives the compacted file the name puts the old database over the new one: ask
  ``ReadOnlyFileStorage/isStillAtPath`` of the reader's `fileStorage` before the rename.
- **A recovery of the file while the reader is open**, back before a commit the reader has read, takes pages from under
  its map, which is a signal and no error: recover with no reader open.
- **A reader opened while the writer is halfway through a commit** can be refused with ``XitDBError/invalidDatabase`` or
  ``XitDBError/truncatedDatabase``, and is never given a wrong database: open it again.
- **On a volume the library does not map**, the reader reads by file calls, and ``ReadOnlyFileStorage/isMemoryMapped``,
  asked of its `fileStorage`, says so.

### A source read through a memory map

A storage opened with ``FileReading/memoryMap`` tells the system that its file is read in no order, which is right for
reads by key and wrong for a compaction, which follows the pointers from the root, in the file's own order for data
written in order. So for the length of a compaction of the database itself the storage reads through a second mapping of
its file, left to the system's reading ahead: <doc:HowAFileIsRead> says what that costs and gains. Nothing else about
the reads changes. Only your own offset map can read through the storage in that while, if its code reads this same
storage: it gets the same bytes, and a snapshot it takes there is given the storage's own map. A ``SnapshotDatabase``
over such a storage has no second mapping: compact a snapshot of a reader of its own, as above.

### What is kept

What happens depends on the root:

- **A root that is an ``ArrayList``** is taken to be a history. Only its last moment survives, as the one element of a new
  list. The earlier moments are what compaction is there to discard.
- **A root that is anything else** is copied whole, a ``LinkedArrayList`` or a root set to nothing included.
- **An empty root** commits nothing, and you get an empty database.
- **An ``ArrayList`` at the root whose last element is empty is refused** with ``XitDBError/emptyLastMoment``, before
  anything is written to the target: a list with no elements, or a last element that was appended and never written before
  0.3.0, or by the original before `89da8e7`, however many elements come before it, and whether you meant the list as a
  history or not. Compacting it would give you an empty database, with neither the list nor those elements in it, which is
  what the original does. A last element set to nothing, with `.slot(nil)`, is a moment, and compacts. So does one appended
  and never written since then, which 0.3.0 keeps as a slot set to nothing: you get one moment, set to nothing.

A value or a collection is copied once, however many slots point at it, so two keys that shared a value before share it
afterwards, and a cycle ends. The exception is the partly filled blocks at the end of an array list, which are copied for each
list that has them.

Only the top-level list is treated as a history. A list inside a moment is data, and it is copied whole with all its
elements, which you can use: see "Forgetting one thing" below.

### A target you opened yourself

``Database/compact(into:offsetMap:)`` takes a database you have already opened, and which keeps its own file ID and hash ID:

```swift
// A database you opened yourself, with its own file ID and hash ID.
let target = try Database(creating: MemoryStorage(), hashing: SHA256.self, hashID: "sha2")
var offsets = MemoryOffsetMap()
try database.compact(into: target, offsetMap: &offsets)
```

Its root has to be empty and its hash size the same as the source's, and it keeps the hasher it was given. Otherwise the
call throws ``XitDBError/targetNotEmpty`` or ``XitDBError/invalidHashSize``. The first of these is also what stops you
compacting a database into itself.

A compaction is one ordinary transaction on the target. If it fails, what it wrote is discarded at once, as after any
transaction that fails, and nothing of it is reachable.

### The offset map

As it copies, a compaction has to remember where each object went, so that a second slot pointing at it is pointed at the
same copy and a cycle ends. That is an ``OffsetMap``. It is reset at the start, and it holds a mapping for every object
copied until the end, so one map can serve many compactions in turn.

``MemoryOffsetMap`` is the one to use unless the mappings will not fit in memory. It keeps two 64-bit numbers for each
object copied in a table it holds at most half full, which it doubles as it fills, and while it doubles it holds the old
table as well: 32 to 64 bytes an object, and up to 96 at a doubling. A compaction of a list of 4,000,000 values took 384
MiB for its two tables at the last doubling, about 100 bytes a value, and 256 MiB after it. If that is too much, keep
the offsets on disk, in another database:

```swift
// A scratch database holds the offsets, with hashes of eight bytes.
struct DiskOffsets: OffsetMap {
    var map: HashMap<ReadWrite>

    private func hash(_ offset: UInt64) -> [UInt8] {
        withUnsafeBytes(of: offset.bigEndian) { Array($0) }
    }

    mutating func reset() throws {
        var cursor = map.cursor
        try cursor.write(.slot(nil))
        map = try HashMap<ReadWrite>(cursor)
    }

    mutating func get(_ sourceOffset: UInt64) throws -> UInt64? {
        try map.cursor(forHash: hash(sourceOffset))?.readUInt64()
    }

    mutating func put(_ sourceOffset: UInt64, _ targetOffset: UInt64) throws {
        try map.put(.uint(targetOffset), forHash: hash(sourceOffset))
    }
}

// Nothing here needs to survive a crash, so nothing is synced.
let scratchStorage = try FileStorage(
    path: "offsets.db", access: .truncate, durability: .unsynced)
let offsetsDatabase = try Database(creating: scratchStorage, hashSize: 8)
let target = try BufferedFileStorage(path: "compact.db", access: .truncate)

// One transaction around the whole compaction, so that the offsets
// are not each committed on their own.
let compacted = try offsetsDatabase.withTransaction { cursor in
    var offsets = DiskOffsets(map: try HashMap<ReadWrite>(cursor))
    return try database.compact(into: target, offsetMap: &offsets)
}
```

An error thrown by your own map comes out of the compaction as ``XitDBError/callerError(_:)``, with your error inside it.

### What to do with the old file

That is up to you. Compaction leaves the source as it was, and the new database in another file. Anything committed to the
source after the compaction started is not in the new one, so stop writing first. Then, to replace the old file:

```swift
// Once nothing is writing to the old file, put the new one in its place.
_ = try FileManager.default.replaceItemAt(
    URL(fileURLWithPath: "main.db"),
    withItemAt: URL(fileURLWithPath: "compact.db"))
```

Other processes need to open the file again: one that has the old file open goes on reading the old file, and its
storage's `isStillAtPath`, such as ``ReadOnlyFileStorage/isStillAtPath``, is then `false`, which tells it to open the
path again. A ``Snapshot`` taken before the replacement goes on reading the old file too. It reads through the file it
was taken from, which stays open while the snapshot lives, so it reads the old bytes and is not affected.

### Forgetting one thing

Removing something from the latest moment and compacting does remove its bytes, and it also discards the history of
everything else. To evict one person's data and keep everyone else's history, keep the history you care about inside the
moment, where compaction will not discard it.

The top-level list is the only history that compaction discards. Here each person is a list of that person's versions, and a
`versions` list says which version of each person each global version had, by index:

```json
{
  "people": [
    ["Alice, 25"],
    ["Bob, 42", "Bob, 43"]
  ],
  "versions": [
    [0, 0],
    [0, 1]
  ]
}
```

A compaction cannot follow an integer, so `people` is the only way to reach Alice. To evict her, clear her slot in a new moment
and compact:

```swift
// Alice asks to be forgotten: clear her slot, and compact.
try history.append(.slot(try history.slot(at: -1))) { cursor in
    let moment = try HashMap<ReadWrite>(cursor)
    let people = try ArrayList<ReadWrite>(moment.putCursor(forKey: "people"))
    try people.put(.slot(nil), at: 0)
}

let target = MemoryStorage()
var offsets = MemoryOffsetMap()
let compacted = try database.compact(into: target, offsetMap: &offsets)
```

The bytes of "Alice, 25" are in the old file and not in the new one, and both of Bob's versions are in the new one. Your code then
has to deal with integers in `versions` that no longer lead anywhere. The old file still holds Alice until you delete it.

## See Also

- ``OffsetMap``
- ``MemoryOffsetMap``
- <doc:MomentsAndHistory>
- <doc:Replication>
