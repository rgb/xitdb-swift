# Recovery

What opening does with a root header it cannot trust, what recovering does, and what it can lose.

## Overview

A file starts with a header of 20 bytes and then the root header, which holds the committed size: eight bytes that every
commit rewrites last, at offset 24 in a version 2 file and at 29 in a version 1 file (see <doc:Storage>). Every commit ends
with a trailer of 25 bytes, whose checksum covers the file's ID, the trailer's own position, the root slot and the commit's
ID. So a trailer that verifies is the end of a commit of this file, written where it is.

Opening reads the header, then the root header, and checks that the committed size ends at a trailer that verifies. It writes
nothing. A root header that fails the check is refused, and ``Database/recover(_:ignoringRootHeader:)`` is the one call that
does anything about it. That call cuts a database back to an earlier commit of its own, which can lose the commits after it.

### What a root header can be

The examples are a history of three moments. Its commits end at 57 bytes (the new database), 251 (the empty history),
and 639, 1,027 and 1,415 (one moment each).

- **Sound.** The committed size is inside the file and ends at a trailer that verifies. The file opens. Bytes past the committed
  size, if there are any, are what an unfinished transaction left, and the next transaction discards them.
- **Damaged in its size.** The size is not zero, and is past the end of the file, smaller than a database can be, or not at a
  trailer that verifies, as when the root header's own write was torn: by a power loss, or by a storage that failed in that
  write, which the call that was committing threw as ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` (<doc:Errors>).
  Opening throws ``XitDBError/untrustedRootHeader(lastVerified:)``, and `lastVerified` is where the last trailer that verifies
  ends: 1,415 here, as nothing else is wrong.
- **Zero.** A committed size of zero is not taken for damage. A file longer than a new database whose size is zero opens,
  whatever left it so, as a database without a first commit, in which nothing can be read: that is what a full copy that did
  not finish can leave (see the last section). If it happens to a database that had commits,
  ``Database/recover(_:ignoringRootHeader:)`` takes it back to the last one that verifies, and `xitdb-dump` says where that
  is: see <doc:ReadingAFileWithXitdbDump>. A file no longer than a new database whose size is zero is a creation that did not
  finish, which opening refuses: see <doc:Storage>.
- **Pointing at a damaged trailer**, or past the end of a file that was cut short. Opening throws the same error, and
  `lastVerified` is the end of the commit before: 1,027.
- **In a file with no commit to go back to.** If the file does not start with a database's header, or no trailer in it verifies,
  opening throws ``XitDBError/invalidDatabase``, as there is nothing to recover to. A damaged file ID in the header does that too,
  since every trailer's checksum covers it, even with every commit intact. A file too short for its headers throws
  ``XitDBError/endOfStream``, and an empty one ``XitDBError/invalidDatabase``.

The trailers are checksummed and the data is not. A changed byte in a value, with the root header and the trailers intact, opens
without an error and reads back wrong. Recovery does not help there, and nothing detects it: see <doc:Errors>.

### Recovering

On a root header that opening refused, ``Database/recover(_:ignoringRootHeader:)`` scans the storage back from its end for
the last trailer that verifies, cuts the storage off after it, writes that commit's end as the committed size, syncs, and opens
the database. ``Database/recover(_:hashing:ignoringRootHeader:)`` does the same and opens it with a hasher, as
``Database/init(opening:hashing:)`` does; it checks the hasher's size first, and refuses another with
``XitDBError/invalidHashSize`` before it cuts anything:

```swift
func openOrRecover(_ storage: any WritableStorage) throws(XitDBError) -> Database {
    do {
        return try Database(opening: storage, hashing: SHA256.self)
    } catch .untrustedRootHeader(let lastVerified) {
        // Copy the file first if what lies past lastVerified might be wanted.
        print("cutting the file back to \(lastVerified) bytes")
        return try Database.recover(storage, hashing: SHA256.self)
    }
}
```

On the file cut short by one byte, that gives a database of two moments and 1,027 bytes. The third commit is gone, because its
trailer was. From there the database goes on as any other.

What to know before calling it:

- **It can lose a commit.** Everything after the last trailer that verifies is discarded: a commit whose trailer was damaged, and
  whatever followed. If those bytes might be wanted, copy the file first. Opening never drops anything; the bytes stay as they
  are until you call this.
- **A sound root header is the commit.** Called on a file whose root header is sound, it opens the database at the commit the
  root header names, cuts off what lies past it, and writes nothing. It does not go on to a later trailer, even one that
  verifies. A trailer's checksum covers the trailer and not the data before it, so after a power loss a trailer can be in the
  file whose data never arrived; the root header, which a commit writes only once its data is synced, is what says that a
  commit is whole.
- **Going by the trailers alone has to be asked for.** A process that died after a transaction's trailer and before its root
  header, on a machine that kept running, leaves a complete transaction past the committed size. Recovering with
  `ignoringRootHeader: true` commits it: a file that opens with two moments recovers to three. Ask for it only when you know
  that the data before that trailer is there. After a power loss you do not, and a file recovered that way can open without an
  error and read as damaged, or as a database with nothing in it.
- **It does not go past a commit it cannot read, either.** A root header that names a trailer which verifies, and whose root
  slot has a tag this version does not know, is refused with ``XitDBError/invalidEnumTag``, as opening refuses it, and nothing
  is cut. A trailer that verifies was written so, by a version of the format that knows more than this one. It is not damage,
  and recovering neither goes on to a later trailer unasked nor cuts back before it, which would destroy what the newer
  version wrote. With `ignoringRootHeader: true` it goes to the last trailer that verifies, and refuses that one the same way
  if its tag is unknown.
- **It takes a storage that can be written**, since it mends the root header and cuts what follows the commit it goes to.
  A file opened to be read, a ``ReadOnlyFileStorage``, is none, and asking for its recovery does not compile: open the
  file with ``BufferedFileStorage`` or ``FileStorage`` to recover it.
- **It ends as a commit does** where it writes the committed size: a failure of the storage in the sync after that write is
  ``XitDBError/commitNotSynced(_:)``, after which the file is recovered, and is to be opened again; so is a failure of the write
  itself where the storage has the size all the same. Any other failure of that write is
  ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)``: a recovery has no root header from before to tell "not recovered"
  by. Made again once the storage reads, it finishes what this one began; where the root header did land it writes and syncs
  nothing, so call ``Database/sync()`` on the database it returns, as after ``XitDBError/commitNotSynced(_:)`` (<doc:Errors>).
  The database it then opens reads the file afresh, so a storage that fails there throws its own error after the file was
  mended.
- **It refuses a file with no commit to go back to**, with ``XitDBError/invalidDatabase``, or ``XitDBError/endOfStream`` if the
  storage is too short for a header, and leaves the storage as it was.

### What a power loss can leave

A commit writes its data and its trailer, syncs, rewrites the root header, and syncs again. At ``Durability/full`` and
``Durability/ordered``, the first sync keeps the data ahead of the root header, so after a power loss the root header names a
commit that reached the disk, or an earlier one. A later transaction's trailer can lie past it, with its data or without:
opening reads as of the root header, and recovering keeps to it. What can still happen is a root header whose own write was
torn, which opening refuses and recovering repairs, keeping the commit whose trailer made it.

Without that order, the root header can reach the disk ahead of the commit it names. That is ``Durability/unsynced``, and a volume
on which the storage has to settle for plain `fsync` on macOS. If the trailer it names did not arrive, opening refuses the file,
and recovering takes it back to the last commit whose trailer did. The original does not open such a file at all. If the trailer
arrived and some of the data before it did not, opening accepts the file, and the missing bytes read as whatever is there.

Recovering checks trailers and nothing else. Where writes are not kept in order, a trailer can reach the disk before some of the
data it ends, and recovering keeps that commit with whatever the missing bytes read as. Use ``Durability/ordered`` or
``Durability/full`` for a file that has to survive a power loss: see <doc:Transactions>.

### A replica after a failed sync at 0

A sync at 0 checks the source's database header, and that the count holds a database, before it touches the replica, and one
that fails there leaves the replica as it was. On a file it goes on into a new file, which takes the replica's name only once it
is whole, so a sync that fails before then leaves the replica's database as it was too, and there is nothing to recover; once it
has the name, a failure is ``XitDBError/commitNotSynced(_:)``, and the replica is the new database (see <doc:Replication>). In
memory, and in a storage of your own, it empties the replica and writes the source's file from its start, as the original does,
so one that fails partway leaves the start of the source's file: a database without a first commit, whose committed size is
zero. A file that the original, or a version of this package up to 0.5.1, was syncing in place is left so too. A sync from a
``ByteSource`` writes the data after the headers in blocks of 4,096 bytes, each once all of it has arrived, so what is left ends
where the last whole block does; one from an array leaves all it was given. If that is longer than a new database, it opens, and
there are two ways on. Its ``Database/replicaState`` is a size of zero and a checksum of zero, to which the source answers 0, so
the next sync replaces it whole. Or, if what is left reaches past the end of one of the source's commits, it holds that commit
whole, and recovering keeps the last such commit. The source can then send only the rest:

```swift
// What arrived holds the source's earlier commits. Keep the last of them.
replica = try Database.recover(replicaStorage)
let start = try source.replicationStart(for: try replica.replicaState)
let end = try source.committedSize
let bytes = try source.readCommitted(from: start, to: end)
try replica.applyReplicated(at: start, bytes: bytes)
```

Take as the source the history above with a fourth moment that stores a byte array of 5,000 bytes, which takes the file to 6,811
bytes. A sync into memory from a ``ByteSource`` whose connection drops after 4,500 bytes leaves the headers and the first block,
4,128 bytes. Recovering keeps the three moments, to 1,415, and the sync sends the last 5,396. One that stops within the first
block leaves the headers alone, 32 bytes, and there is nothing to recover: recovering throws, and opening refuses what is left,
as it refuses a creation that did not finish. The database that ran the sync can still take the next one from 0, and after a
restart so can a database created over what is left. See <doc:Replication>.

## See Also

- ``Database/recover(_:ignoringRootHeader:)``
- ``XitDBError/untrustedRootHeader(lastVerified:)``
- <doc:Errors>
- <doc:Storage>
- <doc:Replication>
