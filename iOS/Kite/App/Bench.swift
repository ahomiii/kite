import UIKit
import WebKit

/// Benchmark hooks for `iOS/KitePerfTests` and `scripts/ios-bench-*.sh`. Inert unless the app
/// runs with `KITE_BENCH=1` (the perf tests set it through `launchEnvironment`):
///
///   KITE_BENCH_LOG       file that receives `mark\t<name>\t<ms since process start>`,
///                        `result\t<json>` and a final `done` line (the simulator shares the
///                        Mac's file system, so the test runner reads it)
///   KITE_BENCH_GROUPS    with KITE_BENCH_SESSION: that many tab groups, each holding the URLs
///   KITE_BENCH_SESSION   space-separated URLs written as the window's saved session before
///                        it is restored (every scene UIKit kept from the last launch): a
///                        launch then restores them as records and loads the selected one,
///                        the normal path. The first URL is selected.
///   KITE_BENCH_SCENARIO  `loads` / `memory` / `idle` (in-app, after the first frame; needs
///                        KITE_BENCH_BASE, the test runner's page server), see `BenchScenario`
///   KITE_BENCH_TABS      tabs for the memory scenario (default 5)
///
/// Launch marks (`Launch.mark`) are always compiled; the scenarios only in Debug and Bench
/// builds (`KITE_BENCH` compilation condition), so a Release app carries none of them.
@MainActor
enum Bench {
    static let environment = ProcessInfo.processInfo.environment
    #if DEBUG || KITE_BENCH
    static let enabled = environment["KITE_BENCH"] == "1"
    #else
    static let enabled = false   // a Release app never reads bench switches or writes a bench log
    #endif
    private static let logURL: URL? = environment["KITE_BENCH_LOG"].map { URL(fileURLWithPath: $0) }
    private static let lock = NSLock()

    /// Appends a line to the bench log (any thread).
    nonisolated static func write(_ line: String) {
        #if DEBUG || KITE_BENCH
        guard let url = ProcessInfo.processInfo.environment["KITE_BENCH_LOG"].map({ URL(fileURLWithPath: $0) }) else { return }
        lock.lock(); defer { lock.unlock() }
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
        #endif
    }

    /// Bench-only A/B switches (`KITE_BENCH_NO_<NAME>=1`), false outside bench runs.
    static func off(_ name: String) -> Bool { enabled && environment["KITE_BENCH_NO_" + name.uppercased()] == "1" }

    nonisolated static func result(_ fields: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        write("result\t" + text)
    }

    /// Called from `Features.installAll` (FeatureList): before the first scene connects.
    static func install() {
        #if DEBUG || KITE_BENCH
        guard enabled else { return }
        _ = logURL
        seedSession()
        Task { @MainActor in
            await WebEngine.shared.blocker.whenReady()
            Launch.mark("blockerReady")
        }
        var committed = false, painted = false, finished = false
        WebHooks.shared.didCommit.append { _ in if !committed { committed = true; Launch.mark("firstCommit") } }
        WebHooks.shared.firstPaint.append { _ in if !painted { painted = true; Launch.mark("firstPaint") } }
        WebHooks.shared.didFinish.append { _ in if !finished { finished = true; Launch.mark("firstFinish") } }
        BenchScenario.install()
        #endif
    }

