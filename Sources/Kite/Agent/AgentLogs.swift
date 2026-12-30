import WebKit

/// Console messages and fetch/XHR requests of tabs an agent drives (console_log,
/// network_log, wait_for_load(until: networkidle)). Installed on a web view the
/// first time an agent uses it, never on tabs agents don't touch: a small
/// page-world script wraps `console.*`, `fetch` and `XMLHttpRequest` and posts to
/// a message handler. Pages can see these wrappers (they only learn that an agent
/// is watching); what they post is page content, so it is treated as untrusted.
/// Text answers of fetch/XHR calls (JSON, HTML…; never what was sent) are kept for `network_log(id:)`, up to
/// `bodyLimit` characters each and `bodyTotal` per tab, until the page goes.
/// In Chromium tabs the same script runs at document start through the tab's agent session (ChromiumAgent)
/// and posts through a DevTools binding instead (`chromiumSource`).
@MainActor
final class AgentLogs: NSObject, WKScriptMessageHandler, PageMessageReceiver {
    static let shared = AgentLogs()
    static let handlerName = "kiteAgentLog"
    static let limit = 300

    struct Entry {
        let time: Date
        let level: String     // console: log/info/warn/error/debug; network: fetch/xhr
        let text: String
        /// Network: "n12", the document and the number the page's script gave it.
        var id = 0
        var document = 0, number = 0
        var body: String?
        /// The whole answer's length, when `body` was cut.
        var length = 0
    }
    static let bodyLimit = 300_000, bodyTotal = 8_000_000

    private final class Log {
        weak var webView: WKWebView?
        var console: [Entry] = []
        var network: [Entry] = []
        var pending = 0
        var document = 0
        init(_ webView: WKWebView) { self.webView = webView }
    }

    private var logs: [ObjectIdentifier: Log] = [:]
    private var lastID = 0
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()

