import Foundation

/// Training samples on disk (docs/predictive-preload.md, "ML core"): fixed-width Float32
/// records in a ring file of `capacity` records; the oldest is overwritten when it is full.
/// A record is usually a net's inputs followed by its targets (`Trainer.Samples` reads that
/// layout directly).
///
/// Public surface:
///
///     let store = SampleStore(url: Predict.directory.appendingPathComponent("pointer.samples"),
///                             width: 32, capacity: 24_000)
///     store.append(row) -> Bool                  // false: wrong width, non-finite value, I/O error
///     store.append(rows: flat) -> Int            // several rows, row-major; returns rows written
///     store.readAll() -> (rows: Int, values: [Float])   // oldest first, row-major
///     store.count, store.totalAppended           // totalAppended: ever appended, survives restarts
///     store.removeAll()
///
/// Nothing is read or created until the first call (constructing one costs nothing, so
/// Efficiency mode never touches the file). One instance per file; it is thread-safe (one
/// lock), meant for one writer and occasional readers (training reads on a background queue).
/// If the file is deleted under it (Predict.forget), the next call starts a new, empty one.
///
/// Crash safety without fsync: an append writes the record, then the header. Each record
/// carries a checksum seeded with its sequence number, so a torn record, one whose header
/// update never landed, or a stale record from the previous lap of the ring is skipped on
/// read. A file whose header doesn't match (magic, version, width, capacity, checksum,
/// impossible size) is replaced by an empty one.
///
/// Measured (M1 Pro, -Osize): an append takes 6 µs (two `pwrite`s, no rewrite);
/// reading a full 24,000 × 32 ring 4 ms (debug build: 15 µs, 25 ms).
final class SampleStore: @unchecked Sendable {
    let url: URL
    let width: Int
    let capacity: Int

    init(url: URL, width: Int, capacity: Int) {
        precondition(width > 0 && capacity > 0)
        self.url = url
        self.width = width
        self.capacity = capacity
    }

    deinit { if fd >= 0 { close(fd) } }

    /// Rows currently stored (at most `capacity`).
    var count: Int { locked { open() ? Int(min(total, UInt64(capacity))) : 0 } }

    /// Rows ever appended to this file (monotonic across launches; `removeAll` and a deleted
    /// file start it again at 0). Callers compare it with the value at their last training.
    var totalAppended: Int { locked { open() ? Int(total) : 0 } }

    /// Appends one row; false (nothing written) for a wrong width, a non-finite value or an
    /// I/O error.
    @discardableResult
    func append(_ row: [Float]) -> Bool {
        guard row.count == width else { return false }
        return append(rows: row) == 1
    }

