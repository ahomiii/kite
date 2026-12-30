import CryptoKit
import Foundation
import os

let blockerLog = Logger(subsystem: "BlockerKit", category: "blocker")

/// Hands malloc's free pages back to the system after heavy work (a list compile, an
/// engine build, an update's conversion) and records the footprint before and after, so
/// an app without the worker process (iOS) can see what stays (`ContentBlocker.reliefLog`).
public enum MemoryRelief {
    public struct Entry: Sendable {
        public var label: String
        /// Physical footprint (what jetsam counts), MB, before and after the relief.
        public var before: Double
        public var after: Double
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [Entry] = []

    /// The reliefs so far (at most 64, oldest first).
    public static var log: [Entry] { lock.withLock { entries } }

    static func relieve(_ label: String) {
        let before = footprintMegabytes()
        malloc_zone_pressure_relief(nil, 0)
        let entry = Entry(label: label, before: before, after: footprintMegabytes())
        lock.withLock {
            entries.append(entry)
            if entries.count > 64 { entries.removeFirst() }
        }
    }

    public static func footprintMegabytes() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}

/// Where BlockerKit keeps its files. Everything is derived from two folders: the
/// bundled, read-only `Blocker` resources and a writable folder inside the app's
/// Application Support directory.
struct BlockerPaths: Sendable {
    /// `<app>.app/Contents/Resources/Blocker` (or an override for tests).
    let resources: URL
    /// `<appSupport>/BlockerKit`.
    let root: URL

    var ruleListStore: URL { root.appendingPathComponent("ContentRuleLists", isDirectory: true) }
    var engines: URL { root.appendingPathComponent("Engines", isDirectory: true) }
    /// Memory-mapped tables built from the lists: generic element hiding (`GenericIndexFile`)
    /// and popup rules (`PopupRuleTable`), one set per rule set.
    var mapped: URL { root.appendingPathComponent("Mapped", isDirectory: true) }
    var lists: URL { root.appendingPathComponent("Lists", isDirectory: true) }
    var activeRules: URL { root.appendingPathComponent("active.json") }
    var allowlist: URL { root.appendingPathComponent("allowlist.json") }
    var updateState: URL { lists.appendingPathComponent("state.json") }
    var updateLock: URL { lists.appendingPathComponent(".update.lock") }

    func url(for source: RuleSource) -> URL {
        switch source.location {
        case .bundle: resources.appendingPathComponent(source.path)
        case .support: root.appendingPathComponent(source.path)
        }
    }
}

/// One rule file, bundled or downloaded, identified by the SHA-256 of its
/// uncompressed contents so that nothing has to be hashed at launch.
struct RuleSource: Codable, Sendable, Hashable {
    enum Location: String, Codable, Sendable { case bundle, support }
    var location: Location
    /// Relative to `BlockerPaths.resources` or `BlockerPaths.root`.
    var path: String
    var sha256: String
}

/// The rules currently in use. Persisted (as `active.json`) only once downloaded
/// rules replace the bundled ones.
struct ActiveRules: Codable, Sendable, Equatable {
    /// 2: components and sharded lists. 3: generic element hiding outside WebKit's lists
    /// (`generic`). Older files decode as 1.
    /// 4: uBlock Origin syntax adapted before conversion (`UblockSyntax`), exact `$badfilter`.
    /// 5: `$redirect` stand-ins first in every shard, `$removeparam` as a list of its own (`RedirectRules`).
    /// 6: uBlock Origin's rules name its own scriptlets (`ubo:<name>`); one request rewriter on
    /// YouTube (`RuleBuilder.YouTubeScripts`). A download of an older format yields to the bundled rules.
    static let currentFormat = 6

    struct NativeGroup: Codable, Sendable, Equatable {
        /// 1-based shard within its component.
        var group: Int
        var source: RuleSource
        var rules: Int
        /// The shard's popup-relevant rules (see `PopupRuleExtraction`).
        var popup: RuleSource?
        /// `FilterCatalog.ads` (nil in format 1 files) or `FilterCatalog.cookies`.
        var component: String?

        var componentName: String { component ?? FilterCatalog.ads }
    }
    var native: [NativeGroup]
    /// Advanced rules of the `ads` component (plus `additionalAdvancedRules`).
    var advanced: RuleSource
    /// Advanced rules of the other components (`cookies`).
    var componentAdvanced: [String: RuleSource]?
    /// Component → generic element hiding index (`GenericCosmeticIndex` JSON).
    var generic: [String: RuleSource]?
    var origin: String
    var updated: Date?
    var format: Int?

    init(native: [NativeGroup], advanced: RuleSource, componentAdvanced: [String: RuleSource]? = nil,
         generic: [String: RuleSource]? = nil, origin: String, updated: Date?, format: Int? = ActiveRules.currentFormat) {
        self.native = native
        self.advanced = advanced
        self.componentAdvanced = componentAdvanced
        self.generic = generic
        self.origin = origin
        self.updated = updated
        self.format = format
    }

