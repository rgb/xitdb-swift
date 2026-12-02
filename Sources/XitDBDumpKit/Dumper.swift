// Reading a file into the dump's tree: every read that fails becomes a
// node that says so, and nothing traps.

package import XitDB

/// Reads a database into a ``Dump``.
package struct Dumper {
    package let options: DumpOptions

    /// Collections already dumped, by position, with where they were seen.
    private var seen: [UInt64: String] = [:]
    /// Key names by hash, from `--keys`.
    private var names: [[UInt8]: String] = [:]
    private var hashSize = 0
    private var depthLimit: Int
    /// Nodes left before the dump stops: a damaged file can describe more
    /// than any dump should print.
    private var budget: Int
    private var budgetSpent = false
    /// The budget the dump started with, for the note that says it was
    /// spent.
    private let nodeBudget: Int

    /// The most nodes one dump makes: a million, or ten times the
    /// per-collection limit when that is raised, so that a reader who asks
    /// for a large collection gets it.
    package static func nodeBudget(limit: Int) -> Int {
        max(1_000_000, limit.multipliedReportingOverflow(by: 10).partialValue)
    }

    /// - Parameter nodeBudget: The most nodes the dump makes, where a test
    ///   wants fewer than ``nodeBudget(limit:)`` gives.
    package init(options: DumpOptions, nodeBudget: Int? = nil) {
        self.options = options
        depthLimit = options.depth ?? DumpOptions.defaultDepth
        self.nodeBudget = nodeBudget ?? Self.nodeBudget(limit: options.limit)
        budget = self.nodeBudget
    }

    /// Dumps the file in a storage, read-only; a damaged file is dumped as
    /// far as its last good commit, which is said.
    package mutating func dump(_ storage: any WritableStorage) -> Dump {
        var dump = Dump()
        let fileSize: UInt64
        do {
            fileSize = try storage.length
        } catch {
            dump.notes.append("the storage's length could not be read: \(Self.word(for: error))")
            dump.exitCode = 2
            return dump
        }
        if options.verify {
            verify(storage, fileSize: fileSize, into: &dump)
        }
        var database: Database
        do {
            database = try Database(opening: storage)
        } catch .untrustedRootHeader(let lastVerified) {
            // Recovery cuts the file back to its last good commit and mends
            // the root header: done to a copy in memory, so that the file
            // stays as it is, and what opens is what recovery would open.
            dump.notes.append(
                "the root header cannot be trusted: the last commit that verifies ends at byte \(lastVerified) of \(fileSize); what follows is what recovery would open"
            )
            dump.exitCode = 1
            guard let copy = Self.copy(storage, upTo: fileSize) else {
                dump.notes.append("the file could not be read into memory")
                dump.exitCode = 2
                return dump
            }
            do {
                database = try Database.recover(copy)
            } catch {
                dump.notes.append("recovery does not open it either: \(Self.word(for: error))")
                dump.exitCode = 2
                return dump
            }
        } catch {
            // A header that reads, no first commit and no more bytes than
            // a new database has: a creation that did not finish. The
            // library creates over such a file, which holds nothing, so
            // the dump says what it is and shows the header it has.
            if let left = try? Database.unfinishedCreation(in: storage) {
                dump.header = header(of: left, fileSize: fileSize, committedSize: 0)
                dump.notes.append(
                    "the file is a creation that did not finish: a header that reads, no first commit, and no more bytes than a new database has; there is nothing to show, and creating a database in it starts it over"
                )
                dump.exitCode = 1
                return dump
            }
            dump.notes.append("not an xitdb file that opens: \(Self.word(for: error))")
            dump.exitCode = 2
            return dump
        }
        // A database without a first commit: a full copy that did not
        // finish, which opens so that a sync from 0 can replace it, and in
        // which nothing reads. What recovery would open is the last commit
        // of the source that arrived whole: shown from a copy in memory, as
        // for a root header that cannot be trusted.
        if (try? database.replicaState) == ReplicaState(committedSize: 0, checksum: 0) {
            dump.exitCode = 1
            let what = "the file has no first commit, as a full copy that did not finish leaves it"
            if let copy = Self.copy(storage, upTo: fileSize), let recovered = try? Database.recover(copy),
                let end = try? recovered.committedSize
            {
                dump.notes.append(
                    "\(what): the last commit that arrived whole ends at byte \(end) of \(fileSize); what follows is what recovery would open"
                )
                database = recovered
            } else {
                dump.notes.append("\(what), and no commit in it verifies: there is nothing to show")
                dump.header = header(of: database.header, fileSize: fileSize, committedSize: 0)
                return dump
            }
        }
        read(database, fileSize: fileSize, into: &dump)
        return dump
    }

    /// Dumps a database already open.
    package mutating func dump(_ database: Database) -> Dump {
        var dump = Dump()
        read(database, fileSize: (try? database.committedSize) ?? 0, into: &dump)
        return dump
    }

    private static func copy(_ storage: any ReadableStorage, upTo end: UInt64) -> MemoryStorage? {
        guard let count = Int(exactly: end) else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        var span = bytes.mutableSpan
        guard let read = try? storage.read(into: &span, range: 0..<count, at: 0), read == count else { return nil }
        return MemoryStorage(bytes: bytes)
    }

    /// The dump's first line from a database header: the format's
    /// version, the hash size, the hash ID as text when its bytes are
    /// printable, the file ID; the count of moments is filled in once the
    /// root has been read.
    private func header(of header: DatabaseHeader, fileSize: UInt64, committedSize: UInt64) -> Dump.Header {
        let hashID = header.hashID.rawValue
        let hashIDBytes = [
            UInt8(hashID >> 24), UInt8(hashID >> 16 & 0xFF), UInt8(hashID >> 8 & 0xFF), UInt8(hashID & 0xFF),
        ]
        let hashIDText =
            hashIDBytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) ? String(decoding: hashIDBytes, as: UTF8.self) : nil
        return Dump.Header(
            fileSize: fileSize, committedSize: committedSize, version: Int(header.version),
            hashSize: Int(header.hashSize), hashIDText: hashIDText, hashIDHex: Self.hex(hashIDBytes),
            fileID: Self.hex(bigEndian: header.fileID), momentCount: nil)
    }

    private mutating func read(_ database: Database, fileSize: UInt64, into dump: inout Dump) {
        hashSize = Int(database.header.hashSize)
        for name in options.keys {
            let hash = options.hash.hash(Array(name.utf8))
            if hash.count >= hashSize { names[Array(hash.prefix(hashSize))] = name }
        }
        let root = database.rootCursor.readOnly
        var header = header(
            of: database.header, fileSize: fileSize, committedSize: (try? database.committedSize) ?? fileSize)
        let history: ArrayList<ReadOnly>?
        do {
            let list = try ArrayList<ReadOnly>(root)
            header.momentCount = try list.count
            history = list
        } catch {
            history = nil
        }
        dump.header = header
        guard let history, let count = header.momentCount else {
            // The root is not a history: it is dumped as one moment, moment
            // 0, and what the options say of a moment holds for it. A path
            // starts below it; no other moment than it is there.
            dump.notes.append("the root is not a list of moments; it is dumped as it is")
            if let wanted = options.moment, wanted != 0, wanted != -1 {
                dump.notes.append("there is no moment \(wanted): the root is not a list of moments")
                dump.exitCode = max(dump.exitCode, 1)
                return
            }
            dump.moments = [Dump.Moment(index: 0, root: node(below: root, label: "root"))]
            noteASpentBudget(in: &dump)
            if dump.exitCode == 0, containsDamage(dump.moments[0].root) { dump.exitCode = 1 }
            return
        }
        var indexes: [Int] = []
        if options.allMoments {
            indexes = Array(0..<Int(min(count, UInt64(Int.max))))
        } else if count > 0 {
            let wanted = options.moment ?? -1
            let index = wanted < 0 ? Int(count) + wanted : wanted
            if index < 0 || UInt64(index) >= count {
                dump.notes.append("there is no moment \(wanted): the history has \(count)")
                dump.exitCode = max(dump.exitCode, 1)
            } else {
                indexes = [index]
            }
        }
        for index in indexes {
            var cursor: Cursor<ReadOnly>?
            do {
                cursor = try history.cursor(at: index)
            } catch {
                dump.moments.append(
                    Dump.Moment(
                        index: index, root: Node(.unreadable, text: "moment \(index): \(Self.word(for: error))")))
                continue
            }
            guard let cursor else {
                dump.moments.append(Dump.Moment(index: index, root: Node(.empty)))
                continue
            }
            dump.moments.append(Dump.Moment(index: index, root: node(below: cursor, label: "moment \(index)")))
        }
        noteASpentBudget(in: &dump)
        if dump.exitCode == 0, dump.moments.contains(where: { containsDamage($0.root) }) { dump.exitCode = 1 }
    }

    /// Says that the dump stopped for its budget of nodes, if it did:
    /// whatever the root is, a list of moments or not.
    private func noteASpentBudget(in dump: inout Dump) {
        guard budgetSpent else { return }
        dump.notes.append(
            "the dump stopped at \(nodeBudget) nodes, what came first; --limit raises it with the collections' cap"
        )
    }

    // MARK: Paths

    /// The node at the options' path below `cursor`, or, where a step is not
    /// there or does not fit what it is taken on, the node that says which.
    /// `label` is what the place below `cursor` is called in the paths of
    /// what is shared.
    private mutating func node(below cursor: Cursor<ReadOnly>, label: String) -> Node {
        var cursor = cursor
        var label = label
        for step in options.path {
            switch descend(cursor, by: step) {
            case .success(let next):
                cursor = next
                label += "/" + Self.describe(step)
            case .failure(let failure):
                return Node(.unreadable, text: "no such place: \(Self.describe(step)) (\(failure.description))")
            }
        }
        return node(cursor, path: label, depth: 0)
    }

    private enum StepFailure: Error, CustomStringConvertible {
        case missing
        case kind(String)
        case read(XitDBError)
        var description: String {
            switch self {
            case .missing: "nothing there"
            case .kind(let what): what
            case .read(let error): Dumper.word(for: error)
            }
        }
    }

    private func descend(_ cursor: Cursor<ReadOnly>, by step: DumpOptions.PathStep) -> Result<
        Cursor<ReadOnly>, StepFailure
    > {
        do {
            let tag = try cursor.slot.tag
            switch step {
            case .index(let index):
                let next: Cursor<ReadOnly>?
                switch tag {
                case .arrayList: next = try ArrayList<ReadOnly>(cursor).cursor(at: index)
                case .linkedArrayList: next = try LinkedArrayList<ReadOnly>(cursor).cursor(at: index)
                case .sortedMap:
                    // A sorted collection has positions too, in key order:
                    // the value at one in a map, as a name leads to the
                    // value, and nothing where the value was never written.
                    let value = try SortedMap<ReadOnly>(cursor).entry(at: index)?.value
                    next = try value.flatMap { value throws(XitDBError) in try value.slot.isEmpty ? nil : value }
                case .sortedSet:
                    // The member at a position in a set.
                    next = try SortedSet<ReadOnly>(cursor).entry(at: index)?.key
                default: return .failure(.kind("not a list: \(tag)"))
                }
                guard let next else { return .failure(.missing) }
                return .success(next)
            case .key(let name):
                switch tag {
                case .sortedMap:
                    guard let next = try SortedMap<ReadOnly>(cursor).cursor(forKey: Array(name.utf8)) else {
                        return .failure(.missing)
                    }
                    return .success(next)
                case .sortedSet:
                    // A sorted set keeps its keys, so the name is the
                    // member itself, at its place in key order: as a name
                    // leads to the member of a hashed set.
                    let set = try SortedSet<ReadOnly>(cursor)
                    let key = Array(name.utf8)
                    guard try set.contains(key), let entry = try set.entry(at: try set.rank(of: key)) else {
                        return .failure(.missing)
                    }
                    return .success(entry.key)
                default:
                    return descend(cursor, by: .hash(options.hash.hash(Array(name.utf8))))
                }
            case .hash(let hash):
                let next: Cursor<ReadOnly>?
                switch tag {
                case .hashMap: next = try HashMap<ReadOnly>(cursor).cursor(forHash: hash)
                case .countedHashMap: next = try CountedHashMap<ReadOnly>(cursor).cursor(forHash: hash)
                case .hashSet: next = try HashSet<ReadOnly>(cursor).cursor(forHash: hash)
                case .countedHashSet: next = try CountedHashSet<ReadOnly>(cursor).cursor(forHash: hash)
                case .sortedMap, .sortedSet:
                    // A sorted collection is ordered by its keys and keeps
                    // no hashes: a hash names nothing in it, though it is a
                    // map or a set.
                    return .failure(.kind("a \(tag) has no hashes: it is reached by a key or a position"))
                default: return .failure(.kind("not a map: \(tag)"))
                }
                guard let next else { return .failure(.missing) }
                return .success(next)
            }
        } catch {
            return .failure(.read(error))
        }
    }

    /// An error as the listing writes it: the case's name, which is its
    /// code's raw value, and after it what the case carries, so that a
    /// reader keeps a position or a system's number. The listing is a
    /// format, pinned and compared byte for byte, so its word for an error
    /// is never what the error prints: neither of its descriptions.
    package static func word(for error: XitDBError) -> String {
        switch error {
        case .storageFailure(let errno): "\(error.code.rawValue)(errno: \(errno))"
        case .untrustedRootHeader(let lastVerified): "\(error.code.rawValue)(lastVerified: \(lastVerified))"
        // A reader commits nothing, so the listing never meets these two;
        // they are written as the others are, with the error inside by its
        // own word.
        case .commitNotSynced(let inside): "\(error.code.rawValue)(\(word(for: inside)))"
        case .commitInDoubt(let size, let inside):
            "\(error.code.rawValue)(committedSizeIfItStands: \(size), \(word(for: inside)))"
        default: error.code.rawValue
        }
    }

    private static func describe(_ step: DumpOptions.PathStep) -> String {
        switch step {
        case .index(let index): "#\(index)"
        case .key(let name): name
        case .hash(let hash): hex(hash)
        }
    }

    // MARK: Nodes

    /// A child still to be read, or ready.
    private struct Pending {
        var cursor: Cursor<ReadOnly>?
        var ready: Node?
        var child: Node.Child
        var path: String
    }

    /// A collection being built: its own node, its children still to do,
    /// and how it hangs from its parent.
    private final class Frame {
        var node: Node
        var pending: [Pending]
        let depth: Int
        let template: Node.Child

        init(node: Node, pending: [Pending], depth: Int, template: Node.Child) {
            self.node = node
            self.pending = pending.reversed()
            self.depth = depth
            self.template = template
        }
    }

    /// The tree under a cursor, built with a stack of its own rather than
    /// by recursion: the nesting of the data is bounded by nothing but the
    /// file, and the tool runs on whatever thread calls it.
    private mutating func node(_ cursor: Cursor<ReadOnly>, path: String, depth: Int) -> Node {
        let (root, pending) = expand(cursor, path: path, depth: depth)
        if pending.isEmpty { return root }
        var stack = [Frame(node: root, pending: pending, depth: depth, template: Node.Child(node: Node(.empty)))]
        while let frame = stack.last {
            if let next = frame.pending.popLast() {
                var child = next.child
                if let ready = next.ready {
                    child.node = ready
                    frame.node.children.append(child)
                    continue
                }
                guard let cursor = next.cursor else { continue }
                let (node, pending) = expand(cursor, path: next.path, depth: frame.depth + 1)
                if pending.isEmpty {
                    child.node = node
                    frame.node.children.append(child)
                } else {
                    stack.append(Frame(node: node, pending: pending, depth: frame.depth + 1, template: child))
                }
            } else {
                stack.removeLast()
                guard let parent = stack.last else { return frame.node }
                var child = frame.template
                child.node = frame.node
                parent.node.children.append(child)
            }
        }
        return root
    }

    /// The node for one slot, and the children a collection there has
    /// still to be read.
    private mutating func expand(_ cursor: Cursor<ReadOnly>, path: String, depth: Int) -> (Node, [Pending]) {
        if budget <= 0 {
            budgetSpent = true
            return (Node(.truncated, text: "past the dump's limit"), [])
        }
        budget -= 1
        let slot: Slot
        do {
            slot = try cursor.slot
        } catch {
            return (Node(.unreadable, text: "the slot could not be read: \(Self.word(for: error))"), [])
        }
        if Self.pointsAtCollection(slot.tag) {
            if let before = seen[slot.value] {
                return (Node(before == path || path.hasPrefix(before + "/") ? .cycle : .shared, text: before), [])
            }
            seen[slot.value] = path
        }
        if depth > depthLimit {
            return (Node(.truncated, text: "nesting past \(depthLimit) levels; --depth raises it"), [])
        }
        do {
            switch slot.tag {
            case .none:
                return (Node(slot.full ? .nothing : .empty), [])
            case .uint:
                return (Node(.uint, text: String(try cursor.readUInt64())), [])
            case .int:
                return (Node(.int, text: String(try cursor.readInt64())), [])
            case .float:
                return (Node(.float, text: Self.float(bits: try cursor.readDouble().bitPattern)), [])
            case .bytes, .shortBytes:
                return (try bytes(cursor, slot: slot), [])
            case .kvPair, .sortedKvPair:
                // A pair met as a value: shown as a map of its one entry.
                let entry = try cursor.readEntry()
                var node = Node(.map)
                node.count = 1
                return (node, [pending(for: entry, sorted: slot.tag == .sortedKvPair, path: path)])
            case .arrayList:
                let list = try ArrayList<ReadOnly>(cursor)
                return try self.list(.list, count: try list.count, slot: slot, path: path) {
                    (index) throws(XitDBError) in
                    try list.cursor(at: index)
                }
            case .linkedArrayList:
                let list = try LinkedArrayList<ReadOnly>(cursor)
                return try self.list(.linked, count: try list.count, slot: slot, path: path) {
                    (index) throws(XitDBError) in try list.cursor(at: index)
                }
            case .hashMap:
                return try entries(.map, try HashMap<ReadOnly>(cursor).iterator(), count: nil, slot: slot, path: path)
            case .hashSet:
                return try entries(.set, try HashSet<ReadOnly>(cursor).iterator(), count: nil, slot: slot, path: path)
            case .countedHashMap:
                let map = try CountedHashMap<ReadOnly>(cursor)
                return try entries(.countedMap, try map.iterator(), count: try map.count, slot: slot, path: path)
            case .countedHashSet:
                let set = try CountedHashSet<ReadOnly>(cursor)
                return try entries(.countedSet, try set.iterator(), count: try set.count, slot: slot, path: path)
            case .sortedMap:
                let map = try SortedMap<ReadOnly>(cursor)
                return try entries(.sortedMap, try map.iterator(), count: try map.count, slot: slot, path: path)
            case .sortedSet:
                let set = try SortedSet<ReadOnly>(cursor)
                return try entries(.sortedSet, try set.iterator(), count: try set.count, slot: slot, path: path)
            case .index:
                return (Node(.unreadable, text: "an index block where a value should be"), [])
            }
        } catch {
            return (Node(.unreadable, text: "\(slot.tag) could not be read: \(Self.word(for: error))"), [])
        }
    }

    private func bytes(_ cursor: Cursor<ReadOnly>, slot: Slot) throws(XitDBError) -> Node {
        var node = Node(.bytes)
        let length = try cursor.count
        node.length = length
        let shown: [UInt8]
        if length <= 64 {
            // Whole, with its format tag if it has one.
            let bytes = try cursor.readBytesWithFormatTag()
            if let tag = bytes.formatTag { node.formatTag = "\(tag)" }
            shown = bytes.value
        } else {
            var reader = try cursor.reader()
            var buffer = [UInt8](repeating: 0, count: 64)
            var span = buffer.mutableSpan
            let read = try reader.read(into: &span)
            shown = Array(buffer.prefix(read))
        }
        if length <= 64, let text = String(validating: shown, as: UTF8.self), Self.isText(text) {
            node.text = text
        } else {
            node.hex = Self.hex(shown)
        }
        if options.offsets, slot.tag == .bytes {
            node.position = slot.value
            node.size = FormatSizes.bytesLength + length + (node.formatTag == nil ? 0 : FormatSizes.bytesFormatTag)
        }
        return node
    }

    private func list(
        _ kind: Node.Kind, count: UInt64, slot: Slot, path: String,
        element: (Int) throws(XitDBError) -> Cursor<ReadOnly>?
    ) throws(XitDBError) -> (Node, [Pending]) {
        var node = Node(kind)
        node.count = count
        if options.offsets {
            node.position = slot.value
            node.size = FormatSizes.listHeader
        }
        var pending: [Pending] = []
        let shown = Int(min(count, UInt64(options.limit)))
        for index in 0..<shown {
            let child = Node.Child(index: index, node: Node(.empty))
            let childPath = path + "/#\(index)"
            do {
                if let cursor = try element(index) {
                    pending.append(Pending(cursor: cursor, ready: nil, child: child, path: childPath))
                } else {
                    pending.append(Pending(cursor: nil, ready: Node(.empty), child: child, path: childPath))
                }
            } catch {
                pending.append(
                    Pending(
                        cursor: nil,
                        ready: Node(
                            .unreadable, text: "element \(index) could not be read: \(Self.word(for: error))"),
                        child: child, path: childPath))
            }
        }
        if count > UInt64(shown) {
            pending.append(
                Pending(
                    cursor: nil,
                    ready: Node(.truncated, text: "\(count - UInt64(shown)) more elements; --limit shows them"),
                    child: Node.Child(node: Node(.empty)), path: path))
        }
        return (node, pending)
    }

    private func entries(
        _ kind: Node.Kind, _ iterator: CollectionIterator, count: UInt64?, slot: Slot, path: String
    ) throws(XitDBError) -> (Node, [Pending]) {
        var node = Node(kind)
        if options.offsets {
            node.position = slot.value
            switch kind {
            case .countedMap, .countedSet: node.size = FormatSizes.count + FormatSizes.indexBlock
            case .sortedMap, .sortedSet: node.size = FormatSizes.treeHeader
            default: node.size = FormatSizes.indexBlock
            }
        }
        var iterator = iterator
        let sorted = kind == .sortedMap || kind == .sortedSet
        var pending: [Pending] = []
        var shown = 0
        func note(_ text: String) {
            pending.append(
                Pending(
                    cursor: nil, ready: Node(.unreadable, text: text), child: Node.Child(node: Node(.empty)), path: path
                ))
        }
        while true {
            let next: Cursor<ReadOnly>?
            do {
                next = try iterator.next()
            } catch {
                note("the iteration failed: \(Self.word(for: error))")
                break
            }
            guard let next else { break }
            if shown == options.limit {
                pending.append(
                    Pending(
                        cursor: nil,
                        ready: Node(.truncated, text: "more entries past the first \(shown); --limit shows them"),
                        child: Node.Child(node: Node(.empty)), path: path))
                break
            }
            shown += 1
            let elementTag = try? next.slot.tag
            do {
                let slot = try next.slot
                if slot.tag == .none {
                    // An entry written as nothing: the iterator gives its slot.
                    pending.append(
                        Pending(
                            cursor: nil, ready: Node(slot.full ? .nothing : .empty),
                            child: Node.Child(node: Node(.empty)), path: path))
                    continue
                }
                pending.append(self.pending(for: try next.readEntry(), sorted: sorted, path: path))
            } catch {
                let what = elementTag.map { "a \($0) where an entry should be" } ?? "an entry that could not be read"
                note("\(what): \(Self.word(for: error))")
            }
        }
        node.count = count ?? UInt64(shown)
        return (node, pending)
    }

    /// An entry's value, still to be read, with the entry's label.
    private func pending(for entry: Entry, sorted: Bool, path: String) -> Pending {
        var child = Node.Child(node: Node(.empty))
        var label: String
        if sorted {
            // A sorted collection's key is the pair's bytes.
            if let key = try? entry.key.readBytes(), let text = String(validating: key, as: UTF8.self),
                Self.isText(text)
            {
                child.name = text
                label = Self.escaped(text)
            } else if let key = try? entry.key.readBytes() {
                child.keyHex = Self.hex(key)
                label = child.keyHex!
            } else {
                label = "?"
            }
        } else {
            child.hash = entry.hash
            label = Self.hex(options.fullHashes ? entry.hash : Array(entry.hash.prefix(8)))
            if let keyTag = try? entry.key.slot.tag, keyTag == .bytes || keyTag == .shortBytes,
                let key = try? entry.key.readBytes(), let text = String(validating: key, as: UTF8.self),
                Self.isText(text)
            {
                child.name = text
            } else if let name = names[entry.hash] {
                child.name = name
            }
            if let name = child.name { label = Self.escaped(name) }
        }
        return Pending(cursor: entry.value, ready: nil, child: child, path: path + "/" + label)
    }

    // MARK: Verify

    private func verify(_ storage: any ReadableStorage, fileSize: UInt64, into dump: inout Dump) {
        do {
            let commits = try Database.verifiedCommits(in: storage)
            let last = commits.last?.end ?? 0
            dump.verification = Dump.Verification(
                commits: commits.map {
                    Dump.Commit(end: $0.end, commitID: Self.hex(bigEndian: $0.commitID), rootTag: "\($0.root.tag)")
                },
                fileSize: fileSize, bytesPastLastCommit: last == fileSize ? nil : fileSize - last)
            if commits.isEmpty {
                dump.notes.append("no commit verifies")
            } else if last != fileSize {
                dump.notes.append(
                    "\(fileSize - last) bytes after the last good commit, which ends at \(last), do not verify")
            }
        } catch {
            dump.notes.append("the commits could not be verified: \(Self.word(for: error))")
        }
    }

    // MARK: Helpers

    private func containsDamage(_ node: Node) -> Bool {
        if node.kind == .unreadable { return true }
        return node.children.contains { containsDamage($0.node) }
    }

    private static func pointsAtCollection(_ tag: Slot.Tag) -> Bool {
        switch tag {
        case .arrayList, .linkedArrayList, .hashMap, .hashSet, .countedHashMap, .countedHashSet, .sortedMap, .sortedSet:
            true
        default:
            false
        }
    }

    /// Whether bytes that are valid UTF-8 are shown as text: they are
    /// unless they hold a control character other than a line feed, a
    /// carriage return and a tab, which ``escaped(_:)`` writes out.
    private static func isText(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: true
            case 0x00..<0x20, 0x7F..<0xA0: false
            default: true
            }
        }
    }

    /// Text as the dump shows it between double quotes, on one line: a
    /// line feed, a carriage return and a tab as `\n`, `\r` and `\t`, and
    /// the backslash and the double quote with a backslash before them.
    package static func escaped(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    package static func hex(_ bytes: [UInt8]) -> String {
        var text = ""
        for byte in bytes {
            let digits = String(byte, radix: 16)
            text += digits.count == 1 ? "0" + digits : digits
        }
        return text
    }

    package static func hex(bigEndian value: UInt64) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    /// A double as the dump prints it, from its bits alone, so that the same
    /// bytes give the same text on every machine: whole finite values with
    /// ".0", other finite values as Swift prints them, "inf" and "-inf", and
    /// a NaN as "nan", or "snan" when its quiet bit is clear, with the rest
    /// of its mantissa in hex when that is not zero, "nan(0x28047692a8cb)".
    /// `Double`'s own description shows a NaN's payload on some machines and
    /// not others, and leaves out the bit below the quiet bit; here every
    /// bit of the file shows.
    package static func float(bits: UInt64) -> String {
        let exponent = (bits >> 52) & 0x7FF
        let mantissa = bits & ((1 << 52) - 1)
        let negative = bits >> 63 == 1
        if exponent == 0x7FF {
            if mantissa == 0 { return negative ? "-inf" : "inf" }
            let quiet = mantissa & (1 << 51) != 0
            let payload = mantissa & ((1 << 51) - 1)
            let name = quiet ? "nan" : "snan"
            return payload == 0 ? name : "\(name)(0x\(String(payload, radix: 16)))"
        }
        let value = Double(bitPattern: bits)
        if value == value.rounded(), abs(value) < 1e15 {
            return (negative && value == 0 ? "-" : "") + String(Int64(value)) + ".0"
        }
        return "\(value)"
    }
}
