import WebKit

/// Kite's page scripts for Chromium tabs (docs/chromium-engine.md, "Scripts and messages").
///
/// The scripts are the ones a WebKit tab gets (WebEngine.configureFresh), read from a configuration made for the
/// purpose: page-world scripts become the engine's page script (main world, document start, every frame, set
/// once for the whole engine), isolated-world scripts become content scripts of the Kite bridge extension
/// (ChromiumBridge). The ad blocker's scripts are left out (uBlock Origin blocks Chromium tabs), and so is
/// the Safari identity shim. Rebuilt when a setting that decides which scripts a tab gets changes.
@MainActor
enum ChromiumScripts {
    struct Script: Equatable {
        let source: String
        let atDocumentStart: Bool
        let mainFrameOnly: Bool
    }

    struct Set: Equatable {
        var page: [Script] = []
        var isolated: [Script] = []
        /// Handler names that answer (WKScriptMessageHandlerWithReply): their postMessage returns a promise.
        var replyHandlers: [String] = []
    }

    /// The sources of every script in the engine-wide set (installed by ChromiumBridge): a tab's controller
    /// holding a script that isn't one of them got it later, and runs it itself (ChromiumWebView.runLateScripts).
    static var globalSources: Swift.Set<String> = []

    /// Building the configuration for Chromium: WebEngine.configureFresh leaves out what Chromium doesn't use.
    static var building = false

    static func current() -> Set {
        building = true
        defer { building = false }
        let configuration = WebEngine.shared.makeConfiguration(isPrivate: false)
        #if DEBUG
        for script in extraScriptsForTesting { configuration.userContentController.addUserScript(script) }
        #endif
        var set = collect(configuration.userContentController)
        // A running component extension keeps its original manifest. Reloading it to switch
        // Performance on invalidates open pages and can leave new ones without click handling.
        // Install the two main-frame link scripts per document instead (runLateScripts).
        set.isolated.removeAll { $0.source == LinkPreload.chromiumScript || $0.source == LinkNetScript.loader }
        if !set.replyHandlers.contains(LinkNet.handlerName) {
            set.replyHandlers.append(LinkNet.handlerName)
            set.replyHandlers.sort()
        }
        return set
    }

    #if DEBUG
    /// ChromiumSelfTest's own scripts, added to the engine-wide set.
    static var extraScriptsForTesting: [WKUserScript] = []
    #endif

    static func collect(_ controller: WKUserContentController) -> Set {
        var set = Set()
        for script in controller.userScripts {
            let item = Script(source: script.source, atDocumentStart: script.injectionTime == .atDocumentStart,
                              mainFrameOnly: script.isForMainFrameOnly)
            if script.kiteWorld.isPage { set.page.append(item) } else { set.isolated.append(item) }
        }
        if let kite = controller as? KiteUserContentController {
            set.replyHandlers = kite.handlers.values.filter(\.withReply).map(\.name).sorted()
        }
        return set
    }

    // MARK: The engine's page script (main world)

