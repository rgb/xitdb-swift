import Foundation
import Testing

@testable import XitDB

@Suite struct FileStorageTests {
    @Test func createsWritesReopensAndReadsBack() throws {
        let directory = try TemporaryDirectory()
        do {
            let storage = try FileStorage(path: directory.path(), access: .create)
            #expect(try storage.length == 0)
            try writeBytes(storage, Array("Hello".utf8), at: 0)
            try writeBytes(storage, bigEndianBytes(42), at: 5)
            #expect(try storage.length == 13)
        }
        #expect(try directory.contents() == Array("Hello".utf8) + bigEndianBytes(42))

        let reopened = try FileStorage(path: directory.path(), access: .readWrite)
        #expect(try reopened.length == 13)
        #expect(try readBytes(reopened, at: 0, count: 5) == Array("Hello".utf8))
        #expect(try readBytes(reopened, at: 5, count: 100) == bigEndianBytes(42))
        #expect(try readBytes(reopened, at: 13, count: 4) == [])
    }

    @Test func accessDecidesWhetherTheFileIsCreatedOrEmptied() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()

        // neither of these creates a file
        #expect(throws: XitDBError.storageFailure(errno: ENOENT)) { try FileStorage(openedToBeReadAt: path) }
        #expect(throws: XitDBError.storageFailure(errno: ENOENT)) { try FileStorage(path: path, access: .readWrite) }
        #expect(!FileManager.default.fileExists(atPath: path))

        // create makes it, and leaves an existing file as it is
        try writeBytes(try FileStorage(path: path, access: .create), [1, 2, 3], at: 0)
        #expect(try FileStorage(path: path, access: .create).length == 3)
        #expect(try FileStorage(path: path, access: .readWrite).length == 3)
        #expect(try FileStorage(openedToBeReadAt: path).length == 3)

