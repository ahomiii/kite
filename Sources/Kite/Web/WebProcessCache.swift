import AppKit
import WebKit

/// WebKit's web process cache (`_WKProcessPoolConfiguration.usesWebProcessCache`, Safari-style
/// pools have it on): when a page closes or leaves its site, its web content process is kept per
/// site (registrable domain), suspended after 30 s, and the next page of that site takes it back
/// with its memory caches, compiled scripts and fonts warm, instead of launching a process
/// (60–230 ms). WebKit keeps up to min(RAM / 256 MB, 32) for 30 min, never under memory pressure,
/// and empties it 5 min after the app resigns active.
///
/// Kite's trim on top: at most `maxProcesses`, each at most `lifetime` (WebKit's own per-process
/// timer), emptied on memory pressure and after a tab sleeps (a slept tab's memory must really
/// come back).
///
/// Off by default (`-KiteProcessCache YES` turns it on). Measured (EngineSelfTest, docs/performance.md):
/// a closed tab's process stays at its full size (32 MB for a small test page) for 30 s, then 11 MB
/// suspended, for up to `lifetime`, where without the cache it exits at once; reopening its site saved
/// ~35 ms of a 290 ms simulated load. Higher memory for a small gain: not shipped.
@MainActor
enum WebProcessCache {
    nonisolated static let enabled = LaunchArguments.bool("KiteProcessCache")
    /// Kite's cap: above it, the whole cache is emptied (WebKit has no per-process eviction SPI).
    static let maxProcesses = 3
    /// How long WebKit keeps a cached process (its default: 30 min).
    static let lifetime: TimeInterval = 10 * 60

    private static weak var pool: WKProcessPool?
    private static var pressure: DispatchSourceMemoryPressure?
    private static var trimScheduled = false
    private static var sleptSinceTrim = false

    /// WebEngine made the shared pool.
    static func configure(_ pool: WKProcessPool) {
        self.pool = pool
        guard enabled else { return }
        let selector = NSSelectorFromString("_setCachedProcessLifetimeForTesting:")
        if let method = class_getInstanceMethod(WKProcessPool.self, selector) {
            typealias Setter = @convention(c) (AnyObject, Selector, Double) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(pool, selector, lifetime)
        }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { clear() } }
        source.resume()
        pressure = source
    }

    /// Processes in the cache now (0 without the SPI).
    static var size: Int {
        let selector = NSSelectorFromString("_processCacheSize")
        guard let pool, let method = class_getInstanceMethod(WKProcessPool.self, selector) else { return 0 }
        typealias Getter = @convention(c) (AnyObject, Selector) -> UInt
        return Int(unsafeBitCast(method_getImplementation(method), to: Getter.self)(pool, selector))
    }

    /// Empties the cache: every cached process exits.
    static func clear() {
        guard enabled, let pool else { return }
        let selector = NSSelectorFromString("_clearWebProcessCache")
        if pool.responds(to: selector) { pool.perform(selector) }
    }

    /// A page closed (`WebKitPrivate.closePage`): its process may have gone into the cache.
    static func pageClosed() { scheduleTrim() }

    /// A tab slept: what its process held must come back, so the cache is emptied.
    static func pageSlept() {
        guard enabled else { return }
        sleptSinceTrim = true
        scheduleTrim()
    }

    /// WebKit adds a process once its last page is gone, after the close message round trip.
    private static func scheduleTrim() {
        guard enabled, !trimScheduled else { return }
        trimScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                trimScheduled = false
                if sleptSinceTrim || size > maxProcesses { clear() }
                sleptSinceTrim = false
            }
        }
    }
}