    /// The engine's page script: a function the engine calls in every frame at document start with `post`, a
    /// private channel to Kite; it returns the function Kite's `callPage`/`callFrame` reach. Kite's page-world
    /// scripts run inside it, so neither `post` nor their message handlers are reachable from the page.
    static func pageScript(_ set: Set) -> String {
        var body = ""
        for (index, script) in set.page.enumerated() {
            let source = rewriteHandlers(script.source)
            let run = "function kiteScript\(index)() {\n\(source)\n}"
            let call = script.atDocumentStart
                ? "kiteRun(kiteScript\(index));"
                : "kiteAtEnd(kiteScript\(index));"
            body += "\(run)\n\(script.mainFrameOnly ? "if (isTop) " : "")\(call)\n"
        }
        return """
        (function (post) {
          "use strict";
          const web = /^https?:$/.test(location.protocol) || (location.protocol === "about:" && window !== window.top && /^https?:\\/\\//.test(self.origin));
          if (!web) return function () {};
          const isTop = window === window.top;
          const toJSON = JSON.stringify, fromJSON = JSON.parse;
          const pending = new Map();
          let seq = 0;
          const replies = new Set(\(json(set.replyHandlers)));
          const send = (name, body) => {
            const id = ++seq, reply = replies.has(name);
            let value = null;
            try { value = fromJSON(toJSON(body === undefined ? null : body)); } catch (e) {}
            const done = reply ? new Promise((resolve, reject) => pending.set(id, { resolve, reject })) : Promise.resolve(undefined);
            post("kite.msg", toJSON({ name, body: value, id, reply }));
            return done;
          };
          const __kiteHandlers = new Proxy(Object.create(null), {
            get: (_, name) => typeof name === "string" ? { postMessage: (body) => send(name, body) } : undefined,
          });
          const __kiteWebkit = Object.freeze({ messageHandlers: __kiteHandlers });
          const kiteRun = (fn) => { try { fn(); } catch (e) {} };
          const kiteAtEnd = (fn) => {
            if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", () => kiteRun(fn), { once: true });
            else kiteRun(fn);
          };
        \(body)
          return function (kind, text) {
            if (kind !== "kite.reply") return;
            let m;
            try { m = fromJSON(text); } catch (e) { return; }
            const p = pending.get(m.id);
            if (!p) return;
            pending.delete(m.id);
            if (m.error != null) p.reject(new Error(String(m.error))); else p.resolve(m.value);
          };
        })
        """
    }

    /// Page-world scripts reach their handlers through `__kiteHandlers` (closure-private) instead of the global
    /// `webkit.messageHandlers`, which a Chromium page doesn't have and Kite must not give it.
    /// A remaining `window.webkit` (a feature test such as `window.webkit && window.webkit.messageHandlers`, as
    /// PasskeyScript has) becomes `__kiteWebkit`, the closure's own `{ messageHandlers: __kiteHandlers }`.
    static func rewriteHandlers(_ source: String) -> String {
        source
            .replacingOccurrences(of: "window.webkit.messageHandlers", with: "__kiteHandlers")
            .replacingOccurrences(of: "globalThis.webkit.messageHandlers", with: "__kiteHandlers")
            .replacingOccurrences(of: "self.webkit.messageHandlers", with: "__kiteHandlers")
            .replacingOccurrences(of: "webkit.messageHandlers", with: "__kiteHandlers")
            .replacingOccurrences(of: "window.webkit", with: "__kiteWebkit")
            .replacingOccurrences(of: "globalThis.webkit", with: "__kiteWebkit")
    }

    // MARK: The bridge extension's content scripts (isolated world)