        // truncate empties it, and makes it when it is missing
        #expect(try FileStorage(path: path, access: .truncate).length == 0)
        #expect(try directory.contents() == [])
        let other = directory.path("other.db")
        #expect(try FileStorage(path: other, access: .truncate).length == 0)
        #expect(FileManager.default.fileExists(atPath: other))
    }

    /// The durability a storage has where none is given is the full one;
    /// and the access that creates is held by what happens, since a storage
    /// does not say how it was opened: a path that is not there is made.
    @Test func theDefaultDurabilityIsFullAndCreateMakesAFileThatIsNotThere() throws {
        let directory = try TemporaryDirectory()
        #expect(!FileManager.default.fileExists(atPath: directory.path()))
        let storage = try FileStorage(path: directory.path(), access: .create)
        #expect(storage.durability == .full)
        #expect(FileManager.default.fileExists(atPath: directory.path()))
        // and one that is there is opened, not emptied
        try writeBytes(storage, [1, 2, 3], at: 0)
        #expect(try FileStorage(path: directory.path(), access: .create).length == 3)
    }

    @Test func aWritePastTheEndFillsTheGapWithZeros() throws {
        let directory = try TemporaryDirectory()
        let storage = try FileStorage(path: directory.path(), access: .create)
        try writeBytes(storage, [1, 2], at: 0)
        try writeBytes(storage, [9], at: 5)
        #expect(try directory.contents() == [1, 2, 0, 0, 0, 9])
        #expect(try readBytes(storage, at: 1, count: 10) == [2, 0, 0, 0, 9])

        // writing nothing does nothing, even beyond the end
        try writeBytes(storage, [], at: 100)
        #expect(try storage.length == 6)
    }

    @Test func setLengthShortensAndNeverLengthens() throws {
        let directory = try TemporaryDirectory()
        let storage = try FileStorage(path: directory.path(), access: .create)
        try writeBytes(storage, [1, 2, 3, 4], at: 0)

        for length in [5, UInt64.max] {
            #expect(throws: XitDBError.invalidLength) { try storage.truncate(to: length) }
            #expect(try directory.contents() == [1, 2, 3, 4])
        }

        try storage.truncate(to: 4)
        #expect(try directory.contents() == [1, 2, 3, 4])
        try storage.truncate(to: 2)
        #expect(try directory.contents() == [1, 2])
        #expect(try readBytes(storage, at: 2, count: 1) == [])
        try storage.truncate(to: 0)
        #expect(try storage.length == 0)
    }

    /// The file storage in its reading mode, plain and under a buffer,
    /// rejects a write at once and with the same error. Zig's buffered file
    /// accepts the write into its buffer and fails only when it flushes.
    /// A request to shorten it is refused too, by the system, whose answer
    /// is carried, as the original carries it since `2b8a980`; until then
    /// both took the request and did nothing.
    /// (No client holds such a storage: a file opened to be read is a
    /// `ReadOnlyFileStorage`, which has no write. The mode is the engine's,
    /// for the original's behaviour on a read-only file, and is reached
    /// here by the package's door.)
    @Test(arguments: [false, true])
    func aReadOnlyStorageRejectsWritesAndRefusesACut(buffered: Bool) throws {
        let directory = try TemporaryDirectory()
        try writeBytes(try FileStorage(path: directory.path(), access: .create), [1, 2, 3, 4], at: 0)

        let file = try FileStorage(openedToBeReadAt: directory.path())
        let storage: any WritableStorage = buffered ? BufferedFileStorage(file, bufferLimit: 16) : file
        #expect(try readBytes(storage, at: 0, count: 10) == [1, 2, 3, 4])

        // the error is the one the system gives for a write to a descriptor
        // that is not open for writing
        #expect(throws: XitDBError.storageFailure(errno: EBADF)) { try writeBytes(storage, [9], at: 0) }
        #expect(throws: XitDBError.storageFailure(errno: EBADF)) { try writeBytes(storage, [9], at: 4) }
        #expect(throws: XitDBError.storageFailure(errno: EBADF)) { try writeBytes(storage, [9], at: 100) }
        // nothing was taken into a buffer
        #expect(try storage.length == 4)
        #expect(try readBytes(storage, at: 0, count: 10) == [1, 2, 3, 4])
        // writing nothing is still nothing
        try writeBytes(storage, [], at: 0)

        // a request to shorten is refused: the system is asked, and macOS
        // and Linux both answer EINVAL for a file not open for writing,
        // whatever the length asked, the file's own among them
        #expect(throws: XitDBError.storageFailure(errno: EINVAL)) { try storage.truncate(to: 2) }
        #expect(throws: XitDBError.storageFailure(errno: EINVAL)) { try storage.truncate(to: 0) }
        #expect(throws: XitDBError.storageFailure(errno: EINVAL)) { try storage.truncate(to: 4) }
        #expect(try storage.length == 4)
        #expect(try readBytes(storage, at: 0, count: 10) == [1, 2, 3, 4])
        #expect(try directory.contents() == [1, 2, 3, 4])

        // a request to lengthen is invalid for every storage
        #expect(throws: XitDBError.invalidLength) { try storage.truncate(to: 5) }

        // flushing and syncing a file that was not written are harmless
        try storage.flush()
        try storage.sync(.beforeRootHeader)
        try storage.sync(.afterRootHeader)
    }

    /// A cut that is refused has changed nothing of the storage: the system
    /// is asked before anything else is done. A snapshot's fence is not
    /// tripped, though the cut asked for is below what the snapshot reads,
    /// and the storage goes on reading every byte, through file calls and
    /// through a map, whose limit a cut that is made lowers first.
    @Test(arguments: FileReading.allCases, [false, true])
    func aRefusedCutOfAFileOpenedToBeReadChangesNothingOfTheStorage(reading: FileReading, buffered: Bool) throws {
        let bytes = (0..<100).map { UInt8($0) }
        let directory = try TemporaryDirectory()
        try writeBytes(try FileStorage(path: directory.path(), access: .create), bytes, at: 0)

        let file = try FileStorage(openedToBeReadAt: directory.path(), reading: reading)
        let storage: any WritableStorage = buffered ? BufferedFileStorage(file, bufferLimit: 16) : file
        let snapshot = file.snapshotSource(upTo: 100, committedSizeAt: 24)
        #expect(try readBytes(storage, at: 0, count: 200) == bytes)

        for length: UInt64 in [0, 23, 50, 99, 100] {
            #expect(throws: XitDBError.storageFailure(errno: EINVAL), "to \(length)") {
                try storage.truncate(to: length)
            }
            #expect(!snapshot.fence.isTripped, "to \(length)")
            #expect(try storage.length == 100, "to \(length)")
            #expect(try readBytes(storage, at: 0, count: 200) == bytes, "to \(length)")
            #expect(try readBytes(storage, at: 60, count: 200) == Array(bytes[60...]), "to \(length)")
        }
        // the fence is still the one a later snapshot is given
        #expect(file.snapshotSource(upTo: 100, committedSizeAt: 24).fence === snapshot.fence)
        #expect(try directory.contents() == bytes)
    }

    /// Opening for reading must not ask the system for more than reading,
    /// or a file the user may only read could not be opened at all. Root may
    /// write a read-only file, so under root the system refuses nothing and
    /// there is nothing to test: the Linux gate's container runs as root.
    @Test(.enabled(if: geteuid() != 0, "root may write a read-only file, so nothing is refused"))
    func aFileWithoutWritePermissionOpensReadOnly() throws {
        let directory = try TemporaryDirectory()
        try writeBytes(try FileStorage(path: directory.path(), access: .create), [1, 2, 3], at: 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: directory.path())

        #expect(try readBytes(try ReadOnlyFileStorage(path: directory.path()), at: 0, count: 10) == [1, 2, 3])
        // and the file storage in its reading mode, plain and under a
        // buffer, as the engine's own tests have it
        let storage = try FileStorage(openedToBeReadAt: directory.path())
        #expect(try readBytes(storage, at: 0, count: 10) == [1, 2, 3])
        let buffered = BufferedFileStorage(try FileStorage(openedToBeReadAt: directory.path()))
        #expect(try readBytes(buffered, at: 0, count: 10) == [1, 2, 3])

        // the other ways of opening need write access, and say so
        #expect(throws: XitDBError.storageFailure(errno: EACCES)) {
            try FileStorage(path: directory.path(), access: .readWrite)
        }
        #expect(throws: XitDBError.storageFailure(errno: EACCES)) {
            try FileStorage(path: directory.path(), access: .create)
        }
    }

    @Test func readsThatReachTheEndAreShort() throws {
        let directory = try TemporaryDirectory()
        let storage = try FileStorage(path: directory.path(), access: .create)
        try writeBytes(storage, (0..<200).map { UInt8($0) }, at: 0)
        #expect(try readBytes(storage, at: 190, count: 50) == (190..<200).map { UInt8($0) })
        #expect(try readBytes(storage, at: 200, count: 50) == [])
        #expect(try readBytes(storage, at: .max, count: 50) == [])
        #expect(try readBytes(storage, at: 0, count: 0) == [])

        // the part of the buffer that was not read into is left as it was
        var buffer = [UInt8](repeating: 7, count: 4)
        var span = buffer.mutableSpan
        #expect(try storage.read(into: &span, at: 198) == 2)
        #expect(buffer == [198, 199, 7, 7])
    }

    @Test func anOffsetTheSystemCannotExpressIsAStorageFailure() throws {
        let directory = try TemporaryDirectory()
        let storage = try FileStorage(path: directory.path(), access: .create)
        #expect(throws: XitDBError.storageFailure(errno: EFBIG)) { try writeBytes(storage, [1], at: .max) }
        #expect(try storage.length == 0)
    }

    /// A C string ends at the first NUL, so a path with one in it would
    /// open the file that the part before the NUL names: "test.db\0-new"
    /// would open test.db. Every file storage refuses it with EINVAL.
    @Test func aPathWithANULByteIsRefused() throws {
        let directory = try TemporaryDirectory()
        let truncated = directory.path()
        let paths = [truncated + "\u{0}-new", truncated + "\u{0}", "\u{0}" + truncated]
        let invalid = XitDBError.storageFailure(errno: EINVAL)
        for path in paths {
            for access in [FileAccess.readWrite, .create, .truncate] {
                #expect(throws: invalid, "\(path.debugDescription), \(access)") {
                    try FileStorage(path: path, access: access, lock: .exclusive)
                }
                #expect(throws: invalid, "\(path.debugDescription), \(access)") {
                    try BufferedFileStorage(path: path, access: access)
                }
            }
            #expect(throws: invalid, "\(path.debugDescription), to be read") {
                try ReadOnlyFileStorage(path: path, lock: .exclusive)
            }
        }
        // neither the file named before the NUL nor any other was made
        #expect(!FileManager.default.fileExists(atPath: truncated))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.url.path) == [])

        // with that file there, the path is still refused rather than opened
        try writeBytes(try FileStorage(path: truncated, access: .create), [1, 2, 3], at: 0)
        for path in paths {
            #expect(throws: invalid) { try FileStorage(openedToBeReadAt: path) }
            #expect(throws: invalid) { try BufferedFileStorage(path: path, access: .truncate) }
        }
        #expect(try directory.contents() == [1, 2, 3])
    }
}

