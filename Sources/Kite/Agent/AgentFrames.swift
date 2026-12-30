import WebKit

/// Cross-origin iframes (payment fields, embedded players, sign-in widgets, ads…).
/// The page library can't reach into them from the main document, so Kite runs it
/// in each such frame's own KiteAgent world: WebKit's frame tree (`_frames:`) gives
/// a `WKFrameInfo` per frame, `callAsyncJavaScript(in: frame)` runs there, and
/// `_convertPoint:fromFrame:toMainFrameCoordinates:` maps a point in the frame to
/// the main viewport, so real clicks land on frame content too. Refs inside a frame
/// carry its id ("f2e5"); the ids are stable for the frame's lifetime.
/// Both calls are SPI that WebKit has shipped since macOS 15.4; without them,
/// cross-origin frames stay opaque (snapshots show `[cross-origin <url>]`).
/// Chromium tabs get the same from their agent session (ChromiumAgent): the frame tree and out-of-process
/// iframes' sessions, and each frame owner's box for the point conversion.
@MainActor
enum AgentFrames {
    struct Frame {
        /// The WebKit frame. Never nil for frames from `subframes` (WebKit tabs only); nil for a Chromium
        /// tab's frames (`agentSubframes`), which carry `chromium` instead.
        let info: WKFrameInfo!
        /// The Chromium frame (nil in a WebKit tab).
        var chromium: ChromiumAgent.FrameRef? = nil
        let id: String          // "f2"
        let url: String
        /// Another origin than its parent frame (or sandboxed): the parent's library
        /// can't see into it, so lookups have to run in the frame itself.
        let separate: Bool
    }

    private static let framesSelector = NSSelectorFromString("_frames:")
    private static let convertSelector = NSSelectorFromString("_convertPoint:fromFrame:toMainFrameCoordinates:")
    static let available = WKWebView.instancesRespond(to: framesSelector) && WKWebView.instancesRespond(to: convertSelector)

    /// "f2" per frame ("w<WebKit frame id>", "c<Chromium session|frame id>"), for this run.
    private static let ids = ShortIDsBox()
    @MainActor private final class ShortIDsBox { let value = ShortIDs<String>("f") }

    /// Whether cross-origin frames can be reached in this tab.
    static func available(in webView: WKWebView) -> Bool { webView is ChromiumWebView || available }

    static func frameID(_ info: WKFrameInfo) -> UInt64? {
        (info.value(forKey: "_handle") as? NSObject)?.value(forKey: "frameID") as? UInt64
    }

    /// Every frame below the main frame, depth-first (at most `limit`, which keeps
    /// ad-heavy pages cheap). The main document's library already covers frames it
    /// can reach (same origin); callers use these for the ones it reports as
    /// unreachable (cross-origin or sandboxed).
    static func subframes(_ webView: WKWebView, limit: Int = 24) async -> [Frame] {
        guard available, !(webView is ChromiumWebView), let imp = class_getMethodImplementation(WKWebView.self, framesSelector) else { return [] }
        typealias Fn = @convention(c) (AnyObject, Selector, @escaping @convention(block) (AnyObject?) -> Void) -> Void
        let root: AnyObject? = await withCheckedContinuation { continuation in
            unsafeBitCast(imp, to: Fn.self)(webView, framesSelector) { continuation.resume(returning: $0) }
        }
        guard let root else { return [] }
        var out: [Frame] = []
        func walk(_ node: AnyObject, parent: WKSecurityOrigin?) {
            guard out.count < limit, let info = node.value(forKey: "info") as? WKFrameInfo else { return }
            let origin = info.securityOrigin
            if !info.isMainFrame, let id = frameID(info) {
                let separate = parent.map { !same(origin, $0) } ?? true
                out.append(Frame(info: info, id: ids.value.id("w\(id)"), url: info.request.url?.absoluteString ?? "", separate: separate))
            }
            for child in (node.value(forKey: "childFrames") as? [AnyObject]) ?? [] { walk(child, parent: origin) }
        }
        walk(root, parent: nil)
        return out
    }

    private static func same(_ a: WKSecurityOrigin, _ b: WKSecurityOrigin) -> Bool {
        !a.host.isEmpty && a.protocol == b.protocol && a.host == b.host && a.port == b.port
    }

    /// `subframes` for agents: also a Chromium tab's frames (through its agent session).
    static func agentSubframes(_ webView: WKWebView, limit: Int = 24) async -> [Frame] {
        if let chromium = webView as? ChromiumWebView {
            return await ChromiumAgent.subframes(chromium, limit: limit) { ids.value.id("c" + $0) }
        }
        return await subframes(webView, limit: limit)
    }

    /// The frame with this id ("f2") in the tab's page, if it still exists.
    static func frame(_ id: String, in webView: WKWebView) async -> Frame? {
        await agentSubframes(webView, limit: 200).first { $0.id == id }
    }

    /// A point in `frame`'s viewport (CSS px) → the main frame's viewport.
    static func toMain(_ point: CGPoint, from frame: Frame, in webView: WKWebView) async -> CGPoint? {
        if let chromium = webView as? ChromiumWebView {
            guard let ref = frame.chromium else { return nil }
            return await ChromiumAgent.toMain(point, from: ref, in: chromium)
        }
        guard let info = frame.info else { return nil }
        return await toMain(point, from: info, in: webView)
    }

    /// A point in a WebKit frame's viewport (CSS px) → the main frame's viewport.
    static func toMain(_ point: CGPoint, from frame: WKFrameInfo, in webView: WKWebView) async -> CGPoint? {
        guard available, let imp = class_getMethodImplementation(WKWebView.self, convertSelector) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, CGPoint, WKFrameInfo, @escaping @convention(block) (CGPoint, NSError?) -> Void) -> Void
        return await withCheckedContinuation { continuation in
            unsafeBitCast(imp, to: Fn.self)(webView, convertSelector, point, frame) { converted, error in
                continuation.resume(returning: error == nil ? converted : nil)
            }
        }
    }

    /// "f2e5" → ("f2", "e5"); "e5" → (nil, "e5").
    static func split(_ ref: String) -> (frame: String?, ref: String) {
        let clean = ref.replacingOccurrences(of: "[ref=", with: "").replacingOccurrences(of: "ref=", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        guard clean.hasPrefix("f"), let e = clean.firstIndex(of: "e"), clean.index(after: clean.startIndex) < e,
              clean[clean.index(after: clean.startIndex)..<e].allSatisfy(\.isNumber) else { return (nil, clean) }
        return (String(clean[..<e]), String(clean[e...]))
    }
}