    /// The isolated world's message channel: `window.webkit.messageHandlers.<name>.postMessage` as in WebKit,
    /// relayed through the extension to Kite (ChromiumBridge). Its `window` is the extension world's, so the
    /// page never sees it.
    static func contentPrelude(_ set: Set) -> String {
        """
        (() => {
          if (window.webkit && window.webkit.__kite) return;
          const pending = new Map();
          let seq = 0;
          const replies = new Set(\(json(set.replyHandlers)));
          const send = (name, body, reply = replies.has(name)) => {
            const id = ++seq;
            let value = null;
            try { value = JSON.parse(JSON.stringify(body === undefined ? null : body)); } catch (e) {}
            const done = reply ? new Promise((resolve, reject) => pending.set(id, { resolve, reject })) : Promise.resolve(undefined);
            try { chrome.runtime.sendMessage({ k: "msg", name, body: value, id, reply }); }
            catch (e) { pending.delete(id); return Promise.reject(e); }
            return done;
          };
          chrome.runtime.onMessage.addListener((m, sender) => {
            if (sender.id !== chrome.runtime.id || !m || m.k !== "reply") return;
            const p = pending.get(m.id);
            if (!p) return;
            pending.delete(m.id);
            if (m.error != null) p.reject(new Error(String(m.error))); else p.resolve(m.value);
          });
          const handlers = new Proxy(Object.create(null), {
            get: (_, name) => typeof name === "string" ? { postMessage: (body) => send(name, body) } : undefined,
          });
          window.webkit = { __kite: true, messageHandlers: handlers };
          // A player can create its own frame long after the tab committed, or
          // return from the back/forward cache after the preference changed.
          let settings = {};
          window.__kiteApplySettings = value => {
            settings = value;
            window.__kiteVideoFEnabled = value.fullscreenKey;
          };
          const refresh = () => send('kiteFrameSettings', null, true).then(window.__kiteApplySettings, () => {});
          // Chromium has no WKNavigationAction policy callback. Leave ordinary links,
          // downloads and site-handled clicks to Chromium. Only a trusted click in
          // the isolated world can ask Kite for one of its modifier-click actions.
          const modifiedLink = e => {
            if (!e.isTrusted || e.defaultPrevented || e.button !== 0 || e.ctrlKey || !(e.shiftKey || e.altKey)) return;
            if (e.metaKey && (!e.altKey || e.shiftKey)) return;
            const action = e.metaKey ? 'little' : e.altKey ? 'split' : 'peek';
            if (!settings[action] || !chrome.runtime?.id) return;
            const link = e.composedPath().find(n => n instanceof HTMLAnchorElement || n instanceof HTMLAreaElement);
            if (!link || link.hasAttribute('download') || !/^https?:$/.test(link.protocol)) return;
            e.preventDefault();
            send('kiteModifiedLink', { action, href: link.href }).catch(() => {});
          };
          document.addEventListener('DOMContentLoaded', () => {
            refresh();
            addEventListener('click', modifiedLink);
          }, { once: true });
          addEventListener('pageshow', e => { if (e.persisted) refresh(); });
          if (window !== top || !window.navigation) return;
          // A cross-site traversal can disconnect the old frame before its pagehide
          // message arrives. Remember the offset when scrolling stops as well.
          const savePosition = () => {
            const key = navigation.currentEntry?.key;
            if (key && history.scrollRestoration === 'auto')
              send('kiteHistoryPosition', [key, scrollX, scrollY]).catch(() => {});
          };
          addEventListener('scrollend', savePosition, { passive: true });
          addEventListener('pagehide', savePosition);
          // Dynamic results can be too short at first. Leave cached pages and
          // sites that restore their own scroll positions alone.
          addEventListener('pageshow', async e => {
            if (e.persisted || performance.getEntriesByType('navigation')[0]?.type !== 'back_forward') return;
            const key = navigation.currentEntry?.key;
            if (!key || history.scrollRestoration !== 'auto') return;
            const cancel = new AbortController();
            const stop = () => cancel.abort();
            for (const type of ['wheel', 'touchstart', 'pointerdown', 'keydown', 'pagehide'])
              addEventListener(type, stop, { capture: true, passive: true, signal: cancel.signal });
            const timer = setTimeout(stop, 2000);
            const point = await send('kiteHistoryPosition', key, true).catch(() => null);
            if (!point || cancel.signal.aborted) { clearTimeout(timer); stop(); return; }
            const [x, y] = point;
            const restore = () => {
              if (navigation.currentEntry?.key !== key || history.scrollRestoration !== 'auto') return stop();
              if (scrollX !== x || scrollY !== y) scrollTo({ left: x, top: y, behavior: 'instant' });
              if (Math.abs(scrollX - x) < 1 && Math.abs(scrollY - y) < 1) stop();
            };
            const observer = new ResizeObserver(restore);
            cancel.signal.addEventListener('abort', () => { observer.disconnect(); clearTimeout(timer); });
            observer.observe(document.documentElement);
            if (document.body) observer.observe(document.body);
            restore();
          });
        })();
        """
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }
}
