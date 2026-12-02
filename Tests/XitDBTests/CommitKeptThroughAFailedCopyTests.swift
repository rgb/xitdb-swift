import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A commit that stands is kept through a full copy onto its file that
/// fails (brief 42, a finding of its build).
///
/// A buffered storage keeps a commit's root header in its buffer until
/// the flush of the commit's last sync. Where that flush fails, the call
/// throws `commitNotSynced`: the commit stands for its database, which
/// reads the buffer. A full copy onto the file is written into a new file,
/// and the buffer is needed for that file's bytes. Up to 0.8.0 the storage
/// threw the buffer away when the copy began, the commit's root header
/// with it; when the copy then failed before the new file had the name,
/// the storage went back to the old file and the database to the commit
/// before, with the process alive: a commit the program had been told
/// stands was gone, and nothing said so. The storage now keeps the buffer
/// aside while the new file is written and puts it back when the copy is
/// given up, as the file storage keeps the old file's map.
///
/// What is held: after such a copy the database has the commit, its sync
/// puts it in the file for any opener, and the next transaction builds on
/// it; a storage whose root header went straight to the file has no such
/// loss; and a copy that ends drops what was kept, so that the old file's
/// root header never reaches the new file.
@Suite struct CommitKeptThroughAFailedCopyTests {
    typealias Record = TheNextCommitAfterOneNotSyncedTests.Record
    typealias Failure = TheNextCommitAfterOneNotSyncedTests.Failure

    static let failure = XitDBError.storageFailure(errno: EIO)

    /// How a full copy fails before its new file has the name.
    enum CopyFailure: String, CaseIterable, CustomTestStringConvertible {
        /// Its bytes do not end with a commit: refused before the new
        /// file's root header is written.
        case bytesWithoutACommit
        /// The new file is whole and synced, and cannot be given the name.
        case rename
        /// The sync of the new file's first bytes fails.
        case sync

        var testDescription: String { rawValue }
    }

    /// Whether a rename fails, and whether every sync does.
    final class Switches {
        var renamesFail = false
        var syncsFail = false
    }

    /// The error of a transaction that puts a number under "n".
    private static func error(ofPutting number: UInt64, in database: Database) -> XitDBError? {
        do {
            try database.withTransaction { root in try HashMap(root).put(number, forKey: "n") }
            return nil
        } catch let error as XitDBError {
            return error
        } catch {
            Issue.record("not the library's error: \(error)")
            return nil
        }
    }

    /// What is under "n" in a database.
    private static func number(in database: Database) throws -> UInt64? {
        try HashMap(database.rootCursor.readOnly).value(forKey: "n", as: UInt64.self)
    }

