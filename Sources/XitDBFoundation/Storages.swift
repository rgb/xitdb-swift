public import Foundation
public import XitDB

extension FileStorage {
    /// Opens the file a URL names as a storage: `init(path:access:durability:lock:reading:)`
    /// with the URL's path.
    ///
    /// The URL has to be a file's (`isFileURL`). Its path is taken without
    /// percent-encoding, so a name with a space or a letter outside ASCII
    /// opens the file of that name. A URL to a folder the app was granted
    /// (a security-scoped one) is the caller's to start and stop accessing
    /// around the storage's life.
    ///
    /// - Parameters:
    ///   - url: The file's URL.
    ///   - access: How to open the file.
    ///   - durability: How far a commit goes to reach the disk.
    ///   - lock: The advisory lock to take, `unlocked` for none.
    ///   - reading: How the storage reads the file.
    /// - Throws: `storageFailure(errno:)` carrying `EINVAL` if the URL is
    ///   not a file's, before anything is opened, and what the
    ///   initialiser that takes a path throws.
    public convenience init(
        url: URL,
        access: FileAccess,
        durability: Durability = .full,
        lock: FileLock = .unlocked,
        reading: FileReading = .fileCalls
    ) throws(XitDBError) {
        guard url.isFileURL else { throw .storageFailure(errno: EINVAL) }
        try self.init(
            path: url.path(percentEncoded: false), access: access, durability: durability, lock: lock,
            reading: reading)
    }
}

extension BufferedFileStorage {
    /// Opens the file a URL names as a buffered storage:
    /// `init(path:access:durability:lock:reading:bufferLimit:)` with the
    /// URL's path.
    ///
    /// The URL has to be a file's (`isFileURL`). Its path is taken without
    /// percent-encoding, so a name with a space or a letter outside ASCII
    /// opens the file of that name. A URL to a folder the app was granted
    /// (a security-scoped one) is the caller's to start and stop accessing
    /// around the storage's life.
    ///
    /// - Parameters:
    ///   - url: The file's URL.
    ///   - access: How to open the file.
    ///   - durability: How far a commit goes to reach the disk.
    ///   - lock: The advisory lock to take, `unlocked` for none.
    ///   - reading: How the storage reads the file.
    ///   - bufferLimit: The most bytes to hold before flushing.
    /// - Throws: `storageFailure(errno:)` carrying `EINVAL` if the URL is
    ///   not a file's, before anything is opened, and what the
    ///   initialiser that takes a path throws.
    public convenience init(
        url: URL,
        access: FileAccess,
        durability: Durability = .full,
        lock: FileLock = .unlocked,
        reading: FileReading = .fileCalls,
        bufferLimit: UInt64 = BufferedFileStorage.defaultBufferLimit
    ) throws(XitDBError) {
        guard url.isFileURL else { throw .storageFailure(errno: EINVAL) }
        try self.init(
            path: url.path(percentEncoded: false), access: access, durability: durability, lock: lock,
            reading: reading, bufferLimit: bufferLimit)
    }
}

extension ReadOnlyFileStorage {
    /// Opens the file a URL names to be read: `init(path:lock:reading:)`
    /// with the URL's path.
    ///
    /// The URL has to be a file's (`isFileURL`). Its path is taken without
    /// percent-encoding, so a name with a space or a letter outside ASCII
    /// opens the file of that name. A URL to a folder the app was granted
    /// (a security-scoped one) is the caller's to start and stop accessing
    /// around the storage's life.
    ///
    /// - Parameters:
    ///   - url: The file's URL.
    ///   - lock: The advisory lock to take, `unlocked` for none.
    ///   - reading: How the storage reads the file.
    /// - Throws: `storageFailure(errno:)` carrying `EINVAL` if the URL is
    ///   not a file's, before anything is opened, and what the
    ///   initialiser that takes a path throws.
    public convenience init(
        url: URL,
        lock: FileLock = .unlocked,
        reading: FileReading = .fileCalls
    ) throws(XitDBError) {
        guard url.isFileURL else { throw .storageFailure(errno: EINVAL) }
        try self.init(path: url.path(percentEncoded: false), lock: lock, reading: reading)
    }
}

extension ReadOnlyDatabase {
    /// Opens the file a URL names to be read, and the database in it:
    /// `init(path:lock:reading:hashSize:)` with the URL's path, the short
    /// form for a reader that reads and goes.
    ///
    /// The URL has to be a file's (`isFileURL`), and its path is taken
    /// without percent-encoding, as the storages' own initialisers take
    /// it. The storage this opens is kept by the database and not handed
    /// out: a reader that asks its storage anything, or closes it, opens a
    /// `ReadOnlyFileStorage` by the URL and the database over that.
    ///
    /// - Parameters:
    ///   - url: The file's URL.
    ///   - lock: The advisory lock to take, `unlocked` for none.
    ///   - reading: How the file is read.
    ///   - hashSize: The size in bytes the database's hashes must have, or
    ///     `nil` to take whatever the database records.
    /// - Throws: `storageFailure(errno:)` carrying `EINVAL` if the URL is
    ///   not a file's, before anything is opened, and what the
    ///   initialiser that takes a path throws.
    public convenience init(
        url: URL,
        lock: FileLock = .unlocked,
        reading: FileReading = .fileCalls,
        hashSize: Int? = nil
    ) throws(XitDBError) {
        try self.init(opening: ReadOnlyFileStorage(url: url, lock: lock, reading: reading), hashSize: hashSize)
    }

    /// Opens the file a URL names to be read, and the database in it, with
    /// the hasher of its keys: `init(path:lock:reading:hashing:)` with the
    /// URL's path, and everything said of the form that takes a hash size.
    ///
    /// - Parameters:
    ///   - url: The file's URL.
    ///   - lock: The advisory lock to take, `unlocked` for none.
    ///   - reading: How the file is read.
    ///   - hashing: The hash function of the database's keys.
    /// - Throws: `storageFailure(errno:)` carrying `EINVAL` if the URL is
    ///   not a file's, before anything is opened, and what the
    ///   initialiser that takes a path throws.
    public convenience init(
        url: URL,
        lock: FileLock = .unlocked,
        reading: FileReading = .fileCalls,
        hashing: (some KeyHashing).Type
    ) throws(XitDBError) {
        try self.init(opening: ReadOnlyFileStorage(url: url, lock: lock, reading: reading), hashing: hashing)
    }
}