    /// Appends `rows.count / width` rows (row-major). Rows with a non-finite value are
    /// skipped; returns the number written. Nothing is written when the count isn't a
    /// multiple of `width`.
    @discardableResult
    func append(rows: [Float]) -> Int {
        guard !rows.isEmpty, rows.count % width == 0 else { return 0 }
        return locked {
            guard open() else { return 0 }
            let rowCount = rows.count / width
            var packed = [UInt8](repeating: 0, count: rowCount * recordBytes)
            var written = 0
            let startSequence = total
            rows.withUnsafeBufferPointer { values in
                packed.withUnsafeMutableBytes { out in
                    for start in stride(from: 0, to: values.count, by: width) {
                        let row = UnsafeBufferPointer(rebasing: values[start..<(start + width)])
                        guard row.allSatisfy(\.isFinite) else { continue }
                        let sequence = startSequence + UInt64(written)
                        let base = written * recordBytes
                        for (i, value) in row.enumerated() {
                            out.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: base + 4 * i, as: UInt32.self)
                        }
                        let sum = Self.recordChecksum(UnsafeRawBufferPointer(rebasing: out[base..<(base + 4 * width)]), sequence: sequence)
                        out.storeBytes(of: sum.littleEndian, toByteOffset: base + 4 * width, as: UInt32.self)
                        written += 1
                    }
                }
            }
            guard written > 0 else { return 0 }
            // Write at most two contiguous chunks (even across a ring wrap) instead of one pwrite per row.
            let writeCount = min(written, capacity)
            let startRow = written - writeCount
            let firstSeq = startSequence + UInt64(startRow)
            let slot = Int(firstSeq % UInt64(capacity))
            let firstChunkRows = min(capacity - slot, writeCount)
            let firstBytes = firstChunkRows * recordBytes
            let secondBytes = (writeCount - firstChunkRows) * recordBytes
            let ok = packed.withUnsafeBytes { bytes -> Bool in
                guard let base = bytes.baseAddress else { return false }
                let src = base + startRow * recordBytes
                guard pwrite(fd, src, firstBytes, off_t(Self.headerBytes + slot * recordBytes)) == firstBytes else { return false }
                if secondBytes > 0 {
                    guard pwrite(fd, src + firstBytes, secondBytes, off_t(Self.headerBytes)) == secondBytes else { return false }
                }
                return true
            }
            guard ok else { return 0 }
            total += UInt64(written)
            writeHeader()
            return written
        }
    }

    /// Every stored row, oldest first: `values` holds `rows × width` floats. Torn records are
    /// left out.
    func readAll(limit: Int = .max) -> (rows: Int, values: [Float]) {
        locked {
            guard open(), total > 0 else { return (0, []) }
            let stored = min(max(0, limit), Int(min(total, UInt64(capacity))))
            let first = total - UInt64(stored)
            let slot = Int(first % UInt64(capacity))
            let stride = width + 1
            // A suffix of the ring is at most two contiguous reads, even across a wrap.
            var buffer = [Float](repeating: 0, count: stored * stride)
            let readRecords = buffer.withUnsafeMutableBytes { bytes -> Int in
                guard let start = bytes.baseAddress else { return 0 }
                let length = min(capacity - slot, stored) * recordBytes
                let read = pread(fd, start, length, off_t(Self.headerBytes + slot * recordBytes))
                guard read == length, length < bytes.count else { return max(0, read) / recordBytes }
                let rest = pread(fd, start + length, bytes.count - length, off_t(Self.headerBytes))
                return (length + max(0, rest)) / recordBytes
            }
            var values: [Float] = []
            values.reserveCapacity(stored * width)
            var rows = 0
            buffer.withUnsafeBufferPointer { floats in
                for slot in 0..<readRecords {
                    let sequence = first + UInt64(slot)
                    let payload = UnsafeBufferPointer(rebasing: floats[(slot * stride)..<(slot * stride + width)])
                    guard floats[slot * stride + width].bitPattern == Self.recordChecksum(UnsafeRawBufferPointer(payload), sequence: sequence),
                          payload.allSatisfy(\.isFinite) else { continue }   // appends never write one: a crafted file's row
                    values.append(contentsOf: payload)
                    rows += 1
                }
            }
            return (rows, values)
        }
    }

    /// The rows of a store's file (`data`) appended after the first `sent` ever, oldest first,
    /// for uploads: read from a copy, so the store in use isn't touched. `first`: how many were
    /// appended before them; rows overwritten since or torn are left out. A file started again
    /// (its total is below `sent`) is read whole. Nil: not a whole store file.
    static func rows(in data: Data, after sent: Int) -> (width: Int, first: Int, total: Int, rows: [Data])? {
        guard data.count >= headerBytes else { return nil }
        return data.withUnsafeBytes { bytes -> (Int, Int, Int, [Data])? in
            func u32(_ at: Int) -> UInt32 { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
            let total = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 24, as: UInt64.self))
            let width = Int(u32(8)), capacity = Int(u32(12))
            guard u32(32) == TinyNet.checksum(UnsafeRawBufferPointer(rebasing: bytes[0..<32])), u32(0) == magic, u32(4) == version,
                  width > 0, width <= 1024, capacity > 0, total <= UInt64(Int32.max) else { return nil }
            let end = Int(total), record = 4 * width + 4
            let first = max(sent <= end ? max(0, sent) : 0, end - capacity)
            var rows: [Data] = []
            for sequence in first..<end {
                let start = headerBytes + sequence % capacity * record
                guard start + record <= bytes.count else { continue }
                let payload = UnsafeRawBufferPointer(rebasing: bytes[start..<(start + 4 * width)])
                guard u32(start + 4 * width) == recordChecksum(payload, sequence: UInt64(sequence)) else { continue }
                rows.append(Data(payload))
            }
            return (width, first, end, rows)
        }
    }

    /// Empties the file (and starts `totalAppended` again at 0).
    func removeAll() {
        locked {
            guard open() else { return }
            reset()
        }
    }

    // MARK: File

    /// Header, little-endian: "KTSS" magic, UInt32 version, UInt32 width, UInt32 capacity,
    /// UInt64 write index (= total % capacity), UInt64 total appended, UInt32 FNV-1a of the
    /// preceding 32 bytes, 12 reserved bytes. One 48-byte `pwrite` at offset 0.
    static let magic: UInt32 = 0x5353_544B // "KTSS"
    static let version: UInt32 = 1
    static let headerBytes = 48

    private var recordBytes: Int { 4 * width + 4 }
    private var fd: Int32 = -1
    private var total: UInt64 = 0
    private let lock = NSLock()

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Opens (or reopens, after the file was deleted) and validates the file. Under the lock.
    private func open() -> Bool {
        if fd >= 0 {
            var info = stat()
            if fstat(fd, &info) == 0, info.st_nlink > 0 { return true }
            close(fd)
            fd = -1
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        if let header = readHeader() {
            total = header
        } else {
            reset()
        }
        return true
    }

    /// The stored total, or nil when the header doesn't describe this store's file.
    private func readHeader() -> UInt64? {
        var info = stat()
        guard fstat(fd, &info) == 0,
              Int(info.st_size) >= Self.headerBytes,
              Int(info.st_size) <= Self.headerBytes + capacity * recordBytes else { return nil }
        var header = [UInt8](repeating: 0, count: Self.headerBytes)
        guard pread(fd, &header, Self.headerBytes, 0) == Self.headerBytes else { return nil }
        return header.withUnsafeBytes { bytes -> UInt64? in
            func u32(_ at: Int) -> UInt32 { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
            func u64(_ at: Int) -> UInt64 { UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self)) }
            guard u32(32) == TinyNet.checksum(UnsafeRawBufferPointer(rebasing: bytes[0..<32])),
                  u32(0) == Self.magic, u32(4) == Self.version,
                  u32(8) == UInt32(width), u32(12) == UInt32(capacity),
                  u64(16) == u64(24) % UInt64(capacity),
                  u64(24) <= UInt64(Int32.max) else { return nil }   // callers read it as an Int (a crafted header must not trap)
            return u64(24)
        }
    }

    private func writeHeader() {
        var header = [UInt8](repeating: 0, count: Self.headerBytes)
        header.withUnsafeMutableBytes { bytes in
            bytes.storeBytes(of: Self.magic.littleEndian, toByteOffset: 0, as: UInt32.self)
            bytes.storeBytes(of: Self.version.littleEndian, toByteOffset: 4, as: UInt32.self)
            bytes.storeBytes(of: UInt32(width).littleEndian, toByteOffset: 8, as: UInt32.self)
            bytes.storeBytes(of: UInt32(capacity).littleEndian, toByteOffset: 12, as: UInt32.self)
            bytes.storeBytes(of: (total % UInt64(capacity)).littleEndian, toByteOffset: 16, as: UInt64.self)
            bytes.storeBytes(of: total.littleEndian, toByteOffset: 24, as: UInt64.self)
            let sum = TinyNet.checksum(UnsafeRawBufferPointer(rebasing: bytes[0..<32]))
            bytes.storeBytes(of: sum.littleEndian, toByteOffset: 32, as: UInt32.self)
        }
        _ = pwrite(fd, header, Self.headerBytes, 0)
    }

    private func reset() {
        total = 0
        _ = ftruncate(fd, off_t(Self.headerBytes))
        writeHeader()
    }

    /// The record checksum is seeded with the record's sequence number: a record left from
    /// the previous lap of the ring (same slot, older sequence) doesn't verify.
    private static func recordChecksum(_ payload: UnsafeRawBufferPointer, sequence: UInt64) -> UInt32 {
        var seed: UInt32 = 0x811C_9DC5
        withUnsafeBytes(of: sequence.littleEndian) { seed = TinyNet.checksum($0, seed: seed) }
        return TinyNet.checksum(payload, seed: seed)
    }
}
