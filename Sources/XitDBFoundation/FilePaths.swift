// A storage opened by a `FilePath`, where the system has the type without
// a dependency: Apple's platforms, whose System framework it is. On Linux
// `FilePath` is the swift-system package's, which this package does not
// take, so these initialisers are not there.
#if canImport(System)
    public import System
    public import XitDB

    extension FileStorage {
        /// Opens the file at a `FilePath` as a storage:
        /// `init(path:access:durability:lock:reading:)` with the path's
        /// string. On Apple's platforms only.
        ///
        /// - Parameters:
        ///   - path: The file's path.
        ///   - access: How to open the file.
        ///   - durability: How far a commit goes to reach the disk.
        ///   - lock: The advisory lock to take, `unlocked` for none.
        ///   - reading: How the storage reads the file.
        /// - Throws: What the initialiser that takes a string throws.
        public convenience init(
            path: FilePath,
            access: FileAccess,
            durability: Durability = .full,
            lock: FileLock = .unlocked,
            reading: FileReading = .fileCalls
        ) throws(XitDBError) {
            try self.init(path: path.string, access: access, durability: durability, lock: lock, reading: reading)
        }
    }

    extension BufferedFileStorage {
        /// Opens the file at a `FilePath` as a buffered storage:
        /// `init(path:access:durability:lock:reading:bufferLimit:)` with
        /// the path's string. On Apple's platforms only.
        ///
        /// - Parameters:
        ///   - path: The file's path.
        ///   - access: How to open the file.
        ///   - durability: How far a commit goes to reach the disk.
        ///   - lock: The advisory lock to take, `unlocked` for none.
        ///   - reading: How the storage reads the file.
        ///   - bufferLimit: The most bytes to hold before flushing.
        /// - Throws: What the initialiser that takes a string throws.
        public convenience init(
            path: FilePath,
            access: FileAccess,
            durability: Durability = .full,
            lock: FileLock = .unlocked,
            reading: FileReading = .fileCalls,
            bufferLimit: UInt64 = BufferedFileStorage.defaultBufferLimit
        ) throws(XitDBError) {
            try self.init(
                path: path.string, access: access, durability: durability, lock: lock, reading: reading,
                bufferLimit: bufferLimit)
        }
    }

    extension ReadOnlyFileStorage {
        /// Opens the file at a `FilePath` to be read:
        /// `init(path:lock:reading:)` with the path's string. On Apple's
        /// platforms only.
        ///
        /// - Parameters:
        ///   - path: The file's path.
        ///   - lock: The advisory lock to take, `unlocked` for none.
        ///   - reading: How the storage reads the file.
        /// - Throws: What the initialiser that takes a string throws.
        public convenience init(
            path: FilePath,
            lock: FileLock = .unlocked,
            reading: FileReading = .fileCalls
        ) throws(XitDBError) {
            try self.init(path: path.string, lock: lock, reading: reading)
        }
    }

    extension ReadOnlyDatabase {
        /// Opens the file at a `FilePath` to be read, and the database in
        /// it: `init(path:lock:reading:hashSize:)` with the path's string,
        /// the short form, whose storage is the database's `fileStorage`.
        /// On Apple's platforms only.
        ///
        /// - Parameters:
        ///   - path: The file's path.
        ///   - lock: The advisory lock to take, `unlocked` for none.
        ///   - reading: How the file is read.
        ///   - hashSize: The size in bytes the database's hashes must
        ///     have, or `nil` to take whatever the database records.
        /// - Throws: What the initialiser that takes a string throws.
        public convenience init(
            path: FilePath,
            lock: FileLock = .unlocked,
            reading: FileReading = .fileCalls,
            hashSize: Int? = nil
        ) throws(XitDBError) {
            try self.init(path: path.string, lock: lock, reading: reading, hashSize: hashSize)
        }

        /// Opens the file at a `FilePath` to be read, and the database in
        /// it, with the hasher of its keys:
        /// `init(path:lock:reading:hashing:)` with the path's string. On
        /// Apple's platforms only.
        ///
        /// - Parameters:
        ///   - path: The file's path.
        ///   - lock: The advisory lock to take, `unlocked` for none.
        ///   - reading: How the file is read.
        ///   - hashing: The hash function of the database's keys.
        /// - Throws: What the initialiser that takes a string throws.
        public convenience init(
            path: FilePath,
            lock: FileLock = .unlocked,
            reading: FileReading = .fileCalls,
            hashing: (some KeyHashing).Type
        ) throws(XitDBError) {
            try self.init(path: path.string, lock: lock, reading: reading, hashing: hashing)
        }
    }
#endif
