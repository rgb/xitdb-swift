import Foundation
import Testing
import XitDB
import XitDBHashing

/// The four types a file storage is opened with, as a program's
/// configuration names them (brief 38, point 3; the first client's review
/// of 0.6.0, section 2, item 4): ``FileAccess``, ``Durability``,
/// ``FileLock`` and ``FileReading`` each have their cases' names as raw
/// values, and `allCases`.
///
/// The eleven words are promised, so they are held here by value, each
/// written out and none taken from the type it is compared with: a case
/// that is renamed has to keep its word, and this is where a changed word
/// fails. What is held beside them: each word gives its case and no other
/// word gives one; `allCases` has every case once, in the order declared;
/// no lock has no word; a storage opened with choices read from text is
/// the storage those choices name; and, since 0.7.0, each of the four is
/// `Codable`, coded as its word and from it, a word that names no case
/// refused by the decoder.
@Suite struct ConfigurationWordsTests {
    /// The words of each type, in the order its cases are declared.
    @Test func theElevenWordsAreTheirCasesNames() {
        #expect(FileAccess.allCases.map(\.rawValue) == ["readWrite", "create", "truncate"])
        #expect(Durability.allCases.map(\.rawValue) == ["none", "ordered", "full"])
        #expect(FileLock.allCases.map(\.rawValue) == ["shared", "exclusive"])
        #expect(FileReading.allCases.map(\.rawValue) == ["fileCalls", "memoryMap", "memoryMapReadAhead"])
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
        try codedAsItsWords(FileLock.self, ["shared", "exclusive"])
        try codedAsItsWords(FileReading.self, ["fileCalls", "memoryMap", "memoryMapReadAhead"])
    }

