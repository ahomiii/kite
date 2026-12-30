import Foundation
import WebKit

/// How a page's localStorage reaches the engine: a script in the app's isolated world (main frame
/// only) reports it a moment after load and when the page is hidden or left, only when it changed
/// (a hash of keys and values). Sites with more than ~600 kB of storage aren't reported.
@MainActor
public struct PageStorageReport {
    /// "https://example.com" (or with a port).
    public let origin: String
    public let items: [String: String]
    /// The document's first report (see `LoginSyncEngine.observeStorage`).
    public let isFirst: Bool

    /// nil: not a main-frame report of a web page.
    public init?(_ message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        self.init(isMainFrame: message.frameInfo.isMainFrame, scheme: origin.protocol, host: origin.host, port: origin.port, body: message.body)
    }

    /// The same from any engine: the frame's origin as the browser reports it (never the page), and the message's body.
    public init?(isMainFrame: Bool, scheme: String, host: String, port: Int, body: Any) {
        guard isMainFrame, let body = body as? [String: Any], let items = body["items"] as? [String: String] else { return nil }
        let scheme = scheme.lowercased()
        let host = host.lowercased()
        guard scheme == "https" || scheme == "http", !host.isEmpty else { return nil }
        let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        self.origin = port == 0 || defaultPort ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        self.items = items
        isFirst = body["first"] as? Bool ?? false
    }

    public static func source(handlerName: String) -> String {
        """
        (() => {
          const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\(handlerName);
          if (!handler || window.top !== window) return;
          const LIMIT = 600000;
          let last = null, first = true;
          const hash = s => { let h = 2166136261; for (let i = 0; i < s.length; i++) { h ^= s.charCodeAt(i); h = Math.imul(h, 16777619); } return (h >>> 0).toString(36) + ':' + s.length; };
          const report = () => {
            let n;
            try { n = localStorage.length; } catch (e) { return; }
            const items = Object.create(null), keys = [];
            let size = 0;
            for (let i = 0; i < n; i++) {
              const k = localStorage.key(i);
              if (k === null) continue;
              const v = localStorage.getItem(k);
              if (v === null) continue;
              size += k.length + v.length;
              if (size > LIMIT) return;
              items[k] = v;
              keys.push(k);
            }
            keys.sort();
            let joined = '';
            for (const k of keys) joined += k + '\\u0000' + items[k] + '\\u0001';
            const h = hash(joined);
            if (h === last) return;
            last = h;
            handler.postMessage({ items, first });
            first = false;
          };
          setTimeout(report, 1500);
          setTimeout(report, 8000);
          addEventListener('visibilitychange', () => { if (document.visibilityState === 'hidden') report(); });
          addEventListener('pagehide', report);
        })();
        """
    }
}
