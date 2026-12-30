import Network
import WebKit
import XCTest
@testable import Kite

/// A loopback HTTP/1.1 server whose pages can answer late (a page's server time, for the
/// commit-to-shown measurement), recording every path it is asked for.
final class PredictServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kite.tests.predict-server", attributes: .concurrent)
    private let lock = NSLock()
    private var _hits: [String] = []
    private var _heads: [String] = []
    private var routes: [String: (status: Int, headers: [String: String], body: String, delay: TimeInterval)] = [:]
    private(set) var port: UInt16 = 0

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    self.port = self.listener.port?.rawValue ?? 0
                    continuation.resume()
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                self.receive(connection, buffer: Data())
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    var base: String { "http://127.0.0.1:\(port)" }
    func url(_ path: String) -> URL { URL(string: base + path)! }

    var hits: [String] { lock.withLock { _hits } }
    /// The header lines of every request for `path` (with any query), lowercased names.
    func requestHeaders(_ path: String) -> [[String: String]] {
        lock.withLock { _heads }.compactMap { head in
            let lines = head.split(separator: "\r\n")
            let target = (lines.first ?? "").split(separator: " ").dropFirst().first.map(String.init) ?? ""
            guard target == path || target.hasPrefix(path + "?") else { return nil }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            return headers
        }
    }
    /// Requests for `path` (with any query).
    func hits(_ path: String) -> Int { hits.filter { $0 == path || $0.hasPrefix(path + "?") }.count }

    func html(_ path: String, _ body: String, delay: TimeInterval = 0) {
        lock.withLock { routes[path] = (200, ["Content-Type": "text/html; charset=utf-8"], body, delay) }
    }

    func route(_ path: String, status: Int, headers: [String: String], body: String = "") {
        lock.withLock { routes[path] = (status, headers, body, 0) }
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let parts = (head.split(separator: "\r\n").first ?? "").split(separator: " ")
        let target = parts.count > 1 ? String(parts[1]) : "/"
        lock.withLock { _hits.append(target); _heads.append(head) }
        let path = String(target.split(separator: "?", maxSplits: 1).first ?? "/")
        let route = lock.withLock { routes[path] } ?? (404, ["Content-Type": "text/plain"], "not found", 0)
        let body = Data(route.body.utf8)
        var headers = route.headers
        headers["Content-Length"] = "\(body.count)"
        headers["Connection"] = "close"
        headers["Cache-Control"] = "no-store"
        var response = "HTTP/1.1 \(route.status) \(route.status == 200 ? "OK" : "Status")\r\n"
        for (name, value) in headers { response += "\(name): \(value)\r\n" }
        var data = Data((response + "\r\n").utf8)
        data.append(body)
        queue.asyncAfter(deadline: .now() + route.delay) {
            connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

/// Performance mode with every condition of `Predict.allowed` met (whatever the simulator
/// says), a temporary Predict folder, the loopback server's host counted as visited, and the
/// app's browser window.
@MainActor
class PredictTestCase: XCTestCase {
    /// One folder for the whole run: the shared SearchPredictor binds its files at creation.
    static let directory: URL = {
        // The app picks the folder at launch in a test run (PredictFeature.install): keep it.
        if let chosen = Predict.directoryForTesting { return chosen }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("KitePredictTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    var server: PredictServer!
    var browser: BrowserViewController!
    var store: TabStore { browser.store }
    var preloader: Preloader { Preloader.shared }
    private var savedMode: PerformanceMode = .efficiency
    private var opened: [Tab] = []

    static let allowedConditions = Predict.Conditions(lowPower: false, thermal: .nominal, background: false, network: (false, false))

    override func setUp() async throws {
        Predict.directoryForTesting = Self.directory
        savedMode = Preferences.shared.performanceMode
        Predict.conditionsForTesting = Self.allowedConditions
        Predict.resetMemoryPressureForTesting()
        Preferences.shared.performanceMode = .performance
        preloader.resetForTesting()
        PreloadTraces.relaunchForTesting()   // no removal of an earlier test's sites during this one
        server = try PredictServer()
        try await server.start()
        preloader.allowHTTPForTesting("127.0.0.1")
        browser = try await TestBrowser.browser()
        if store.isPrivate { store.setPrivate(false) }
    }

    override func tearDown() async throws {
        Preloader.instance?.resetForTesting()
        PreloadTraces.relaunchForTesting()
        for tab in opened { TestBrowser.close(tab) }
        opened = []
        if store.isPrivate { store.setPrivate(false) }
        Preferences.shared.performanceMode = savedMode
        Predict.conditionsForTesting = Predict.Conditions()
        Predict.resetMemoryPressureForTesting()
        server.stop()
    }

    /// A new tab (its new tab page on screen), closed after the test.
    func newTab(isPrivate: Bool = false) -> Tab {
        let tab = store.open(nil, isPrivate: isPrivate, select: true)
        opened.append(tab)
        return tab
    }

    /// A tab showing `path`'s page, closed after the test.
    func tab(showing path: String) async throws -> Tab {
        let tab = newTab()
        browser.navigate(server.url(path).absoluteString)
        let loaded = await TestBrowser.wait(timeout: 20) { tab.webView.map { !$0.isLoading && $0.url?.path == path } ?? false }
        XCTAssertTrue(loaded, "\(path) loaded")
        try await Task.sleep(for: .milliseconds(200))
        return tab
    }

    /// Waits for the hidden page of `url` to have finished loading.
    @discardableResult
    func preloaded(_ url: URL, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) async -> Preloader.Page? {
        let done = await TestBrowser.wait(timeout: timeout) { self.preloader.pageForTesting(url)?.finished == true }
        if !done {
            let page = preloader.pageForTesting(url)
            let state = page.map { "committed \($0.committed), loading \($0.host.webView?.isLoading == true), progress \($0.host.webView?.estimatedProgress ?? -1)" }
            XCTFail("\(url.path) not preloaded: \(state ?? "no page, last drop \(String(describing: preloader.lastDrop))")", file: file, line: line)
        }
        return done ? preloader.pageForTesting(url) : nil
    }

    /// Waits for a hidden page of `url` to exist (a link's load starts after its sessionStorage is read).
    @discardableResult
    func started(_ url: URL) async -> Preloader.Page? {
        await TestBrowser.wait(timeout: 3) { self.preloader.pageForTesting(url) != nil }
        return preloader.pageForTesting(url)
    }

    /// The page of `tab` is on screen: its web view in the page area, painted, nothing over it.
    func shown(_ tab: Tab) -> Bool {
        guard let webView = tab.webView, webView.superview === browser.pageContainer, PageCover.hasPainted(webView),
              browser.startPage == nil else { return false }
        // Nothing over the page but the start page's leaving fade (a 0.25 s snapshot, inert):
        // no other page and no tab snapshot.
        guard let index = browser.pageContainer.subviews.firstIndex(of: webView) else { return false }
        return !browser.pageContainer.subviews[(index + 1)...].contains { $0 is KiteWebView || $0 is UIImageView }
    }
}
