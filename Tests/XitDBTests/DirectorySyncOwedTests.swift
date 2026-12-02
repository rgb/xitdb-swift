import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A directory's sync that failed is made with the storage's next sync
/// after a root header (brief 42).
///
/// A full copy onto a file is written into a new file, which is then given
/// the old one's name, and the directory is synced, which is what puts the
/// name on the disk. Where that sync fails the copy stands, and the
/// database throws `commitNotSynced`. At 0.8.0 nothing made the
/// directory's sync afterwards: a commit's two syncs and the storage's own
/// are of the file, so the sentence of that release's notes, that the next
/// commit that passes syncs the earlier one with it, was false of this one
/// error, and the name could stay with the old file through any number of
/// commits that returned. The file storage now remembers that its
/// directory's sync is owed, and makes it with its next sync after a root
/// header: a later commit's, the storage's own, or the database's.
///
/// What is held: that the sync is made then, by the call the replacement
/// itself would have made, after the file's own; that it is made once;
/// that one which fails again stays owed and fails the commit it was made
/// with as a commit that is not synced; and that nothing is asked where
/// nothing is owed, or where the durability asks for no sync.
@Suite struct DirectorySyncOwedTests {
    /// The four kinds of file storage.
    static let kinds: [StorageKind] = [.file, .bufferedFile, .mappedFile, .mappedBufferedFile]

    /// A sync a storage asked of the system, of its file or of the
    /// directory its name lies in, with the call and what came back.
    enum Asked: Equatable {
        case file(SyncCall, returned: Int32)
        case directory(SyncCall, returned: Int32)

        var isOfTheDirectory: Bool {
            if case .directory = self { return true }
            return false
        }
    }

    /// The syncs a storage asks for, in order, and whether those of the
    /// directory fail, or the giving of a name.
    final class Record {
        var asked: [Asked] = []
        var directorySyncsFail = false
        var renamesFail = false

        var ofTheDirectory: [Asked] { asked.filter(\.isOfTheDirectory) }

        func calls() -> FileCalls {
            var calls = FileCalls()
            calls.sync = { [self] (descriptor: Int32, call: SyncCall) in
                let returned = Platform.syncFile(descriptor, call)
                asked.append(.file(call, returned: returned))
                return returned
            }
            calls.rename = { [self] (source: String, destination: String) throws(XitDBError) in
                if renamesFail { throw .storageFailure(errno: EIO) }
                try Platform.renameFile(source, to: destination)
            }
            calls.syncDirectory = { [self] (path: String, call: SyncCall) in
                let returned = directorySyncsFail ? EIO : Platform.syncDirectory(of: path, call)
                asked.append(.directory(call, returned: returned))
                return returned
            }
            return calls
        }
    }

    /// The bytes of a database made in memory, with `count` under "n" and
    /// as many entries.
    private static func bytes(count: UInt64) throws -> [UInt8] {
        let database = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        try database.withTransaction { root in
            let map = try HashMap(root)
            try map.put(count, forKey: "n")
            for index in 0..<count {
                try map.put(index, forKey: "entry \(index)")
            }
        }
        return try database.readCommitted(from: 0, to: try database.committedSize)
    }

    /// The database a copy lands on and the one that is copied onto it.
    static let old = Result { try bytes(count: 3) }
    static let new = Result { try bytes(count: 40) }

    /// A writer's database on a file, after a full copy onto it.
    struct Copied {
        let directory: TemporaryDirectory
        let storage: any WritableStorage
        let database: Database
        let record: Record
        /// What the copy threw, if it threw.
        let thrown: XitDBError?
    }

