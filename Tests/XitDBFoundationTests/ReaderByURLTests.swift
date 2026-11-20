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
    private static let busy = XitDBError.storageFailure(errno: EWOULDBLOCK)

    /// A database with one value in a new file, its writer gone.
    private static func write(at url: URL) throws {
        let database = try Database(
            creating: BufferedFileStorage(url: url, access: .create, durability: .none), hashing: SHA256.self)
        try HashMap(database.rootCursor).put(UInt64(42), forKey: "answer")
    }

    /// The value under "answer", by the key where the database has a
    /// hasher and by the key's hash where it has none.
    private static func answer(in database: ReadOnlyDatabase, keyed: Bool) throws -> UInt64? {
        let map = try HashMap(database.rootCursor)
        return keyed
            ? try map.value(forKey: "answer", as: UInt64.self)
            : try map.cursor(forHash: SHA256.keyHash(of: "answer"))?.read(UInt64.self)
    }

    /// How the storage a database keeps was asked to read its file.
    private struct NoFileStorageUnderTheDatabase: Error {}

    private static func reading(of database: ReadOnlyDatabase) throws -> FileReading {
        guard case .file(let storage) = database.engine.storage else { throw NoFileStorageUnderTheDatabase() }
        return storage.requestedReading
    }

    /// A URL opens the file its path names, whatever the name holds, in
    /// both forms; and the arguments are the path initialiser's and reach
    /// it: the hash's size, the lock, and how the file is read.
    @Test func aURLOpensTheFileItsPathNamesToBeRead() throws {
        let folder = try Folder()
        let url = folder.url.appendingPathComponent(Self.name)
        #expect(url.absoluteString.contains("%20"))
        try Self.write(at: url)

        #expect(try Self.answer(in: try ReadOnlyDatabase(url: url), keyed: false) == 42)
        #expect(try Self.answer(in: try ReadOnlyDatabase(url: url, hashSize: 32), keyed: false) == 42)
        #expect(try Self.answer(in: try ReadOnlyDatabase(url: url, hashing: SHA256.self), keyed: true) == 42)
        // With no hasher given there is none, as by a path.
        #expect(throws: XitDBError.noKeyHashing) { try Self.answer(in: try ReadOnlyDatabase(url: url), keyed: true) }

        // The hash's size.
        #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(url: url, hashSize: 20) }
        #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(url: url, hashing: Insecure.SHA1.self) }

        // How the file is read, in each form.
        #expect(try Self.reading(of: try ReadOnlyDatabase(url: url)) == .fileCalls)
        #expect(try Self.reading(of: try ReadOnlyDatabase(url: url, hashing: SHA256.self)) == .fileCalls)
        #expect(try Self.reading(of: try ReadOnlyDatabase(url: url, reading: .memoryMap)) == .memoryMap)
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
        /// On Apple's platforms a `FilePath` opens the file it names to be
        /// read, in both forms and with the same arguments; and a path
        /// written as a string literal is still a `String`'s, so that
        /// importing this module makes no call ambiguous.
        @Test func aFilePathOpensTheFileItNamesToBeRead() throws {
            let folder = try Folder()
            let url = folder.url.appendingPathComponent(Self.name)
            let path = FilePath(url.path(percentEncoded: false))
            try Self.write(at: url)

            #expect(try Self.answer(in: try ReadOnlyDatabase(path: path), keyed: false) == 42)
            #expect(try Self.answer(in: try ReadOnlyDatabase(path: path, hashSize: 32), keyed: false) == 42)
            #expect(try Self.answer(in: try ReadOnlyDatabase(path: path, hashing: SHA256.self), keyed: true) == 42)
            #expect(throws: XitDBError.invalidHashSize) { _ = try ReadOnlyDatabase(path: path, hashSize: 20) }
            #expect(throws: XitDBError.invalidHashSize) {
                _ = try ReadOnlyDatabase(path: path, hashing: Insecure.SHA1.self)
            }

            #expect(try Self.reading(of: try ReadOnlyDatabase(path: path)) == .fileCalls)
            #expect(try Self.reading(of: try ReadOnlyDatabase(path: path, reading: .memoryMap)) == .memoryMap)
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