    /// A settings type that holds the four is `Codable` with nothing
    /// written: its JSON has the words, it comes back equal, a lock left
    /// out or null is no lock, and a word that names no case fails the
    /// whole decoding.
    @Test func aSettingsTypeThatHoldsTheFourIsCodableWithNothingWritten() throws {
        struct Settings: Codable, Equatable {
            var access: FileAccess
            var durability: Durability
            var lock: FileLock?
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

        let unlocked = Settings(access: .readWrite, durability: Durability.none, lock: nil, reading: .fileCalls)
        #expect(
            String(decoding: try encoder.encode(unlocked), as: UTF8.self)
                == #"{"access":"readWrite","durability":"none","reading":"fileCalls"}"#)
        for text in [
            #"{"access":"readWrite","durability":"none","reading":"fileCalls"}"#,
            #"{"access":"readWrite","durability":"none","lock":null,"reading":"fileCalls"}"#,
        ] {
            #expect(try JSONDecoder().decode(Settings.self, from: Data(text.utf8)) == unlocked)
        }
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(
                Settings.self,
                from: Data(#"{"access":"readWrite","durability":"none","lock":"none","reading":"fileCalls"}"#.utf8))
        }
    }

    /// Each case by its own line: the word it gives, and the case its word
    /// gives. A case of ``Durability`` is written with its type, since
    /// `.none` beside an optional is the optional's own.
    @Test func eachCaseGivesItsWordAndEachWordItsCase() {
        #expect(FileAccess.readWrite.rawValue == "readWrite")
        #expect(FileAccess.create.rawValue == "create")
        #expect(FileAccess.truncate.rawValue == "truncate")
        #expect(FileAccess(rawValue: "readWrite") == .readWrite)
        #expect(FileAccess(rawValue: "create") == .create)
        #expect(FileAccess(rawValue: "truncate") == .truncate)

        #expect(Durability.none.rawValue == "none")
        #expect(Durability.ordered.rawValue == "ordered")
        #expect(Durability.full.rawValue == "full")
        #expect(Durability(rawValue: "none") == Durability.none)
        #expect(Durability(rawValue: "ordered") == Durability.ordered)
        #expect(Durability(rawValue: "full") == Durability.full)

        #expect(FileLock.shared.rawValue == "shared")
        #expect(FileLock.exclusive.rawValue == "exclusive")
        #expect(FileLock(rawValue: "shared") == .shared)
        #expect(FileLock(rawValue: "exclusive") == .exclusive)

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
        #expect(Durability.allCases == [Durability.none, .ordered, .full])
        #expect(FileLock.allCases == [.shared, .exclusive])
        #expect(FileReading.allCases == [.fileCalls, .memoryMap, .memoryMapReadAhead])
        #expect(Set(FileAccess.allCases).count == 3)
        #expect(Set(Durability.allCases).count == 3)
        #expect(Set(FileLock.allCases).count == 2)
        #expect(Set(FileReading.allCases).count == 3)
    }

    /// A word is matched as it is written: one that names no case gives
    /// none, another's capitals, a space or another type's word among them.
    @Test(arguments: [
        "", " ", "nil", "0", "default", "ReadWrite", "readwrite", "read_write", "read-write", " create", "create ",
        "Full", "FULL", "ordered\n", "fsync", "Shared", "exclusive lock", "FileCalls", "filecalls", "file_calls",
        "memorymap", "memoryMapReadahead", "memory-map", "map", "mmap", "readAhead",
    ])
    func aWordThatNamesNoCaseGivesNone(word: String) {
        #expect(FileAccess(rawValue: word) == nil)
        #expect(Durability(rawValue: word) == nil)
        #expect(FileLock(rawValue: word) == nil)
        #expect(FileReading(rawValue: word) == nil)
    }

    /// A word is one type's: no type takes another's.
    @Test func aWordIsOneTypesAlone() {
        let words: [String] =
            FileAccess.allCases.map(\.rawValue) + Durability.allCases.map(\.rawValue)
            + FileLock.allCases.map(\.rawValue) + FileReading.allCases.map(\.rawValue)
        #expect(words.count == 11)
        #expect(Set(words).count == 11)
        for word in words {
            let takers = [
                FileAccess(rawValue: word) != nil, Durability(rawValue: word) != nil, FileLock(rawValue: word) != nil,
                FileReading(rawValue: word) != nil,
            ]
            #expect(takers.filter { $0 }.count == 1, "\(word.debugDescription)")
        }
    }

    /// No lock is not a case and has no word: "none" is ``Durability``'s
    /// word and names no lock, and a program that reads its lock from text
    /// looks for its own word for "no lock" first.
    @Test func noLockHasNoWord() {
        #expect(FileLock(rawValue: "none") == nil)
        #expect(Durability(rawValue: "none") == Durability.none)
        #expect(!FileLock.allCases.map(\.rawValue).contains("none"))

        /// A lock read from text, as a program writes it: its own word for
        /// no lock, then the library's words, and a refusal of any other.
        func lock(named word: String) -> FileLock?? {
            if word == "none" { return .some(nil) }
            guard let lock = FileLock(rawValue: word) else { return nil }
            return lock
        }
        #expect(lock(named: "none") == .some(nil))
        #expect(lock(named: "shared") == .some(.shared))
        #expect(lock(named: "exclusive") == .some(.exclusive))
        #expect(lock(named: "exclusiv") == nil)
    }

    /// A storage opened with its four choices read from text is the
    /// storage they name: the file is made, a commit at the level named
    /// stands, the lock keeps a second asker out, and the file is read in
    /// the way named. Each way of reading in turn, the lock following it.
    @Test(arguments: ["fileCalls", "memoryMap", "memoryMapReadAhead"])
    func aStorageOpenedWithChoicesReadFromText(readingWord: String) throws {
        let directory = try TemporaryDirectory()
        let path = directory.path()
        let configuration = ["access": "create", "durability": "ordered"]

        let accessWord = try #require(configuration["access"])
        let durabilityWord = try #require(configuration["durability"])
        let access = try #require(FileAccess(rawValue: accessWord))
        let durability = try #require(Durability(rawValue: durabilityWord))
        let reading = try #require(FileReading(rawValue: readingWord))
        let lock: FileLock? = reading.isThroughAMap ? .exclusive : nil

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
            try FileStorage(path: path, access: .readWrite, durability: .none, lock: .exclusive).requestedReading
        }
        switch lock {
        case .some: #expect(second == .failure(.storageFailure(errno: EWOULDBLOCK)))
        case .none: #expect(second == .success(.fileCalls))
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
            _ = try FileStorage(path: path, access: readWrite, durability: .none)
        }
        #expect(!FileManager.default.fileExists(atPath: path))
        do {
            let database = try Database(
                creating: FileStorage(path: path, access: create, durability: .none), hashing: SHA256.self)
            try database.withTransaction { root in try HashMap(root).put(UInt64(1), forKey: "one") }
        }
        let written = try directory.contents().count
        #expect(written > 0)
        #expect(try FileStorage(path: path, access: readWrite, durability: .none).length == UInt64(written))
        #expect(try FileStorage(path: path, access: create, durability: .none).length == UInt64(written))
        #expect(try FileStorage(path: path, access: truncate, durability: .none).length == 0)
        #expect(try directory.contents().isEmpty)
    }
}