    /// A file that holds the old database, a writer of `kind` on it with
    /// the exclusive lock, and a full copy of the new database onto it;
    /// the directory's sync at the copy's end fails, if it is to.
    private static func copied(
        _ kind: StorageKind, _ durability: Durability, failingTheDirectorysSync: Bool
    ) throws -> Copied {
        let directory = try TemporaryDirectory()
        #expect(FileManager.default.createFile(atPath: directory.path(), contents: Data(try old.get())))
        let record = Record()
        let mapped = kind == .mappedFile || kind == .mappedBufferedFile
        var file = try FileStorage(
            path: directory.path(), access: .readWrite, durability: durability, lock: .exclusive,
            reading: mapped ? .memoryMap : .fileCalls, segmentSize: Platform.pageSize, calls: record.calls())
        if mapped { file = try readThroughTheMap(file, at: directory.path()) }
        let storage: any WritableStorage =
            kind == .bufferedFile || kind == .mappedBufferedFile ? BufferedFileStorage(file) : file
        let database = try Database(opening: storage, hashing: SHA256.self)
        record.directorySyncsFail = failingTheDirectorysSync
        var thrown: XitDBError?
        do {
            try database.applyReplicated(at: 0, bytes: try new.get())
        } catch let error as XitDBError {
            thrown = error
        }
        return Copied(directory: directory, storage: storage, database: database, record: record, thrown: thrown)
    }

    /// The copy whose directory's sync failed: it threw that the commit
    /// stands and is not synced, the path has the new database, and the
    /// one sync asked of the directory came back with the error. The
    /// record starts anew, and the directory's syncs pass from here.
    private static func copiedWithItsDirectoryNotSynced(
        _ kind: StorageKind, _ durability: Durability
    ) throws -> (copied: Copied, failed: Asked) {
        let copied = try Self.copied(kind, durability, failingTheDirectorysSync: true)
        #expect(copied.thrown == .commitNotSynced(.storageFailure(errno: EIO)))
        #expect(try copied.directory.contents() == (try new.get()))
        let failed = try #require(copied.record.ofTheDirectory.first)
        #expect(copied.record.ofTheDirectory.count == 1)
        guard case .directory(_, returned: EIO) = failed else {
            Issue.record("the directory's sync did not fail: \(failed)")
            return (copied, failed)
        }
        copied.record.directorySyncsFail = false
        copied.record.asked = []
        return (copied, failed)
    }

