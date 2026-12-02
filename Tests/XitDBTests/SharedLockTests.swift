import Foundation
import Testing
import XitDBHashing

@testable import XitDB

/// A storage that holds the shared lock lets it go as one that holds the
/// exclusive lock does (brief 40; three hand mutants that survived, each
/// in a path that was `if let lock` while no lock was `nil`, and that the
/// suite held for the exclusive lock and for none, and not for the shared
/// one). This is the storage that goes while a snapshot holds its file
/// open; the two of a replacement are in `FileReplacementTests`.
@Suite struct SharedLockTests {
    /// Who holds the lock: a reader opened by its path, or a writer.
    enum Holder: String, CaseIterable, CustomTestStringConvertible {
        case reader, writer, bufferedWriter

        var testDescription: String { rawValue }
    }

    /// The lock is the storage's and goes with it, though a snapshot holds
    /// the file open after it: the opener that the lock kept out then has
    /// its own, and the snapshot reads its commit on. Each lock in turn,
    /// held by a reader and by a writer.
    @Test(arguments: [FileLock.shared, .exclusive], Holder.allCases)
    func theLockGoesWithItsStorageThoughASnapshotHoldsTheFile(lock: FileLock, holder: Holder) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        do {
            let writer = try Database(
                creating: BufferedFileStorage(path: path, access: .create, durability: .unsynced), hashing: SHA256.self)
            try writer.withTransaction { root in try HashMap(root).put(UInt64(7), forKey: "n") }
        }

        /// Whether an opener that asks for the exclusive lock is refused.
        func theExclusiveLockIsRefused() -> Bool {
            let opening = Result { () throws(XitDBError) in
                try FileStorage(path: path, access: .readWrite, lock: .exclusive).requestedReading
            }
            return opening == .failure(.lockHeld)
        }

        // The database, which holds its storage, and a snapshot of it.
        var holding: AnyObject?
        let snapshot: Snapshot
        switch holder {
        case .reader:
            let database = try ReadOnlyDatabase(path: path, lock: lock, hashing: SHA256.self)
            (holding, snapshot) = (database, try database.snapshot())
        case .writer:
            let storage = try FileStorage(path: path, access: .readWrite, durability: .unsynced, lock: lock)
            let database = try Database(opening: storage, hashing: SHA256.self)
            (holding, snapshot) = (database, try database.snapshot())
        case .bufferedWriter:
            let storage = try BufferedFileStorage(path: path, access: .readWrite, durability: .unsynced, lock: lock)
            let database = try Database(opening: storage, hashing: SHA256.self)
            (holding, snapshot) = (database, try database.snapshot())
        }
        #expect(holding != nil)
        #expect(theExclusiveLockIsRefused())

        // The storage goes with its database, and the snapshot stays.
        holding = nil
        #expect(!theExclusiveLockIsRefused())
        #expect(try HashMap(snapshot.rootCursor).value(forKey: "n", as: UInt64.self) == 7)
    }
}
