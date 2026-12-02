# Transactions

Grouping writes so that they commit together or not at all, what that does to the file, and what a commit costs.

## Overview

Every write happens in a transaction, and a transaction commits whole or not at all. There are two ways to run
one: give ``Database/withTransaction(_:)`` a body, or write through a collection at the root, where each write
is a transaction of its own. The history pattern of <doc:MomentsAndHistory> is the second kind, with a body.

The examples are in a database given `SHA256` as the hasher of its keys: see <doc:Hashing>.

### Running a transaction

``Database/withTransaction(_:)`` runs its body with a cursor at the root of the transaction, commits when the body
returns, and gives back what the body returned:

```swift
let database = try Database(creating: MemoryStorage(), hashing: SHA256.self)

let total = try database.withTransaction { cursor in
    let map = try HashMap<ReadWrite>(cursor)
    try map.put(UInt64(3), forKey: "apples")
    try map.put(UInt64(4), forKey: "pears")
    return 3 + 4
}
```

If the body throws, nothing it wrote stays, and the error comes out of the call as it was thrown:

```swift
struct OutOfStock: Error {}

try database.withTransaction { cursor in
    let map = try HashMap<ReadWrite>(cursor)
    try map.put(UInt64(0), forKey: "stock")
    throw OutOfStock()
}
```

### When an operation fails inside the body

The transaction is the only unit of rollback: nothing undoes part of one. So an operation that fails after it has
written to the storage poisons its transaction. From then on every write in it is refused with
``XitDBError/poisonedTransaction``, and so is the commit, which means the transaction rolls back when the body returns,
whatever the body did with the error. Reads still work.

```swift
let small = try Database(creating: MemoryStorage(maxSize: 2_000), hashing: SHA256.self)
do {
    try small.withTransaction { cursor in
        let map = try HashMap<ReadWrite>(cursor)
        try map.put(UInt64(1), forKey: "small")
        do {
            // Too large for the storage, and only found out
            // after the entry was written.
            let large = [UInt8](repeating: 7, count: 3_000)
            try map.put(large, forKey: "large")
        } catch XitDBError.maxSizeExceeded {
            // Caught, but the transaction is poisoned:
            // the next write, and the commit, fail.
        }
    }
} catch XitDBError.poisonedTransaction {
    // Nothing of the transaction stays, the small value included.
}
```

Having written means any write the operation issued to the storage, whether or not the bytes it wrote were different. Making
a collection is the one exception: its initialiser writes the collection's slot back even when it copies nothing, and that
alone does not count.

An operation that fails before it writes anything leaves the transaction as it was, and the body can catch the error and go on.
Every guard is of that kind: a write through a stale cursor (see <doc:CloningFreezeAndStaleHandles>), a structural slot, an
index that names no element, a collection of the wrong kind for its slot. What poisons is a failure partway: a storage that fails
or runs out of room, a byte array whose body throws, even with a guard's error such as ``XitDBError/byteWriterOpen``, or an
``ArrayList/append(_:_:)`` whose body throws, as the element is already there. The original commits what such an operation
left: see <doc:DifferencesFromTheOriginal>.

### A write through the root is a transaction

A collection made from ``Database/rootCursor`` writes through the root, and each such write commits:

```swift
let separately = try Database(creating: MemoryStorage(), hashing: SHA256.self)
let grouped = try Database(creating: MemoryStorage(), hashing: SHA256.self)

// Three commits: making the map is one, and each write is another.
let map = try HashMap<ReadWrite>(separately.rootCursor)
try map.put(UInt64(3), forKey: "apples")
try map.put(UInt64(4), forKey: "pears")

// One commit.
try grouped.withTransaction { cursor in
    let map = try HashMap<ReadWrite>(cursor)
    try map.put(UInt64(3), forKey: "apples")
    try map.put(UInt64(4), forKey: "pears")
}
```

The first database is 691 bytes after that and the second 335, and the first has paid for three times as many syncs.
If you make many writes, group them.

``ArrayList/append(_:_:)`` on a list at the root is the same kind of transaction, with a body that runs before
it commits. The body may write as much as it likes, so one element of the list costs one commit.

### Where a write is allowed

A write below the root needs a transaction in progress, and a write through the root must not have one in
progress, because it would commit before the transaction ended. Both are errors:

- ``XitDBError/expectedTxStart``: a write through a cursor below the root when no transaction is running.
- ``XitDBError/nestedTopLevelWrite``: a write through the root, a second ``Database/withTransaction(_:)``, or a
  ``Database/sync()``, while one is running.

A cursor belongs to the transaction that made it. Do not keep one for the next transaction; make a new one from
the root. With no transaction running, a write through it throws ``XitDBError/expectedTxStart``, and during a later
transaction ``XitDBError/staleCursor``. A read through it still works if its transaction committed, and reads what the
cursor saw; if the transaction did not commit, the read is refused with ``XitDBError/staleCursor`` too. A collection at
the root is the exception, because it reads the root again each time.

### What a commit does to the file

There is no journal and no write-ahead log. A transaction goes like this:

1. It discards any bytes past the committed size, which only an earlier failure can have left there, and appends
   a 9-byte copy of the root slot to work on. If the root is a collection, it also readies it as its initialiser does:
   an array list copies its header and first block, 160 bytes; a hash map or set its first block, 144, or 152 if it
   keeps a count; a linked array list or a sorted collection its header, 16.