    /// What is under "n" for an opener of a path.
    private static func number(at path: String) throws -> UInt64? {
        let database = try ReadOnlyDatabase(path: path, hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// The bytes of another database, with 9 under "n".
    static let other = Result { () throws -> [UInt8] in
        let database = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try database.withTransaction { root in try HashMap(root).put(UInt64(9), forKey: "n") }
        return try database.readCommitted(from: 0, to: try database.committedSize)
    }

    /// A database at full durability with 1 under "n", and then a commit
    /// of 2 that stands and was not synced, in the way named.
    private static func databaseWithACommitNotSynced(
        _ failure: Failure, at path: String, _ record: Record, _ switches: Switches, givingBack: Bool = false
    ) throws -> Database {
        var calls = record.calls()
        let recorded = calls.sync
        calls.sync = { (descriptor: Int32, call: SyncCall) in
            switches.syncsFail ? EIO : recorded(descriptor, call)
        }
        calls.rename = { (source: String, destination: String) throws(XitDBError) in
            if switches.renamesFail { throw .storageFailure(errno: EIO) }
            try Platform.renameFile(source, to: destination)
        }
        let file = try FileStorage(
            path: path, access: .create, durability: .full, reading: .fileCalls,
            segmentSize: FileStorage.defaultSegmentSize, calls: calls)
        let storage: any WritableStorage = failure == .theSyncOfAFileStorage ? file : BufferedFileStorage(file)
        let database = try Database(creating: storage, hashing: SHA256.self)
        record.rootHeaderPosition = database.header.fileSizePosition
        #expect(error(ofPutting: 1, in: database) == nil)
        let position = Int(record.rootHeaderPosition)
        let headerBefore = Array([UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))[position..<(position + 8)])

        record.startAnew()
        if failure == .theFlushOfABufferedStorage {
            record.failsTheRootHeadersWrite = true
        } else {
            record.failsTheSyncsAfterTheRootHeader = true
        }
        #expect(error(ofPutting: 2, in: database) == .commitNotSynced(Self.failure))
        if givingBack {
            // The system gives back the bytes from before: the root
            // header's eight, written into the file behind the storage.
            let handle = try FileHandle(forUpdating: URL(fileURLWithPath: path))
            try handle.seek(toOffset: record.rootHeaderPosition)
            try handle.write(contentsOf: Data(headerBefore))
            try handle.close()
        }
        #expect(try number(in: database) == 2)
        // Where the flush failed, or the system gave the bytes back, the
        // file does not have the commit.
        #expect(try number(at: path) == (failure == .theFlushOfABufferedStorage || givingBack ? 1 : 2))
        record.startAnew()
        return database
    }

    /// After a commit that stands and was not synced, a full copy onto the
    /// file that fails before its new file has the name leaves the
    /// database the one it was, with that commit: it reads it, its sync
    /// puts it in the file for any opener, and the next transaction builds
    /// on it. Through a buffered storage whose flush had failed, the
    /// commit's root header was in the buffer when the copy began.
    @Test(arguments: Failure.allCases, CopyFailure.allCases)
    func aCommitThatStandsIsKeptThroughACopyThatFails(failure: Failure, copy: CopyFailure) throws {
        let directory = try TemporaryDirectory()
        let (record, switches) = (Record(), Switches())
        let database = try Self.databaseWithACommitNotSynced(failure, at: directory.path(), record, switches)
        let size = try database.committedSize
        let fileID = database.header.fileID

        let other = try Self.other.get()
        switch copy {
        case .bytesWithoutACommit:
            #expect(throws: XitDBError.invalidDatabase) {
                try database.applyReplicated(at: 0, bytes: Array(other.dropLast(3)))
            }
        case .rename:
            switches.renamesFail = true
            #expect(throws: Self.failure) { try database.applyReplicated(at: 0, bytes: other) }
            switches.renamesFail = false
        case .sync:
            switches.syncsFail = true
            #expect(throws: Self.failure) { try database.applyReplicated(at: 0, bytes: other) }
            switches.syncsFail = false
        }

        // The database is the one it was, with the commit that stands.
        #expect(database.header.fileID == fileID)
        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize == size)
        #expect(database.hasUnsyncedCommit)

