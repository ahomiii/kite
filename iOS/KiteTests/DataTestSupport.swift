import XCTest
import UIKit
import WebKit
@testable import Kite

/// Serves canned responses to a URLSession built with `StubURLProtocol.session()`.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: (status: Int, data: Data)] = [:]
    nonisolated(unsafe) static var requests: [URL] = []
    static let lock = NSLock()

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func reset() { lock.withLock { responses = [:]; requests = [] } }
    static func set(_ url: String, status: Int = 200, data: Data) { lock.withLock { responses[url] = (status, data) } }
    static var requested: [URL] { lock.withLock { requests } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let response = Self.lock.withLock { () -> (Int, Data)? in
            Self.requests.append(url)
            return Self.responses[url.absoluteString].map { ($0.status, $0.data) }
        }
        let (status, data) = response ?? (404, Data())
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A fresh temporary folder per test.
func temporaryFolder(_ name: String = #function) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("KiteTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Loads HTML into an off-screen web view and waits for it (script tests).
@MainActor
enum WKWebViewHarness {
    private final class Waiter: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { continuation?.resume(); continuation = nil }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { continuation?.resume(throwing: error); continuation = nil }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error); continuation = nil
        }
    }
    private static var waiters: [ObjectIdentifier: Waiter] = [:]

    static func make(configuration: WKWebViewConfiguration = WKWebViewConfiguration()) -> WKWebView {
        configuration.websiteDataStore = .nonPersistent()
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: configuration)
    }

    static func load(_ html: String, baseURL: URL, in webView: WKWebView) async throws {
        let waiter = Waiter()
        waiters[ObjectIdentifier(webView)] = waiter
        webView.navigationDelegate = waiter
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            waiter.continuation = continuation
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }
}

/// A PNG of `size`×`size` pixels, one color.
func pngData(size: Int, color: UIColor = .systemIndigo) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format).pngData { context in
        color.setFill()
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    }
}