    /// Component → advanced rules, `ads` included.
    var advancedByComponent: [String: RuleSource] {
        var all = componentAdvanced ?? [:]
        all[FilterCatalog.ads] = advanced
        return all
    }

    var advancedSources: [RuleSource] { Array(advancedByComponent.values) + Array((generic ?? [:]).values) }

    func nativeIdentifier(_ group: NativeGroup) -> String {
        let component = group.componentName
        let prefix = component == FilterCatalog.ads ? "blockerkit.g\(group.group)" : "blockerkit.\(component).g\(group.group)"
        return Self.compiledIdentifier(prefix, sha256: group.source.sha256)
    }

    /// `.m4`: compiled with RuleBuilder.mergedSiteExceptions, MethodTriggers, HidingIndex and HostUnions applied (older compiled
    /// forms block until the new ones are ready, then they are pruned).
    /// `.v13`: rewritten for a WebKit older than Safari 26's (LegacyTriggers); never reused by a newer one.
    static func compiledIdentifier(_ prefix: String, sha256: String) -> String {
        "\(prefix).\(sha256.prefix(24)).\(HidingIndex.version)" + (LegacyTriggers.needed ? ".v13" : "")
    }
}

/// `Resources/Blocker/manifest.json`, written by `scripts/blocker-build-data.sh`.
struct BundledManifest: Decodable, Sendable {
    struct Part: Decodable, Sendable {
        let file: String
        let sha256: String
    }
    struct File: Decodable, Sendable {
        let file: String
        let popup: Part?
        let sha256: String
        let bytes: Int
        let rules: Int?
        let group: Int?
        let component: String?
        let version: String?
    }
    let format: Int
    /// When the bundled lists were built (format 2). A download older than this is replaced by them.
    let generated: Date?
    let native: [File]
    let advanced: File
    /// Format 2: advanced rules of the other components (`cookies`).
    let componentAdvanced: [String: File]?
    /// Format 3: generic element hiding index per component.
    let generic: [String: File]?
    let scriptlets: File
    let extendedCss: File
    /// The list that blocks while the others compile for the first time (`StarterList`).
    let starter: File?
    struct ListInfo: Decodable, Sendable {
        let id: String
        let bytes: Int?
    }
    /// The lists the bundled data was built from (format 4 adds their sizes).
    let lists: [ListInfo]?

    var listSizes: [String: Int] {
        Dictionary((lists ?? []).compactMap { info in info.bytes.map { (info.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    static func load(from resources: URL) throws -> BundledManifest {
        let data = try Data(contentsOf: resources.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder.blocker.decode(BundledManifest.self, from: data)
        guard (1...ActiveRules.currentFormat).contains(manifest.format) else {
            throw BlockerError("Unsupported Blocker/manifest.json format \(manifest.format)")
        }
        return manifest
    }

    var activeRules: ActiveRules {
        ActiveRules(
            native: native.enumerated().map { index, file in
                ActiveRules.NativeGroup(group: file.group ?? index + 1,
                                        source: RuleSource(location: .bundle, path: file.file, sha256: file.sha256),
                                        rules: file.rules ?? 0,
                                        popup: file.popup.map { RuleSource(location: .bundle, path: $0.file, sha256: $0.sha256) },
                                        component: file.component)
            },
            advanced: RuleSource(location: .bundle, path: advanced.file, sha256: advanced.sha256),
            componentAdvanced: componentAdvanced?.mapValues { RuleSource(location: .bundle, path: $0.file, sha256: $0.sha256) },
            generic: generic?.mapValues { RuleSource(location: .bundle, path: $0.file, sha256: $0.sha256) },
            origin: "bundled", updated: generated, format: format)
    }
}

struct BlockerError: LocalizedError, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    var description: String { message }
}

enum DataCodec {
    /// Reads a rule file; `.lzma` and `.lzfse` files are decompressed.
    static func read(_ url: URL) throws -> Data {
        let raw = try Data(contentsOf: url, options: .mappedIfSafe)
        switch url.pathExtension {
        case "lzma": return try (raw as NSData).decompressed(using: .lzma) as Data
        case "lzfse": return try (raw as NSData).decompressed(using: .lzfse) as Data
        default: return raw
        }
    }

    static func readString(_ url: URL) throws -> String {
        String(decoding: try read(url), as: UTF8.self)
    }

    /// Writes LZFSE: about 9x smaller than JSON and decompresses at ~1 GB/s.
    static func writeCompressed(_ data: Data, to url: URL) throws {
        try ((data as NSData).compressed(using: .lzfse) as Data).write(to: url, options: .atomic)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension JSONEncoder {
    static let blocker: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

extension JSONDecoder {
    static let blocker: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Monotonic milliseconds, for the timings BlockerKit reports.
func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
    let duration = ContinuousClock.now - start
    return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}