    #if DEBUG || KITE_BENCH
    /// KITE_BENCH_SESSION: the saved session of every scene UIKit restores this launch.
    private static func seedSession() {
        guard let list = environment["KITE_BENCH_SESSION"], !list.isEmpty else { return }
        let urls = list.split(separator: " ").compactMap { URL(string: String($0)) }
        // KITE_BENCH_GROUPS=N: the URLs once per tab group, N groups (the first on screen).
        let groupCount = Int(environment["KITE_BENCH_GROUPS"] ?? "") ?? 0
        let groups = (0..<groupCount).map { TabGroup(id: UUID(), title: "Group \($0 + 1)") }
        let lists: [UUID?] = groups.isEmpty ? [nil] : groups.map(\.id)
        let tabs = lists.flatMap { group in
            urls.map { SessionStore.TabRecord(id: UUID(), url: $0, title: $0.host ?? "", state: nil, lastActive: Date(), group: group) }
        }
        let record = SessionStore.WindowRecord(tabs: tabs, selected: tabs.first?.id, groups: groups.isEmpty ? nil : groups,
                                               currentGroup: groups.first?.id)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(record) else { return }
        try? FileManager.default.createDirectory(at: SessionStore.directory, withIntermediateDirectories: true)
        for session in UIApplication.shared.openSessions {
            let name = session.persistentIdentifier.replacingOccurrences(of: "/", with: "_") + ".plist"
            try? data.write(to: SessionStore.directory.appendingPathComponent(name))
        }
        // UIKit sometimes starts with no saved scene (the last run was killed before it wrote
        // its scene list): the window it makes then gets the session (`seedNewScene`), instead
        // of a launch to the start page that never loads a page.
        if UIApplication.shared.openSessions.isEmpty { seedForNewScene = data }
        write("info\tseededScenes\t\(UIApplication.shared.openSessions.count)")
    }

    private static var seedForNewScene: Data?
    #endif

    /// Called by the scene delegate before it restores a scene's tabs (no-op outside bench runs).
    static func seedNewScene(_ identifier: String) {
        #if DEBUG || KITE_BENCH
        guard let data = seedForNewScene else { return }
        seedForNewScene = nil
        let name = identifier.replacingOccurrences(of: "/", with: "_") + ".plist"
        try? data.write(to: SessionStore.directory.appendingPathComponent(name))
        write("info\tseededNewScene\t1")
        #endif
    }
}

#if DEBUG || KITE_BENCH

/// Memory and CPU of this process and of WebKit's helper processes (on the simulator they
/// are Mac processes of the same user, so `proc_pid_rusage` can read them; on a device the
/// sandbox allows only the app's own).
enum ProcessStats {
    struct Usage {
        var footprint: UInt64 = 0
        /// User + system CPU, nanoseconds.
        var cpu: UInt64 = 0
        /// Package-idle + interrupt wakeups.
        var wakeups: UInt64 = 0
    }

    @_silgen_name("proc_pid_rusage")
    private static func proc_pid_rusage(_ pid: Int32, _ flavor: Int32, _ buffer: UnsafeMutableRawPointer) -> Int32

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func usage(of pid: pid_t) -> Usage? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { proc_pid_rusage(pid, 4 /* RUSAGE_INFO_V4 */, $0) }
        guard status == 0 else { return nil }
        let cpu = (info.ri_user_time + info.ri_system_time) * UInt64(timebase.numer) / UInt64(timebase.denom)
        return Usage(footprint: info.ri_phys_footprint, cpu: cpu, wakeups: info.ri_pkg_idle_wkups + info.ri_interrupt_wkups)
    }

    /// This process's `phys_footprint` (what jetsam counts).
    static var appFootprint: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// The web content process of a web view (`-[WKWebView _webProcessIdentifier]`), 0 if none.
    @MainActor
    static func webProcessID(_ webView: WKWebView) -> pid_t {
        guard webView.responds(to: NSSelectorFromString("_webProcessIdentifier")) else { return 0 }
        return (webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value ?? 0
    }

    /// WebKit's GPU and networking processes, where this WebKit names them.
    @MainActor
    static func helperProcessIDs(_ webView: WKWebView?) -> [String: pid_t] {
        var ids: [String: pid_t] = [:]
        if let webView, webView.responds(to: NSSelectorFromString("_gpuProcessIdentifier")),
           let pid = (webView.value(forKey: "_gpuProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 { ids["gpu"] = pid }
        let store = WKWebsiteDataStore.default()
        if store.responds(to: NSSelectorFromString("_networkProcessIdentifier")),
           let pid = (store.value(forKey: "_networkProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 { ids["network"] = pid }
        return ids
    }
}
#endif
