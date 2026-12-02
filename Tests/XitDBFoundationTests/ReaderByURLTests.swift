import Foundation
import Testing
import XitDBFoundation
import XitDBHashing

@testable import XitDB

#if canImport(System)
    import System
#endif

/// A database that only reads, opened by its file's `URL`, and on Apple's
/// platforms by a `FilePath` (brief 38, point 1): each is the initialiser
/// that takes a path, with the same arguments, in its two forms. The
/// initialiser by a path is held by `ReaderByPathTests`; what is held here
/// is that these reach it, with the URL's rule of the storages' own.
///
/// The storage such a database keeps is not handed out, so how it reads is
/// looked at through the engine, which is why this file's import of the
/// library is a testable one.
@Suite struct ReaderByURLTests {
    /// A folder for one test's files, removed when the value goes away.
    private final class Folder {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("xitdb-foundation-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        deinit {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// A name with a space, a letter outside ASCII and a per cent sign,
    /// which a URL writes percent-encoded.
    private static let name = "my café 100% notes.db"

    /// The error of an opener that is refused the lock.
    private static let busy = XitDBError.lockHeld

    /// A database with one value in a new file, its writer gone, its keys
    /// hashed with SHA-256, or with SHA-1 for a file whose hashes are of
    /// another size.
    private static func write(at url: URL, withSHA1: Bool = false) throws {
        let storage = try BufferedFileStorage(url: url, access: .create, durability: .unsynced)
        let database =
            withSHA1
            ? try Database(creating: storage, hashing: Insecure.SHA1.self)
            : try Database(creating: storage, hashing: SHA256.self)
        try HashMap(database.rootCursor).put(UInt64(42), forKey: "answer")
    }

    /// What an opening gives: a database, or the error it throws.
    private typealias Opening = () throws(XitDBError) -> ReadOnlyDatabase

    /// The value under "answer" read by its key's hash, which a database
    /// reads with a hasher or with none: the value, or the error.
    private static func byHash(_ open: Opening) -> Result<UInt64?, XitDBError> {
        Result { () throws(XitDBError) in
            try HashMap(try open().rootCursor).cursor(forHash: SHA256.keyHash(of: "answer"))?.read(UInt64.self)
        }
    }

    /// The value under "answer" read by its key, which only a database
    /// that was given a hasher does: the value, or the error.
    private static func byKey(_ open: Opening) -> Result<UInt64?, XitDBError> {
        Result { () throws(XitDBError) in
            try HashMap(try open().rootCursor).value(forKey: "answer", as: UInt64.self)
        }
    }

    /// The same read through a snapshot of the database, which holds the
    /// database's hasher.
    private static func byKeyInASnapshot(_ open: Opening) -> Result<UInt64?, XitDBError> {
        Result { () throws(XitDBError) in
            try HashMap(try open().snapshot().rootCursor).value(forKey: "answer", as: UInt64.self)
        }
    }

    /// How the storage a database keeps was asked to read its file.
    private struct NoFileStorageUnderTheDatabase: Error {}

    private static func reading(of database: ReadOnlyDatabase) throws -> FileReading {
        guard case .file(let storage) = database.engine.storage else { throw NoFileStorageUnderTheDatabase() }
        return storage.requestedReading
    }

    /// Opened by a URL, the database hands out the storage it opened, as
    /// one opened by a path does: asked how it reads, whether the map was
    /// had and whether the URL's path still leads to its file.
    @Test func aDatabaseOpenedByAURLHandsOutItsStorage() throws {
        let folder = try Folder()
        let url = folder.url.appendingPathComponent(Self.name)
        try Self.write(at: url)

        let database = try ReadOnlyDatabase(url: url, reading: .memoryMap, hashing: SHA256.self)
        let storage = try #require(database.fileStorage)
        #expect(storage.requestedReading == .memoryMap)
        // A scratch folder is on this machine's own volume, which is mapped.
        #expect(storage.isMemoryMapped)
        #expect(try storage.isStillAtPath)
        #expect(database.fileStorage === storage)
        #expect(try ReadOnlyDatabase(url: url).fileStorage?.requestedReading == .fileCalls)
        #expect(try ReadOnlyDatabase(url: url, hashSize: 32).fileStorage?.isMemoryMapped == false)
    }

    /// A URL opens the file its path names, whatever the name holds, in
    /// both forms; and the arguments are the path initialiser's and reach
    /// it: the hash's size, the lock, and how the file is read.
    @Test func aURLOpensTheFileItsPathNamesToBeRead() throws {
        let folder = try Folder()
        let url = folder.url.appendingPathComponent(Self.name)
        #expect(url.absoluteString.contains("%20"))
        try Self.write(at: url)

        #expect(Self.byHash { () throws(XitDBError) in try ReadOnlyDatabase(url: url) } == .success(42))
        #expect(Self.byHash { () throws(XitDBError) in try ReadOnlyDatabase(url: url, hashSize: 32) } == .success(42))
        // The hasher is the database's, and its snapshots', where the
        // opening was given one, and only there, as by a path.
        #expect(
            Self.byKey { () throws(XitDBError) in try ReadOnlyDatabase(url: url, hashing: SHA256.self) } == .success(42)
        )
        #expect(
            Self.byKeyInASnapshot { () throws(XitDBError) in try ReadOnlyDatabase(url: url, hashing: SHA256.self) }
                == .success(42))
        #expect(Self.byKey { () throws(XitDBError) in try ReadOnlyDatabase(url: url) } == .failure(.noKeyHashing))
        #expect(
            Self.byKey { () throws(XitDBError) in try ReadOnlyDatabase(url: url, hashSize: 32) }
                == .failure(.noKeyHashing))

