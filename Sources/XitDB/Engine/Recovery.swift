// Opening a database whose root header cannot be trusted, and recovering
// one: opening refuses and names
// the last commit that verifies; a separate call cuts the storage back to
// it. Nothing is dropped except by that call.

extension DatabaseReader {
    /// Checks the root header as opening a database does.
    ///
    /// The root header is trusted when its committed size is at least a new
    /// database's, within the storage, and ends at a trailer whose checksum
    /// verifies: exactly when ``rootHeader()`` reads it. Otherwise the
    /// storage is scanned for the last trailer that verifies, so that the
    /// error can name where a recovery would cut.
    ///
    /// - Throws: `untrustedRootHeader(lastVerified:)` if the root header
    ///   cannot be trusted and some trailer verifies; `invalidDatabase` if
    ///   none does, as there is no commit to recover to; `endOfStream` if
    ///   the storage ends inside the root header; `invalidEnumTag` if the
    ///   trailer the root header names verifies but its root slot's tag is
    ///   unknown.
    func verifyRootHeader() throws(XitDBError) {
        do {
            _ = try rootHeader()
        } catch .invalidDatabase, .truncatedDatabase {
            guard let lastVerified = try lastVerifiedCommitEnd() else { throw .invalidDatabase }
            throw .untrustedRootHeader(lastVerified: lastVerified)
        }
    }

    /// The position after the last trailer whose checksum verifies,
    /// scanning back from the end of the storage, or `nil` if none does.
    ///
    /// A trailer's checksum covers the file ID, the position the trailer
    /// was written at and its own seventeen bytes, so a trailer of another
    /// file, or one that has moved, does not verify, and its sixty-four bits
    /// make a chance match negligible. That is what makes the scan safe:
    /// the first trailer found from the end is the end of a commit of this
    /// file.
    ///
    /// Every position from the storage's length down to the size of a new
    /// database of the file's format version is tried as the end of a
    /// trailer. The storage is read in
    /// windows from the end back, each overlapping the one before by one
    /// byte less than a trailer, so that a trailer across a window's edge
    /// is seen whole in the next.
    ///
    /// - Throws: `endOfStream` if the storage ends before its length said,
    ///   or ``XitDBError/storageFailure(errno:)`` if the storage fails.
    func lastVerifiedCommitEnd() throws(XitDBError) -> UInt64? {
        let length = try storage.length
        let header = self.header
        guard length >= header.minimumFileSize else { return nil }
        let trailerSize = Int(RootTrailer.byteCount)
        let window = UInt64(Self.scanWindow)
        // The first trailer starts right after the root header, which is
        // where the file's format version says.
        let lowest = header.dataStart
        // Every trailer's checksum starts with the file ID.
        var fileChecksum = CRC64XZ()
        fileChecksum.updateBigEndian(fileID)

        var buffer = [UInt8](repeating: 0, count: Self.scanWindow)
        var end = length
        while true {
            let start = max(lowest, end > window ? end - window : 0)
            let count = Int(end - start)
            var span = buffer.mutableSpan
            let read = try storage.read(into: &span, range: 0..<count, at: start)
            guard read == count else { throw .endOfStream }
            var offset = count - trailerSize
            while offset >= 0 {
                let position = start + UInt64(offset)
                var checksum = fileChecksum
                checksum.updateBigEndian(position)
                checksum.update(buffer.span, at: offset, count: 17)
                let recorded: UInt64 = buffer.span.bigEndian(at: offset + 17)
                if checksum.checksum == recorded {
                    return position + RootTrailer.byteCount
                }
                offset -= 1
            }
            if start == lowest { return nil }
            end = start + UInt64(trailerSize - 1)
        }
    }

    /// The size of the windows the scan reads: large enough that a scan
    /// over a damaged tail is a few reads, small enough to sit in a buffer.
    static let scanWindow = 64 * 1024
}

