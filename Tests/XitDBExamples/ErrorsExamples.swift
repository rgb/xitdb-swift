import Testing
import XitDB
import XitDBHashing

@Suite("Errors") struct ErrorsExamples {
    private func newDatabaseBytes() throws -> [UInt8] {
        let storage = MemoryStorage()
        let database = try Database(creating: storage, hashSize: 32)
        let map = try HashMap<ReadWrite>(database.rootCursor)
        try map.put(.bytes([UInt8](repeating: 7, count: 100)), forHash: sha256("value"))
        return storage.bytes
    }

    @Test func whatTheFileCanCause() throws {
        let good = try newDatabaseBytes()

        // Not a database.
        #expect(throws: XitDBError.invalidDatabase) {
            try Database(opening: MemoryStorage(bytes: Array(repeating: 0, count: 100)))
        }
        // Shorter than a header.
        #expect(throws: XitDBError.endOfStream) {
            try Database(opening: MemoryStorage(bytes: Array(good[..<10])))
        }
        // Cut short: it says it has more than it has, so its root header cannot
        // be trusted; the error names the end of the last commit that verifies,
        // and `Database.recover(_:)` cuts the file back to it.
        #expect(throws: XitDBError.untrustedRootHeader(lastVerified: 235)) {
            try Database(opening: MemoryStorage(bytes: Array(good[..<(good.count - 1)])))
        }
        // Long enough for a header and too short for the root header after it.
        #expect(throws: XitDBError.endOfStream) {
            try Database(opening: MemoryStorage(bytes: Array(good[..<30])))
        }
        // A later version of the format.
        var newer = good
        newer[5] = 9
        #expect(throws: XitDBError.invalidVersion) {
            try Database(opening: MemoryStorage(bytes: newer))
        }
    }

    @Test func aDamagedFileIsAnErrorNotACrash() throws {
        // Every byte of a file overwritten in turn: whatever happens, it is
        // not a trap, and this test finishing says so.
        let good = try newDatabaseBytes()
        var opened = 0
        for position in good.indices {
            var damaged = good
            damaged[position] ^= 0xFF
            do {
                let database = try Database(opening: MemoryStorage(bytes: damaged))
                let map = try HashMap<ReadOnly>(database.rootCursor)
                _ = try map.cursor(forHash: sha256("value"))?.readBytes()
                opened += 1
            } catch {
                // An `XitDBError`, which this is typed to. Any error will do.
                continue
            }
        }
        #expect(opened < good.count)
    }

    @Test func aChangedByteInAValueIsNotNoticed() throws {
        let storage = MemoryStorage()
        let database = try Database(creating: storage, hashSize: 32)
        let value = Array("a value long enough for a record".utf8)
        try HashMap<ReadWrite>(database.rootCursor).put(.bytes(value), forHash: sha256("value"))

        // Only the trailer that ends a commit is checksummed, so damage to the data
        // opens without complaint and reads back wrong.
        var bytes = storage.bytes
        let place = try #require(bytes.indices.first { bytes[$0...].starts(with: value) })
        bytes[place] ^= 0x01
        let damaged = try Database(opening: MemoryStorage(bytes: bytes))
        let read = try HashMap<ReadOnly>(damaged.rootCursor).cursor(forHash: sha256("value"))!.readBytes()
        #expect(read != value)
        #expect(read.count == value.count)
    }

    @Test func aFreezeOutsideATransaction() throws {
        let database = try Database(creating: MemoryStorage(), hashSize: 32)
        #expect(throws: XitDBError.expectedTxStart) {
            try database.freeze()
        }
        var root = database.rootCursor
        #expect(throws: XitDBError.expectedTxStart) {
            try root.freeze()
        }
    }

    @Test func aBadCursorInAProgram() throws {
        let database = try Database(creating: MemoryStorage(), hashSize: 32)
        let map = try HashMap<ReadWrite>(database.rootCursor)
        try map.put(.uint(1), forHash: sha256("a"))
        #expect(throws: XitDBError.unexpectedTag) {
            try map.cursor(forHash: sha256("a"))!.readBytes()
        }
    }

    @Test func handlingTheCasesYouExpect() throws {
        // A program handles the few it expects, and lets the rest go up,
        // a root header that cannot be trusted among them.
        func open(_ storage: any WritableStorage) throws -> Database? {
            do {
                return try Database(opening: storage, hashing: SHA256.self)
            } catch .invalidDatabase, .endOfStream {
                return nil
            }
        }
        #expect(try open(MemoryStorage()) == nil)
        #expect(try open(MemoryStorage(bytes: [1, 2, 3])) == nil)
        #expect(try open(MemoryStorage(bytes: try newDatabaseBytes())) != nil)
        #expect(throws: XitDBError.untrustedRootHeader(lastVerified: 235)) {
            try open(MemoryStorage(bytes: Array(try newDatabaseBytes().dropLast())))
        }
    }

    @Test func aFailureOfTheSystem() throws {
        let scratch = ScratchDirectory()
        defer { scratch.remove() }
        do {
            _ = try ReadOnlyFileStorage(path: scratch.path("nothing-here.db"))
            Issue.record("opening should have failed")
        } catch {
            guard case .storageFailure(let number) = error else {
                Issue.record("expected storageFailure, got \(error)")
                return
            }
            #expect(number > 0)
        }
    }

    @Test func aWriteToAListYouClearedAfterMakingIt() throws {
        let database = try Database(creating: MemoryStorage(), hashSize: 32)
        try database.withTransaction { cursor in
            let moment = try HashMap<ReadWrite>(cursor)
            var slot = try moment.putCursor(forHash: sha256("list"))
            let list = try ArrayList<ReadWrite>(slot)
            try slot.write(.slot(nil))
            #expect(throws: XitDBError.keyNotFound) {
                try list.put(.uint(1), at: 0)
            }

            var other = try moment.putCursor(forHash: sha256("map"))
            let map = try HashMap<ReadWrite>(other)
            try other.write(.slot(nil))
            #expect(throws: XitDBError.keyNotFound) {
                try map.put(.uint(1), forHash: sha256("a"))
            }
        }
    }

    @Test func errorsCountedAndLoggedByTheirCode() throws {
        let files: [[UInt8]] = [Array(repeating: 0, count: 100), [1, 2, 3], Array(try newDatabaseBytes()[..<10])]

        var met: [XitDBError.Code: Int] = [:]
        var log: [String] = []
        for bytes in files {
            do {
                _ = try Database(opening: MemoryStorage(bytes: bytes))
            } catch {
                met[error.code, default: 0] += 1
                log.append("\(error.code.rawValue): \(error)")
            }
        }
        #expect(met == [.invalidDatabase: 1, .endOfStream: 2])
        #expect(log.first == "invalidDatabase: the data is not a valid xitdb database")
        #expect(log.last == "endOfStream: the data ended before a complete value could be read")

        // The way back from a word, and the original's name for a code.
        #expect(XitDBError.Code(rawValue: "endOfStream") == .endOfStream)
        #expect(XitDBError.Code(rawValue: "no such case") == nil)
        #expect(XitDBError.Code.allCases.count == 46)
        #expect(XitDBError.Code.endOfStream.originalName == "EndOfStream")
        #expect(XitDBError.Code.staleCursor.originalName == nil)
        #expect(XitDBError.storageFailure(errno: 28).code == .storageFailure)
        #expect(XitDBError.endOfStream.kind == .file)
        #expect(XitDBError.Code.endOfStream.kind == .file)
    }

    @Test func twoCallerErrorsCompareByTypeAndByTheirOwnEquality() {
        struct Failed: Error {}
        struct Refused: Error, Equatable {
            let attempt: Int
        }
        #expect(XitDBError.callerError(Failed()) == XitDBError.callerError(Failed()))
        #expect(XitDBError.callerError(Failed()) != XitDBError.callerError(Refused(attempt: 1)))
        #expect(XitDBError.callerError(Refused(attempt: 1)) == XitDBError.callerError(Refused(attempt: 1)))
        #expect(XitDBError.callerError(Refused(attempt: 1)) != XitDBError.callerError(Refused(attempt: 2)))
        #expect(XitDBError.storageFailure(errno: 2) != XitDBError.storageFailure(errno: 3))
    }

    @Test func typedThrowsWhereThereIsNoClosure() throws {
        let database = try Database(creating: MemoryStorage(), hashSize: 32)

        // A method with no closure throws only `XitDBError`, so the error is typed.
        do {
            _ = try database.committedSize
            try database.freeze()
        } catch {
            let typed: XitDBError = error
            #expect(typed == .expectedTxStart)
        }

        // A method that runs your closure throws what the closure does as well.
        struct Mine: Error {}
        #expect(throws: Mine.self) {
            try database.withTransaction { _ in throw Mine() }
        }
    }

    @Test func aCallThatTakesAClosureWhereTheLibrarysErrorIsDeclared() throws {
        let database = try Database(creating: MemoryStorage(), hashing: SHA256.self)

        struct Refused: Error {}

        func record(_ visits: UInt64, in database: Database) throws(XitDBError) {
            try XitDBError.carrying {
                try database.withTransaction { root in
                    guard visits > 0 else { throw Refused() }
                    try HashMap(root).put(visits, forKey: "visits")
                }
            }
        }

        var refused = false
        do {
            try record(0, in: database)
        } catch .callerError(let carried) where carried is Refused {
            refused = true
        }
        #expect(refused)
        #expect(try database.rootCursor.slot.isEmpty)

        try record(3, in: database)
        #expect(try HashMap(database.rootCursor.readOnly).value(forKey: "visits", as: UInt64.self) == 3)

        // An error of the library's comes out as itself: here a map asked
        // for at a root that the transaction above left a map, read as a
        // list.
        func count(in database: Database) throws(XitDBError) -> UInt64 {
            try XitDBError.carrying {
                try database.withTransaction { root in try ArrayList(root).count }
            }
        }
        #expect(throws: XitDBError.unexpectedTag) { try count(in: database) }
    }

    /// The article's list of what `invalidHashSize` covers, and the errors
    /// it says come from the data.
    @Test func theUsesOfInvalidHashSize() throws {
        // Creating over an unfinished creation of another size.
        let full = MemoryStorage()
        _ = try Database(creating: full, hashing: Insecure.SHA1.self)
        // Its header, and a committed size of zero: what a process that died
        // while creating it leaves.
        let unfinished = MemoryStorage(bytes: Array(full.bytes[..<24]) + [UInt8](repeating: 0, count: 8))
        #expect(throws: XitDBError.invalidHashSize) { try Database(creating: unfinished, hashing: SHA256.self) }
        #expect(throws: XitDBError.invalidHashSize) { try Database(creating: unfinished, hashSize: 32) }
        _ = try Database(creating: unfinished, hashSize: 20)

        // A hasher whose digest is not its size, once there is a map.
        enum Short: KeyHashing {
            static var size: Int { 20 }
            static func hash(_ bytes: Span<UInt8>, into output: inout OutputSpan<UInt8>) {
                for byte in [1, 2, 3] as [UInt8] { output.append(byte) }
            }
        }
        let database = try Database(creating: MemoryStorage(), hashing: Short.self)
        let short = try HashMap<ReadWrite>(database.rootCursor)
        #expect(throws: XitDBError.invalidHashSize) { try short.put("x", forKey: "x") }

        // A hash of another length on a read-only view of an empty slot has
        // no map to look in, and finds nothing.
        let empty = try Database(creating: MemoryStorage(), hashSize: 32)
        #expect(try HashMap<ReadOnly>(empty.rootCursor).cursor(forHash: [1, 2, 3]) == nil)

        // A value longer than the limit it is read with.
        let values = try Database(creating: MemoryStorage(), hashing: SHA256.self)
        let map = try HashMap<ReadWrite>(values.rootCursor)
        try map.put("hello, world", forKey: "greeting")
        #expect(throws: XitDBError.streamTooLong) { try map.cursor(forKey: "greeting")!.readBytes(maxCount: 4) }
    }

    /// Whether a transaction that may fail at the end of its commit wrote,
    /// as the page's section on the end of a commit settles it.
    private static func visit(_ database: Database) throws -> Bool {
        var written = false
        do {
            try database.withTransaction { root in
                try HashMap(root).put(UInt64(2), forKey: "visits")
            }
            written = true
        } catch XitDBError.commitNotSynced {
            // The commit stands, and is not to be made again. Its sync is owed:
            // the next commit makes it, or this, now or later.
            written = true
            try? database.sync()
        } catch XitDBError.commitInDoubt(let sizeIfItStands, _) {
            // Asked once the storage reads again: a torn root header throws here.
            written = try database.committedSize == sizeIfItStands
        }
        return written
    }

    /// A database in a storage that fails at the end of a commit as it is
    /// told, with 1 under "visits".
    private static func visited() throws -> (Database, FailingAtTheEnd) {
        let storage = FailingAtTheEnd()
        let database = try Database(creating: storage, hashing: SHA256.self)
        try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "visits") }
        return (database, storage)
    }

    private static func visits(in database: Database) throws -> UInt64? {
        try HashMap(database.rootCursor.readOnly).value(forKey: "visits", as: UInt64.self)
    }

    @Test func theEndOfACommit() throws {
        // Nothing fails: written.
        var (database, storage) = try Self.visited()
        #expect(try Self.visit(database))
        #expect(try Self.visits(in: database) == 2)

        // The sync after the root header fails: written, and read. The
        // sync the catch asks for fails too, and is still owed; once the
        // storage syncs again, asked of the database, it is made.
        (database, storage) = try Self.visited()
        storage.failure = .syncAfterTheRootHeader
        #expect(try Self.visit(database))
        #expect(database.hasUnsyncedCommit)
        storage.failure = .passing
        #expect(try Self.visits(in: database) == 2)
        try database.sync()
        #expect(!database.hasUnsyncedCommit)
        #expect(try Self.visits(in: database) == 2)

        // The root header's write fails before a byte of it: not written.
        // The database reads the root header back and throws the storage's
        // error as it came, which the page's code lets through, as any
        // error that says nothing was committed.
        (database, storage) = try Self.visited()
        let before = try database.committedSize
        storage.failure = .rootHeaderWrite(keeping: 0)
        #expect(throws: XitDBError.storageFailure(errno: 5)) { try Self.visit(database) }
        storage.failure = .passing
        #expect(try database.committedSize == before)
        #expect(try Self.visits(in: database) == 1)

        // It fails after all eight bytes: written, which the database says
        // itself, having read them back: the commit stands.
        (database, storage) = try Self.visited()
        storage.failure = .rootHeaderWrite(keeping: 8)
        #expect(try Self.visit(database))
        storage.failure = .passing
        #expect(try Self.visits(in: database) == 2)

        // It fails after seven, which name neither commit: the committed
        // size throws, and a recovery brings the file to one of the two.
        (database, storage) = try Self.visited()
        storage.failure = .rootHeaderWrite(keeping: 7)
        #expect(throws: XitDBError.self) { try Self.visit(database) }
        storage.failure = .passing
        let recovered = try Database.recover(storage, hashing: SHA256.self)
        #expect(try [UInt64(1), 2].contains(Self.visits(in: recovered)))
    }
}

