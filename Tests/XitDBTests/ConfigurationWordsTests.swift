import Foundation
import Testing
import XitDB
import XitDBHashing

/// The four types a file storage is opened with, as a program's
/// configuration names them (brief 38, point 3; the first client's review
/// of 0.6.0, section 2, item 4; brief 40, points 1 and 2): ``FileAccess``,
/// ``Durability``, ``FileLock`` and ``FileReading`` each have a word for
/// each case as its raw value, and `allCases`.
///
/// The twelve words are promised, so they are held here by value, each
/// written out and none taken from the type it is compared with: a case
/// that is renamed has to keep its word, and this is where a changed word
/// fails. What is held beside them: each word gives its case and no other
/// word gives one; `allCases` has every case once, in the order declared;
/// no lock and no sync are cases with the word `none`, and no case is
/// named `none`, which beside an optional is the optional's own; a storage
/// opened with choices read from text is the storage those choices name;
/// and each of the four is `Codable`, coded as its word and from it, a
/// word that names no case refused by the decoder.
@Suite struct ConfigurationWordsTests {
    /// The words of each type, in the order its cases are declared.
    @Test func theTwelveWordsOfTheFourTypes() {
        #expect(FileAccess.allCases.map(\.rawValue) == ["readWrite", "create", "truncate"])
        #expect(Durability.allCases.map(\.rawValue) == ["none", "ordered", "full"])
        #expect(FileLock.allCases.map(\.rawValue) == ["none", "shared", "exclusive"])
        #expect(FileReading.allCases.map(\.rawValue) == ["fileCalls", "memoryMap", "memoryMapReadAhead"])
    }

    /// A word is its case's name, but for the two whose word is `none`:
    /// no case of the four is named `none`.
    @Test func aWordIsItsCasesNameButForNone() {
        func names<Choice: CaseIterable>(_ type: Choice.Type) -> [String] { Choice.allCases.map { "\($0)" } }
        #expect(names(FileAccess.self) == ["readWrite", "create", "truncate"])
        #expect(names(Durability.self) == ["unsynced", "ordered", "full"])
        #expect(names(FileLock.self) == ["unlocked", "shared", "exclusive"])
        #expect(names(FileReading.self) == ["fileCalls", "memoryMap", "memoryMapReadAhead"])
        let all = names(FileAccess.self) + names(Durability.self) + names(FileLock.self) + names(FileReading.self)
        #expect(!all.contains("none"))
    }

    // MARK: Codable, as the word