extension Database {
    /// Recovers a database whose root header cannot be trusted, by cutting
    /// the storage back to the last commit whose trailer verifies, and
    /// opens it.
    ///
    /// This is the call for a storage that ``init(opening:hashSize:)``
    /// refused with ``XitDBError/untrustedRootHeader(lastVerified:)``: a
    /// crash, a failed write or a damaged sector has left a root header
    /// whose committed size is past the end of the storage, smaller than a
    /// database can be, or not at a trailer whose checksum verifies. It is
    /// also the other way on from a full copy that did not finish, which
    /// opening accepts so that a sync from 0 can replace it: recovering it
    /// instead keeps the last commit of the source that arrived whole, from
    /// which the next sync goes on. And where a creation did not finish but
    /// its first trailer is whole, it finishes the creation. The
    /// storage is scanned from its end back for the last trailer that
    /// verifies, as the error's `lastVerified` was found; the storage is
    /// cut off after that trailer; the root header is written for it, that
    /// position as the committed size, where the file's format version
    /// keeps it; the storage is synced, as after a commit's root header;
    /// and the database is opened. Nothing else is written, and nothing is drawn from the
    /// system's randomness: the recovered database draws its commit IDs
    /// from it as an opened one does.
    ///
    /// **A commit may be lost by this call.** Everything after the last trailer
    /// that verifies is discarded: a commit whose trailer was damaged, and
    /// whatever followed it. This is the only call that cuts a database back to
    /// an earlier commit of its own; opening a damaged database fails instead,
    /// and its bytes stay as they were until this is called. Copy the storage
    /// first if the discarded bytes might be wanted. The article on recovery
    /// says what opening does with a root header it cannot trust and what
    /// recovering can lose.
    ///
    /// **A root header that is sound is the commit.** Where the root
    /// header's committed size ends at a trailer that verifies, as opening
    /// checks it, the database is recovered to that commit and nothing past
    /// it is adopted: what lies beyond is cut off, the root header is left
    /// as it is and nothing is written. That is where the original commits:
    /// the root header is written after the data is synced, so the commit it
    /// names is one whose data reached the storage. A trailer past it says
    /// less than it seems to. Its checksum covers the trailer and not the
    /// data before it, so after a power loss a trailer can verify whose
    /// data never arrived, and a database recovered to it opens and reads
    /// as damaged, or as empty.
    ///
    /// With `ignoringRootHeader` the scan goes by the trailers alone, as it
    /// does where the root header cannot be trusted: on a storage whose
    /// root header is sound, a transaction whose trailer reached the
    /// storage and whose root header did not, as a process that died
    /// between the two leaves, is then committed. Ask for it only when you
    /// know that the data before that trailer is there: after a process's
    /// death on a machine that kept running, and not after a power loss.
    ///
    /// A root header that names a trailer which verifies, and whose root
    /// slot has a tag this version does not know, is not gone past either:
    /// the call throws ``XitDBError/invalidEnumTag``, as opening does, and
    /// cuts nothing. Such a trailer is not damage. It was written so, by a
    /// version of the format that knows more than this one, and this call
    /// neither goes on to a later trailer unasked nor cuts back before
    /// it, which would destroy what that version wrote. With
    /// `ignoringRootHeader` it goes to the last trailer that verifies,
    /// and refuses that one the same way if its tag is unknown.
    ///
    /// - Parameters:
    ///   - storage: Where the database's bytes are. It must be writable
    ///     where the root header has to be written; the database becomes
    ///     the only writer to it.
    ///   - ignoringRootHeader: Whether to recover to the last trailer that
    ///     verifies even where the root header is sound and names an
    ///     earlier commit.
    /// - Returns: The recovered database, open.
    /// - Throws: ``XitDBError/invalidDatabase`` if the storage is empty or
    ///   does not start with a database header, or holds no trailer that
    ///   verifies, so that there is no commit to recover to; in both the
    ///   storage is left as it was. ``XitDBError/invalidVersion`` if the
    ///   format's version is one this implementation does not read;
    ///   ``XitDBError/endOfStream`` if the storage is too short to hold a
    ///   header, or ends before its length said; ``XitDBError/invalidEnumTag``
    ///   if the trailer recovered to has a root slot whose tag is unknown,
    ///   the one a sound root header names included, which is not gone
    ///   past either; ``XitDBError/storageFailure(errno:)`` if the storage
    ///   fails; ``XitDBError/commitNotSynced(_:)`` if it fails in the sync
    ///   after the root header's write, or in that write where the storage,
    ///   read back, has the root header all the same: the file is
    ///   recovered and to be opened, and the database opened is asked for
    ///   the sync, with ``sync()``, since a recovery made again finds the
    ///   root header sound, and writes and syncs nothing;
    ///   ``XitDBError/commitInDoubt(committedSizeIfItStands:_:)`` if it
    ///   fails in the write of the root header, which is what recovers the
    ///   file, and the storage cannot be read back or has anything else: a
    ///   recovery has no size from before to tell "not recovered" by;
    ///   and what ``init(opening:hashSize:)`` throws, which the storage
    ///   this call has just checked or written does not raise.
    public static func recover(
        _ storage: any WritableStorage, ignoringRootHeader: Bool = false
    ) throws(XitDBError) -> Database {
        try recover(
            storage, random: RandomSource(SystemRandomNumberGenerator()), ignoringRootHeader: ignoringRootHeader)
    }