/// The number of this process's descriptors that refer to the file at
/// `path`: every descriptor number the process may have, asked whether the
/// path leads to its file, by device and inode. Descriptors of other files,
/// which other tests open and close at the same time, do not count, and a
/// number that is no open descriptor is an error that counts as none.
///
/// The asking is the library's (`Platform.leads`), and not a `stat` of the
/// tests' own: on Linux the compiler finds the members of the system's
/// file status through one module or another, by what else the tests
/// import, and refuses them when it is not one this file imports. In the
/// library only the system's own module is there to find them in.
private func descriptorsOpen(on path: String) throws -> Int {
    try #require(FileManager.default.fileExists(atPath: path))
    var count = 0
    for descriptor in 0..<getdtablesize() where (try? Platform.leads(path, to: descriptor)) == true {
        count += 1
    }
    return count
}

@Suite struct FileDescriptorTests {
    /// The descriptor is not inherited by a process this one starts: it is
    /// opened with `O_CLOEXEC`.
    @Test func theDescriptorIsClosedOnExec() throws {
        let directory = try TemporaryDirectory()
        for access in [FileAccess.create, .readWrite, .truncate] {
            let storage = try FileStorage(path: directory.path(), access: access)
            let flags = fcntl(storage.descriptor.rawValue, F_GETFD)
            #expect(flags >= 0, "\(access)")
            #expect(flags & FD_CLOEXEC != 0, "\(access)")
        }
        // and a file opened to be read
        let reader = try ReadOnlyFileStorage(path: directory.path())
        let flags = fcntl(reader.file.descriptor.rawValue, F_GETFD)
        #expect(flags >= 0, "to be read")
        #expect(flags & FD_CLOEXEC != 0, "to be read")
    }

