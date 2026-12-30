import AppKit
import WebKit

/// Benchmark hooks for scripts/bench-*.sh. Everything here is inert unless the
/// app was started with `KITE_BENCH=1`:
///
///   KITE_BENCH_LOG    file that receives "<milestone>\t<ms since process start>" lines (default: stderr)
///   KITE_BENCH_URLS   space-separated URLs opened as tabs of one fresh window; the first
///                     one ends up selected. Session restore and session saving are off.
///   KITE_PROFILE_DIR  or `-KiteDataDir <dir>` (AppPaths, also outside bench mode): support/cache directory
///   KITE_BENCH_SCENARIO  `ui`: after the first page loaded, times new tab / new window / preset switch /
///                     kite:// pages / a page load in a new tab (KITE_BENCH_PAGE) in-process;
///                     `sites`: loads KITE_BENCH_SITES (space-separated) one after another in the
///                     selected tab, twice (cold, then warm cache), and records each load.
///                     `loads`: typed address (same / other site), link click, back, forward,
///                     reload and a new tab on the local test pages (KITE_BENCH_PAGE), each timed
///                     to WebKit's first visually non-empty layout and to `load`;
///                     `history`: gives every tab a back list (for KITE_BENCH_SESSION=save).
///                     Results are "result\t<json>" lines in the log; "scenarioDone" ends it.
///   KITE_BENCH_SESSION `save`: the session is saved at quit; `restore`: the saved session is
///                     restored as at a normal launch (real Session.plist path, page states)
///   -KiteBenchPlain YES  web views with WebKit's defaults + Safari's user agent only (reference)
///   -KiteBenchActive YES the (off-screen) window tells WebKit it is the key window, as in front of a user:
///                     WebKit's opportunistic garbage collection only runs in such a page
///   KITE_BENCH_STALLS=<seconds>  posts an event to the app every few milliseconds that long and records
///                     when the first one was handled (`firstEvent`: the window is usable), the longest wait
///                     (`eventLatencyMax`), and the waits over 8 ms (`stallTotal`, "stall <at> <ms>" lines)
///   SIGUSR1           sleep (discard) every background tab, like TabLifecycle does after idle time
///   SIGUSR2           run the memory-pressure-warning handler
///   SIGTERM           quit normally (NSApp.terminate)
///
/// Web content uses a separate persistent data store (fixed identifier), so a
/// benchmark never touches the user's cookies or caches. scripts/bench-*.sh
/// always add `-KiteBackground YES`, so benchmark windows stay off-screen and
/// the app never takes focus.
@MainActor
enum Bench {
    #if DEBUG || KITE_BENCH
    nonisolated static let enabled = ProcessInfo.processInfo.environment["KITE_BENCH"] == "1"
    #else
    /// Shipping builds have no benchmark mode (scripts/bench/common.sh builds with
    /// `-DKITE_BENCH`): `KITE_BENCH=1` would turn session saving off, add signal handlers
    /// and, with `KITE_BENCH_SESSION=save`, write private windows into the real session.
    nonisolated static let enabled = false
    #endif
    /// Bench scenarios: the app put a frame on screen ahead of slow work (showSelectionFirst).
    static var earlyFrame: (() -> Void)?

    /// `-KiteBenchPlain YES` (bench only): web views get WebKit's defaults plus Safari's
    /// user agent and none of Kite's additions (ad blocker, page scripts, message
    /// handlers): the reference for what WebKit itself costs, as Safari would load a page.
    static let plainWebView = enabled && LaunchArguments.bool("KiteBenchPlain")

    /// `-KiteBenchActive YES` (bench only).
    static let actsAsKey = enabled && LaunchArguments.bool("KiteBenchActive")

    /// `KITE_BENCH_SKIP=password,autofill,…` (bench only): Kite's page scripts left out of every new page, one by
    /// one, to see what each costs (WebEngine.configureFresh names them).
    static let skippedScripts: Set<String> = enabled
        ? Set((ProcessInfo.processInfo.environment["KITE_BENCH_SKIP"] ?? "").split(separator: ",").map(String.init)) : []

