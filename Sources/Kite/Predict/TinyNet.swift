import Accelerate
import Foundation

/// A tiny dense feed-forward net (docs/predictive-preload.md, "ML core"): Float32, ReLU on
/// the hidden layers, linear output (callers apply `TinyNet.sigmoid` / `exp` themselves).
/// A value type: copy it to a background queue, train the copy, hand the result back.
///
/// Public surface (all the predictors need):
///
///     let net = TinyNet(sizes: [24, 32, 16, 1], seed: 1)        // He-uniform, deterministic
///     net.parameterCount                                          // 1,345 (Net B 30-32-16-3: 1,571)
///     net.predict([Float]) -> [Float]                             // convenience, allocates
///     let ws = TinyNet.Workspace(for: net)                        // once, on the caller's thread
///     ws.input[i] = …; net.predict(ws); ws.output[0]             // hot path, no allocation
///     net.predict(input:output:scratch:)                          // the same on raw pointers
///     try net.write(to: url, schemaVersion: 1, sampleCount: n, extras: ["theta": 0.6])
///     TinyNet.load(contentsOf: url, schemaVersion: 1, sizes: [24, 32, 16, 1]) -> TinyNet.Saved?
///
/// Training (`Trainer`) uses `forward(_:rows:tape:)` and `backward(tape:rows:dOutput:gradient:)`.
///
/// Measured (M1 Pro): one inference through the hot path takes 0.17 µs with -Osize
/// (1.2 µs in a debug build) for either shape: per layer one `vDSP_mmul` of a single row,
/// a bias add and a ReLU threshold.
struct TinyNet: Sendable, Equatable {
    /// Layer widths, input first: [24, 32, 16, 1] is 24 inputs, two hidden layers, one output.
    let sizes: [Int]
    /// All weights and biases, layer by layer: the layer's weights as an in × out row-major
    /// matrix (weight from input i to unit o at i * out + o), then its out biases. This is also
    /// the order on disk.
    private(set) var parameters: [Float]
    /// Width of the widest layer after the input (hot-path scratch is two of these).
    let maxHiddenWidth: Int

    var inputCount: Int { sizes[0] }
    var outputCount: Int { sizes[sizes.count - 1] }
    var layerCount: Int { sizes.count - 1 }
    var parameterCount: Int { parameters.count }

    /// Floats of scratch `predict(input:output:scratch:)` needs.
    var scratchCount: Int { 2 * maxHiddenWidth }

    static func parameterCount(sizes: [Int]) -> Int {
        zip(sizes, sizes.dropFirst()).reduce(0) { $0 + $1.0 * $1.1 + $1.1 }
    }

    /// He-uniform initialisation (U(±√(6 / fan-in)), the variance of He's normal) from
    /// `TinyNet.Random`: uniform draws and a square root only, both exact in IEEE arithmetic,
    /// so a seed gives bit-identical weights on every Mac. Biases start at 0.
    init(sizes: [Int], seed: UInt64) {
        precondition(sizes.count >= 2 && sizes.allSatisfy { $0 > 0 }, "TinyNet needs at least an input and an output layer")
        self.sizes = sizes
        maxHiddenWidth = sizes.dropFirst().max() ?? 1
        var random = Random(seed: seed)
        var parameters: [Float] = []
        parameters.reserveCapacity(Self.parameterCount(sizes: sizes))
        for (fanIn, fanOut) in zip(sizes, sizes.dropFirst()) {
            let limit = (6 / Float(fanIn)).squareRoot()
            for _ in 0..<(fanIn * fanOut) { parameters.append((random.nextFloat() * 2 - 1) * limit) }
            parameters.append(contentsOf: repeatElement(0, count: fanOut))
        }
        self.parameters = parameters
    }

    /// A net with the given parameters (in the order documented on `parameters`); nil when
    /// the count doesn't fit the sizes or a value is not finite.
    init?(sizes: [Int], parameters: [Float]) {
        guard sizes.count >= 2, sizes.allSatisfy({ $0 > 0 }),
              parameters.count == Self.parameterCount(sizes: sizes),
              parameters.allSatisfy(\.isFinite) else { return nil }
        self.sizes = sizes
        self.parameters = parameters
        maxHiddenWidth = sizes.dropFirst().max() ?? 1
    }

    var isFinite: Bool { parameters.allSatisfy(\.isFinite) }