    /// An init that fails after the file is open, because the lock cannot
    /// be had, closes the descriptor it opened. The count of descriptors on
    /// the file is shown to see a second opener first.
    @Test func anInitThatFailsAfterOpeningClosesTheDescriptor() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let holder = try FileStorage(path: path, access: .create, lock: .exclusive)
        try writeBytes(holder, [1, 2, 3], at: 0)
        #expect(try descriptorsOpen(on: path) == 1)
        do {
            let second = try FileStorage(openedToBeReadAt: path)
            #expect(try descriptorsOpen(on: path) == 2)
            try second.flush()
        }
        #expect(try descriptorsOpen(on: path) == 1)

        for access in [FileAccess.readWrite, .create, .truncate] {
            #expect(throws: XitDBError.lockHeld, "\(access)") {
                try FileStorage(path: path, access: access, lock: .exclusive)
            }
            #expect(try descriptorsOpen(on: path) == 1, "\(access)")
            #expect(throws: XitDBError.lockHeld, "\(access)") {
                try BufferedFileStorage(path: path, access: access, lock: .exclusive)
            }
            #expect(try descriptorsOpen(on: path) == 1, "\(access)")
        }
        // and a reader that asks for a lock, which it cannot have
        #expect(throws: XitDBError.lockHeld, "to be read") {
            try ReadOnlyFileStorage(path: path, lock: .shared)
        }
        #expect(try descriptorsOpen(on: path) == 1, "to be read")
        // and the file was not emptied by the truncating opener
        #expect(try directory.contents() == [1, 2, 3])
        try holder.flush()
    }
}