/// A storage in memory that fails at the end of a commit when it is told
/// to: in the write of the root header's committed size, eight bytes at
/// offset 24, after writing as many of them as it is to keep, or in the
/// sync after it.
private final class FailingAtTheEnd: WritableStorage {
    enum Failure {
        case passing
        case rootHeaderWrite(keeping: Int)
        case syncAfterTheRootHeader
    }

    private let inner = MemoryStorage()
    var failure = Failure.passing

    func read(into buffer: inout MutableSpan<UInt8>, range: Range<Int>, at offset: UInt64) throws(XitDBError) -> Int {
        try inner.read(into: &buffer, range: range, at: offset)
    }

    var length: UInt64 {
        get throws(XitDBError) { try inner.length }
    }

    func write(_ bytes: Span<UInt8>, at offset: UInt64) throws(XitDBError) {
        if case .rootHeaderWrite(let keeping) = failure, offset == 24, bytes.count == 8 {
            if keeping > 0 { try inner.write(bytes.extracting(0..<keeping), at: offset) }
            throw .storageFailure(errno: 5)
        }
        try inner.write(bytes, at: offset)
    }

    func truncate(to length: UInt64) throws(XitDBError) {
        try inner.truncate(to: length)
    }

    func flush() throws(XitDBError) {}

    func sync(_ point: SyncPoint) throws(XitDBError) {
        if case .syncAfterTheRootHeader = failure, case .afterRootHeader = point {
            throw .storageFailure(errno: 5)
        }
    }
}
