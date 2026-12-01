import Testing

@testable import XitDB

/// The proof that a snapshot reads exactly what a read-only database opened
/// at its committed size reads, whatever the writer does afterwards, run
/// over the conformance fixtures (D25, the design paper's section 5).
///
/// The fixture's replay takes a snapshot of every open database after every
/// top-level op, with a copy of the storage's bytes at that moment, and at
/// the end holds each snapshot to its copy: its read half gives the copy's
/// first bytes, the root header excepted on the file kinds, where the file's
/// own is read and later commits rewrite it; a structural walk from its root
/// equals the walk of a database opened on the copy; and, for a database
/// that never synced from zero, the copy's first bytes are the expected
/// file's, since committed bytes never change.
///
/// Three kinds of op change a file in ways the guarantee does not cover, and
/// the snapshots of that database are checked before them and dropped on
/// the file kinds: a raw write, load or cut while the database is closed, a
/// recovery, and a reopening, which is a second storage object on the same
/// path and may create the file again where its creation did not finish. A
/// sync from zero is covered on every kind, and on every kind the snapshots
/// read on: in memory they keep the bytes, and on a file the copy goes into
/// a new file, so that the snapshots taken before it go on reading the old
/// one, through file calls or through its memory map, whether the copy went
/// through or failed.
final class SnapshotProof {
    struct Kept {
        let database: String
        let step: Int
        let snapshot: Snapshot
        let copy: [UInt8]
        /// Whether a sync from zero of the database came after it.
        var zeroSynced = false
        /// Whether a raw write or a recovery of the database came after it,
        /// so that the expected file says nothing about its copy.
        var fileChangedOutsideTheEngine = false
    }

    /// How often the walks of a fixture's snapshots say that a header and
    /// its tree disagree, in the two ways the walk has of saying it.
    struct Disagreements: Equatable, CustomStringConvertible {
        /// Positions of a linked array list that its tree does not have.
        var positionsLacking = 0
        /// Collections whose count is not the number of elements given.
        var countsApart = 0
        /// Reads that were refused and described: a sorted map's or set's
        /// walk ended with `invalidBTreeNode`, and a hashed entry whose
        /// slots have a tag no version knows.
        var readsRefused = 0
        /// Linked array lists too long to walk, described by a sample of
        /// their positions.
        var listsSampled = 0

        var description: String {
            "\(positionsLacking) positions a tree does not have, \(countsApart) counts apart from the elements given, \(readsRefused) reads refused and \(listsSampled) lists sampled"
        }
    }