@Suite struct FileLockTests {
    @Test func aSecondExclusiveLockFailsAtOnce() throws {
        let directory = try TemporaryDirectory()
        let holder = try FileStorage(path: directory.path(), access: .create, lock: .exclusive)
        #expect(throws: XitDBError.lockHeld) {
            try FileStorage(path: directory.path(), access: .create, lock: .exclusive)
        }
        #expect(throws: XitDBError.lockHeld) {
            try FileStorage(openedToBeReadAt: directory.path(), lock: .shared)
        }
        #expect(throws: XitDBError.lockHeld) {
            try BufferedFileStorage(path: directory.path(), access: .create, lock: .exclusive)
        }
        try holder.flush()
    }

    /// A lock that another opener's keeps out is an error of its own, with
    /// no number of the system's to compare, whichever of the two locks is
    /// asked for and whichever is held. Any other failure of the system's
    /// call keeps its number: here a descriptor that is no file's.
    @Test func aLockAnotherHoldsIsAnErrorOfItsOwnAndAnotherFailureKeepsItsNumber() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        do {
            let holder = try FileStorage(path: path, access: .create, lock: .exclusive)
            for lock in [FileLock.shared, .exclusive] {
                let refusal = #expect(throws: XitDBError.self) { try ReadOnlyFileStorage(path: path, lock: lock) }
                #expect(refusal == .lockHeld, "\(lock)")
                #expect(refusal?.code.rawValue == "lockHeld")
                #expect(refusal?.kind == .storage)
                #expect(refusal != .storageFailure(errno: EWOULDBLOCK))
            }
            try holder.flush()
        }
        do {
            let holder = try ReadOnlyFileStorage(path: path, lock: .shared)
            #expect(throws: XitDBError.lockHeld) { try FileStorage(path: path, access: .readWrite, lock: .exclusive) }
            #expect(holder.isMemoryMapped == false)
        }
        #expect(throws: XitDBError.storageFailure(errno: EBADF)) { try Platform.lockFile(-1, .exclusive) }
        #expect(throws: XitDBError.storageFailure(errno: EBADF)) { try Platform.lockFile(-1, .shared) }
    }

    @Test func sharedLocksCoexistAndKeepOutAnExclusiveOne() throws {
        let directory = try TemporaryDirectory()
        let first = try FileStorage(path: directory.path(), access: .create, lock: .shared)
        let second = try FileStorage(openedToBeReadAt: directory.path(), lock: .shared)
        #expect(throws: XitDBError.lockHeld) {
            try FileStorage(path: directory.path(), access: .create, lock: .exclusive)
        }
        try first.flush()
        try second.flush()
    }

    @Test func noLockIsTakenUnlessAskedFor() throws {
        let directory = try TemporaryDirectory()
        // two storages that ask for no lock do not get in each other's way
        let first = try FileStorage(path: directory.path(), access: .create)
        let second = try FileStorage(path: directory.path(), access: .create)
        // and an exclusive lock can still be had, because they hold none
        let locked = try FileStorage(path: directory.path(), access: .create, lock: .exclusive)
        // locks are advisory: an opener that asks for none is not kept out
        let unlocked = try FileStorage(path: directory.path(), access: .create)
        try writeBytes(unlocked, [1], at: 0)
        #expect(try locked.length == 1)
        try first.flush()
        try second.flush()
    }

    @Test func theLockIsReleasedWhenTheStorageGoesAway() throws {
        let directory = try TemporaryDirectory()
        do {
            let holder = try FileStorage(path: directory.path(), access: .create, lock: .exclusive)
            try holder.flush()
        }
        let next = try FileStorage(path: directory.path(), access: .create, lock: .exclusive)
        try next.flush()
    }

    @Test func anOpenerThatFailsToGetTheLockDoesNotEmptyTheFile() throws {
        let directory = try TemporaryDirectory()
        let holder = try FileStorage(path: directory.path(), access: .create, lock: .exclusive)
        try writeBytes(holder, [1, 2, 3], at: 0)
        #expect(throws: XitDBError.lockHeld) {
            try FileStorage(path: directory.path(), access: .truncate, lock: .exclusive)
        }
        #expect(try directory.contents() == [1, 2, 3])

        // with the lock free, the same opener empties the file
        try holder.flush()
    }

    @Test func truncateEmptiesTheFileOnceTheLockIsHeld() throws {
        let directory = try TemporaryDirectory()
        try writeBytes(try FileStorage(path: directory.path(), access: .create), [1, 2, 3], at: 0)
        let storage = try FileStorage(path: directory.path(), access: .truncate, lock: .exclusive)
        #expect(try storage.length == 0)
        #expect(try directory.contents() == [])
    }
}

