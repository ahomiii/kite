import AppKit

/// One launch read. Only its serial queue touches the result. The first caller
/// waits for any remaining work and takes ownership, including a failed read.
final class LaunchRead<Value: Sendable>: @unchecked Sendable {
    private let queue = DispatchQueue(label: "kite.launch.read", qos: .userInitiated)
    private var result: Value?

    init(_ read: @escaping @Sendable () -> Value?) {
        queue.async { self.result = read() }
    }

    func take() -> Value? {
        queue.sync {
            defer { result = nil }
            return result
        }
    }
}

/// Launch work that can run on another core while AppKit starts up.
///
/// From `main` to `applicationDidFinishLaunching` the main thread spends ~80 ms in
/// AppKit, most of it waiting (window server, LaunchServices), while the other cores
/// are idle. Profiled on the launch path, the main thread later spends:
///
/// - ~12–15 ms rendering the chrome's SF Symbol masks (`SymbolImages.mask`) before the
///   first window can be drawn;
/// - ~9 ms in a LaunchServices query (`-[NSWorkspace URLsForApplicationsToOpenURL:]`,
///   WebKit asks whether Kite is a web browser) when the first data store is created.
///
/// Both start on a background queue at `main`: the symbol masks the last launch drew
/// (recorded below), then the same LaunchServices query, which leaves LaunchServices'
/// caches warm for WebKit's (~3 ms instead of ~9). Nothing on screen depends on it:
/// the main thread uses a warmed mask if it is there and draws it itself otherwise,
/// exactly as before. (Warming CoreText's font list for WebKit's ~20 ms font scan in
/// the first page load didn't help: WebKit's scan is not cached. Pages now get the
/// system's fonts only, which skips that scan: see `Features.configure`.)
enum LaunchWarmup {
    /// A symbol mask and the symbol's size in points (what `SymbolImages.mask` returns).
    struct Mask: @unchecked Sendable {
        let image: CGImage
        let size: NSSize
    }

    private struct Key: Codable, Hashable {
        var name: String
        var size: Double
        var weight: Double
        var scale: Double
        var text: String { SymbolImages.maskKey(name, size: CGFloat(size), weight: NSFont.Weight(CGFloat(weight)), scale: CGFloat(scale)) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var warmed: [String: Mask] = [:]
    /// Masks the main thread asked for during this launch (recorded until `save`).
    nonisolated(unsafe) private static var used: [Key] = []
    nonisolated(unsafe) private static var usedSet: Set<Key> = []
    nonisolated(unsafe) private static var loaded: [Key] = []
    nonisolated(unsafe) private static var recording = true

    /// Benchmarks can switch it off for A/B runs (`KITE_BENCH=1 KITE_BENCH_WARMUP=0`).
    private static let enabled: Bool = {
        !(Bench.enabled && ProcessInfo.processInfo.environment["KITE_BENCH_WARMUP"] == "0")
    }()

    /// Bench A/B switch for the Writing Tools preload (`KITE_BENCH=1 KITE_BENCH_WARMUP_WT=0`).
    private static let writingToolsEnabled: Bool = {
        !(Bench.enabled && ProcessInfo.processInfo.environment["KITE_BENCH_WARMUP_WT"] == "0")
    }()

    private static var fileURL: URL { AppPaths.caches.appendingPathComponent("LaunchSymbols.plist") }

    /// Called first thing in `main` (after the user defaults are chosen).
    static func start(headless: Bool) {
        guard enabled else { recording = false; return }
        // Side by side: drawing the first symbol waits until AppKit is up on the main
        // thread, so whatever comes after it is ready only once AppKit has already needed it.
        let queue = DispatchQueue.global(qos: .userInteractive)
        queue.async {
            if !headless { warmSymbols() }
            // LaunchServices: WebKit asks which apps open http: when it creates the first data store.
            // (After the symbols: a query made before AppKit has checked in with it warms less.)
            if let url = URL(string: "http:") { _ = NSWorkspace.shared.urlsForApplications(toOpen: url) }
        }
        guard !headless else { return }
        // The first WKWebView collects the screens' properties for the GPU process on the main
        // thread, and its first OpenGL renderer query loads the renderer plugins.
        queue.async { warmRendererInfo() }
        // The first window's title and buttons need the system font, whose first use in a
        // process builds CoreText's font registry (~2 ms).
        queue.async { _ = NSFont.systemFont(ofSize: 13).boundingRectForFont }
        // The colorful sidebar's color maps (off by default).
        if UserDefaults.standard.bool(forKey: "arcColorfulSidebar") || UserDefaults.standard.string(forKey: ArcSidebarColor.key) == ArcSidebarColor.page.rawValue {
            ArcGlassMap.warm()
        }
        // AppKit soft-links the Writing Tools UI library the first time a window updates its
        // text input context (`+[NSTextInputContext initialize]`, right after the first
        // window is ordered in): ~10 ms of main thread while the first page starts and
        // before the menu bar (shortcuts) is installed. Loaded here, AppKit finds it loaded.
        if writingToolsEnabled {
            queue.async { _ = dlopen("/System/Library/PrivateFrameworks/WritingToolsUI.framework/WritingToolsUI", RTLD_LAZY) }
        }
    }

    /// The first connection to the window server takes ~50 ms, nearly all of it waiting, and the
    /// background queues above ask for it too. The main thread makes WebKit's process pool meanwhile
    /// (~20 ms, needed by every launch); it used to after the first window was on screen, before the first
    /// page could load and a click could be handled. (Starting the first page's web content process here as
    /// well doesn't help: it can't go on before the main thread is back in its run loop.)
    @MainActor static func startWebKit() {
        guard Profiles.acquireInstanceLock() else { return }   // else this process is about to quit
        LoginSync.shared.preloadState()
        _ = WebEngine.shared
    }

    /// `Preferences.restoreSession` (on by default), readable before its defaults are registered.
    static var restoresSession: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "restoreSession") == nil || defaults.bool(forKey: "restoreSession")
    }