    /// The fixtures whose walks may say that a header and its tree
    /// disagree, that a read was refused, or that a list was sampled, and
    /// how often theirs do, over the snapshots of one replay: the files
    /// the freeze hazard leaves, which hold a copy whose header counts
    /// other elements than its tree has, the files that hold damage made
    /// by hand, and the one with a list too long to walk. Every other
    /// fixture's walks must say it nowhere. Without this list a fault that
    /// made a database and its snapshot lack the same position, miscount
    /// alike or be refused alike would walk to equal strings and pass as a
    /// proof.
    ///
    /// The three `-writes` fixtures (the conformance commit 0aa572e) write
    /// through three of those clones, a write to a step, and every step's
    /// snapshot holds the clone still: their figures are the clone's own
    /// (2, 1 and 10 positions) times the snapshots that hold it (35, 18
    /// and 26).
    ///
    /// Three more hold trees and entries made by hand to be refused, since
    /// the original followed to `88c63db`: raw writes point values of the
    /// root map at them while the file is closed, and they are there to the
    /// file's end. Each replay keeps two snapshots that hold them, the one
    /// taken when the file is open again and the one after the script's one
    /// commit since, so each figure is a walk's own, twice. A linked list
    /// of 65 nodes, one whose node is its own child and one whose branch has
    /// no children each lack both the positions their headers count (6).
    /// The sorted sets made the same way give no element of the two each
    /// counts (3), and the walk of the first two is refused (2); on these
    /// the proof asks the walk to describe a refused read and go on, which
    /// it does for no other fixture. So it does on the hashed entries, two
    /// of which have a tag no version knows, one in its key slot and one in
    /// its value slot (2).
    ///
    /// And one holds nothing wrong and a list no walk comes to the end of:
    /// `linked-concat-overflow` joins a list of one element with itself 63
    /// times, a commit each, to 2^63 elements, and then with each of its
    /// earlier states, a commit each, to 2^64 − 1. The nodes are shared, so
    /// the file is a few kilobytes. On this fixture alone the proof asks
    /// the walk to describe a linked list of more than 4,096 elements by a
    /// sample of its positions and its count. The root is that list: 51 of
    /// the doublings leave it longer than that, from 2^13 on, and so do all
    /// 63 of the joins after them, and each of those commits is a snapshot
    /// (114). The snapshots before, and the one after the slice that ends
    /// the script with two elements, are walked whole.
    static let disagreements: [String: Disagreements] = [
        "linked-counts-above-leaves": Disagreements(positionsLacking: 2),
        "linked-counts-above-leaves-writes": Disagreements(positionsLacking: 70),
        "linked-counts-below-leaves": Disagreements(positionsLacking: 1),
        "linked-counts-below-leaves-writes--port": Disagreements(positionsLacking: 18),
        "linked-header-above-tree": Disagreements(positionsLacking: 10),
        "linked-header-above-tree-writes--port": Disagreements(positionsLacking: 260),
        "sorted-counts-above-leaves": Disagreements(countsApart: 2),
        "sorted-header-above-tree": Disagreements(countsApart: 2),
        "hash-map-pair-invalid-tag": Disagreements(readsRefused: 4),
        "linked-concat-overflow": Disagreements(listsSampled: 114),
        "linked-deeper-than-64": Disagreements(positionsLacking: 12),
        "sorted-deeper-than-64": Disagreements(countsApart: 6, readsRefused: 4),
    ]

    let kind: StorageKind
    /// The fixture whose replay is proved, by its name.
    let fixture: String
    private(set) var kept: [Kept] = []
    /// How many snapshots were checked, so that a proof that checked none
    /// can be told from one that passed.
    private(set) var checked = 0
    /// What each snapshot's walk said of a header and its tree, by the
    /// database and the step it was taken at, so that one checked twice
    /// counts once.
    private var said: [String: Disagreements] = [:]

    init(kind: StorageKind, fixture: String) {
        self.kind = kind
        self.fixture = fixture
    }

    private var isFile: Bool { kind != .memory }

    /// Before a top-level op runs: the ops that change a file outside the
    /// engine's guarantee have the current database's snapshots checked and,
    /// on the file kinds, dropped.
    func before(op name: String, on database: String) throws {
        switch name {
        case "raw_write", "raw_append", "raw_load", "raw_truncate", "recover", "reopen":
            for index in kept.indices where kept[index].database == database {
                if name != "reopen" { kept[index].fileChangedOutsideTheEngine = true }
            }
            if isFile {
                let dropped = kept.filter { $0.database == database }
                kept.removeAll { $0.database == database }
                for one in dropped {
                    try check(one, expected: nil)
                }
            }
        default:
            break
        }
    }

    /// After a sync from zero of a database: its snapshots read on, on every
    /// kind, and what they read is no longer a prefix of the expected file.
    func zeroSynced(_ database: String) {
        for index in kept.indices where kept[index].database == database {
            kept[index].zeroSynced = true
        }
    }

    /// After a top-level op: a snapshot of every open database that is in a
    /// state to give one, which must have the committed size the sidecar
    /// has, with a copy of the storage.
    func after(step: Int, _ runner: ScriptRunner) throws {
        for name in runner.databaseNames {
            guard let database = runner.openDatabase(named: name), let size = try runner.committedSize(of: name) else {
                continue
            }
            let snapshot = try database.snapshot()
            guard snapshot.committedSize == size else {
                throw ScriptFailure(
                    "after op \(step) the snapshot of \(name) has committed size \(snapshot.committedSize), and the database says \(size)"
                )
            }
            // An op that committed nothing gives the snapshot the last op
            // gave, the same commit and root: checking it again proves
            // nothing more, and the proof's cost is in the checks.
            if let last = kept.last(where: { $0.database == name }), last.snapshot.committedSize == size,
                last.snapshot.root == snapshot.root, !last.zeroSynced, !last.fileChangedOutsideTheEngine
            {
                continue
            }
            kept.append(Kept(database: name, step: step, snapshot: snapshot, copy: try runner.contents(of: name)))
        }
    }