    static func sigmoid(_ x: Float) -> Float {
        if x >= 0 { return 1 / (1 + Foundation.exp(-x)) }
        let e = Foundation.exp(x)
        return e / (1 + e)
    }

    // MARK: Inference

    /// Convenience inference (allocates its buffers: not for per-event use).
    func predict(_ input: [Float]) -> [Float] {
        precondition(input.count == inputCount, "TinyNet input has \(input.count) values, expected \(inputCount)")
        var output = [Float](repeating: 0, count: outputCount)
        var scratch = [Float](repeating: 0, count: scratchCount)
        input.withUnsafeBufferPointer { inp in
            output.withUnsafeMutableBufferPointer { out in
                scratch.withUnsafeMutableBufferPointer { s in
                    predict(input: inp.baseAddress!, output: out.baseAddress!, scratch: s.baseAddress!)
                }
            }
        }
        return output
    }

    /// The hot path: no heap allocation, no locks, safe on any thread. `input` holds
    /// `inputCount` floats, `output` receives `outputCount`, `scratch` has `scratchCount`.
    func predict(input: UnsafePointer<Float>, output: UnsafeMutablePointer<Float>, scratch: UnsafeMutablePointer<Float>) {
        parameters.withUnsafeBufferPointer { p in
            let base = p.baseAddress!
            var source = input
            var offset = 0
            let last = layerCount - 1
            for layer in 0...last {
                let fanIn = sizes[layer], fanOut = sizes[layer + 1]
                let target = layer == last ? output : scratch + (layer & 1) * maxHiddenWidth
                vDSP_mmul(source, 1, base + offset, 1, target, 1, 1, vDSP_Length(fanOut), vDSP_Length(fanIn))
                vDSP_vadd(target, 1, base + offset + fanIn * fanOut, 1, target, 1, vDSP_Length(fanOut))
                if layer < last { Self.relu(target, count: fanOut) }
                source = UnsafePointer(target)
                offset += fanIn * fanOut + fanOut
            }
        }
    }

    /// `predict(input:output:scratch:)` on buffers owned by a workspace.
    func predict(_ workspace: Workspace) {
        precondition(workspace.inputCount == inputCount && workspace.outputCount == outputCount && workspace.scratchCount >= scratchCount)
        predict(input: workspace.input.baseAddress!, output: workspace.output.baseAddress!, scratch: workspace.scratch)
    }

    /// Input, output and scratch buffers for the hot path, allocated once. Owned by one thread
    /// (e.g. the pointer predictor on the main thread): fill `input`, call `net.predict(ws)`,
    /// read `output`.
    final class Workspace {
        let input: UnsafeMutableBufferPointer<Float>
        let output: UnsafeMutableBufferPointer<Float>
        fileprivate let scratch: UnsafeMutablePointer<Float>
        fileprivate let scratchCount: Int
        var inputCount: Int { input.count }
        var outputCount: Int { output.count }

        convenience init(for net: TinyNet) { self.init(sizes: net.sizes) }

        init(sizes: [Int]) {
            input = .allocate(capacity: sizes[0])
            input.initialize(repeating: 0)
            output = .allocate(capacity: sizes[sizes.count - 1])
            output.initialize(repeating: 0)
            scratchCount = 2 * (sizes.dropFirst().max() ?? 1)
            scratch = .allocate(capacity: scratchCount)
            scratch.initialize(repeating: 0, count: scratchCount)
        }

        deinit {
            input.deallocate()
            output.deallocate()
            scratch.deallocate()
        }
    }

    @inline(__always)
    private static func relu(_ values: UnsafeMutablePointer<Float>, count: Int) {
        var zero: Float = 0
        vDSP_vthr(values, 1, &zero, values, 1, vDSP_Length(count))
    }

    /// values ← 0 wherever `activation` is not positive (the ReLU's gradient). Eight at a time and
    /// without a branch: half the units are off in no order a CPU can predict, and the
    /// mispredicted branches were 40 % of a whole training.
    private static func maskInactive(_ values: UnsafeMutablePointer<Float>, where activation: UnsafePointer<Float>, count: Int) {
        let whole = count & ~7
        for i in stride(from: 0, to: whole, by: 8) {
            let v = UnsafeRawPointer(values + i).loadUnaligned(as: SIMD8<Float>.self)
            let a = UnsafeRawPointer(activation + i).loadUnaligned(as: SIMD8<Float>.self)
            UnsafeMutableRawPointer(values + i).storeBytes(of: v.replacing(with: 0, where: a .<= 0), as: SIMD8<Float>.self)
        }
        for i in whole..<count where activation[i] <= 0 { values[i] = 0 }
    }