        // The hash's size, on a file of each size: one that is not the
        // file's is refused, and the file's own opens.
        let other = folder.url.appendingPathComponent("sha1.db")
        try Self.write(at: other, withSHA1: true)
        #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(url: url, hashSize: 20) }
        #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(url: other, hashSize: 32) }
        #expect(throws: Never.self) { _ = try ReadOnlyDatabase(url: other, hashSize: 20) }
        #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(url: url, hashing: Insecure.SHA1.self) }
        #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(url: other, hashing: SHA256.self) }

        // How the file is read, each way in each form.
        #expect(try Self.reading(of: try ReadOnlyDatabase(url: url)) == .fileCalls)
        #expect(try Self.reading(of: try ReadOnlyDatabase(url: url, reading: .memoryMap)) == .memoryMap)
        #expect(
            try Self.reading(of: try ReadOnlyDatabase(url: url, reading: .memoryMapReadAhead)) == .memoryMapReadAhead)
        #expect(try Self.reading(of: try ReadOnlyDatabase(url: url, hashing: SHA256.self)) == .fileCalls)
        #expect(
            try Self.reading(of: try ReadOnlyDatabase(url: url, reading: .memoryMap, hashing: SHA256.self))
                == .memoryMap)
        #expect(
            try Self.reading(of: try ReadOnlyDatabase(url: url, reading: .memoryMapReadAhead, hashing: SHA256.self))
                == .memoryMapReadAhead)

        // The lock, in each form: it keeps out whom the storage's keeps
        // out, and left out it is none.
        do {
            let locked = try ReadOnlyDatabase(url: url, lock: .exclusive)
            #expect(throws: Self.busy) { _ = try ReadOnlyDatabase(url: url, lock: .shared, hashing: SHA256.self) }
            #expect(throws: Self.busy) { _ = try ReadOnlyFileStorage(url: url, lock: .shared) }
            #expect(throws: Never.self) { _ = try ReadOnlyDatabase(url: url) }
            #expect(throws: Never.self) { _ = try ReadOnlyDatabase(url: url, hashing: SHA256.self) }
            withExtendedLifetime(locked) {}
        }
        do {
            let locked = try ReadOnlyDatabase(url: url, lock: .shared, hashing: SHA256.self)
            #expect(throws: Self.busy) { _ = try ReadOnlyDatabase(url: url, lock: .exclusive) }
            withExtendedLifetime(locked) {}
        }
        #expect(throws: Never.self) { _ = try ReadOnlyDatabase(url: url, lock: .exclusive) }

        // A file that is not there is not made.
        let missing = folder.url.appendingPathComponent("none.db")
        #expect(throws: XitDBError.storageFailure(errno: ENOENT)) { _ = try ReadOnlyDatabase(url: missing) }
        #expect(throws: XitDBError.storageFailure(errno: ENOENT)) {
            _ = try ReadOnlyDatabase(url: missing, hashing: SHA256.self)
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path(percentEncoded: false)))
    }

    /// A URL that is not a file's is refused before anything is opened, in
    /// both forms.
    @Test func aURLThatIsNoFilesIsRefused() throws {
        let web = try #require(URL(string: "https://example.com/main.db"))
        #expect(throws: XitDBError.storageFailure(errno: EINVAL)) { _ = try ReadOnlyDatabase(url: web) }
        #expect(throws: XitDBError.storageFailure(errno: EINVAL)) {
            _ = try ReadOnlyDatabase(url: web, hashing: SHA256.self)
        }
    }

    #if canImport(System)
        /// Opened by a `FilePath`, in each of its two forms, the database
        /// hands out the storage it opened, as one opened by a path does
        /// (brief 40, point 3): asked how it reads, whether the map was had
        /// and whether the path still leads to its file, and closed, which
        /// lets go the lock the form took.
        @Test func aDatabaseOpenedByAFilePathHandsOutItsStorage() throws {
            let folder = try Folder()
            let url = folder.url.appendingPathComponent(Self.name)
            try Self.write(at: url)
            let path = FilePath(url.path(percentEncoded: false))

            let bySize = try ReadOnlyDatabase(path: path, reading: .memoryMap, hashSize: 32)
            let storage = try #require(bySize.fileStorage)
            #expect(storage.requestedReading == .memoryMap)
            // A scratch folder is on this machine's own volume, which is mapped.
            #expect(storage.isMemoryMapped)
            #expect(try storage.isStillAtPath)
            #expect(bySize.fileStorage === storage)

            let byHasher = try ReadOnlyDatabase(path: path, lock: .shared, hashing: SHA256.self)
            #expect(byHasher.fileStorage?.requestedReading == .fileCalls)
            #expect(byHasher.fileStorage?.isMemoryMapped == false)
            #expect(throws: Self.busy) { _ = try FileStorage(path: path, access: .readWrite, lock: .exclusive) }
            #expect(byHasher.fileStorage?.close() == true)
            #expect(throws: Never.self) { _ = try FileStorage(path: path, access: .readWrite, lock: .exclusive) }
            #expect(throws: XitDBError.storageClosed) { _ = try byHasher.committedSize }
        }

        /// On Apple's platforms a `FilePath` opens the file it names to be
        /// read, in both forms and with the same arguments; and a path
        /// written as a string literal is still a `String`'s, so that
        /// importing this module makes no call ambiguous.
        @Test func aFilePathOpensTheFileItNamesToBeRead() throws {
            let folder = try Folder()
            let url = folder.url.appendingPathComponent(Self.name)
            let path = FilePath(url.path(percentEncoded: false))
            try Self.write(at: url)

            #expect(Self.byHash { () throws(XitDBError) in try ReadOnlyDatabase(path: path) } == .success(42))
            #expect(
                Self.byHash { () throws(XitDBError) in try ReadOnlyDatabase(path: path, hashSize: 32) } == .success(42))
            #expect(
                Self.byKey { () throws(XitDBError) in try ReadOnlyDatabase(path: path, hashing: SHA256.self) }
                    == .success(42))
            #expect(
                Self.byKeyInASnapshot { () throws(XitDBError) in try ReadOnlyDatabase(path: path, hashing: SHA256.self)
                } == .success(42))
            #expect(Self.byKey { () throws(XitDBError) in try ReadOnlyDatabase(path: path) } == .failure(.noKeyHashing))
            #expect(
                Self.byKey { () throws(XitDBError) in try ReadOnlyDatabase(path: path, hashSize: 32) }
                    == .failure(.noKeyHashing))

            let otherURL = folder.url.appendingPathComponent("sha1.db")
            let other = FilePath(otherURL.path(percentEncoded: false))
            try Self.write(at: otherURL, withSHA1: true)
            #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(path: path, hashSize: 20) }
            #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(path: other, hashSize: 32) }
            #expect(throws: Never.self) { _ = try ReadOnlyDatabase(path: other, hashSize: 20) }
            #expect(throws: XitDBError.invalidHashSize) {
                _ = try ReadOnlyDatabase(path: path, hashing: Insecure.SHA1.self)
            }
            #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(path: other, hashing: SHA256.self) }

            #expect(try Self.reading(of: try ReadOnlyDatabase(path: path)) == .fileCalls)
            #expect(try Self.reading(of: try ReadOnlyDatabase(path: path, reading: .memoryMap)) == .memoryMap)
            #expect(
                try Self.reading(of: try ReadOnlyDatabase(path: path, reading: .memoryMapReadAhead))
                    == .memoryMapReadAhead)
            #expect(try Self.reading(of: try ReadOnlyDatabase(path: path, hashing: SHA256.self)) == .fileCalls)
            #expect(
                try Self.reading(of: try ReadOnlyDatabase(path: path, reading: .memoryMap, hashing: SHA256.self))
                    == .memoryMap)
            #expect(
                try Self.reading(
                    of: try ReadOnlyDatabase(path: path, reading: .memoryMapReadAhead, hashing: SHA256.self))
                    == .memoryMapReadAhead)

            do {
                let locked = try ReadOnlyDatabase(path: path, lock: .exclusive, hashing: SHA256.self)
                #expect(throws: Self.busy) { _ = try ReadOnlyDatabase(path: path, lock: .shared) }
                #expect(throws: Never.self) { _ = try ReadOnlyDatabase(path: path) }
                withExtendedLifetime(locked) {}
            }
            do {
                let locked = try ReadOnlyDatabase(path: path, lock: .shared)
                #expect(throws: Self.busy) {
                    _ = try ReadOnlyDatabase(path: path, lock: .exclusive, hashing: SHA256.self)
                }
                withExtendedLifetime(locked) {}
            }

            let missing = FilePath(folder.url.appendingPathComponent("none.db").path(percentEncoded: false))
            #expect(throws: XitDBError.storageFailure(errno: ENOENT)) { _ = try ReadOnlyDatabase(path: missing) }
            #expect(throws: XitDBError.storageFailure(errno: ENOENT)) {
                _ = try ReadOnlyDatabase(path: missing, hashing: SHA256.self)
            }
            #expect(!FileManager.default.fileExists(atPath: missing.string))

            // A literal: the string's initialisers, as before the import.
            #expect(throws: XitDBError.storageFailure(errno: ENOENT)) {
                _ = try ReadOnlyDatabase(path: "/xitdb-foundation-tests-no-such-folder/none.db")
            }
            #expect(throws: XitDBError.storageFailure(errno: ENOENT)) {
                _ = try ReadOnlyDatabase(path: "/xitdb-foundation-tests-no-such-folder/none.db", hashing: SHA256.self)
            }
        }
    #endif
}