    /// The same call of the directory, come back without an error.
    private static func passed(_ failed: Asked) -> Asked {
        guard case .directory(let call, _) = failed else { return failed }
        return .directory(call, returned: 0)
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

    /// What is under "n" for an opener of the path.
    private static func number(at path: String) throws -> UInt64? {
        let database = try ReadOnlyDatabase(path: path, hashing: SHA256.self)
        return try HashMap(database.rootCursor).value(forKey: "n", as: UInt64.self)
    }

    /// The next commit that passes syncs the directory: once, by the call
    /// the replacement would have made, after its own two syncs of the
    /// file. The commit after it asks nothing of the directory.
    @Test(arguments: kinds, [Durability.full, .ordered])
    func theNextCommitMakesTheDirectorysSync(kind: StorageKind, durability: Durability) throws {
        let (copied, failed) = try Self.copiedWithItsDirectoryNotSynced(kind, durability)
        let record = copied.record

        #expect(Self.error(ofPutting: 41, in: copied.database) == nil)
        #expect(record.ofTheDirectory == [Self.passed(failed)])
        // after the file's own syncs, the two of a commit
        #expect(record.asked.last == Self.passed(failed))
        #expect(record.asked.count == 3)
        #expect(try Self.number(at: copied.directory.path()) == 41)

        record.asked = []
        #expect(Self.error(ofPutting: 42, in: copied.database) == nil)
        #expect(record.ofTheDirectory.isEmpty)
        #expect(record.asked.count == 2)
    }

    /// The storage's own sync after a root header syncs the directory,
    /// once; its sync before a root header does not, which is a barrier
    /// for what a transaction has written and promises nothing of a
    /// commit.
    @Test(arguments: kinds, [Durability.full, .ordered])
    func theStoragesOwnSyncMakesTheDirectorysSync(kind: StorageKind, durability: Durability) throws {
        let (copied, failed) = try Self.copiedWithItsDirectoryNotSynced(kind, durability)
        let record = copied.record

        try copied.storage.sync(.beforeRootHeader)
        #expect(record.ofTheDirectory.isEmpty)
        #expect(record.asked.count == 1)

        record.asked = []
        try copied.storage.sync(.afterRootHeader)
        #expect(record.ofTheDirectory == [Self.passed(failed)])
        #expect(record.asked.last == Self.passed(failed))
        #expect(record.asked.count == 2)

        record.asked = []
        try copied.storage.sync(.afterRootHeader)
        #expect(record.ofTheDirectory.isEmpty)
        #expect(record.asked.count == 1)
    }

    /// A directory's sync that fails again stays owed. The commit it was
    /// made with stands and is thrown as one that is not synced, with the
    /// directory's error; the storage's own sync throws that error as it
    /// came. When the directory's sync passes, it is made, and then no
    /// more.
    @Test(arguments: kinds)
    func aDirectorysSyncThatFailsAgainStaysOwed(kind: StorageKind) throws {
        let (copied, failed) = try Self.copiedWithItsDirectoryNotSynced(kind, .full)
        let record = copied.record
        let failure = XitDBError.storageFailure(errno: EIO)

        record.directorySyncsFail = true
        #expect(Self.error(ofPutting: 41, in: copied.database) == .commitNotSynced(failure))
        #expect(record.ofTheDirectory == [failed])
        // the commit stands, for the writer and for whoever opens the path
        #expect(try HashMap(copied.database.rootCursor.readOnly).value(forKey: "n", as: UInt64.self) == 41)
        #expect(try Self.number(at: copied.directory.path()) == 41)

        record.asked = []
        #expect(throws: failure) { try copied.storage.sync(.afterRootHeader) }
        #expect(record.ofTheDirectory == [failed])

        record.asked = []
        record.directorySyncsFail = false
        #expect(Self.error(ofPutting: 42, in: copied.database) == nil)
        #expect(record.ofTheDirectory == [Self.passed(failed)])

        record.asked = []
        #expect(Self.error(ofPutting: 43, in: copied.database) == nil)
        try copied.storage.sync(.afterRootHeader)
        #expect(record.ofTheDirectory.isEmpty)
        #expect(try Self.number(at: copied.directory.path()) == 43)
    }

    /// A second full copy makes the sync that is owed with the sync of its
    /// own new file, before that file is given the name: if the second
    /// copy then fails, the name of the first is on the disk. Its end
    /// syncs the directory as any copy's does, and nothing is owed after
    /// it.
    @Test(arguments: kinds)
    func aLaterCopyMakesTheSyncThatIsOwedAndLeavesNothingOwed(kind: StorageKind) throws {
        let (copied, failed) = try Self.copiedWithItsDirectoryNotSynced(kind, .full)
        let record = copied.record

        try copied.database.applyReplicated(at: 0, bytes: try Self.old.get())
        #expect(record.ofTheDirectory == [Self.passed(failed), Self.passed(failed)])
        // the owed one right after the new file's own sync after its root
        // header, the copy's own as the last call of all
        let owed = try #require(record.asked.firstIndex(of: Self.passed(failed)))
        #expect(owed > 0 && !record.asked[owed - 1].isOfTheDirectory)
        #expect(record.asked.last == Self.passed(failed))
        #expect(record.asked.count == owed + 2)
        #expect(try copied.directory.contents() == (try Self.old.get()))

        record.asked = []
        #expect(Self.error(ofPutting: 4, in: copied.database) == nil)
        try copied.storage.sync(.afterRootHeader)
        #expect(record.ofTheDirectory.isEmpty)
    }

    /// The database's own sync makes the directory's sync, and the
    /// database says until then that a sync is owed: after the copy that
    /// threw, and after a sync of its own that failed on the directory
    /// again, which throws that the commit, the copy, stands and is not
    /// synced, with the storage's error inside.
    @Test(arguments: kinds)
    func theDatabasesSyncMakesTheDirectorysSync(kind: StorageKind) throws {
        let (copied, failed) = try Self.copiedWithItsDirectoryNotSynced(kind, .full)
        let record = copied.record
        #expect(copied.database.hasUnsyncedCommit)

        // The database holds the copy, so a sync of its own that fails on
        // the directory again says of it that it stands and is not synced.
        record.directorySyncsFail = true
        #expect(throws: XitDBError.commitNotSynced(.storageFailure(errno: EIO))) { try copied.database.sync() }
        #expect(record.ofTheDirectory == [failed])
        #expect(copied.database.hasUnsyncedCommit)

        record.directorySyncsFail = false
        record.asked = []
        try copied.database.sync()
        #expect(record.ofTheDirectory == [Self.passed(failed)])
        #expect(record.asked.last == Self.passed(failed))
        #expect(record.asked.count == 2)
        #expect(!copied.database.hasUnsyncedCommit)

        record.asked = []
        try copied.database.sync()
        #expect(record.ofTheDirectory.isEmpty)
        #expect(record.asked.count == 1)
        #expect(try copied.directory.contents() == (try Self.new.get()))
    }

    /// A full copy onto a file that ends owes nothing, whatever was owed
    /// before it: the new file was synced before it had the name, and the
    /// directory after. One that fails before the new file has the name
    /// leaves the old database, and what was owed as it was: a copy whose
    /// bytes do not end with a commit, which is refused before the new
    /// file's root header is written, and one whose new file is whole and
    /// synced and cannot be given the name.
    @Test(arguments: kinds)
    func aCopyOntoAFileAndWhatIsOwed(kind: StorageKind) throws {
        let cut = Array(try Self.old.get().dropLast(3))
        let failure = XitDBError.storageFailure(errno: EIO)
        /// The two copies that do not end, each leaving the new database
        /// under the name.
        func copiesThatDoNotEnd(_ copied: Copied, owed: Bool) throws {
            #expect(throws: XitDBError.self) { try copied.database.applyReplicated(at: 0, bytes: cut) }
            #expect(copied.database.hasUnsyncedCommit == owed)
            copied.record.renamesFail = true
            #expect(throws: failure) { try copied.database.applyReplicated(at: 0, bytes: try Self.old.get()) }
            copied.record.renamesFail = false
            #expect(copied.database.hasUnsyncedCommit == owed)
            #expect(try copied.directory.contents() == (try Self.new.get()))
            #expect(try Self.number(at: copied.directory.path()) == 40)
        }

        // nothing owed before
        let whole = try Self.copied(kind, .full, failingTheDirectorysSync: false)
        #expect(whole.thrown == nil)
        #expect(!whole.database.hasUnsyncedCommit)
        try copiesThatDoNotEnd(whole, owed: false)

        // a sync owed before
        let (copied, _) = try Self.copiedWithItsDirectoryNotSynced(kind, .full)
        #expect(copied.database.hasUnsyncedCommit)
        try copiesThatDoNotEnd(copied, owed: true)

        // and a copy that ends
        try copied.database.applyReplicated(at: 0, bytes: try Self.old.get())
        #expect(!copied.database.hasUnsyncedCommit)
        #expect(try copied.directory.contents() == (try Self.old.get()))
    }

    /// Where the copy's own end synced the directory, nothing is owed: no
    /// commit and no sync of the storage asks for the directory again.
    @Test(arguments: kinds, [Durability.full, .ordered])
    func nothingIsAskedWhereNothingIsOwed(kind: StorageKind, durability: Durability) throws {
        let copied = try Self.copied(kind, durability, failingTheDirectorysSync: false)
        #expect(copied.thrown == nil)
        #expect(copied.record.ofTheDirectory.count == 1)

        copied.record.asked = []
        #expect(Self.error(ofPutting: 41, in: copied.database) == nil)
        try copied.storage.sync(.afterRootHeader)
        #expect(copied.record.ofTheDirectory.isEmpty)
        #expect(copied.record.asked.count == 3)
    }

    /// A storage that syncs nothing asks nothing of its directory, at the
    /// copy's end or after it: there is no sync to fail, and none is owed.
    @Test(arguments: kinds)
    func aStorageThatSyncsNothingOwesNothing(kind: StorageKind) throws {
        let copied = try Self.copied(kind, .unsynced, failingTheDirectorysSync: true)
        #expect(copied.thrown == nil)
        #expect(try copied.directory.contents() == (try Self.new.get()))

        #expect(Self.error(ofPutting: 41, in: copied.database) == nil)
        try copied.storage.sync(.afterRootHeader)
        #expect(copied.record.asked.isEmpty)
        #expect(try Self.number(at: copied.directory.path()) == 41)
    }
}
