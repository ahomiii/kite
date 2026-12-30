import AppKit
import WebKit

/// The `engine.*` commands of Settings ▸ Browser engine (Resources/Pages/settings.html): the browser engine
/// mode, the Chromium engine's install, updates and removal, and the per-site engine list. Registered in
/// InternalPages.handle; every `engine.` command is sensitive there (never from a tab an agent drove), and
/// only kite://settings may send them. Open settings pages also get every change as a `kite:engine` event
/// (`broadcast`), so install progress keeps moving in any settings tab, however it was opened.
@MainActor
enum EnginePage {
    typealias Reply = @MainActor (Any?, String?) -> Void

    static func handle(_ cmd: String, _ args: [String: Any], webView: WKWebView?, reply: @escaping Reply) -> Bool {
        guard cmd.hasPrefix("engine.") else { return false }
        guard isTrusted(webView) else { reply(nil, "forbidden"); return true }
        let str = { (key: String) in args[key] as? String ?? "" }
        let installer = EngineInstaller.shared
        switch cmd {
        case "engine.status":
            reply(status(), nil)
        case "engine.setMode":
            guard let mode = EngineMode(rawValue: str("mode")) else { reply(nil, "Unknown mode."); return true }
            if mode != .webkit, !EngineStore.isInstalled {
                // The engine first; the mode follows when it is installed.
                installer.modeAfterInstall = mode
                if !installer.isBusy { Task { await installer.installLatest() } }
            } else {
                installer.modeAfterInstall = nil
                EngineMode.chosen = mode
            }
            reply(status(), nil)
        case "engine.install":
            if !installer.isBusy { Task { await installer.installLatest() } }
            reply(status(), nil)
        case "engine.cancel":
            installer.modeAfterInstall = nil
            installer.cancel()
            reply(status(), nil)
        case "engine.checkUpdates":
            Task {
                let outcome = await EngineUpdater.shared.check(manual: true)
                let message: String
                switch outcome {
                case .upToDate(let version): message = "Chromium engine \(version) is up to date"
                case .installed(let version): message = "Engine \(version) installed. Relaunch Kite to use it."
                case .failed(let text): message = text
                case .busy: message = "The engine is being installed"
                }
                reply(["message": message, "status": status()], nil)
            }
        case "engine.remove":
            installer.uninstall()
            reply(status(), nil)
        case "engine.siteRule.set":
            guard let site = normalizedSite(str("site")) else {
                reply(nil, "Enter a site such as example.com.")
                return true
            }
            guard let engine = EngineMode.Engine(rawValue: str("engine")) else { reply(nil, "Unknown engine."); return true }
            var rules = EngineMode.siteRules
            rules[site] = engine
            EngineMode.siteRules = rules
            reply(status(), nil)
        case "engine.siteRule.remove":
            var rules = EngineMode.siteRules
            rules[str("site").lowercased()] = nil
            EngineMode.siteRules = rules
            reply(status(), nil)
        case "engine.relaunch":
            if relaunch() { reply(true, nil) } else { reply(nil, "Kite couldn’t relaunch itself. Quit Kite and open it again.") }
        default:
            reply(nil, "unknown command")
        }
        return true
    }

    /// kite://settings; in DEBUG also direct Swift calls (nil).
    private static func isTrusted(_ webView: WKWebView?) -> Bool {
        guard let webView else {
            #if DEBUG
            return true
            #else
            return false
            #endif
        }
        guard webView.url?.scheme?.lowercased() == InternalPages.scheme,
              webView.url?.host?.lowercased() == "settings" else { return false }
        return !AgentHooks.isControlled(webView)
    }

    /// What the page shows.
    static func status() -> [String: Any] {
        let installer = EngineInstaller.shared.state
        var out: [String: Any] = [
            "chosen": EngineMode.chosen.rawValue,
            "running": EngineMode.running.rawValue,
            "pendingMode": EngineInstaller.shared.modeAfterInstall?.rawValue as Any,
            "installer": [
                "phase": installer.phase.rawValue,
                "busy": installer.phase.isBusy,
                "version": installer.version as Any,
                "received": installer.bytesReceived,
                "expected": installer.bytesExpected,
                "stepDone": installer.stepDone,
                "stepTotal": installer.stepTotal,
                "error": installer.error as Any,
                "background": installer.background,
            ] as [String: Any],
            "siteRules": EngineMode.siteRules.sorted { $0.key < $1.key }.map { ["site": $0.key, "engine": $0.value.rawValue] },
            "streaming": EngineMode.streamingSites.sorted(),
            "updater": ["lastResult": EngineUpdater.shared.lastResult as Any, "newest": EngineUpdater.shared.newestKnown as Any],
            "canRelaunch": !AppDelegate.isBackground,
        ]
        if let active = EngineStore.active, EngineStore.isInstalled {
            let info = EngineStore.info(for: active.version)
            out["installed"] = [
                "version": active.version,
                "chromium": info?.chromiumVersion ?? "",
                "date": (info?.installed ?? active.installed).timeIntervalSince1970 * 1000,
                "loaded": EngineBundle.bundledVersion as Any,
            ] as [String: Any]
        }
        return out
    }

    // MARK: Live updates

    private static var broadcastPending = false
    private static var observing = false

    /// Starts sending installer and mode changes to open settings pages (InternalPages, once).
    static func startBroadcasting() {
        guard !observing else { return }
        observing = true
        for name in [EngineInstaller.didChange, EngineMode.didChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { broadcast() }
            }
        }
    }

    /// The status to every open settings page as `kite:engine`, at most every 80 ms (download progress
    /// changes ten times a second; the newest state is what goes out).
    static func broadcast() {
        guard !broadcastPending else { return }
        broadcastPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            MainActor.assumeIsolated {
                broadcastPending = false
                guard let data = try? JSONSerialization.data(withJSONObject: status()),
                      let json = String(data: data, encoding: .utf8) else { return }
                InternalPages.shared.sendEvent("kite:engine", json: json, host: "settings") { !AgentHooks.isControlled($0) }
            }
        }
    }

    /// "https://www.Example.com/path" → "www.example.com"; nil when it isn't a host name.
    static func normalizedSite(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.contains("://"), let host = URL(string: value)?.host { value = host }
        else if let slash = value.firstIndex(of: "/") { value = String(value[..<slash]) }
        if let colon = value.firstIndex(of: ":") { value = String(value[..<colon]) }
        while value.hasSuffix(".") { value.removeLast() }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard value.count >= 3, value.count <= 253, value.contains("."), !value.hasPrefix("."), !value.contains(".."),
              value.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return value
    }

    /// Quits Kite and opens it again once this process has exited (same profile). The session is saved
    /// on quit as usual. Never in background test runs.
    @discardableResult
    static func relaunch() -> Bool {
        guard !AppDelegate.isBackground else { return false }
        var arguments: [String] = []
        if let id = ProfileContext.id { arguments += ["-KiteProfile", id.uuidString] }
        let script = "while /bin/kill -0 \"$0\" 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open -n \"$1\" --args \"${@:2}\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script, String(getpid()), Bundle.main.bundleURL.path] + arguments
        do { try process.run() } catch { return false }
        DispatchQueue.main.async { NSApp.terminate(nil) }
        return true
    }
}