    /// Recovers a database whose root header cannot be trusted, and opens
    /// it with the hasher of its keys.
    ///
    /// This is ``recover(_:ignoringRootHeader:)``, with everything said there, for a database
    /// that is opened with ``init(opening:hashing:)``: the database it
    /// returns holds the hasher. The hasher's size is checked against the
    /// header first, so a hasher of another size is refused before
    /// anything is cut.
    ///
    /// - Parameters:
    ///   - storage: Where the database's bytes are. It must be writable;
    ///     the database becomes the only writer to it.
    ///   - hashing: The hash function of the database's keys. Its
    ///     ``KeyHashing/size`` must be the database's hash size.
    ///   - ignoringRootHeader: Whether to recover to the last trailer that
    ///     verifies even where the root header is sound and names an
    ///     earlier commit.
    /// - Returns: The recovered database, open.
    /// - Throws: ``XitDBError/invalidHashSize`` if the database's hash size
    ///   is not the hasher's, in which case the storage is left as it was,
    ///   and what ``recover(_:ignoringRootHeader:)`` throws.
    public static func recover(
        _ storage: any WritableStorage, hashing: (some KeyHashing).Type, ignoringRootHeader: Bool = false
    ) throws(XitDBError) -> Database {
        try recover(
            storage, random: RandomSource(SystemRandomNumberGenerator()), hasher: KeyHasher(hashing),
            ignoringRootHeader: ignoringRootHeader)
    }

    /// Recovers a database with a given source of randomness for the
    /// recovered database's commit IDs. The recovery itself draws nothing.
    package static func recover(
        _ storage: any WritableStorage, random: any RandomNumberGenerator, ignoringRootHeader: Bool = false
    ) throws(XitDBError) -> Database {
        try recover(storage, random: RandomSource(random), ignoringRootHeader: ignoringRootHeader)
    }

    /// Recovers a database whose recovered database draws its commit IDs
    /// from a source another database draws from, and holds the hasher
    /// given, if any.
    ///
    /// - Throws: What ``recover(_:ignoringRootHeader:)`` throws, and
    ///   `invalidHashSize`, before anything is cut, if the database's hash
    ///   size is not the hasher's.
    package static func recover(
        _ storage: any WritableStorage, random: RandomSource, hasher: KeyHasher? = nil,
        ignoringRootHeader: Bool = false
    ) throws(XitDBError) -> Database {
        let header = try DatabaseHeader(reading: storage)
        if let hasher, Int(header.hashSize) != hasher.size { throw .invalidHashSize }
        let reader = DatabaseReader(storage: BuiltInStorage(storage), identity: DatabaseIdentity(header: header))

        // A root header that is sound, as opening checks it, names the
        // commit: its data was synced before the root header was written.
        // Nothing past it is adopted unless the caller asks for the
        // trailers alone. One that names a trailer which verifies and
        // whose root slot has a tag this implementation does not know is
        // refused here, as opening refuses it, and not gone past: a
        // trailer that verifies was written so, by a writer that knows
        // more than this version, and is not damage. Nothing is cut back
        // before such a trailer either, here or below, which would
        // destroy what a newer version wrote.
        let named: UInt64?
        if ignoringRootHeader {
            named = nil
        } else {
            do {
                named = try reader.rootHeader().fileSize
            } catch .invalidDatabase, .truncatedDatabase, .endOfStream {
                named = nil
            }
        }
        let commit: UInt64
        if let named {
            commit = named
        } else {
            guard let lastVerified = try reader.lastVerifiedCommitEnd() else { throw .invalidDatabase }
            commit = lastVerified
        }
        // The trailer's root slot must be one this implementation reads,
        // before anything is cut.
        _ = try reader.rootTrailer(endingAt: commit)

        if try storage.length > commit {
            try storage.truncate(to: commit)
        }
        if named == nil {
            let committedSize = InlineArray<8, UInt8> { (output: inout OutputSpan<UInt8>) in
                output.appendBigEndian(commit)
            }
            // The root header's write is what recovers the file, as it is
            // what commits a transaction. Where it throws, the eight bytes
            // are read back at once, as a commit reads them back: if they
            // are the size written, the file is recovered and not known
            // to be on the disk, as after a failure of the sync below.
            // Anything else leaves the recovery in doubt: there is no size
            // from before to tell "not recovered" by, since the root
            // header before was the one to be mended.
            do throws(XitDBError) {
                try storage.write(committedSize.span, at: header.fileSizePosition)
            } catch {
                var now = InlineArray<8, UInt8>(repeating: 0)
                var span = now.mutableSpan
                if let read = try? storage.read(into: &span, at: header.fileSizePosition), read == 8,
                    now.span.bigEndian(at: 0) == commit
                {
                    throw .commitNotSynced(error)
                }
                throw .commitInDoubt(committedSizeIfItStands: commit, error)
            }
            // The data was synced by the commit that wrote it, where the
            // root header named that commit once; for a trailer the root
            // header never named, that is the caller's to know. This is
            // the commit's second sync, for the root header.
            do throws(XitDBError) {
                try storage.sync(.afterRootHeader)
            } catch {
                throw .commitNotSynced(error)
            }
        }
        return try Database(opening: storage, hashSize: nil, random: random, hasher: hasher)
    }
}