2. The body's writes append to the end of the storage. What the transaction made itself is changed in place;
   anything older is copied first.
3. To commit, it appends a 25-byte trailer: the new root slot, a random commit ID, and a checksum over those, the
   file's ID and the trailer's position.
4. It syncs the storage.
5. It rewrites the committed size in the root header: eight bytes, at offset 24, or at 29 in a version 1 file (see
   <doc:Storage>). The transaction takes effect here. If this write fails, the database reads the eight bytes back at
   once: the size it wrote, and the commit stands, ``XitDBError/commitNotSynced(_:)``; the size from before, and nothing
   was committed, the storage's error as it came; neither, or no answer, and the call throws
   ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)``: the commit may stand or not, and the committed size says
   which once the storage reads again. After a commit that was not synced the database goes by that commit, as
   <doc:Errors> says.
6. It syncs the storage again. If this one fails, the call throws ``XitDBError/commitNotSynced(_:)``, and the commit
   stands, but it may not survive a crash or a power loss. The next commit that passes makes the sync, and
   ``Database/sync()`` asks for it again.

A failure at any earlier step is thrown as it came, and nothing is committed; so is a failure of step 5 that left the
root header as it was. The two errors of a commit's end are no rollback, and running the transaction again answers
neither: after ``XitDBError/commitNotSynced(_:)`` the transaction is committed, and the next builds on it; after
``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` the program asks ``Database/committedSize`` once the storage
reads again, which is the size the error carries if the commit stands, and the size from before if it does not.
<doc:Errors> says what else either can mean, and what a ``BufferedFileStorage`` adds.

So a transaction that writes nothing costs 34 bytes with an empty root, 50 with a linked array list or a sorted collection
at the root, 178 with a hash map or set, 186 with a counted one, and 194 with an array list.

A reader looks only at the root header. It reads the committed size there and takes the root from the trailer
that ends at that size, whose checksum it checks. So a transaction's bytes are invisible until step 5, and a
crash before that leaves bytes that nothing refers to.

Rolling back is cutting those bytes off. When a body throws, the storage goes back to its committed size at once, or, if
the storage refuses to be cut, when the next write gets there. If the process died instead, they stay until the next write discards them: a transaction, a replica's sync, or a
read-write collection made on the root cursor.

### Durability

A file storage is opened with a ``Durability``, which decides what the two syncs do:

```swift
let storage = try BufferedFileStorage(
    path: "cache.db", access: .create, durability: .unsynced)
```

A level that a program takes from its configuration is made from its word, `Durability(rawValue:)`: the three words are
`none`, ``Durability/unsynced``'s, and the other two levels' names (<doc:Storage>).

| Level | The syncs | After a power loss | A small commit took |
|---|---|---|---|
| ``Durability/full`` (the default) | A barrier, then a full flush of the drive | A commit that returned is there | about 4.1 ms |
| ``Durability/ordered`` | A barrier, twice | The file opens; the latest commits may be missing | 0.2 to 0.7 ms |
| ``Durability/unsynced`` | Nothing | The file may not open at all | about 0.012 ms |

The times are indicative: measured on 2026-11-18 on one machine, an Apple M4 with its internal SSD on APFS, macOS
27.2.1, by `XitDBBenchmark --commit-cost`. A commit there is a small transaction through a ``BufferedFileStorage``, a
moment appended to a history and one number put under a key; each time is the median of a run, of 300 commits at
``Durability/full``, 999 at ``Durability/ordered`` and 19,998 at ``Durability/unsynced``, and for ``Durability/ordered`` the
range is the tenth to the ninetieth percentile. Yours will differ, by a lot on another kind of disk. What to take from
them is the ratios: a full flush is expensive, and it is paid per commit, not per byte.

On Apple platforms a barrier is `F_BARRIERFSYNC` and a full flush is `F_FULLFSYNC`. On Linux there is no barrier call
and `fsync` waits for the drive to flush, so every sync there is a full flush: ``Durability/ordered`` gives what
``Durability/full`` gives, at the same price. ``Durability`` says which calls each level makes, and that a volume that
does not support one gets the next best.

The table has one hole, at every level. A power loss in the middle of rewriting the committed size can leave it
unreadable. Such a file does not open, although its commits are intact behind it: opening refuses it with
``XitDBError/untrustedRootHeader(lastVerified:)``, and ``Database/recover(_:ignoringRootHeader:)`` repairs it. See <doc:Recovery>, which also
says what recovering can keep at ``Durability/unsynced``.

None of the levels matters if only the process crashes: what has been written is in the operating system's hands
by then, and a commit that returned survives at every level. They are about power loss and system crashes.

How to choose:

- Use ``Durability/full`` for data you cannot get back, and group writes to keep the number of commits down.
- Use ``Durability/ordered`` where losing the last few transactions is acceptable and a damaged file is not.
- Use ``Durability/unsynced`` for a file you would delete after a crash anyway, such as a scratch database or a cache.

A ``MemoryStorage`` has nothing to sync, and its commits cost only what they write. <doc:Storage> says how a level is
given, along with the rest of how to open a file.

## See Also

- <doc:MomentsAndHistory>
- <doc:CursorsAndValues>
- <doc:CloningFreezeAndStaleHandles>
- <doc:Recovery>
- <doc:Storage>
- ``Database``
