// Reading the value a slot holds: byte arrays, key-value pairs and counts.

extension DatabaseReader {
    /// Reads the byte array a slot holds, with its format tag.
    ///
    /// An empty slot reads as no bytes.
    ///
    /// - Parameter maxSize: The most bytes to read, or `nil` for no limit.
    /// - Throws: `streamTooLong` if the value is larger than `maxSize`,
    ///   `unexpectedTag` if the slot does not hold bytes, or `endOfStream`
    ///   if the storage ends before the value does.
    func bytesObject(_ slot: Slot, maxSize: Int?) throws(XitDBError) -> Bytes {
        switch slot.tag {
        case .none:
            return Bytes([])
        case .bytes:
            let size = try uint64(at: slot.value)
            if let maxSize, size > UInt64(max(maxSize, 0)) { throw .streamTooLong }
            let start = try slot.value.offset(by: ByteArrayFormat.lengthByteCount)
            // A size that the storage cannot hold comes from a corrupt file.
            // It must not be allocated. A caller's limit bounds it already;
            // without one, the storage's length does: the length known so
            // far, and the storage's own only for an array that does not
            // fit that, since on a file asking is a system call.
            guard let count = Int(exactly: size) else { throw .endOfStream }
            if maxSize == nil {
                try checkExtent(from: start, size: size)
            }
            var value = [UInt8](repeating: 0, count: count)
            var span = value.mutableSpan
            let read = try storage.read(into: &span, at: start)
            guard read == count else { throw .endOfStream }
            return Bytes(value, formatTag: try formatTag(of: slot, valueStart: start, size: size))
        case .shortBytes:
            let count = ByteArrayFormat.shortByteCount(of: slot)
            if let maxSize, count > maxSize { throw .streamTooLong }
            let bytes = ByteArrayFormat.valueBytes(of: slot)
            var value: [UInt8] = []
            value.reserveCapacity(count)
            for index in 0..<count {
                value.append(bytes[index])
            }
            return Bytes(value, formatTag: ByteArrayFormat.shortFormatTag(of: slot))
        default:
            throw .unexpectedTag
        }
    }

    /// Reads the byte array a slot holds into `buffer`.
    ///
    /// An empty slot reads as no bytes, whatever the buffer's size, as the
    /// allocating read gives no bytes. (Until `2b8a980` Zig reported the
    /// end of the stream there unless the buffer was empty; since then its
    /// two reads agree, as these two always did.)
    ///
    /// - Returns: The number of bytes read and the value's format tag.
    /// - Throws: `streamTooLong` if the value does not fit in `buffer`,
    ///   `unexpectedTag` if the slot does not hold bytes, or `endOfStream`
    ///   if the storage ends before the value does.
    func bytesObject(
        _ slot: Slot,
        into buffer: inout MutableSpan<UInt8>
    ) throws(XitDBError) -> (count: Int, formatTag: FormatTag?) {
        switch slot.tag {
        case .none:
            return (0, nil)
        case .bytes:
            let size = try uint64(at: slot.value)
            if size > UInt64(buffer.count) { throw .streamTooLong }
            let count = Int(size)
            let start = try slot.value.offset(by: ByteArrayFormat.lengthByteCount)
            // One call, into the part of the buffer the value takes. The
            // rest of the caller's buffer is left alone.
            let read = try storage.read(into: &buffer, range: 0..<count, at: start)
            guard read == count else { throw .endOfStream }
            return (count, try formatTag(of: slot, valueStart: start, size: size))
        case .shortBytes:
            let count = ByteArrayFormat.shortByteCount(of: slot)
            if count > buffer.count { throw .streamTooLong }
            let bytes = ByteArrayFormat.valueBytes(of: slot)
            for index in 0..<count {
                buffer[index] = bytes[index]
            }
            return (count, ByteArrayFormat.shortFormatTag(of: slot))
        default:
            throw .unexpectedTag
        }
    }

    /// The format tag stored after a `bytes` record's value, if the slot
    /// says there is one.
    private func formatTag(
        of slot: Slot,
        valueStart: UInt64,
        size: UInt64
    ) throws(XitDBError) -> FormatTag? {
        guard slot.full else { return nil }
        let tagBytes: InlineArray<2, UInt8> = try bytes(at: try valueStart.offset(by: size))
        return FormatTag(bytes: tagBytes)
    }

    /// Reads the key-value pair that an entry slot stands for.
    ///
    /// An entry is either a pointer to a pair (`kvPair`, `sortedKvPair`) or,
    /// in a sorted set, a key on its own (`bytes`, `shortBytes`), whose
    /// value is empty. Only a `kvPair` has a hash; the others report zeros.
    ///
    /// - Throws: `unexpectedTag` if the slot is not an entry.
    func keyValuePair(_ entry: Slot) throws(XitDBError) -> HashedPair {
        if KeyValuePair.isKeyOnlyEntry(entry) {
            return HashedPair(hash: zeroHash(), pair: KeyValuePair(keySlot: entry, valueSlot: Slot()))
        }
        switch entry.tag {
        case .kvPair: return try hashedPair(at: entry.value)
        case .sortedKvPair: return HashedPair(hash: zeroHash(), pair: try sortedPair(at: entry.value))
        default: throw .unexpectedTag
        }
    }

    private func zeroHash() -> KeyHash {
        KeyHash(zeros: Int(hashSize))
    }

    /// The number of elements in the collection a slot holds, or of bytes in
    /// its byte array. Only headers are read.
    ///
    /// - Throws: `unexpectedTag` for a slot that has no count: a number, or
    ///   a hash map or set that does not keep one.
    func count(_ slot: Slot) throws(XitDBError) -> UInt64 {
        switch slot.tag {
        case .none: return 0
        case .arrayList: return try checkedArrayListHeader(at: slot.value).size
        case .linkedArrayList: return try bTreeHeader(at: slot.value).size
        case .sortedMap, .sortedSet: return try checkedSortedHeader(at: slot.value).size
        case .bytes: return try uint64(at: slot.value)
        case .shortBytes: return UInt64(ByteArrayFormat.shortByteCount(of: slot))
        case .countedHashMap, .countedHashSet: return try checkedHashMapCount(at: slot.value)
        default: throw .unexpectedTag
        }
    }
}
