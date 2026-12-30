#if DEBUG
import AppKit
import CryptoKit
import SQLite3
import WebKit

/// What several privacy cases use (PrivacyRegression.swift).
@MainActor
enum PrivacySupport {
    typealias Response = SelfTestHTTPServer.Response

    nonisolated static func page(_ body: String, headers: [String: String] = [:]) -> Response {
        Response(body: Data("<!doctype html><meta charset=utf-8><title>fixture</title>\(body)".utf8), headers: headers)
    }

    /// 1.5 MB in about 2 s, resumable.
    nonisolated static func slowFile(_ headers: [String: String]) -> Response {
        let payload = Data(count: 1_500_000)
        var extra = ["Content-Disposition": "attachment; filename=\"kite-private.bin\"", "ETag": "\"v1\"", "Accept-Ranges": "bytes",
                     "Last-Modified": "Mon, 01 Dec 2025 00:00:00 GMT"]
        guard let start = headers["range"].flatMap({ Int($0.dropFirst("bytes=".count).prefix { $0 != "-" }) }) else {
            return Response(type: "application/octet-stream", body: payload, headers: extra, chunkDelay: 0.04)
        }
        extra["Content-Range"] = "bytes \(start)-\(payload.count - 1)/\(payload.count)"
        return Response(status: "206 Partial Content", type: "application/octet-stream", body: payload.subdata(in: start..<payload.count), headers: extra)
    }

    private static var hasStarted = false

    /// Before a run's first case: Chromium holds its first page until its extension is ready, on a busy Mac longer than
    /// a case waits for a page.
    static func engineStarts(_ t: RegressionTest) async {
        guard EngineMode.running != .webkit, !hasStarted else { return }
        hasStarted = true
        let port = await t.pages("<p>first</p>"), tab = t.window().model.newTab(url: URL(string: "http://127.0.0.1:\(port)/"))
        _ = await t.until(40) { tab.committedURL != nil && tab.webView?.isLoading == false }
    }