    /// WebKit's `collectScreenProperties` (the first `WKWebView`'s `ensureGPUProcess`) asks
    /// OpenGL for each display's renderer (`CGLQueryRendererInfo`, for the GPU's registry ID).
    /// The first query in a process loads and initializes the renderer plugins: ~10–20 ms of
    /// main thread before the first page can load. The same query here leaves them loaded;
    /// WebKit's own query then only reads them. Looked up at run time: nothing links OpenGL.
    private static func warmRendererInfo() {
        typealias Query = @convention(c) (UInt32, UnsafeMutablePointer<OpaquePointer?>, UnsafeMutablePointer<Int32>) -> Int32
        typealias Describe = @convention(c) (OpaquePointer, Int32, Int32, UnsafeMutablePointer<Int32>) -> Int32
        typealias Destroy = @convention(c) (OpaquePointer) -> Int32
        typealias DisplayMask = @convention(c) (UInt32) -> UInt32
        guard let gl = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_LAZY | RTLD_GLOBAL),
              let query = dlsym(gl, "CGLQueryRendererInfo"), let describe = dlsym(gl, "CGLDescribeRenderer"),
              let destroy = dlsym(gl, "CGLDestroyRendererInfo"),
              let mask = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGDisplayIDToOpenGLDisplayMask") else { return }
        var info: OpaquePointer?
        var count: Int32 = 0
        let displayMask = unsafeBitCast(mask, to: DisplayMask.self)(CGMainDisplayID())
        guard unsafeBitCast(query, to: Query.self)(displayMask, &info, &count) == 0, let info else { return }
        var value: Int32 = 0
        if count > 0 { _ = unsafeBitCast(describe, to: Describe.self)(info, 0, 140 /* kCGLRPRegistryIDLow */, &value) }
        _ = unsafeBitCast(destroy, to: Destroy.self)(info)
    }

    private static func warmSymbols() {
        guard let data = try? Data(contentsOf: fileURL),
              let keys = try? PropertyListDecoder().decode([Key].self, from: data), !keys.isEmpty else { return }
        lock.withLock { loaded = keys }
        for key in keys.prefix(200) {
            let weight = NSFont.Weight(CGFloat(key.weight))
            guard let image = SymbolImages.makeSymbol(key.name, size: CGFloat(key.size), weight: weight),
                  let mask = SymbolImages.render(image.size, scale: CGFloat(key.scale), { image.draw(in: NSRect(origin: .zero, size: image.size)) })
            else { continue }
            let text = key.text
            lock.withLock { warmed[text] = Mask(image: mask, size: image.size) }
        }
    }

    /// Masks taken warm / drawn on the main thread while recording (benchmarks report them).
    nonisolated(unsafe) private(set) static var hits = 0
    nonisolated(unsafe) private(set) static var misses = 0

    /// The warmed mask for `key`, if the background queue has drawn it (taken: the caller caches it).
    static func takeMask(_ key: String) -> Mask? {
        lock.withLock {
            let mask = warmed.removeValue(forKey: key)
            if recording { if mask == nil { misses += 1 } else { hits += 1 } }
            return mask
        }
    }

    /// The main thread drew or used a mask: remembered for the next launch.
    static func noteMask(_ name: String, size: CGFloat, weight: NSFont.Weight, scale: CGFloat) {
        lock.withLock {
            guard recording else { return }
            let key = Key(name: name, size: Double(size), weight: Double(weight.rawValue), scale: Double(scale))
            if usedSet.insert(key).inserted { used.append(key) }
        }
    }

    /// After launch (or at quit, whichever is first): stops recording, drops unused warm
    /// masks and writes this launch's set for the next one (only when it changed).
    static func finish(sync: Bool = false) {
        FaviconStore.endReadAhead()
        let (keys, changed): ([Key], Bool) = lock.withLock {
            guard recording else { return ([], false) }
            recording = false
            warmed.removeAll()
            let snapshot = used
            let diff = used != loaded
            usedSet.removeAll()
            loaded.removeAll()
            #if !DEBUG
            used.removeAll()
            #endif
            return (snapshot, diff)
        }
        guard enabled, changed, !keys.isEmpty else { return }
        let url = fileURL
        let write: @Sendable () -> Void = {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            if let data = try? encoder.encode(keys) { try? data.write(to: url, options: .atomic) }
        }
        if sync { write() } else { DispatchQueue.global(qos: .utility).async(execute: write) }
    }

    #if DEBUG
    /// Self-tests: masks recorded during this launch, and where they are saved.
    static var recordedCountForTesting: Int { lock.withLock { used.count } }
    static var fileURLForTesting: URL { fileURL }
    static func savedKeysForTesting() -> [String] {
        guard let data = try? Data(contentsOf: fileURL), let keys = try? PropertyListDecoder().decode([Key].self, from: data) else { return [] }
        return keys.map(\.text)
    }
    #endif
}