    /// Bench A/B switches for this round's navigation changes (`-KiteBenchNo<Name> YES`,
    /// e.g. `--kite nocover=$APP::-KiteBenchNoCover::YES`): false outside bench mode.
    static func off(_ name: String) -> Bool { enabled && LaunchArguments.bool("KiteBenchNo" + name) }

    /// Bench-only website data store, persistent like the real one.
    /// `KITE_BENCH_STORE_ID=<uuid>`: a store of its own, so builds compared side by side
    /// (scripts/research/xb) don't share cookies and cache.
    static let dataStore: WKWebsiteDataStore? = enabled
        ? WKWebsiteDataStore.kiteStore(forIdentifier: ProcessInfo.processInfo.environment["KITE_BENCH_STORE_ID"].flatMap(UUID.init(uuidString:))
                             ?? UUID(uuidString: "6B1D2C3A-0000-4000-8000-00000000BE4C")!) : nil

    private static var seen: Set<String> = []
    private static var sources: [DispatchSourceSignal] = []
    private static var occlusionObserver: NSObjectProtocol?

    /// Milliseconds since this process was created (includes dyld and static init).
    nonisolated static func millisecondsSinceProcessStart() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_un.__p_starttime
        var now = timeval()
        gettimeofday(&now, nil)
        return Double(now.tv_sec - start.tv_sec) * 1000 + Double(now.tv_usec - start.tv_usec) / 1000
    }

    /// KITE_BENCH_PAUSE=<seconds>: wait at `main` so a sampler (`sample <pid>`) can attach
    /// before the rest of launch runs (profiling only; timings of that run are meaningless).
    static func pauseForProfilerIfRequested() {
        guard enabled, let value = ProcessInfo.processInfo.environment["KITE_BENCH_PAUSE"], let seconds = Double(value) else { return }
        Thread.sleep(forTimeInterval: seconds)
    }

    /// Records a milestone once per run.
    static func mark(_ name: String) {
        guard enabled, seen.insert(name).inserted else { return }
        write("\(name)\t\(String(format: "%.2f", millisecondsSinceProcessStart()))\n")
    }

    /// KITE_BENCH_STALLS: how long a key press or click would wait while the app starts.
    static func measureStallsIfRequested() {
        guard enabled, let seconds = ProcessInfo.processInfo.environment["KITE_BENCH_STALLS"].flatMap(Double.init) else { return }
        let subtype: Int16 = 0x4B42, waiting = DispatchSemaphore(value: 0)
        var waits: [(at: Double, ms: Double)] = []
        _ = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
            guard event.subtype.rawValue == subtype else { return event }
            let posted = Double(event.data1) / 1000, now = millisecondsSinceProcessStart()
            if event.data2 == 0 { mark("firstEvent") } else { waits.append((posted, now - posted)) }
            if event.data2 < 0 {
                writeLine("eventLatencyMax\t\(String(format: "%.1f", waits.map(\.ms).max() ?? 0))")
                writeLine("stallTotal\t\(String(format: "%.1f", waits.map { max(0, $0.ms - 8) }.reduce(0, +)))")
                for wait in waits where wait.ms > 8 { writeLine("stall\t\(String(format: "%.0f %.1f", wait.at, wait.ms))") }
            }
            waiting.signal()
            return nil
        }
        let app = NSApplication.shared
        nonisolated(unsafe) let poster = app
        Thread.detachNewThread {
            let start = millisecondsSinceProcessStart()
            var index = 0
            while index >= 0 {
                let now = millisecondsSinceProcessStart()
                if now - start > seconds * 1000 { index = -1 }
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                  context: nil, subtype: subtype, data1: Int(now * 1000), data2: index) {
                    poster.postEvent(event, atStart: false)
                }
                waiting.wait()
                if index >= 0 { index += 1 }
                usleep(2000)
            }
        }
    }

    /// The rendering milestones web views report (`_webView:renderingProgressDidChange:` in
    /// TabWebDelegate): Kite needs the first visually non-empty layout (Tab's first paint);
    /// bench mode also marks the first page's layout, paint and meaningful paint, and
    /// BenchScenario times each navigation's first visually non-empty layout.
    static let renderingEvents: UInt = enabled ? 1 << 0 | 1 << 1 | 1 << 6 | 1 << 8 : WebKitPrivate.firstVisuallyNonEmptyLayout

    /// `_WKRenderingProgressEvents` reached by `webView`.
    static func renderingProgress(_ webView: WKWebView, _ events: UInt) {
        guard enabled else { return }
        if events & (1 << 0) != 0 { mark("firstLayout") }
        if events & (1 << 1) != 0 { mark("firstVisualLayout"); BenchScenario.didRender(webView) }
        if events & (1 << 6) != 0 { mark("firstPaint") }
        if events & (1 << 8) != 0 { mark("firstMeaningfulPaint") }
    }

    /// Appends a raw line to the bench log (BenchScenario results).
    static func writeLine(_ line: String) {
        guard enabled else { return }
        write(line + "\n")
    }

    private static func write(_ line: String) {
        if let path = ProcessInfo.processInfo.environment["KITE_BENCH_LOG"],
           let handle = FileHandle(forWritingAtPath: path) ?? {
               FileManager.default.createFile(atPath: path, contents: nil)
               return FileHandle(forWritingAtPath: path)
           }() {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    /// Replaces session restore in bench mode: one window with the requested tabs.
    /// `KITE_BENCH_SESSION=save`: the session is saved at quit (the "history" scenario gives
    /// every tab a back list first); `restore`: the saved session is restored as at a real launch.
    static func openWindow(_ delegate: AppDelegate) {
        let urls = (ProcessInfo.processInfo.environment["KITE_BENCH_URLS"] ?? "")
            .split(separator: " ").compactMap { URL(string: String($0)) }
        let controller: BrowserWindowController
        let restored = Int(ProcessInfo.processInfo.environment["KITE_BENCH_RESTORE_TABS"] ?? "") ?? 0
        let session = ProcessInfo.processInfo.environment["KITE_BENCH_SESSION"]
        if session != nil {
            SessionStore.shared.windowsProvider = { [weak delegate] in delegate?.windows.map(\.model.record) ?? [] }
        }
        if session == "restore" {
            delegate.restoreUserSession(openDefault: true)
            guard let first = delegate.windows.first else { return }
            controller = first
        } else if restored > 0, let first = urls.first {
            // Like a restored session of `restored` tabs (first one selected): only it loads.
            let records = (0..<restored).map { index in
                TabRecord(id: UUID(), kind: .normal, url: index == 0 ? first : URL(string: "https://site\(index).example/page"),
                          homeURL: nil, title: "Tab \(index)", state: nil, lastActive: nil)
            }
            let space = SpaceRecord(id: UUID(), name: "Space", icon: "", theme: .default, pinned: [], tabs: records,
                                    selected: records[0].id)
            let model = BrowserModel(record: WindowRecord(favorites: [], spaces: [space], currentSpace: 0, frame: nil))
            controller = delegate.openWindow(model: model)
        } else if urls.isEmpty {
            delegate.newWindow(nil)
            guard let front = delegate.windows.last else { return }
            controller = front
        } else {
            // Like session restore: the model exists before its window. The other
            // tabs are then opened (and loaded) one after another, as a user would.
            let model = BrowserModel(isPrivate: false)
            model.newTab(url: urls[0])
            controller = delegate.openWindow(model: model)
            for url in urls.dropFirst() { model.newTab(url: url) }
            if let first = model.stripTabs.first { model.select(first) }
        }
        mark("windowOrdered")
        if let window = controller.window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let window = note.object as? NSWindow, window.occlusionState.contains(.visible) else { return }
                    mark("windowVisible")
                }
            }
        }
        // No activation and no window level change: benchmarks run with
        // -KiteBackground YES so they never disturb the user.
        installSignals()
        BenchScenario.start(delegate, controller)
    }

    private static func installSignals() {
        let handlers: [(Int32, @MainActor () -> Void)] = [
            (SIGUSR1, { TabLifecycle.shared.sweep(olderThan: 0); mark("sleptTabs") }),
            (SIGUSR2, { TabLifecycle.shared.handleMemoryPressure(critical: false) }),
            (SIGTERM, { NSApp.terminate(nil) }),
        ]
        for (number, handler) in handlers {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { handler() } }
            source.resume()
            sources.append(source)
        }
    }
}