    static func views<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        return (root as? T).map { [$0] } ?? [] + root.subviews.flatMap { views(type, in: $0) }
    }

    /// The text of every label in `root`.
    static func labels(in root: NSView?) -> [String] { views(NSTextField.self, in: root).map(\.stringValue) }

    /// An async body in the page's world ("error: …" when it throws).
    static func call(_ tab: Tab?, _ body: String) async -> String {
        guard let webView = tab?.webView else { return "no web view" }
        do { return "\(try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) ?? "nil")" }
        catch { return "error: \(error)" }
    }

    /// A kite:// page's command: "ok", or why it was refused.
    static func command(_ tab: Tab?, _ name: String, _ args: String = "{}") async -> String {
        await call(tab, """
            try { await webkit.messageHandlers.kite.postMessage({ cmd: '\(name)', args: \(args) }); return 'ok' }
            catch (e) { return 'refused: ' + (e.message || e) }
            """)
    }

    static func setCookie(_ name: String, _ value: String, host: String, in store: WKWebsiteDataStore) async {
        guard let cookie = HTTPCookie(properties: [.name: name, .value: value, .domain: host, .path: "/"]) else { return }
        await store.httpCookieStore.setCookie(cookie)
    }

    /// The Vertical layout in every window until the case ends.
    static func useVertical(_ t: RegressionTest) {
        let before = Preferences.shared.interface
        Preferences.shared.interface = .arc
        t.afterwards { Preferences.shared.interface = before }
    }

    /// Performance mode, with http pages of 127.0.0.1 and localhost allowed to load ahead of time.
    static func usePreloader(_ t: RegressionTest, _ window: BrowserWindowController, _ port: UInt16) async -> Bool {
        let mode = Preferences.shared.performanceMode, preloader = Preloader.shared, timings = preloader.timings
        Preferences.shared.performanceMode = .performance
        preloader.timings.rateLimit = 10_000
        preloader.timings.siteLimit = 10_000
        preloader.timings.pageGrace = 5
        t.afterwards {
            preloader.dropAll()
            preloader.resetLinkStateForTesting()
            preloader.timings = timings
            Preferences.shared.performanceMode = mode
        }
        guard t.check(Predict.allowed, "preloading is allowed on this Mac now") else { return false }
        for host in ["127.0.0.1", "localhost"] {
            guard let url = URL(string: "http://\(host):\(port)/warm") else { return false }
            HistoryStore.shared.recordVisit(url: url, title: "warm")
            preloader.preloadPages([url], in: window.model, loadFirst: true, isSearch: false)
            guard t.check(await t.until { preloader.pages.contains { $0.url == url } }, "\(host) counts as visited") else { return false }
            preloader.dropAll()
        }
        return true
    }

    /// The app other Kites run from. While this one runs on Chromium, a copy without the engine (in the run's data folder,
    /// deleted with it): a WebKit launch with no engine installed takes it out of its bundle.
    private static let appForOthers: URL? = {
        guard EngineMode.running != .webkit else { return Bundle.main.bundleURL }
        let app = AppPaths.support.appendingPathComponent("Kite.app")
        guard clonefile(Bundle.main.bundlePath, app.path, 0) == 0 else { return nil }
        EngineBundle.remove(frameworks: app.appendingPathComponent("Contents/Frameworks"))
        return app
    }()

    /// Another Kite of its own (data folder, defaults; hidden, WebKit) runs `item`; true when it passed.
    static func runApart(_ item: String, _ arguments: [String], environment: [String: String] = [:], _ t: RegressionTest) async -> (ok: Bool, log: String) {
        guard let app = appForOthers else { return (false, "no copy of the app") }
        let process = Process(), pipe = Pipe()
        process.executableURL = app.appendingPathComponent("Contents/MacOS/Kite")
        process.arguments = ["-KiteBackground", "YES", "-restoreSession", "NO", "-agentAPIEnabled", "NO", "-KitePasswordStore", "memory",
                             "-KiteMuteAll", "YES", "-KitePrivacyApart", "YES", "-KiteRegressionSelfTest", "privacy", "-KiteRegressionCase", item] + arguments
        var variables = ProcessInfo.processInfo.environment
        variables["KITE_PROFILE_DIR"] = nil
        process.environment = variables.merging(environment) { $1 }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (false, "did not start") }
        t.afterwards { if process.isRunning { process.terminate() } }
        let output = await Task.detached { String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
        // (Without its summary: chromium-test.sh ends a run at the first line with one.)
        let log = output.split(separator: "\n").filter { !$0.contains("SELFTEST:") }.joined(separator: "\n")
        _ = await t.until { !process.isRunning }
        return (!process.isRunning && process.terminationStatus == 0, log)
    }

    /// This process is the one `runApart` started.
    static let isApart = LaunchArguments.bool("KitePrivacyApart")

    static func number(_ file: URL, _ query: String) -> Int {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    static func fingerprint(_ identity: SecIdentity) -> Data {
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        return certificate.map { Data(SHA256.hash(data: SecCertificateCopyData($0) as Data)) } ?? Data()
    }

    /// A tab showing https://localhost, whose certificate the user accepted by hand: shown as not secure.
    static func acceptedCertificate(_ t: RegressionTest, in window: BrowserWindowController, _ html: String) async -> Tab? {
        guard let identity = SelfTestHTTPServer.selfSignedIdentity(),
              let server = try? SelfTestHTTPServer(tls: identity, routeWithHeaders: { _, _ in page(html) }) else {
            t.check(false, "a TLS server"); return nil
        }
        let port = await server.start()
        t.afterwards { server.stop(); CertificateExceptions.reset() }
        CertificateExceptions.allow(host: "localhost", fingerprint: fingerprint(identity), isPrivate: window.model.isPrivate)
        return await t.tab("https://localhost:\(port)/", in: window)
    }

    /// Starts a download by opening `url` in a new tab of `window`.
    static func download(_ url: String, in window: BrowserWindowController, _ t: RegressionTest) async -> DownloadManager.Item? {
        let last = DownloadManager.shared.items.first
        window.model.selectedTab?.load(URL(string: url)!)
        let started = await t.until { DownloadManager.shared.items.first !== last && DownloadManager.shared.items.first != nil }
        guard t.check(started, "the download starts"), let item = DownloadManager.shared.items.first else { return nil }
        t.afterwards {
            DownloadManager.shared.remove(item)
            if let file = item.destination { try? FileManager.default.removeItem(at: file) }
        }
        return item
    }

    /// A drag as a view gets it, with a pasteboard of its own.
    @MainActor final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingSource: Any?
        let draggingLocation: NSPoint
        private(set) weak var draggingDestinationWindow: NSWindow?
        init(_ url: URL, from source: Any?) {
            draggingSource = source
            draggingPasteboard = .withUniqueName()
            draggingLocation = .zero
            super.init()
            draggingPasteboard.clearContents()
            draggingPasteboard.writeObjects([url as NSURL])
        }
        init(_ pasteboard: NSPasteboard, in window: NSWindow, at point: NSPoint) {
            draggingSource = nil
            draggingPasteboard = pasteboard
            draggingLocation = point
            draggingDestinationWindow = window
        }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .move, .link] }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSequenceNumber: Int { 11 }
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    /// Replaces the Objective-C method `selector` of `type` until the case ends. `make` gets the original.
    static func replace(_ type: AnyClass, _ selector: Selector, _ t: RegressionTest, _ make: (IMP) -> Any) -> Bool {
        guard let method = class_getInstanceMethod(type, selector) else { return t.check(false, "\(type) has \(selector)") }
        let original = method_getImplementation(method)
        method_setImplementation(method, imp_implementationWithBlock(make(original)))
        t.afterwards { method_setImplementation(method, original) }
        return true
    }

    final class Seen { var urls: [URL] = [] }

    /// Every address opened in another app from now on is noted, and nothing opens.
    static func holdOpenedApps(_ t: RegressionTest) -> Seen? {
        let seen = Seen()
        let ok = replace(type(of: NSWorkspace.shared), NSSelectorFromString("openURL:"), t) { _ in
            let block: @convention(block) (AnyObject, NSURL) -> Bool = { _, url in seen.urls.append(url as URL); return true }
            return block
        }
        return ok ? seen : nil
    }

    /// Every URLSession task made from an address alone (search suggestions) is noted, and asks a closed loopback port instead.
    static func holdSuggestionRequests(_ t: RegressionTest) -> Seen? {
        let seen = Seen(), selector = NSSelectorFromString("dataTaskWithURL:completionHandler:")
        typealias Completion = @convention(block) (NSData?, URLResponse?, NSError?) -> Void
        let sample = URLSession(configuration: .ephemeral)
        defer { sample.invalidateAndCancel() }
        let ok = replace(type(of: sample), selector, t) { original in
            let call = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector, NSURL, @escaping Completion) -> URLSessionDataTask).self)
            let block: @convention(block) (AnyObject, NSURL, @escaping Completion) -> URLSessionDataTask = { session, url, done in
                seen.urls.append(url as URL)
                return call(session, selector, NSURL(string: "http://127.0.0.1:1/")!, done)
            }
            return block
        }
        return ok ? seen : nil
    }

    /// `Kite --mcp-stdio` with an agent.json of its own, whose Kite is a stand-in process on `port`.
    final class Bridge {
        let process = Process(), kite = Process()
        private let input = Pipe(), output = Pipe(), errors = Pipe()
        private let lock = NSLock()
        private var out = "", err = ""
        static let token = String(repeating: "ab", count: 32)

        init?(folder: URL, port: UInt16) {
            kite.executableURL = URL(fileURLWithPath: "/bin/sleep")
            kite.arguments = ["60"]
            guard (try? kite.run()) != nil else { return nil }
            let support = folder.appendingPathComponent("Support")
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let config = AgentConfig(url: "http://127.0.0.1:\(port)/mcp", port: Int(port), token: Self.token, pid: kite.processIdentifier, app: nil, enabled: true)
            try? JSONEncoder().encode(config).write(to: support.appendingPathComponent("agent.json"))
            process.executableURL = Bundle.main.executableURL
            process.arguments = ["--mcp-stdio", "-KiteDataDir", folder.path]
            process.environment = ProcessInfo.processInfo.environment.merging(["KITE_MCP_NO_LAUNCH": "1"]) { $1 }
            (process.standardInput, process.standardOutput, process.standardError) = (input, output, errors)
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.add(handle.availableData, isError: false) }
            errors.fileHandleForReading.readabilityHandler = { [weak self] handle in self?.add(handle.availableData, isError: true) }
            guard (try? process.run()) != nil else { kite.terminate(); return nil }
        }

        private func add(_ data: Data, isError: Bool) {
            lock.withLock { if isError { err += String(decoding: data, as: UTF8.self) } else { out += String(decoding: data, as: UTF8.self) } }
        }
        var replies: Int { lock.withLock { out.filter { $0 == "\n" }.count } }
        var log: String { lock.withLock { err } }

        func send(_ method: String, id: Int) {
            input.fileHandleForWriting.write(Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{}}"#.utf8) + Data("\n".utf8))
        }

        func stop() {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            for one in [process, kite] where one.isRunning { kill(one.processIdentifier, SIGKILL) }
        }

        /// How the real Kite proves itself to the bridge.
        nonisolated static func proof(_ headers: [String: String]) -> Response? {
            headers[AgentProof.challengeHeader].map {
                Response(status: "204 No Content", headers: [AgentProof.proofHeader: AgentProof.proof(token: String(repeating: "ab", count: 32), challenge: $0)])
            }
        }
    }
}
#endif