    /// values ← values + bias, one row (too short for a vDSP call to pay).
    @inline(__always)
    private static func add(_ bias: UnsafePointer<Float>, to values: UnsafeMutablePointer<Float>, count: Int) {
        let whole = count & ~7
        for i in stride(from: 0, to: whole, by: 8) {
            let v = UnsafeRawPointer(values + i).loadUnaligned(as: SIMD8<Float>.self)
            let b = UnsafeRawPointer(bias + i).loadUnaligned(as: SIMD8<Float>.self)
            UnsafeMutableRawPointer(values + i).storeBytes(of: v + b, as: SIMD8<Float>.self)
        }
        for i in whole..<count { values[i] += bias[i] }
    }

    // MARK: Training passes

    /// Activations of a batch kept for the backward pass, plus its scratch. One per training
    /// run (not shared between threads); sized for up to `maxRows` rows.
    final class Tape {
        let maxRows: Int
        /// activations[0] = the batch's inputs, activations[l] = layer l's output (after ReLU
        /// for hidden layers), the last one = the net's raw outputs, rows × width each.
        fileprivate let activations: [UnsafeMutablePointer<Float>]
        fileprivate let deltaA: UnsafeMutablePointer<Float>
        fileprivate let deltaB: UnsafeMutablePointer<Float>
        fileprivate let transposed: UnsafeMutablePointer<Float>
        fileprivate let ones: UnsafeMutablePointer<Float>
        private let all: [UnsafeMutablePointer<Float>]

        init(sizes: [Int], maxRows: Int) {
            self.maxRows = maxRows
            let widest = sizes.max() ?? 1
            // The caller fills the inputs, and the matrix operations overwrite every
            // output and scratch element they use. Only the bias multiplier needs filling.
            activations = sizes.map { .allocate(capacity: $0 * maxRows) }
            deltaA = .allocate(capacity: widest * maxRows)
            deltaB = .allocate(capacity: widest * maxRows)
            transposed = .allocate(capacity: widest * max(widest, maxRows))
            ones = .allocate(capacity: maxRows)
            ones.initialize(repeating: 1, count: maxRows)
            all = activations + [deltaA, deltaB, transposed, ones]
        }

        /// Where row-major inputs (rows × inputCount) go before `forward`.
        var inputs: UnsafeMutablePointer<Float> { activations[0] }

        deinit { for p in all { p.deallocate() } }
    }

    /// Forward pass of `rows` rows already copied to `tape.inputs`; returns the outputs
    /// (rows × outputCount, row-major, valid until the tape's next forward).
    @discardableResult
    func forward(rows: Int, tape: Tape) -> UnsafePointer<Float> {
        precondition(rows >= 1 && rows <= tape.maxRows && tape.activations.count == sizes.count)
        parameters.withUnsafeBufferPointer { p in
            let base = p.baseAddress!
            var offset = 0
            for layer in 0..<layerCount {
                let fanIn = sizes[layer], fanOut = sizes[layer + 1]
                let source = tape.activations[layer], target = tape.activations[layer + 1]
                vDSP_mmul(source, 1, base + offset, 1, target, 1, vDSP_Length(rows), vDSP_Length(fanOut), vDSP_Length(fanIn))
                let bias = base + offset + fanIn * fanOut
                for row in 0..<rows { Self.add(bias, to: target + row * fanOut, count: fanOut) }
                if layer < layerCount - 1 { Self.relu(target, count: rows * fanOut) }
                offset += fanIn * fanOut + fanOut
            }
        }
        return UnsafePointer(tape.activations[layerCount])
    }