    /// What a type's cases are coded as and from, through Foundation's
    /// JSON coders: each case as its word and from it, and a word that
    /// names no case refused by the decoder with its own error. The coders
    /// are Foundation's because that is what a program's settings go
    /// through and the tests may import it; the conformance itself is the
    /// standard library's, and the library imports nothing for it.
    private func codedAsItsWords<Choice>(_ type: Choice.Type, _ words: [String]) throws
    where Choice: Codable & CaseIterable & Equatable & RawRepresentable, Choice.RawValue == String {
        let cases = Array(Choice.allCases)
        try #require(cases.count == words.count)
        for (choice, word) in zip(cases, words) {
            let coded = try JSONEncoder().encode([choice])
            #expect(String(decoding: coded, as: UTF8.self) == "[\"\(word)\"]", "\(type)")
            #expect(try JSONDecoder().decode([Choice].self, from: Data("[\"\(word)\"]".utf8)) == [choice], "\(type)")
        }
        // A word that names no case, a case's word in other capitals, and
        // what is no word at all: each is refused, by the decoder's error.
        for text in ["[\"no-such-word\"]", "[\"\(words[0].uppercased())\"]", "[\"\"]", "[0]", "[null]"] {
            #expect(throws: DecodingError.self, "\(type): \(text)") {
                _ = try JSONDecoder().decode([Choice].self, from: Data(text.utf8))
            }
        }
    }

    /// Each of the four is `Codable`, coded as its raw value, the word.
    /// The words are written out here once more and not taken from the
    /// types.
    @Test func eachCaseIsCodedAsItsWordAndFromIt() throws {
        try codedAsItsWords(FileAccess.self, ["readWrite", "create", "truncate"])
        try codedAsItsWords(Durability.self, ["none", "ordered", "full"])
        try codedAsItsWords(FileLock.self, ["none", "shared", "exclusive"])
        try codedAsItsWords(FileReading.self, ["fileCalls", "memoryMap", "memoryMapReadAhead"])
    }

    /// A settings type that holds the four is `Codable` with nothing
    /// written: its JSON has the words, it comes back equal, no lock is
    /// the word `none` as no sync is, and a word that names no case fails
    /// the whole decoding, a misspelt lock among them (the first client's
    /// findings 1 and 3 of 0.7.0).
    @Test func aSettingsTypeThatHoldsTheFourIsCodableWithNothingWritten() throws {
        struct Settings: Codable, Equatable {
            var access: FileAccess
            var durability: Durability
            var lock: FileLock
            var reading: FileReading
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let settings = Settings(access: .create, durability: .ordered, lock: .exclusive, reading: .memoryMapReadAhead)
        let coded = try encoder.encode(settings)
        #expect(
            String(decoding: coded, as: UTF8.self)
                == #"{"access":"create","durability":"ordered","lock":"exclusive","reading":"memoryMapReadAhead"}"#)
        #expect(try JSONDecoder().decode(Settings.self, from: coded) == settings)

        let unlocked = Settings(access: .readWrite, durability: .unsynced, lock: .unlocked, reading: .fileCalls)
        let itsText = #"{"access":"readWrite","durability":"none","lock":"none","reading":"fileCalls"}"#
        #expect(String(decoding: try encoder.encode(unlocked), as: UTF8.self) == itsText)
        #expect(try JSONDecoder().decode(Settings.self, from: Data(itsText.utf8)) == unlocked)
        // A lock that is misspelt, left out or null is no settings at all:
        // it does not become "no lock".
        for text in [
            #"{"access":"readWrite","durability":"none","lock":"exclusiv","reading":"fileCalls"}"#,
            #"{"access":"readWrite","durability":"none","reading":"fileCalls"}"#,
            #"{"access":"readWrite","durability":"none","lock":null,"reading":"fileCalls"}"#,
        ] {
            #expect(throws: DecodingError.self, "\(text)") {
                _ = try JSONDecoder().decode(Settings.self, from: Data(text.utf8))
            }
        }

        // A settings type that keeps the lock as an optional compiles, and
        // has two ways to say no lock: left out or null, and the word.
        struct Kept: Codable, Equatable {
            var lock: FileLock?
        }
        #expect(try JSONDecoder().decode(Kept.self, from: Data("{}".utf8)) == Kept(lock: nil))
        #expect(try JSONDecoder().decode(Kept.self, from: Data(#"{"lock":null}"#.utf8)) == Kept(lock: nil))
        #expect(try JSONDecoder().decode(Kept.self, from: Data(#"{"lock":"none"}"#.utf8)) == Kept(lock: .unlocked))
        #expect(Kept(lock: nil) != Kept(lock: .unlocked))
    }

    /// Each case by its own line: the word it gives, and the case its word
    /// gives. The two names that are not words give no case.
    @Test func eachCaseGivesItsWordAndEachWordItsCase() {
        #expect(FileAccess.readWrite.rawValue == "readWrite")
        #expect(FileAccess.create.rawValue == "create")
        #expect(FileAccess.truncate.rawValue == "truncate")
        #expect(FileAccess(rawValue: "readWrite") == .readWrite)
        #expect(FileAccess(rawValue: "create") == .create)
        #expect(FileAccess(rawValue: "truncate") == .truncate)

        #expect(Durability.unsynced.rawValue == "none")
        #expect(Durability.ordered.rawValue == "ordered")
        #expect(Durability.full.rawValue == "full")
        #expect(Durability(rawValue: "none") == .unsynced)
        #expect(Durability(rawValue: "ordered") == .ordered)
        #expect(Durability(rawValue: "full") == .full)
        #expect(Durability(rawValue: "unsynced") == nil)

        #expect(FileLock.unlocked.rawValue == "none")
        #expect(FileLock.shared.rawValue == "shared")
        #expect(FileLock.exclusive.rawValue == "exclusive")
        #expect(FileLock(rawValue: "none") == .unlocked)
        #expect(FileLock(rawValue: "shared") == .shared)
        #expect(FileLock(rawValue: "exclusive") == .exclusive)
        #expect(FileLock(rawValue: "unlocked") == nil)

        #expect(FileReading.fileCalls.rawValue == "fileCalls")
        #expect(FileReading.memoryMap.rawValue == "memoryMap")
        #expect(FileReading.memoryMapReadAhead.rawValue == "memoryMapReadAhead")
        #expect(FileReading(rawValue: "fileCalls") == .fileCalls)
        #expect(FileReading(rawValue: "memoryMap") == .memoryMap)
        #expect(FileReading(rawValue: "memoryMapReadAhead") == .memoryMapReadAhead)
    }

    /// `allCases` is every case once, in the order declared.
    @Test func allCasesAreTheCasesInTheOrderDeclared() {
        #expect(FileAccess.allCases == [.readWrite, .create, .truncate])
        #expect(Durability.allCases == [.unsynced, .ordered, .full])
        #expect(FileLock.allCases == [.unlocked, .shared, .exclusive])
        #expect(FileReading.allCases == [.fileCalls, .memoryMap, .memoryMapReadAhead])
        #expect(Set(FileAccess.allCases).count == 3)
        #expect(Set(Durability.allCases).count == 3)
        #expect(Set(FileLock.allCases).count == 3)
        #expect(Set(FileReading.allCases).count == 3)
    }

    /// A word is matched as it is written: one that names no case gives
    /// none, another's capitals, a space or another type's word among them.
    @Test(arguments: [
        "", " ", "nil", "0", "default", "None", "NONE", "none ", "unlocked", "unsynced", "noLock", "noSync",
        "ReadWrite", "readwrite", "read_write", "read-write", " create", "create ",
        "Full", "FULL", "ordered\n", "fsync", "Shared", "exclusive lock", "FileCalls", "filecalls", "file_calls",
        "memorymap", "memoryMapReadahead", "memory-map", "map", "mmap", "readAhead",
    ])
    func aWordThatNamesNoCaseGivesNone(word: String) {
        #expect(FileAccess(rawValue: word) == nil)
        #expect(Durability(rawValue: word) == nil)
        #expect(FileLock(rawValue: word) == nil)
        #expect(FileReading(rawValue: word) == nil)
    }

    /// A word is one type's, but for `none`, which is the word of no sync
    /// and of no lock: no type takes another's otherwise.
    @Test func aWordIsOneTypesAloneButNone() {
        let words: [String] =
            FileAccess.allCases.map(\.rawValue) + Durability.allCases.map(\.rawValue)
            + FileLock.allCases.map(\.rawValue) + FileReading.allCases.map(\.rawValue)
        #expect(words.count == 12)
        #expect(Set(words).count == 11)
        for word in Set(words) {
            let takers = [
                FileAccess(rawValue: word) != nil, Durability(rawValue: word) != nil, FileLock(rawValue: word) != nil,
                FileReading(rawValue: word) != nil,
            ]
            #expect(takers.filter { $0 }.count == (word == "none" ? 2 : 1), "\(word.debugDescription)")
        }
    }

    /// No lock and no sync are cases, and their word is `none`. Beside an
    /// optional `.none` is the optional's own, which is why no case has
    /// the name: a word that names no case is `.none` and is neither.
    /// These lines compile with warnings as errors, as the tests are
    /// built: with a case named `none` the compiler warned at each.
    @Test func noLockAndNoSyncAreCasesWithTheWordNone() {
        #expect(FileLock(rawValue: "none") == .unlocked)
        #expect(Durability(rawValue: "none") == .unsynced)

        #expect(FileLock(rawValue: "exclusiv") == .none)
        #expect(FileLock(rawValue: "exclusiv") != .unlocked)
        #expect(Durability(rawValue: "ful") == .none)
        #expect(Durability(rawValue: "ful") != .unsynced)
        #expect(FileLock(rawValue: "none") != .none)
        #expect(Durability(rawValue: "none") != .none)

        /// A lock read from text, as a program writes it now: the
        /// library's three words, and a refusal of any other, which the
        /// compiler asks for, since `lock:` takes no optional.
        func lock(named word: String) -> Result<FileLock, UnknownWord> {
            guard let lock = FileLock(rawValue: word) else { return .failure(UnknownWord(word: word)) }
            return .success(lock)
        }
        #expect(lock(named: "none") == .success(.unlocked))
        #expect(lock(named: "shared") == .success(.shared))
        #expect(lock(named: "exclusive") == .success(.exclusive))
        #expect(lock(named: "exclusiv") == .failure(UnknownWord(word: "exclusiv")))
    }

    /// A word of a configuration that names no case.
    struct UnknownWord: Error, Equatable {
        var word: String
    }

    /// A storage opened with its four choices read from text is the
    /// storage they name: the file is made, a commit at the level named
    /// stands, the lock keeps a second asker out where one was named, and
    /// the file is read in the way named. Each way of reading in turn, its
    /// lock's word beside it.
    @Test(arguments: [("fileCalls", "none"), ("memoryMap", "exclusive"), ("memoryMapReadAhead", "exclusive")])
    func aStorageOpenedWithChoicesReadFromText(readingWord: String, lockWord: String) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let configuration = ["access": "create", "durability": "ordered", "lock": lockWord]

        let accessWord = try #require(configuration["access"])
        let durabilityWord = try #require(configuration["durability"])
        let access = try #require(FileAccess(rawValue: accessWord))
        let durability = try #require(Durability(rawValue: durabilityWord))
        let reading = try #require(FileReading(rawValue: readingWord))
        let lockWordRead = try #require(configuration["lock"])
        let lock = try #require(FileLock(rawValue: lockWordRead))
        // The word named the lock the way of reading asks for.
        #expect(lock == (reading.isThroughAMap ? .exclusive : .unlocked))

        let storage = try BufferedFileStorage(
            path: path, access: access, durability: durability, lock: lock, reading: reading)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(storage.requestedReading.rawValue == readingWord)
        #expect(storage.isMemoryMapped == (readingWord != "fileCalls"))
        let database = try Database(creating: storage, hashing: SHA256.self)
        try database.withTransaction { root in try HashMap(root).put(UInt64(7), forKey: "seven") }
        #expect(try HashMap(database.rootCursor.readOnly).value(forKey: "seven", as: UInt64.self) == 7)

        // The lock that followed the way of reading is held, where one was taken.
        let second = Result { () throws(XitDBError) in
            try FileStorage(path: path, access: .readWrite, durability: .unsynced, lock: .exclusive).requestedReading
        }
        switch lock {
        case .shared, .exclusive: #expect(second == .failure(.lockHeld))
        case .unlocked: #expect(second == .success(.fileCalls))
        }
    }

    /// Each access by its word does what its case does: the first of the
    /// three asks for a file that is there, the second makes one, the third
    /// empties one.
    @Test func eachAccessByItsWordDoesWhatItsCaseDoes() throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let readWrite = try #require(FileAccess(rawValue: "readWrite"))
        let create = try #require(FileAccess(rawValue: "create"))
        let truncate = try #require(FileAccess(rawValue: "truncate"))

        #expect(throws: XitDBError.storageFailure(errno: ENOENT)) {
            _ = try FileStorage(path: path, access: readWrite, durability: .unsynced)
        }
        #expect(!FileManager.default.fileExists(atPath: path))
        do {
            let database = try Database(
                creating: FileStorage(path: path, access: create, durability: .unsynced), hashing: SHA256.self)
            try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "one") }
        }
        let written = try directory.contents().count
        #expect(written > 0)
        #expect(try FileStorage(path: path, access: readWrite, durability: .unsynced).length == UInt64(written))
        #expect(try FileStorage(path: path, access: create, durability: .unsynced).length == UInt64(written))
        #expect(try FileStorage(path: path, access: truncate, durability: .unsynced).length == 0)
        #expect(try directory.contents().isEmpty)
    }
}
