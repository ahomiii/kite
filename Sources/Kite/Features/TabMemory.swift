import AppKit
import WebKit

/// A tab's memory for its hover card (Chrome's "Memory usage: 312 MB"): the physical footprint
/// of the web content process showing it, read the way the Task Manager reads it
/// (`TaskManager.webProcessID`, `TaskManager.usage`). Popups share their opener's process, so
/// they show the same number, as in the Task Manager. A Chromium tab counts its page's process
/// and those of its cross-site frames (`ChromiumProcesses`).
///
/// Read off the main thread on a utility queue and cached per process (per tab in Chromium): a value is
/// at most `refreshInterval` old before it is read again, and one read per process runs at a time.
@MainActor
enum TabMemory {
    enum Reading: Equatable {
        /// The tab sleeps: it has no web content process.
        case asleep
        /// Awake, but the number is not known yet (its process is starting, or the first read is under way).
        case pending
        case bytes(UInt64)
    }

    static let refreshInterval: TimeInterval = 3

    /// Where a tab's memory is read from.
    private enum Source: Hashable {
        case process(pid_t)
        /// A Chromium tab, by the engine's tab id: its processes are asked for at each read, as a navigation may change them.
        case chromium(Int32)
    }

    private static var cache: [Source: (bytes: UInt64, at: TimeInterval)] = [:]
    private static var waiting: [Source: [@MainActor (UInt64?) -> Void]] = [:]
    private static let queue = DispatchQueue(label: "com.arturberkovics.kite.tabmemory", qos: .utility)

    /// What to show for `tab` now. When the cached number is missing or older than
    /// `refreshInterval`, a new one is read in the background and handed to `updated` (on the
    /// main thread) if it differs from what was returned.
    static func reading(for tab: Tab, updated: @escaping @MainActor (Reading) -> Void) -> Reading {
        guard tab.isLive, let webView = tab.webView else { return .asleep }
        guard let source = source(of: webView) else { return .pending }
        let now = ProcessInfo.processInfo.systemUptime
        let cached = cache[source]
        let shown: Reading = cached.map { .bytes($0.bytes) } ?? .pending
        if cached.map({ now - $0.at >= refreshInterval }) ?? true {
            read(source) { bytes in
                let fresh: Reading = bytes.map { .bytes($0) } ?? .pending
                if fresh != shown { updated(fresh) }
            }
        }
        return shown
    }

    /// "312 MB", "1.2 GB" (the Task Manager's format).
    static func format(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    private static func source(of webView: WKWebView) -> Source? {
        #if DEBUG
        if let override = pidOverride { return override(webView).map(Source.process) }
        #endif
        if let chromium = webView as? ChromiumWebView { return chromium.page.tabId.map(Source.chromium) }
        return TaskManager.webProcessID(webView).map(Source.process)
    }

    private static func read(_ source: Source, _ done: @escaping @MainActor (UInt64?) -> Void) {
        if waiting[source] != nil { waiting[source]?.append(done); return }
        waiting[source] = [done]
        #if DEBUG
        reads += 1
        #endif
        switch source {
        case .process(let pid): measure([pid], for: source)
        case .chromium(let tab):
            Task { @MainActor in measure(await ChromiumProcesses.current()[tab] ?? [], for: source) }
        }
    }

    private static func measure(_ pids: [pid_t], for source: Source) {
        #if DEBUG
        let footprint = footprintOverride
        #endif
        queue.async {
            #if DEBUG
            let sizes = pids.compactMap { pid in footprint.map { $0(pid) } ?? TaskManager.usage(of: pid)?.footprint }
            #else
            let sizes = pids.compactMap { TaskManager.usage(of: $0)?.footprint }
            #endif
            let bytes: UInt64? = sizes.isEmpty ? nil : sizes.reduce(0, +)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let bytes {
                        cache[source] = (bytes, ProcessInfo.processInfo.systemUptime)
                    } else {
                        cache[source] = nil   // the process is gone
                    }
                    if cache.count > 256 {
                        let cutoff = ProcessInfo.processInfo.systemUptime - 60
                        cache = cache.filter { $0.value.at > cutoff }
                    }
                    let callbacks = waiting.removeValue(forKey: source) ?? []
                    for callback in callbacks { callback(bytes) }
                }
            }
        }
    }

    #if DEBUG
    /// Self-tests: pretend process ids and footprints; count background reads.
    static var pidOverride: ((WKWebView) -> pid_t?)?
    nonisolated(unsafe) static var footprintOverride: (@Sendable (pid_t) -> UInt64?)?
    private(set) static var reads = 0
    static func resetForTesting() { cache = [:]; waiting = [:]; reads = 0 }
    #endif
}