    /// At the end: every snapshot still kept against its copy, and against
    /// the expected file of its database where that says anything.
    func finish(expectedFiles: [String: [UInt8]]) throws {
        for one in kept {
            try check(one, expected: expectedFiles[one.database])
        }
        kept.removeAll()

        // The walks said that a header and its tree disagree exactly as
        // often as this fixture is known to, which for all but the freeze
        // hazard's files is never.
        var total = Disagreements()
        for one in said.values {
            total.positionsLacking += one.positionsLacking
            total.countsApart += one.countsApart
            total.readsRefused += one.readsRefused
            total.listsSampled += one.listsSampled
        }
        let expected = Self.disagreements[fixture] ?? Disagreements()
        guard total == expected else {
            throw ScriptFailure(
                "the walks of \(fixture)'s snapshots hold \(total), and \(expected) are expected of it")
        }
    }

    private func check(_ one: Kept, expected: [UInt8]?) throws {
        checked += 1
        let size = Int(one.snapshot.committedSize)
        guard one.copy.count >= size else {
            throw ScriptFailure(
                "step \(one.step): the copy of \(one.database) is shorter than the snapshot's committed size")
        }

        // The read half gives the copy's first bytes, the root header
        // excepted on the file kinds.
        let read = try readBytes(one.snapshot.storage, at: 0, count: size)
        var expectedBytes = Array(one.copy[..<size])
        if isFile { mask(&expectedBytes) }
        var readMasked = read
        if isFile { mask(&readMasked) }
        if let difference = firstDifference(readMasked, expectedBytes) {
            throw ScriptFailure(
                "step \(one.step): the snapshot of \(one.database) reads other bytes than its copy: \(difference)")
        }
        guard try readBytes(one.snapshot.storage, at: UInt64(size), count: 1).isEmpty else {
            throw ScriptFailure("step \(one.step): the snapshot of \(one.database) reads past its committed size")
        }

        // The walk from the snapshot's root equals the walk of a database
        // opened on the copy.
        // A read that is refused ends the walk, and the proof with it, but
        // on the fixtures named for holding such reads by design, where it
        // is described in place on both sides and counted.
        let describing = (Self.disagreements[fixture]?.readsRefused ?? 0) > 0
        // A linked list longer than a bound is described by a sample on
        // the one fixture named for making lists no walk comes to the end
        // of, on both sides alike, and counted.
        let bound = (Self.disagreements[fixture]?.listsSampled ?? 0) > 0 ? StructureWalk.longestListWalkedWhole : nil
        let fromSnapshot: String
        let fromCopy: String
        do {
            fromSnapshot = try StructureWalk.describe(
                one.snapshot.rootCursor, describingRefusedReads: describing, samplingLinkedListsLongerThan: bound)
        } catch {
            throw ScriptFailure("step \(one.step): walking the snapshot of \(one.database) failed: \(error)")
        }
        do {
            let onCopy = try Database(opening: MemoryStorage(bytes: one.copy))
            fromCopy = try StructureWalk.describe(
                onCopy.rootCursor.readOnly, describingRefusedReads: describing, samplingLinkedListsLongerThan: bound)
        } catch {
            throw ScriptFailure("step \(one.step): walking the copy of \(one.database) failed: \(error)")
        }
        guard fromSnapshot == fromCopy else {
            throw ScriptFailure("step \(one.step): the snapshot of \(one.database) walks differently from its copy")
        }
        said["\(one.database) at \(one.step)"] = Disagreements(
            positionsLacking: fromSnapshot.ranges(of: StructureWalk.noPosition).count,
            countsApart: fromSnapshot.ranges(of: StructureWalk.countedAndGiven).count,
            readsRefused: fromSnapshot.ranges(of: StructureWalk.refusedRead).count,
            listsSampled: fromSnapshot.ranges(of: StructureWalk.sampledList).count)

        // Committed bytes never change, so the copy's first bytes are the
        // final file's, unless something outside the engine changed the file
        // or a sync from zero replaced the database.
        if let expected, !one.zeroSynced, !one.fileChangedOutsideTheEngine {
            guard expected.count >= size else {
                throw ScriptFailure("step \(one.step): the expected file of \(one.database) is shorter than a snapshot")
            }
            var copyPrefix = Array(one.copy[..<size])
            var expectedPrefix = Array(expected[..<size])
            mask(&copyPrefix)
            mask(&expectedPrefix)
            if let difference = firstDifference(copyPrefix, expectedPrefix) {
                throw ScriptFailure(
                    "step \(one.step): the committed bytes of \(one.database) differ from the expected file's: \(difference)"
                )
            }
        }
    }

