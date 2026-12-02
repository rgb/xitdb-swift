// The frame around a write path: the transaction that a write from the root
// starts, and the point where a path's callback runs.
//
// The path parts themselves throw `XitDBError`. A callback may throw anything.
// The functions here are therefore generic over the error that leaves them:
// `XitDBError` when there is no callback, any error when there is one. `lift`
// turns an engine error into that type.

extension Database {
    /// Follows a write path from `start`: Zig's `readSlotPointer` in write
    /// mode.
    ///
    /// A path that starts at the root is a transaction. It works on a copy
    /// of the root slot appended to the storage, and commits when the whole
    /// path, callback included, has finished.
    ///
    /// - Parameters:
    ///   - callback: Run with the slot the path arrives at, if the path ends
    ///     in a `ctx` part. What it leaves in the slot pointer is the path's
    ///     result.
    func writeSlotPointer<Failure: Error>(
        _ path: Span<PathPart>,
        at start: SlotPointer,
        frozenAt: UInt64,
        lift: (XitDBError) -> Failure,
        callback: (inout SlotPointer) throws(Failure) -> Void
    ) throws(Failure) -> SlotPointer {
        if path.count == 0 { return start }
        if start.position == RootHeader.position {
            return try transaction(path, frozenAt: frozenAt, lift: lift, callback: callback)
        }
        return try runPath(path, at: start, frozenAt: frozenAt, lift: lift, callback: callback)
    }

    private func runPath<Failure: Error>(
        _ path: Span<PathPart>,
        at start: SlotPointer,
        frozenAt: UInt64,
        lift: (XitDBError) -> Failure,
        callback: (inout SlotPointer) throws(Failure) -> Void
    ) throws(Failure) -> SlotPointer {
        var pointer: SlotPointer
        let callbackDue: Bool
        do throws(XitDBError) {
            (pointer, callbackDue) = try runParts(path, at: start, frozenAt: frozenAt)
        } catch {
            throw lift(error)
        }
        if callbackDue {
            try callback(&pointer)
        }
        return pointer
    }

    private func transaction<Failure: Error>(
        _ path: Span<PathPart>,
        frozenAt: UInt64,
        lift: (XitDBError) -> Failure,
        callback: (inout SlotPointer) throws(Failure) -> Void
    ) throws(Failure) -> SlotPointer {
        let root: Slot
        let scratchPosition: UInt64
        // The committed size the transaction begins from, which its commit
        // writes the root header over.
        let committedBefore: UInt64
        do throws(XitDBError) {
            // The root header is read once, for the root and for the
            // committed size that the storage is cut back to. Zig reads it
            // for each, `readRootSlot` and then `committedSize` in its
            // `truncate`; between the two nothing has changed, so the one
            // reading gives both what the two gave.
            let header = try reader.rootHeader()
            root = header.root
            committedBefore = header.fileSize

            // Initialising a root that is already initialised is free, so
            // that a collection can be wrapped around a root cursor without
            // a transaction. Like starting one, it discards what an
            // unfinished transaction left.
            if path.count == 1, root.tag != .none, let tag = path[0].initTag, tag == root.tag {
                _ = try truncate(toCommitted: header.fileSize)
                return SlotPointer(position: RootHeader.position, slot: root)
            }

            // Discard what an unfinished transaction left, after a crash.
            // The transaction starts where the storage then ends.
            scratchPosition = try truncate(toCommitted: header.fileSize)
        } catch {
            throw lift(error)
        }

        transactionStart = scratchPosition
        beginTransaction()
        defer {
            transactionStart = nil
            bodyPosition = nil
        }

        // Everything from here to the commit is the transaction: an error
        // that leaves it means it did not commit, which the cursors made in
        // it must know. But for one: the root header's write threw, and
        // the storage reads the commit all the same. That transaction
        // committed, which the count of commits says.
        let commitsBefore = commitCount
        do throws(Failure) {
            return try runTransaction(
                path, root: root, scratchPosition: scratchPosition, committedBefore: committedBefore,
                frozenAt: frozenAt, lift: lift, callback: callback)
        } catch {
            if commitCount == commitsBefore { recordFailedTransaction() }
            throw error
        }
    }

    private func runTransaction<Failure: Error>(
        _ path: Span<PathPart>,
        root: Slot,
        scratchPosition: UInt64,
        committedBefore: UInt64,
        frozenAt: UInt64,
        lift: (XitDBError) -> Failure,
        callback: (inout SlotPointer) throws(Failure) -> Void
    ) throws(Failure) -> SlotPointer {
        // The transaction works on a copy of the root slot.
        var rootPointer = SlotPointer(position: scratchPosition, slot: root)
        do throws(XitDBError) {
            try write(root, at: scratchPosition)

            // Every collection expects its init part to copy its header or
            // root block into the transaction before anything writes to it.
            // The root has no enclosing init part, so one is run here.
            if let initPart = PathPart.initPart(for: root.tag) {
                let single: InlineArray<1, PathPart> = [initPart]
                rootPointer = try runParts(single.span, at: rootPointer, frozenAt: frozenAt).pointer
            }
        } catch {
            throw lift(error)
        }

        var result = try runPath(path, at: rootPointer, frozenAt: frozenAt, lift: lift, callback: callback)

        do throws(XitDBError) {
            // An operation that failed after writing has poisoned the
            // transaction: what it left cannot be committed.
            if poisoned { throw .poisonedTransaction }

            // The copy now holds the new root, so commit it.
            let nextRoot = try reader.slot(at: scratchPosition)
            try commitRoot(nextRoot, commitID: nextCommitID(), over: committedBefore)

            // A path that ends at the root, such as an init or a write,
            // gives back a root cursor, which can be used for later
            // transactions.
            if result.position == scratchPosition {
                result = SlotPointer(position: RootHeader.position, slot: nextRoot)
            }
        } catch {
            throw lift(error)
        }
        return result
    }
}