    /// Backward pass after `forward(rows:tape:)`: `dOutput` holds dLoss/dOutput (rows ×
    /// outputCount); `gradient` (parameterCount floats, same order as `parameters`) receives
    /// dLoss/dParameter summed over the rows (the caller divides by the batch size).
    func backward(tape: Tape, rows: Int, dOutput: UnsafePointer<Float>, gradient: UnsafeMutablePointer<Float>) {
        parameters.withUnsafeBufferPointer { p in
            let base = p.baseAddress!
            var end = parameters.count
            var delta = UnsafeMutablePointer(mutating: dOutput)
            var spare = tape.deltaA
            for layer in stride(from: layerCount - 1, through: 0, by: -1) {
                let fanIn = sizes[layer], fanOut = sizes[layer + 1]
                let input = tape.activations[layer]
                let w = end - fanIn * fanOut - fanOut
                end = w
                // dW = inputᵀ · delta, db = 1ᵀ · delta
                vDSP_mtrans(input, 1, tape.transposed, 1, vDSP_Length(fanIn), vDSP_Length(rows))
                vDSP_mmul(tape.transposed, 1, delta, 1, gradient + w, 1, vDSP_Length(fanIn), vDSP_Length(fanOut), vDSP_Length(rows))
                vDSP_mmul(tape.ones, 1, delta, 1, gradient + w + fanIn * fanOut, 1, 1, vDSP_Length(fanOut), vDSP_Length(rows))
                guard layer > 0 else { break }
                // dInput = delta · Wᵀ, through the ReLU that produced `input`.
                vDSP_mtrans(base + w, 1, tape.transposed, 1, vDSP_Length(fanOut), vDSP_Length(fanIn))
                vDSP_mmul(delta, 1, tape.transposed, 1, spare, 1, vDSP_Length(rows), vDSP_Length(fanIn), vDSP_Length(fanOut))
                Self.maskInactive(spare, where: input, count: rows * fanIn)
                delta = spare
                spare = spare == tape.deltaA ? tape.deltaB : tape.deltaA
            }
        }
    }

    /// Trainer's optimiser step writes through this.
    mutating func withMutableParameters<R>(_ body: (UnsafeMutableBufferPointer<Float>) -> R) -> R {
        parameters.withUnsafeMutableBufferPointer { body($0) }
    }

    // MARK: Files

    /// What a net file holds besides the weights.
    struct Saved: Sendable {
        let net: TinyNet
        /// Samples the net was trained on (the caller's count, e.g. SampleStore.totalAppended).
        let sampleCount: UInt64
        /// Calibrated thresholds, holdout metrics, …
        let extras: [String: Float]

        /// `sampleCount` as an Int (a file's value past Int.max must not trap the conversion).
        var samples: Int { Int(clamping: sampleCount) }
    }

    /// A count stored as a Float extra, as an Int in 0…2³¹ (nil, NaN: `fallback`): a file's
    /// huge value must not trap `Int(_:)`.
    static func count(_ value: Float?, fallback: Int = 0) -> Int {
        guard let value, value.isFinite else { return fallback }
        return Int(min(max(value, 0), 2_147_483_648))
    }

    enum FileError: Error {
        case notFinite, badExtras
    }

    /// File format, all little-endian:
    ///   "KTNN" magic, UInt32 format version (1), UInt32 schema version (the caller's
    ///   feature layout), UInt32 layer-size count n, n × UInt32 sizes, UInt64 sample count,
    ///   UInt32 extras count, per extra (UInt16 UTF-8 key length, key, Float32 value),
    ///   UInt32 parameter count, Float32 parameters, UInt32 FNV-1a of everything before it.
    /// Net A's file is 5,432 bytes, Net B's 6,336, plus 6 bytes and the key per extra.
    static let magic: UInt32 = 0x4E4E_544B // "KTNN" read as little-endian bytes
    static let formatVersion: UInt32 = 1
    /// Bounds a file is checked against before anything is allocated from its contents.
    static let maxExtras = 64, maxKeyBytes = 255, maxFileBytes = 1 << 20

    /// The encoded file. Throws for non-finite weights or extras that don't fit the format
    /// (more than 64, a key over 255 UTF-8 bytes, a non-finite value).
    func encoded(schemaVersion: UInt32, sampleCount: UInt64, extras: [String: Float] = [:]) throws -> Data {
        guard isFinite else { throw FileError.notFinite }
        guard extras.count <= Self.maxExtras,
              extras.allSatisfy({ $0.key.utf8.count <= Self.maxKeyBytes && $0.value.isFinite }) else { throw FileError.badExtras }
        var data = Data()
        data.reserveCapacity(64 + 4 * parameters.count + extras.count * 24)
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        put(Self.magic)
        put(Self.formatVersion)
        put(schemaVersion)
        put(UInt32(sizes.count))
        for size in sizes { put(UInt32(size)) }
        put(sampleCount)
        put(UInt32(extras.count))
        for key in extras.keys.sorted() {
            let bytes = Array(key.utf8)
            put(UInt16(bytes.count))
            data.append(contentsOf: bytes)
            put(extras[key]!.bitPattern)
        }
        put(UInt32(parameters.count))
        for value in parameters { put(value.bitPattern) }
        put(data.withUnsafeBytes { Self.checksum($0) })
        return data
    }