    /// Zeroes the root header's committed size, which every commit
    /// rewrites, where the file's own format version keeps it.
    private func mask(_ bytes: inout [UInt8]) {
        guard let header = try? DatabaseHeader(decoding: bytes.span) else { return }
        let start = Int(header.fileSizePosition)
        let end = min(Int(header.dataStart), bytes.count)
        guard start < end else { return }
        for index in start..<end {
            bytes[index] = 0
        }
    }
}

/// The snapshot proof over every passing fixture on every storage kind:
/// the fixtures' replay with `proving`. In a debug build the proof costs
/// many times the replay, so the gate runs this suite in release only and
/// the debug run skips it.
@Suite struct SnapshotProofTests {
    /// Every passing script on every storage kind it runs on, as the
    /// conformance suite selects them.
    static let runnable: [(ConformanceFixture, StorageKind)] = ConformanceFixture.all
        .filter(\.mustPass)
        .flatMap { fixture in
            StorageKind.allCases
                .filter { fixture.runs(on: $0) }
                .map { (fixture, $0) }
        }

    /// The fixtures named for a header and a tree that disagree are
    /// fixtures the proof runs on, so that a name that is no longer one
    /// does not stay in the list unnoticed.
    @Test func theFixturesNamedForADisagreementAreProved() {
        let proved = Set(Self.runnable.map(\.0.name))
        for name in SnapshotProof.disagreements.keys.sorted() {
            #expect(proved.contains(name), "\(name)")
        }
    }

    @Test(arguments: runnable)
    func proof(fixture: ConformanceFixture, kind: StorageKind) throws {
        // The replay nests callbacks up to 64 deep, as the conformance
        // suite notes; the walk itself keeps its own stack.
        try onLargeStack { try fixture.run(on: kind, proving: true) }
    }
}

/// The proof on the four fixtures where it asks more of its walk: the three
/// that hold damage made by hand, where a refused read is described, and
/// the one with a list of 2^63 elements, which is sampled. Run with the
/// debug tests too, since these replays cost a second or two, so that
/// their figures and the walk's words are held wherever the tests run and
/// not in the release run alone; and so that a walk without an end, which
/// the last of them was until its list was sampled, is met here and not
/// first at the gate's release tests.
@Suite struct ProofOfNamedFixturesTests {
    static let fixtures = [
        "hash-map-pair-invalid-tag", "linked-concat-overflow", "linked-deeper-than-64", "sorted-deeper-than-64",
    ]

    @Test(arguments: fixtures, StorageKind.allCases)
    func proof(name: String, kind: StorageKind) throws {
        let fixture = try #require(ConformanceFixture.all.first { $0.name == name })
        try #require(fixture.mustPass && fixture.runs(on: kind))
        try #require(SnapshotProof.disagreements[name] != nil)
        try onLargeStack { try fixture.run(on: kind, proving: true) }
    }
}