/// A commit of a file whose trailer verifies: where it ends, its random
/// commit ID and the root slot it committed; what a tool that shows a
/// file's history of commits reports.
package struct VerifiedCommit: Equatable, Sendable {
    /// The position after the commit's trailer: the file's size as of this
    /// commit.
    package let end: UInt64
    /// The commit's ID: zero for the first, random after it.
    package let commitID: UInt64
    /// The root slot the commit left.
    package let root: Slot
}

extension Database {
    /// Every commit in a storage whose trailer verifies, in file order,
    /// found by trying every position from the first trailer's to the end,
    /// as recovery's scan does from the end; the file ID the header names is
    /// part of every checksum, so a trailer of another file does not count.
    /// For a tool that shows a file as it is: a sound file's last commit
    /// ends at the storage's length, a damaged one's before it.
    ///
    /// - Throws: `invalidDatabase` if the storage does not start with a
    ///   database header, `invalidVersion` for a version this
    ///   implementation does not read, `endOfStream` if it ends before its
    ///   length said, or ``XitDBError/storageFailure(errno:)`` if the storage
    ///   fails.
    package static func verifiedCommits(in storage: any ReadableStorage) throws(XitDBError) -> [VerifiedCommit] {
        let header = try DatabaseHeader(reading: storage)
        let length = try storage.length
        let trailerSize = Int(RootTrailer.byteCount)
        guard length >= header.minimumFileSize else { return [] }
        var fileChecksum = CRC64XZ()
        fileChecksum.updateBigEndian(header.fileID)
        var commits: [VerifiedCommit] = []
        let window = DatabaseReader.scanWindow
        var buffer = [UInt8](repeating: 0, count: window)
        var start = header.dataStart
        while start + UInt64(trailerSize) <= length {
            let count = Int(min(UInt64(window), length - start))
            var span = buffer.mutableSpan
            let read = try storage.read(into: &span, range: 0..<count, at: start)
            guard read == count else { throw .endOfStream }
            var offset = 0
            while offset + trailerSize <= count {
                let position = start + UInt64(offset)
                var checksum = fileChecksum
                checksum.updateBigEndian(position)
                checksum.update(buffer.span, at: offset, count: 17)
                let recorded: UInt64 = buffer.span.bigEndian(at: offset + 17)
                if checksum.checksum == recorded {
                    let trailer = try RootTrailer(
                        decoding: buffer.span, at: offset, fileID: header.fileID, position: position)
                    commits.append(
                        VerifiedCommit(
                            end: position + RootTrailer.byteCount, commitID: trailer.commitID, root: trailer.root))
                }
                offset += 1
            }
            // The next window overlaps this one by a trailer less a byte, so
            // that a trailer across the edge is seen whole.
            if start + UInt64(count) >= length { break }
            start += UInt64(count - (trailerSize - 1))
        }
        return commits
    }
}
