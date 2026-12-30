#if DEBUG
import AppKit
import WebKit

/// Regression tests: one case for each bug that was fixed and that no other self-test guards
/// (docs/regression-tests.md lists every fixed bug and its test). A new bug fix adds its case here, and the case
/// must have been seen failing without the fix.
///
///   scripts/regression-test.sh [group …]          builds once, runs the groups in parallel, prints failures
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -KitePasswordStore memory -KiteMuteAll YES \
///        -KiteRegressionSelfTest <group> [-KiteRegressionCase <part of an id>]
///
/// Prints "REGRESSION <group> SELFTEST: n passed, m failed"; exits 0 only when nothing failed.
@MainActor
enum Regression {
    static let groups: [RegressionGroup] = [
        AgentRegression.group, PrivacyRegression.group, SecurityRegression.group, PerformanceRegression.group,
        CredentialsRegression.group, BlockerPreloadRegression.group, WindowRegression.group, TabsRegression.group,
        MediaDataRegression.group,
    ]

    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, let name = LaunchArguments.string("KiteRegressionSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Predict.ignoresNetwork = true
        guard let group = groups.first(where: { $0.name == name }) else {
            print("REGRESSION \(name) SELFTEST: 0 passed, 1 failed (no such group)")
            exit(1)
        }
        Task { @MainActor in await run(group, app) }
    }

    private static func run(_ group: RegressionGroup, _ app: AppDelegate) async {
        let only = LaunchArguments.string("KiteRegressionCase")
        let chromium = EngineMode.running != .webkit
        var passed = 0, failed = 0
        for item in group.cases where only.map({ item.id.contains($0) }) ?? true {
            guard item.engine == .any || (item.engine == .chromium) == chromium else { continue }
            let test = RegressionTest(app)
            let start = Date()
            // A case that hangs fails by itself; the ones after it still run.
            let finished = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                var answered = false
                func answer(_ value: Bool) { if !answered { answered = true; done.resume(returning: value) } }
                Task { @MainActor in await item.body(test); answer(true) }
                DispatchQueue.main.asyncAfter(deadline: .now() + item.timeout) { MainActor.assumeIsolated { answer(false) } }
            }
            if !finished { test.failures.append("no result within \(Int(item.timeout)) s") }
            if finished, test.checks == 0 { test.failures.append("checked nothing") }
            await test.cleanUp()
            let seconds = String(format: "%.1f s", Date().timeIntervalSince(start))
            if test.failures.isEmpty { passed += 1; print("  ok   \(item.id): \(item.bug) (\(seconds))") }
            else { failed += 1; print("  FAIL \(item.id): \(item.bug) (\(seconds)): \(test.failures.joined(separator: "; "))") }
            fflush(stdout)
        }
        if passed + failed == 0, only != nil { failed = 1; print("  FAIL no case matches") }
        print("REGRESSION \(group.name) SELFTEST: \(passed) passed, \(failed) failed")
        fflush(stdout)
        exit(failed == 0 ? 0 : 1)
    }
}

struct RegressionGroup {
    let name: String
    let cases: [RegressionCase]
}

struct RegressionCase {
    enum Engine { case any, webkit, chromium }
    /// "<fixing commit> <short-slug>".
    let id: String
    /// What went wrong, as the user saw it.
    let bug: String
    /// `any`: runs in whichever engine the run is on.
    var engine: Engine
    var timeout: TimeInterval
    let body: @MainActor (RegressionTest) async -> Void

    init(_ id: String, _ bug: String, engine: Engine = .any, timeout: TimeInterval = 15,
         _ body: @escaping @MainActor (RegressionTest) async -> Void) {
        (self.id, self.bug, self.engine, self.timeout, self.body) = (id, bug, engine, timeout, body)
    }
}

/// What a case works with: checks, waiting, a loopback server, windows and tabs of its own (closed afterwards).
@MainActor
final class RegressionTest {
    let app: AppDelegate
    var checks = 0
    var failures: [String] = []
    private var windows: [BrowserWindowController] = []
    private var servers: [SelfTestHTTPServer] = []
    private var folders: [URL] = []
    private var restores: [@MainActor () -> Void] = []

    init(_ app: AppDelegate) { self.app = app }

    @discardableResult
    func check(_ ok: Bool, _ what: String, _ detail: @autoclosure () -> String = "") -> Bool {
        checks += 1
        if !ok { let more = detail(); failures.append(more.isEmpty ? what : "\(what) (\(more))") }
        return ok
    }

    func equal<T: Equatable>(_ got: T, _ expected: T, _ what: String) {
        check(got == expected, what, "got \(got), expected \(expected)")
    }

    func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    func until(_ timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if condition() { return true }; await sleep(0.02) }
        return condition()
    }

    /// Runs when the case ends, however it ends.
    func afterwards(_ body: @escaping @MainActor () -> Void) { restores.append(body) }

    /// Sets a default for this case only.
    func setDefault(_ key: String, _ value: Any?) {
        let old = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(value, forKey: key)
        afterwards { UserDefaults.standard.set(old, forKey: key) }
    }

    /// A folder of the case's own, deleted afterwards.
    func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kite-regression-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url)
        return url
    }

    /// Loopback server (http://127.0.0.1:port, and http://localhost:port as another site).
    func server(_ route: @escaping @Sendable (_ path: String, _ headers: [String: String]) -> SelfTestHTTPServer.Response) async -> (SelfTestHTTPServer, UInt16)? {
        guard let server = try? SelfTestHTTPServer(routeWithHeaders: route) else { check(false, "test server"); return nil }
        servers.append(server)
        return (server, await server.start())
    }

    /// The same page for every path.
    func pages(_ html: String) async -> UInt16 {
        await server { _, _ in var response = SelfTestHTTPServer.Response(); response.body = Data(html.utf8); return response }?.1 ?? 0
    }

    func window(isPrivate: Bool = false) -> BrowserWindowController {
        let controller = app.openWindow(model: BrowserModel(isPrivate: isPrivate))
        windows.append(controller)
        return controller
    }

    /// A selected tab showing `url`, loaded.
    func tab(_ url: String, in controller: BrowserWindowController, timeout: Double = 12) async -> Tab? {
        guard let target = URL(string: url) else { check(false, "address \(url)"); return nil }
        let tab = controller.model.newTab(url: target)
        let loaded = await until(timeout) { tab.webView?.isLoading == false && tab.committedURL != nil }
        return check(loaded, "\(url) loads") ? tab : nil
    }

    func js(_ tab: Tab, _ script: String) async -> Any? {
        guard let view = tab.webView else { return nil }
        return await withCheckedContinuation { done in
            view.evaluateJavaScript(script) { value, _ in done.resume(returning: value) }
        }
    }

    func cleanUp() async {
        for restore in restores.reversed() { restore() }
        restores.removeAll()
        for controller in windows { controller.window?.close() }
        for server in servers { server.stop() }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        windows.removeAll(); servers.removeAll(); folders.removeAll()
        await sleep(0.05)
    }
}
#endif
