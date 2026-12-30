#if DEBUG
import AppKit
import PDFKit
import WebKit

/// MediaDataRegression: starting on the Chromium engine, and what Chromium tabs do.
@MainActor
enum MediaChromiumCases {
    /// Stands in for Kite's delegate: counts the launches it is told of.
    private final class Launches: NSObject, NSApplicationDelegate {
        var count = 0
        func applicationDidFinishLaunching(_ notification: Notification) { count += 1 }
    }

    /// The engine reports that it started, to a delegate of the case's own (this run's launch is long over).
    private static func startEngine(_ t: RegressionTest, _ prepare: (ChromiumEngineDelegate) -> Void) -> Launches {
        let launches = Launches(), engine = ChromiumEngineDelegate(mode: EngineMode.running) { launches }
        prepare(engine)
        let own = NSApp.delegate
        engine.engineDidStart()
        NSApp.delegate = own
        t.afterwards { withExtendedLifetime(engine) {} }
        return launches
    }

    static let cases: [RegressionCase] = MediaDataRegression.patient([
        // MARK: Launch

        RegressionCase("90bb8696 launched-before-engine", "Kite on Chromium sometimes opened no window at launch", engine: .chromium) { t in
            // AppKit had finished before the engine started.
            let launches = startEngine(t) { $0.appFinishedLaunchingFirst = true; $0.appFinishedLaunching = true }
            t.equal(launches.count, 1, "Kite is told at once")
        },

        RegressionCase("30812fe8 late-launch-event", "Kite on Chromium opened no window for seconds, or never, when macOS sent the launch event late", engine: .chromium) { t in
            let launches = startEngine(t) { _ in }
            t.equal(launches.count, 0, "Kite waits for the event")
            t.check(await t.until(30) { launches.count == 1 }, "but not for long")
        },

        RegressionCase("30812fe8 launched-once", "Kite on Chromium could launch twice when macOS's launch event came after all") { t in
            // This run doesn't restore the session; a user's does, and got every window twice.
            let defaults = UserDefaults.standard, domain = UserDefaults.argumentDomain
            let own = defaults.volatileDomain(forName: domain)
            t.afterwards { defaults.setVolatileDomain(own, forName: domain) }
            defaults.setVolatileDomain(own.filter { $0.key != "restoreSession" }, forName: domain)
            t.setDefault("restoreSession", true)
            t.check(Preferences.shared.restoreSession, "the session is restored at launch")
            MediaSessionCases.borrowSession(t)
            MediaSessionCases.save(MediaSessionCases.session("https://restored.invalid/"))
            t.afterwards { for window in t.app.windows where window.model.allTabs.contains(where: { $0.url?.host == "restored.invalid" }) { window.window?.close() } }
            let windows = t.app.windows.count
            t.app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification, object: NSApp))
            t.equal(t.app.windows.count, windows, "the late event opens no second window")
        },

        RegressionCase("33298f18 launch-arguments", "Kite's launch arguments were ignored once Chromium had started") { t in
            let defaults = UserDefaults.standard, domain = UserDefaults.argumentDomain
            let own = defaults.volatileDomain(forName: domain)
            t.afterwards { defaults.setVolatileDomain(own, forName: domain) }
            t.check(own["KiteRegressionSelfTest"] != nil, "this run's arguments count")
            defaults.setVolatileDomain(["user-data-dir": "x"], forName: domain)   // as the engine leaves it
            t.check(LaunchArguments.string("KiteRegressionSelfTest") == "media", "Kite's switches are still known")
            LaunchArguments.restoreDomainIfChanged()
            t.check(defaults.string(forKey: "KiteRegressionSelfTest") == "media", "settings given as arguments count again")
        },

        // MARK: Tabs

        RegressionCase("a3cc9a04 passkey-without-origin", "A passkey request from a frame without an origin skipped the checks and their answer") { t in
            let port = await t.pages("<!doctype html><title>p</title>")
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window(), timeout: 40), let view = tab.webView else { return }
            let old = Preferences.shared.passkeyRelay
            Preferences.shared.passkeyRelay = true
            t.afterwards { Preferences.shared.passkeyRelay = old; PasskeyLog.clear() }
            PasskeyLog.clear()
            let message = PageMessage(name: PasskeyScript.handlerName, body: ["op": "get", "options": "{\"challenge\":\"AA\"}"], world: .page, isMainFrame: false,
                                      origin: nil, frame: .chromium(extensionFrameId: nil, engineFrame: nil), webView: view)
            let answer = try? await PasskeyRelay.shared.receive(message) as? [String: Any]
            t.check(answer?["error"] as? String == "NotAllowedError", "the page is told no", "\(answer ?? [:])")
            PasskeyLog.flush()
            let log = (try? String(contentsOf: PasskeyLog.file, encoding: .utf8)) ?? ""
            t.check(log.contains("refused, NotAllowedError"), "by the origin check, which is logged", log)
        },

        RegressionCase("1631f661 export-pdf", "Save as PDF of a Chromium tab wrote a blank page", engine: .chromium) { t in
            let port = await t.pages("<!doctype html><title>p</title><h1>Words of the page</h1>")
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window(), timeout: 40), let view = tab.webView else { return }
            let file = t.folder().appendingPathComponent("page.pdf")
            let ok = await withCheckedContinuation { done in SavePage.printToPDF(view, url: file) { done.resume(returning: $0) } }
            t.check(ok && PDFDocument(url: file)?.string?.contains("Words of the page") == true, "Export as PDF has the page's words",
                    PDFDocument(url: file)?.string ?? "no file")
        },

        RegressionCase("a40607e5 engine-window-keyboard", "In Chromium tabs every key after the first F went to nobody until a click", engine: .chromium) { t in
            let port = await t.pages("<!doctype html><title>p</title>")
            guard await t.tab("http://127.0.0.1:\(port)/", in: t.window(), timeout: 40) != nil else { return }
            @MainActor func shown() -> [NSWindow] { ChromiumRuntime.shared.engineNSWindows.filter { $0.parent != nil } }
            t.check(await t.until(30) { !shown().isEmpty }, "the engine's invisible window is over the page")
            t.check(shown().allSatisfy { !$0.canBecomeKey && !$0.canBecomeMain }, "it can't take the keyboard")
        },

        RegressionCase("6b325f41 cookie-tab-closes", "A hidden developer tools tab and its process ran all the time to sync cookies", engine: .chromium) { t in
            let migration = EngineLoginMigration.shared
            @MainActor func property(_ name: String) -> Any? { Mirror(reflecting: migration).descendant(name).flatMap { Mirror(reflecting: $0).children.first?.value } }
            await migration.pushToEngine()
            let runs = migration.runs
            t.check(runs > 0, "the cookies were synced")
            guard let close = property("idleClose") as? DispatchWorkItem, property("tab") != nil else {
                t.check(false, "the hidden tab is going to close"); return
            }
            t.check(!close.isCancelled, "its end is set")
            close.perform()   // 30 s later
            t.check(property("tab") == nil, "the hidden tab closes")
            await t.sleep(1)
            t.check(migration.runs == runs && property("tab") == nil, "and nothing opens it again", "\(migration.runs - runs) more runs")
        },
    ])
}
#endif