    private static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)

    static func install(on webView: WKWebView) {
        if let chromium = webView as? ChromiumWebView {
            ChromiumAgent.attach(chromium)   // its session installs the script (and keeps it for new documents)
            return
        }
        let controller = webView.configuration.userContentController
        guard !shared.controllers.contains(controller) else { return }
        shared.controllers.add(controller)
        controller.add(shared, contentWorld: .page, name: handlerName)
        controller.addUserScript(script)
        webView.evaluateJavaScript(source, in: nil, in: .page) { _ in }   // the document on screen now
    }

    private func log(for webView: WKWebView) -> Log {
        logs = logs.filter { $0.value.webView != nil }
        let key = ObjectIdentifier(webView)
        if let log = logs[key], log.webView === webView { return log }
        let log = Log(webView)
        logs[key] = log
        return log
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.world == .page, let webView = message.webView, let body = message.body as? [String: Any] else { return }
        receive(body, from: webView, origin: PageOrigin(message.frameInfo.securityOrigin))
    }

    func receive(_ message: PageMessage) async throws -> Any? {
        guard message.world.isPage, let webView = message.webView, let body = message.body as? [String: Any] else { return nil }
        receive(body, from: webView, origin: message.origin)
        return nil
    }

    /// A message of the log script in `webView`'s page (`origin`: the frame's, as the engine reports it).
    func receive(_ body: [String: Any], from webView: WKWebView, origin: PageOrigin?) {
        guard !AgentTools.isRestricted(webView.url),
              origin?.scheme != InternalPages.scheme else { return }   // also while it is being left
        // A tab of the user's that agents no longer work in: what it prints and loads isn't theirs to
        // read later. (Running requests are still counted, or `pending` would never come back to 0.)
        if let kind = body["k"] as? String, ["c", "n", "b"].contains(kind), !AgentHooks.isControlled(webView) { return }
        let log = log(for: webView)
        let text = String((body["t"] as? String ?? "").prefix(2000))
        switch body["k"] as? String {
        case "c":
            log.console.append(Entry(time: Date(), level: String((body["l"] as? String ?? "log").prefix(8)), text: text))
            if log.console.count > Self.limit { log.console.removeFirst(log.console.count - Self.limit) }
        case "n":
            lastID += 1
            log.network.append(Entry(time: Date(), level: body["y"] as? String == "xhr" ? "xhr" : "fetch", text: text,
                                     id: lastID, document: log.document, number: (body["i"] as? Int) ?? 0))
            if log.network.count > Self.limit { log.network.removeFirst(log.network.count - Self.limit) }
        case "b":
            guard let number = body["i"] as? Int, let answer = body["b"] as? String,
                  let index = log.network.lastIndex(where: { $0.document == log.document && $0.number == number && $0.body == nil }) else { return }
            log.network[index].body = String(answer.prefix(Self.bodyLimit))
            log.network[index].length = max(answer.count, min((body["z"] as? Int) ?? 0, 1_000_000_000))
            var total = log.network.reduce(0) { $0 + ($1.body?.utf8.count ?? 0) }
            for old in log.network.indices where total > Self.bodyTotal && old != index {
                total -= log.network[old].body?.utf8.count ?? 0
                log.network[old].body = nil
            }
        case "p":
            // The page can post anything here (the handler is in its world): only ±1 steps,
            // so a huge `d` can't overflow the counter (an Int overflow would crash Kite).
            let step = max(-1, min(1, (body["d"] as? Int) ?? 0))
            log.pending = min(max(0, log.pending + step), 1_000_000)
        case "r":
            log.pending = 0   // a new document
            log.document += 1
            for index in log.network.indices { log.network[index].body = nil }
        default: break
        }
    }

    func console(_ webView: WKWebView, clear: Bool) -> [Entry] {
        let log = log(for: webView)
        defer { if clear { log.console.removeAll() } }
        return log.console
    }

    func network(_ webView: WKWebView, clear: Bool) -> [Entry] {
        let log = log(for: webView)
        defer { if clear { log.network.removeAll() } }
        return log.network
    }

    /// fetch/XHR requests still running in the page.
    func pending(_ webView: WKWebView) -> Int { logs[ObjectIdentifier(webView)].flatMap { $0.webView === webView ? $0.pending : nil } ?? 0 }

    /// The Chromium form: main frame only, posting through the agent session's binding (which it takes off
    /// `window`, so later page code finds nothing to call).
    static let chromiumSource: String = {
        let channel = """
          if (window !== window.top) return;
          const b = window.\(ChromiumAgent.logBinding);
          try { delete window.\(ChromiumAgent.logBinding); } catch (e) {}
          const h = typeof b === 'function' ? { postMessage: (m) => b(JSON.stringify(m)) } : null;
        """
        return source.replacingOccurrences(of: webKitChannel, with: channel)
    }()

    private static let webKitChannel = "  const h = window.webkit && webkit.messageHandlers && webkit.messageHandlers.kiteAgentLog;\n"

    private static let source = #"""
    (() => {
      const h = window.webkit && webkit.messageHandlers && webkit.messageHandlers.kiteAgentLog;
      const mark = Symbol.for('kite.agent.log');
      if (!h || window[mark]) return;
      Object.defineProperty(window, mark, { value: true });
      const post = (m) => { try { h.postMessage(m); } catch (e) {} };
      post({ k: 'r' });
      const fmt = (a) => {
        if (typeof a === 'string') return a;
        if (a instanceof Error) return a.stack ? a.message + '\n' + a.stack : String(a);
        try { const s = JSON.stringify(a); return s === undefined ? String(a) : s; } catch (e) { return String(a); }
      };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const orig = console[level];
        if (typeof orig !== 'function') continue;
        console[level] = function (...args) {
          post({ k: 'c', l: level, t: args.map(fmt).join(' ').slice(0, 2000) });
          return orig.apply(this, args);
        };
      }
      addEventListener('error', (e) => {
        if (e.target !== window && e.target && e.target.tagName) {
          post({ k: 'c', l: 'error', t: 'Failed to load ' + e.target.tagName.toLowerCase() + ' ' + (e.target.src || e.target.href || '') });
          return;
        }
        post({ k: 'c', l: 'error', t: 'Uncaught ' + ((e.error && e.error.stack) ? e.error.message + '\n' + e.error.stack : e.message) + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : '') });
      }, true);
      addEventListener('unhandledrejection', (e) => post({ k: 'c', l: 'error', t: 'Unhandled rejection: ' + fmt(e.reason) }));
      let calls = 0;
      const done = (y, m, u, s, t0, err) => {
        const i = ++calls;
        post({ k: 'p', d: -1 });
        post({ k: 'n', y, i, t: m.toUpperCase() + ' ' + (s || (err ? 'failed' : 0)) + ' ' + Math.round(performance.now() - t0) + 'ms ' + String(u).slice(0, 500) + (err ? ' (' + String(err).slice(0, 200) + ')' : '') });
        return i;
      };
      // Text answers only, and not endless ones (event streams) or huge ones.
      const isText = (type, size) => /json|text|xml|javascript|urlencoded/i.test(type || '') && !/event-stream/i.test(type) && !(Number(size) > 3e6);
      const keep = (i, text) => { if (text) post({ k: 'b', i, b: text.slice(0, 300000), z: text.length }); };
      const of = window.fetch;
      if (typeof of === 'function') {
        window.fetch = function (input, init) {
          const m = (init && init.method) || (input && input.method) || 'GET';
          const u = (input && input.url) || String(input);
          const t0 = performance.now();
          post({ k: 'p', d: 1 });
          return of.apply(this, arguments).then(
            (r) => {
              const i = done('fetch', m, r.url || u, r.status, t0);
              try {
                if (r.body && isText(r.headers.get('content-type'), r.headers.get('content-length'))) r.clone().text().then((t) => keep(i, t), () => {});
              } catch (e) {}
              return r;
            },
            (e) => { done('fetch', m, u, 0, t0, e); throw e; });
        };
      }
      const X = XMLHttpRequest.prototype, open = X.open, send = X.send, meta = new WeakMap();
      X.open = function (m, u) { meta.set(this, [String(m), String(u)]); return open.apply(this, arguments); };
      X.send = function () {
        const info = meta.get(this) || ['GET', ''], t0 = performance.now();
        post({ k: 'p', d: 1 });
        const end = () => {
          const i = done('xhr', info[0], this.responseURL || info[1], this.status, t0, this.status ? null : 'network error');
          try {
            const type = this.responseType;
            if (this.status && isText(this.getResponseHeader('content-type'), this.getResponseHeader('content-length')))
              keep(i, type === '' || type === 'text' ? this.responseText : type === 'json' ? JSON.stringify(this.response) : '');
          } catch (e) {}
        };
        this.addEventListener('loadend', end, { once: true });
        // send() can throw (not opened, already sent): no loadend follows, so the request
        // must not stay counted as running (networkidle would never be reached).
        try { return send.apply(this, arguments); } catch (e) { this.removeEventListener('loadend', end); post({ k: 'p', d: -1 }); throw e; }
      };
    })();
    """#
}