/// Records the sync calls a storage makes, and can make chosen ones fail.
final class SyncRecorder {
    var calls: [SyncCall] = []
    var failures: [SyncCall: Int32] = [:]

    func call(_ descriptor: Int32, _ call: SyncCall) -> Int32 {
        calls.append(call)
        return failures[call] ?? 0
    }

    func take() -> [SyncCall] {
        defer { calls = [] }
        return calls
    }
}

@Suite struct DurabilityTests {
    private func storage(
        _ directory: TemporaryDirectory,
        _ durability: Durability,
        _ recorder: SyncRecorder
    ) throws -> FileStorage {
        let storage = try FileStorage(path: directory.path(), access: .create, durability: durability)
        storage.calls.sync = recorder.call
        return storage
    }

    @Test func noneNeverSyncs() throws {
        let directory = try TemporaryDirectory()
        let recorder = SyncRecorder()
        let storage = try storage(directory, .unsynced, recorder)
        try storage.sync(.beforeRootHeader)
        try storage.sync(.afterRootHeader)
        #expect(recorder.calls == [])
    }

    @Test func orderedUsesABarrierAtBothPoints() throws {
        let directory = try TemporaryDirectory()
        let recorder = SyncRecorder()
        let storage = try storage(directory, .ordered, recorder)
        try storage.sync(.beforeRootHeader)
        #expect(recorder.take() == [.barrier])
        try storage.sync(.afterRootHeader)
        #expect(recorder.take() == [.barrier])
    }

    @Test func fullUsesABarrierBeforeTheHeaderAndAFullSyncAfter() throws {
        let directory = try TemporaryDirectory()
        let recorder = SyncRecorder()
        let storage = try storage(directory, .full, recorder)
        try storage.sync(.beforeRootHeader)
        #expect(recorder.take() == [.barrier])
        try storage.sync(.afterRootHeader)
        #expect(recorder.take() == [.full])
    }

    /// What is tried when the volume rejects a call, for each level and sync
    /// point. `rejected` is the set of calls the volume does not support.
    @Test(arguments: [ENOTSUP, EOPNOTSUPP, ENOTTY, EINVAL])
    func aRejectedCallFallsBackToOneThatKeepsTheLevelsPromise(rejection: Int32) throws {
        let directory = try TemporaryDirectory()
        let recorder = SyncRecorder()
        let full = try storage(directory, .full, recorder)
        let ordered = try storage(directory, .ordered, recorder)

        // before the root header, at both levels: barrier, then full, and
        // plain fsync only when neither is to be had, because only the first
        // two keep the data ahead of the header
        for storage in [full, ordered] {
            recorder.failures = [.barrier: rejection]
            try storage.sync(.beforeRootHeader)
            #expect(recorder.take() == [.barrier, .full])

            recorder.failures = [.barrier: rejection, .full: rejection]
            try storage.sync(.beforeRootHeader)
            #expect(recorder.take() == [.barrier, .full, .plain])
        }

        // after the root header at `full`: full, then barrier, then plain
        recorder.failures = [.full: rejection]
        try full.sync(.afterRootHeader)
        #expect(recorder.take() == [.full, .barrier])

        recorder.failures = [.full: rejection, .barrier: rejection]
        try full.sync(.afterRootHeader)
        #expect(recorder.take() == [.full, .barrier, .plain])

        // after the root header at `ordered`: barrier, then plain. A full
        // sync is not tried, because this level does not promise one.
        recorder.failures = [.barrier: rejection]
        try ordered.sync(.afterRootHeader)
        #expect(recorder.take() == [.barrier, .plain])
    }

    @Test(arguments: [ENOTSUP, EOPNOTSUPP, ENOTTY, EINVAL])
    func whenEveryCallIsRejectedTheLastRejectionIsReported(rejection: Int32) throws {
        let directory = try TemporaryDirectory()
        let recorder = SyncRecorder()
        let full = try storage(directory, .full, recorder)
        let ordered = try storage(directory, .ordered, recorder)
        recorder.failures = [.full: rejection, .barrier: rejection, .plain: rejection]

        #expect(throws: XitDBError.storageFailure(errno: rejection)) { try full.sync(.beforeRootHeader) }
        #expect(recorder.take() == [.barrier, .full, .plain])
        #expect(throws: XitDBError.storageFailure(errno: rejection)) { try full.sync(.afterRootHeader) }
        #expect(recorder.take() == [.full, .barrier, .plain])
        #expect(throws: XitDBError.storageFailure(errno: rejection)) { try ordered.sync(.beforeRootHeader) }
        #expect(recorder.take() == [.barrier, .full, .plain])
        #expect(throws: XitDBError.storageFailure(errno: rejection)) { try ordered.sync(.afterRootHeader) }
        #expect(recorder.take() == [.barrier, .plain])
    }

