import WebKit

/// A frame of a page, in either engine.
enum PageFrame: @unchecked Sendable {
    /// A WebKit frame.
    case webkit(WKFrameInfo)
    /// A Chromium frame: the extension API's frame id (0 = the main frame) for messages from Kite's isolated
    /// world, and the engine's frame token for messages from the page's main world (either may be missing).
    case chromium(extensionFrameId: Int?, engineFrame: String?)

    var webkitFrameInfo: WKFrameInfo? { if case .webkit(let info) = self { return info } else { return nil } }
}

/// Where a message came from, as the engine reports it (never what the page claims).
struct PageOrigin: Hashable, Sendable {
    var scheme: String
    var host: String
    var port: Int

    init(scheme: String, host: String, port: Int) { self.scheme = scheme; self.host = host; self.port = port }

    init(_ origin: WKSecurityOrigin) { self.init(scheme: origin.protocol, host: origin.host, port: origin.port) }

    /// "https://example.com" or "https://example.com:8443"
    init?(string: String) {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased() else { return nil }
        self.init(scheme: scheme, host: url.host?.lowercased() ?? "", port: url.port ?? 0)
    }

    var url: URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        if port != 0 { parts.port = port }
        return parts.url
    }
}

/// A script message from a page in either engine: what a WKScriptMessage says, without WebKit's objects
/// (a Chromium tab has none). Handlers that also serve Chromium tabs adopt `PageMessageReceiver`.
@MainActor
final class PageMessage {
    let name: String
    let body: Any
    let world: PageWorld
    let isMainFrame: Bool
    let origin: PageOrigin?
    let frame: PageFrame
    private(set) weak var webView: WKWebView?
    /// The WebKit message this one was made from (nil in Chromium).
    let wkMessage: WKScriptMessage?
    /// Chromium: the address of the frame's document as the browser reports it (isolated-world messages only).
    var documentURL: URL?

    init(name: String, body: Any, world: PageWorld, isMainFrame: Bool, origin: PageOrigin?, frame: PageFrame, webView: WKWebView?) {
        self.name = name
        self.body = body
        self.world = world
        self.isMainFrame = isMainFrame
        self.origin = origin
        self.frame = frame
        self.webView = webView
        self.wkMessage = nil
    }

    init(_ message: WKScriptMessage) {
        name = message.name
        body = message.body
        world = PageWorld(message.world)
        isMainFrame = message.frameInfo.isMainFrame
        origin = PageOrigin(message.frameInfo.securityOrigin)
        frame = .webkit(message.frameInfo)
        webView = message.webView
        wkMessage = message
    }

    /// The frame's address: WebKit reports the frame's request; Chromium its document's address, or its origin.
    var frameURL: URL? {
        if let info = frame.webkitFrameInfo { return info.request.url }
        return documentURL ?? origin?.url
    }

    /// For handlers written around WebKit's reply callback: runs `body` with a reply that ends the wait (only its
    /// first call counts; an error string throws).
    static func awaitReply(_ body: (@escaping @MainActor (Any?, String?) -> Void) -> Void) async throws -> Any? {
        let answer: (value: Any?, error: String?) = await withCheckedContinuation { continuation in
            var done = false
            body { value, error in
                guard !done else { return }
                done = true
                continuation.resume(returning: (value, error))
            }
        }
        if let error = answer.error { throw PageScriptError.failed(error) }
        return answer.value
    }
}

/// A message handler that also takes messages from Chromium tabs. `receive` answers handlers registered with
/// reply (`addScriptMessageHandler(_:contentWorld:name:)`); for the others the return value is ignored.
@MainActor
protocol PageMessageReceiver: AnyObject {
    func receive(_ message: PageMessage) async throws -> Any?
}

enum PageScriptError: LocalizedError {
    case unsupported(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let what): "Not supported in this engine: \(what)"
        case .failed(let text): text
        }
    }
}

extension WKWebView {
    /// True for a Chromium tab (ChromiumWebView).
    @objc var isChromium: Bool { false }

    /// `callAsyncJavaScript` that works in both engines: `frame` from a PageMessage (nil: the main frame).
    @MainActor
    func kiteCallAsync(_ body: String, arguments: [String: Any] = [:], frame: PageFrame? = nil, world: PageWorld) async throws -> Any? {
        if let chromium = self as? ChromiumWebView {
            return try await chromium.callAsync(body, arguments: arguments, frame: frame, world: world)
        }
        let contentWorld: WKContentWorld = switch world {
        case .page: .page
        case .defaultClient: .defaultClient
        case .named(let name): WKContentWorld.world(name: name)
        }
        return try await callAsyncJavaScript(body, arguments: arguments, in: frame?.webkitFrameInfo, contentWorld: contentWorld)
    }
}
