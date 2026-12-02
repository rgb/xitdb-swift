# ``XitDB/Database``

## Topics

### Opening and creating

See <doc:Storage>, and <doc:Recovery> for a file whose root header or last trailer is damaged.

A database given a hasher takes keys; one given a hash size alone takes hashes. See <doc:Hashing>.

A reader that is never to write opens a ``ReadOnlyDatabase``, which has these reading members and no others.

- ``init(opening:hashing:)``
- ``init(creating:hashing:hashID:fileID:)``
- ``recover(_:hashing:ignoringRootHeader:)``
- ``init(opening:hashSize:)``
- ``init(creating:hashSize:hashID:fileID:)``
- ``recover(_:ignoringRootHeader:)``
- ``header``

### Reading and writing

Everything starts at the root cursor, and a transaction groups writes. See <doc:Transactions>, and
<doc:CloningFreezeAndStaleHandles> for what a freeze does.

- ``rootCursor``
- ``withTransaction(_:)``
- ``freeze()``
- ``committedSize``

### A commit that was not synced

A commit that stands and is not known to be on the disk is ``XitDBError/commitNotSynced(_:)``: its last sync failed, or
its root header's write threw and the header was read back written. The next commit that passes makes the sync good; a
program with nothing more to commit, or one that has just opened a database, asks the database for it. See <doc:Errors>.

- ``sync()``
- ``hasUnsyncedCommit``

### Snapshots

A snapshot hands one commit to other threads and tasks, and a ``SnapshotDatabase`` reads it. See
<doc:ConcurrencyAndSnapshots>.

- ``snapshot()``

### Compacting

See <doc:Compaction>.

- ``compact(into:hashID:fileID:offsetMap:)``
- ``compact(into:offsetMap:)``

### Replicating

See <doc:Replication>.

- ``replicaState``
- ``replicationStart(for:)``
- ``readCommitted(from:to:into:)-(_,_,Sink)``
- ``readCommitted(from:to:into:)-(_,_,[UInt8])``
- ``readCommitted(from:to:)``
- ``applyReplicated(at:from:count:)``
- ``applyReplicated(at:bytes:)``