        // Its sync, asked now, is the sync the commit lacked: the commit
        // is in the file for any opener.
        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(at: directory.path()) == 2)
        #expect(try Self.number(in: database) == 2)

        // And the next transaction builds on it.
        #expect(Self.error(ofPutting: 3, in: database) == nil)
        #expect(try Self.number(at: directory.path()) == 3)
    }

    /// A copy that ends drops what the old file was owed: the path has the
    /// copied database, byte for byte, and keeps it through the database's
    /// sync and through the next transaction's beginning, so that nothing
    /// of the old file's buffer, its root header least of all, is written
    /// into the new file.
    @Test(arguments: Failure.allCases)
    func aCopyThatEndsDropsWhatTheOldFileWasOwed(failure: Failure) throws {
        let directory = try TemporaryDirectory()
        let (record, switches) = (Record(), Switches())
        let database = try Self.databaseWithACommitNotSynced(failure, at: directory.path(), record, switches)
        let other = try Self.other.get()

        try database.applyReplicated(at: 0, bytes: other)
        #expect(try Self.number(in: database) == 9)
        #expect(!database.hasUnsyncedCommit)
        #expect(try directory.contents() == other)

        try database.sync()
        #expect(try directory.contents() == other)
        #expect(try Self.number(at: directory.path()) == 9)

        // a transaction whose body throws begins, cuts and commits nothing
        struct Stop: Error {}
        #expect(throws: Stop.self) { try database.withTransaction { _ in throw Stop() } }
        try database.sync()
        #expect(try directory.contents() == other)

        #expect(Self.error(ofPutting: 10, in: database) == nil)
        #expect(try Self.number(at: directory.path()) == 10)
    }

    /// The engine's own part of the same: the size it holds for a commit
    /// that is not known to be synced is the old file's. Here the system
    /// has given back the root header from before, so that only the
    /// engine has the commit. A full copy that fails before its new file
    /// has the name leaves the database holding it; its sync then writes
    /// it into the file for any opener.
    @Test(arguments: [Failure.theSyncOfAFileStorage, .theSyncOfABufferedStorage], CopyFailure.allCases)
    func aCommitTheSystemGaveBackIsKeptThroughACopyThatFails(failure: Failure, copy: CopyFailure) throws {
        let directory = try TemporaryDirectory()
        let (record, switches) = (Record(), Switches())
        let database = try Self.databaseWithACommitNotSynced(
            failure, at: directory.path(), record, switches, givingBack: true)
        let size = try database.committedSize

        let other = try Self.other.get()
        switch copy {
        case .bytesWithoutACommit:
            #expect(throws: XitDBError.invalidDatabase) {
                try database.applyReplicated(at: 0, bytes: Array(other.dropLast(3)))
            }
        case .rename:
            switches.renamesFail = true
            #expect(throws: Self.failure) { try database.applyReplicated(at: 0, bytes: other) }
            switches.renamesFail = false
        case .sync:
            switches.syncsFail = true
            #expect(throws: Self.failure) { try database.applyReplicated(at: 0, bytes: other) }
            switches.syncsFail = false
        }

        #expect(try Self.number(in: database) == 2)
        #expect(try database.committedSize == size)
        #expect(database.hasUnsyncedCommit)
        #expect(try Self.number(at: directory.path()) == 1)

        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.number(at: directory.path()) == 2)
        #expect(Self.error(ofPutting: 3, in: database) == nil)
        #expect(try Self.number(at: directory.path()) == 3)
    }

    /// And a copy that ends drops the size held with the old file: the
    /// database reads the copied one by the new file's own header, and its
    /// sync writes nothing of the old file's into it.
    @Test(arguments: [Failure.theSyncOfAFileStorage, .theSyncOfABufferedStorage])
    func aCopyThatEndsDropsTheSizeHeldForTheOldFile(failure: Failure) throws {
        let directory = try TemporaryDirectory()
        let (record, switches) = (Record(), Switches())
        let database = try Self.databaseWithACommitNotSynced(
            failure, at: directory.path(), record, switches, givingBack: true)
        let other = try Self.other.get()

        try database.applyReplicated(at: 0, bytes: other)
        #expect(try Self.number(in: database) == 9)
        #expect(try database.committedSize == UInt64(other.count))
        #expect(!database.hasUnsyncedCommit)
        try database.sync()
        #expect(try directory.contents() == other)
        #expect(Self.error(ofPutting: 10, in: database) == nil)
        #expect(try Self.number(at: directory.path()) == 10)
    }

    /// The same at the storage itself: what a buffered storage holds when
    /// a replacement begins is there again when the replacement is given
    /// up, at its place, and is written to the old file by the next flush;
    /// what was written for the new file in between is gone with it.
    @Test func theBufferIsPutBackWhenAReplacementIsGivenUp() throws {
        let directory = try TemporaryDirectory()
        let storage = try BufferedFileStorage(path: directory.path(), access: .create, durability: .unsynced)
        let committed: [UInt8] = Array(repeating: 7, count: 64)
        try storage.write(committed.span, at: 0)
        try storage.flush()

        // held and not flushed: eight bytes at 12, as a root header is
        let held: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        try storage.write(held.span, at: 12)
        var expected = committed
        expected.replaceSubrange(12..<20, with: held)
        #expect(try directory.contents() == committed)

        try storage.beginReplacement()
        #expect(try storage.length == 0)
        let incoming: [UInt8] = Array(repeating: 9, count: 30)
        try storage.write(incoming.span, at: 0)
        storage.abandonReplacement()

        // the storage reads the old file with what it held
        #expect(try storage.length == 64)
        #expect(try readBytes(storage, at: 0, count: 64) == expected)
        // and the file gets it at the next flush, and nothing of the new file's
        #expect(try directory.contents() == committed)
        try storage.flush()
        #expect(try directory.contents() == expected)

        // given up where none is under way: nothing is touched
        try storage.write(held.span, at: 40)
        storage.abandonReplacement()
        try storage.flush()
        expected.replaceSubrange(40..<48, with: held)
        #expect(try directory.contents() == expected)
    }

    /// And where the replacement ends: the new file has the name and its
    /// own bytes, and nothing of what the storage held for the old file
    /// reaches it, at the next flush or after a giving up that finds no
    /// replacement under way.
    @Test func nothingOfTheOldBufferReachesANewFileThatHasTheName() throws {
        let directory = try TemporaryDirectory()
        let storage = try BufferedFileStorage(path: directory.path(), access: .create, durability: .unsynced)
        let committed: [UInt8] = Array(repeating: 7, count: 64)
        try storage.write(committed.span, at: 0)
        try storage.flush()
        let held: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        try storage.write(held.span, at: 12)

        try storage.beginReplacement()
        let incoming: [UInt8] = Array(repeating: 9, count: 30)
        try storage.write(incoming.span, at: 0)
        try storage.commitReplacement()
        #expect(try directory.contents() == incoming)
        #expect(try readBytes(storage, at: 0, count: 64) == incoming)

        storage.abandonReplacement()
        try storage.flush()
        #expect(try storage.length == 30)
        #expect(try readBytes(storage, at: 0, count: 64) == incoming)
        #expect(try directory.contents() == incoming)
    }
}
