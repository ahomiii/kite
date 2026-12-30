import Network
import WebKit
import XCTest
@testable import Kite

/// A tiny HTTP/1.1 server on 127.0.0.1 (Network.framework), for blocker tests that must
/// prove a request never left the page: it records every path it is asked for.
final class LoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kite.tests.loopback")
    private let lock = NSLock()
    private var _hits: [String] = []
    private(set) var port: UInt16 = 0
    /// Path (without query) → (status, headers, body). Unknown paths: 404.
    var routes: [String: (status: Int, headers: [String: String], body: String)] = [:]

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
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    var base: String { "http://127.0.0.1:\(port)" }

    /// Paths with their query, in the order they were requested.
    var hits: [String] { lock.withLock { _hits } }
    func hits(_ path: String) -> Int { hits.filter { $0 == path || $0.hasPrefix(path + "?") }.count }
    func reset() { lock.withLock { _hits = [] } }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                self.respond(to: head, on: connection)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let requestLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = requestLine.split(separator: " ")
        let target = parts.count > 1 ? String(parts[1]) : "/"
        lock.withLock { _hits.append(target) }
        let path = String(target.split(separator: "?", maxSplits: 1).first ?? "/")
        let route = lock.withLock { routes[path] } ?? (404, ["Content-Type": "text/plain"], "not found")
        let body = Data(route.body.utf8)
        var headers = route.headers
        headers["Content-Length"] = "\(body.count)"
        headers["Connection"] = "close"
        headers["Cache-Control"] = "no-store"
        let reason = route.status == 200 ? "OK" : route.status == 302 ? "Found" : "Status"
        var response = "HTTP/1.1 \(route.status) \(reason)\r\n"
        for (name, value) in headers { response += "\(name): \(value)\r\n" }
        response += "\r\n"
        var data = Data(response.utf8)
        data.append(body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    func html(_ path: String, _ body: String) {
        lock.withLock { routes[path] = (200, ["Content-Type": "text/html; charset=utf-8"], body) }
    }

    func script(_ path: String, _ body: String) {
        lock.withLock { routes[path] = (200, ["Content-Type": "application/javascript"], body) }
    }

    func redirect(_ path: String, to location: String) {
        lock.withLock { routes[path] = (302, ["Location": location], "") }
    }
}

/// Opens tabs in the app's real browser window (so their web views are in a window and
/// WebKit doesn't suspend them) and waits on pages.
@MainActor
enum TestBrowser {
    static func browser() async throws -> BrowserViewController {
        for _ in 0..<100 {
            // One without a window is what another test left behind.
            if let browser = BrowserViewController.all.first(where: { $0.viewIfLoaded?.window != nil }) { return browser }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw XCTSkip("no browser window")
    }

    static func openTab(isPrivate: Bool = false) async throws -> Tab {
        let browser = try await browser()
        let tab = browser.store.open(nil, isPrivate: isPrivate, select: true)
        tab.ensureWebView()
        return tab
    }

    static func close(_ tab: Tab) {
        tab.store?.close(tab)
    }

    /// Polls `condition` every 20 ms; false after `timeout`.
    @discardableResult
    static func wait(timeout: TimeInterval = 10, _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await condition()
    }

    /// Loads a page from the loopback server (`WKWebView.load`, as `Tab.load` does for a tab with a page).
    @discardableResult
    static func load(_ tab: Tab, _ url: URL, settle: TimeInterval = 0.3) async -> Bool {
        guard let webView = tab.webView else { return false }
        webView.load(URLRequest(url: url))
        return await waitForLoad(tab, settle: settle) { $0 != nil }
    }

    /// Loads `html` as if it came from `url` (no network: `loadSimulatedRequest`).
    @discardableResult
    static func load(_ tab: Tab, html: String, as url: String, settle: TimeInterval = 0.3) async -> Bool {
        guard let webView = tab.webView, let target = URL(string: url) else { return false }
        webView.loadSimulatedRequest(URLRequest(url: target), responseHTML: html)
        return await waitForLoad(tab, settle: settle) { $0 == target }
    }

    static func waitForLoad(_ tab: Tab, settle: TimeInterval, _ urlMatches: @escaping (URL?) -> Bool) async -> Bool {
        try? await Task.sleep(for: .milliseconds(50))
        let loaded = await wait { tab.webView.map { !$0.isLoading && urlMatches($0.url) } ?? false }
        // Blocked-request callbacks, generic hiding answers and the counter arrive just after.
        try? await Task.sleep(for: .seconds(settle))
        return loaded
    }

    static func js(_ tab: Tab, _ body: String) async -> String {
        guard let webView = tab.webView else { return "no web view" }
        do {
            let value = try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
            return value.map { "\($0)" } ?? "nil"
        } catch {
            return "error: \(error.localizedDescription)"
        }
    }

    static func display(_ tab: Tab, _ id: String) async -> String {
        await js(tab, "const e = document.getElementById('\(id)'); return e ? getComputedStyle(e).display : 'missing'")
    }
}