    @Test func aRealFailureIsNotPaperedOverByAWeakerCall() throws {
        let directory = try TemporaryDirectory()
        let recorder = SyncRecorder()
        let storage = try storage(directory, .full, recorder)

        recorder.failures = [.full: EIO]
        #expect(throws: XitDBError.storageFailure(errno: EIO)) { try storage.sync(.afterRootHeader) }
        #expect(recorder.take() == [.full])

        recorder.failures = [.barrier: ENOSPC]
        #expect(throws: XitDBError.storageFailure(errno: ENOSPC)) { try storage.sync(.beforeRootHeader) }
        #expect(recorder.take() == [.barrier])

        // nor when it comes from a call that was itself a fallback
        recorder.failures = [.barrier: ENOTSUP, .full: EIO]
        #expect(throws: XitDBError.storageFailure(errno: EIO)) { try storage.sync(.beforeRootHeader) }
        #expect(recorder.take() == [.barrier, .full])
    }

    @Test func theBufferedStorageFlushesBeforeItSyncs() throws {
        let directory = try TemporaryDirectory()
        let recorder = SyncRecorder()
        let file = try storage(directory, .full, recorder)
        let buffered = BufferedFileStorage(file)
        try writeBytes(buffered, [1, 2, 3], at: 0)
        #expect(try directory.contents() == [])

        try buffered.sync(.beforeRootHeader)
        #expect(recorder.take() == [.barrier])
        #expect(try directory.contents() == [1, 2, 3])

        // it flushes even when the durability level makes no sync call
        let quiet = try TemporaryDirectory()
        let none = BufferedFileStorage(try storage(quiet, .unsynced, recorder))
        try writeBytes(none, [4, 5], at: 0)
        try none.sync(.afterRootHeader)
        #expect(recorder.take() == [])
        #expect(try quiet.contents() == [4, 5])
    }

    /// The three calls themselves, made for real on the volume the tests run
    /// on. This shows that the shim's calls exist and succeed, not that the
    /// data survives a power loss.
    @Test(arguments: [SyncCall.full, .barrier, .plain])
    func theSystemAcceptsEachCall(call: SyncCall) throws {
        let directory = try TemporaryDirectory()
        let storage = try FileStorage(path: directory.path(), access: .create)
        try writeBytes(storage, [1, 2, 3], at: 0)
        #expect(Platform.syncFile(storage.descriptor.rawValue, call) == 0)
    }

    @Test(arguments: [Durability.unsynced, .ordered, .full])
    func everyLevelSyncsARealFile(durability: Durability) throws {
        let directory = try TemporaryDirectory()
        let storage = try FileStorage(path: directory.path(), access: .create, durability: durability)
        try writeBytes(storage, [1, 2, 3], at: 0)
        try storage.sync(.beforeRootHeader)
        try storage.sync(.afterRootHeader)
        #expect(try directory.contents() == [1, 2, 3])
    }

    @Test func theOrderOfCallsForEachLevelAndPoint() {
        #expect(array(FileStorage.syncOrder(.unsynced, .beforeRootHeader)) == [nil, nil, nil])
        #expect(array(FileStorage.syncOrder(.unsynced, .afterRootHeader)) == [nil, nil, nil])
        #expect(array(FileStorage.syncOrder(.ordered, .beforeRootHeader)) == [.barrier, .full, .plain])
        #expect(array(FileStorage.syncOrder(.full, .beforeRootHeader)) == [.barrier, .full, .plain])
        #expect(array(FileStorage.syncOrder(.full, .afterRootHeader)) == [.full, .barrier, .plain])
        #expect(array(FileStorage.syncOrder(.ordered, .afterRootHeader)) == [.barrier, .plain, nil])
    }
}