    /// Writes atomically (a temporary file renamed over the old one), creating the folder.
    func write(to url: URL, schemaVersion: UInt32, sampleCount: UInt64, extras: [String: Float] = [:]) throws {
        let data = try encoded(schemaVersion: schemaVersion, sampleCount: sampleCount, extras: extras)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// The net in `url`, or nil when it is missing, unreadable, larger than 1 MB, or fails
    /// `decode`.
    static func load(contentsOf url: URL, schemaVersion: UInt32, sizes: [Int]) -> Saved? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= maxFileBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        return decode(data, schemaVersion: schemaVersion, sizes: sizes)
    }

    /// Nil (never a trap, never a misread) for a wrong magic or format version, a schema
    /// version or sizes other than the caller expects, a truncated or oversized file, a bad
    /// checksum, or a non-finite weight or extra.
    static func decode(_ data: Data, schemaVersion: UInt32, sizes expected: [Int]) -> Saved? {
        guard data.count >= 8, data.count <= maxFileBytes else { return nil }
        return data.withUnsafeBytes { raw -> Saved? in
            let body = UnsafeRawBufferPointer(rebasing: raw[0..<(raw.count - 4)])
            var reader = Reader(bytes: body)
            guard raw.loadUnaligned(fromByteOffset: raw.count - 4, as: UInt32.self).littleEndian == checksum(body),
                  reader.u32() == magic, reader.u32() == formatVersion, reader.u32() == schemaVersion,
                  let layerCount = reader.u32(), Int(layerCount) == expected.count else { return nil }
            for size in expected { guard reader.u32().map(Int.init) == size else { return nil } }
            guard let sampleCount = reader.u64(), let extraCount = reader.u32(), extraCount <= maxExtras else { return nil }
            var extras: [String: Float] = [:]
            for _ in 0..<extraCount {
                guard let length = reader.u16(), let keyBytes = reader.bytes(Int(length)),
                      let key = String(bytes: keyBytes, encoding: .utf8),
                      let bits = reader.u32(), Float(bitPattern: bits).isFinite else { return nil }
                extras[key] = Float(bitPattern: bits)
            }
            let count = parameterCount(sizes: expected)
            guard reader.u32().map(Int.init) == count, reader.remaining == 4 * count else { return nil }
            var parameters = [Float](repeating: 0, count: count)
            for i in 0..<count { parameters[i] = Float(bitPattern: reader.u32()!) }
            guard let net = TinyNet(sizes: expected, parameters: parameters) else { return nil }
            return Saved(net: net, sampleCount: sampleCount, extras: extras)
        }
    }

    /// FNV-1a (32 bit) of `bytes`, starting from `seed`: the files' integrity check (a torn
    /// or bit-flipped file is rejected, not misread). Not cryptographic; it doesn't need to be.
    static func checksum(_ bytes: UnsafeRawBufferPointer, seed: UInt32 = 0x811C_9DC5) -> UInt32 {
        var hash = seed
        for byte in bytes { hash = (hash ^ UInt32(byte)) &* 0x0100_0193 }
        return hash
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var position = 0
        var remaining: Int { bytes.count - position }

        mutating func bytes(_ count: Int) -> UnsafeRawBufferPointer? {
            guard count <= remaining else { return nil }
            defer { position += count }
            return UnsafeRawBufferPointer(rebasing: bytes[position..<(position + count)])
        }
        mutating func read<T: FixedWidthInteger>(_: T.Type) -> T? {
            guard let b = bytes(MemoryLayout<T>.size) else { return nil }
            return T(littleEndian: b.loadUnaligned(as: T.self))
        }
        mutating func u16() -> UInt16? { read(UInt16.self) }
        mutating func u32() -> UInt32? { read(UInt32.self) }
        mutating func u64() -> UInt64? { read(UInt64.self) }
    }

    // MARK: Randomness

    /// SplitMix64: a tiny, fast, seedable PRNG with the same sequence on every machine
    /// (the system generator can't be seeded). Weight init, Trainer's shuffles, test data.
    struct Random: RandomNumberGenerator, Sendable {
        private var state: UInt64
        init(seed: UInt64) { state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        /// Uniform in [0, 1) with 24 random bits (every value exactly representable).
        mutating func nextFloat() -> Float { Float(next() >> 40) * (1 / 16_777_216) }
    }
}
