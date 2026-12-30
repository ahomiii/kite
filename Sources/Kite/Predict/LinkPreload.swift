import WebKit

/// The page side of preloading links (docs/predictive-preload.md, "Links"): a script in Kite's
/// content world, main frame of every normal tab's page in Performance mode, that tells the
/// Preloader
/// - `cand`: a link worth loading is on screen: the first result of a search results page
///   (Google, Bing, DuckDuckGo, Brave Search, Kagi, Startpage) or the page's "next page"
///   (`rel=next`), `Preloader.linkCandidate`,
/// - `off`: a link the Preloader loaded for is no longer on screen (`Preloader.linkOffScreen`),
/// - `edited`: the user typed into the page (`Preloader.documentEdited`).
/// The page cannot see or call any of it (another content world). Hovering and pressing a link
/// need no script: WebKit and the web view report them (TabWebDelegate → Preconnect.hover →
/// `Preloader.hoverLink`; KiteWebView.mouseDown → `Preloader.pressLink`).
///
/// Cost: one capturing input listener (it stops after the first input); the candidate scan is a few `querySelector` calls at
/// load (and a few times while a results page fills in); the on-screen check runs only while
/// the Preloader holds a page for a link of this page (a scroll-throttled pass, once a second).
@MainActor
final class LinkPreload: NSObject, WKScriptMessageHandler, PageMessageReceiver {
    static let shared = LinkPreload()
    static let handlerName = "kitePreload"

    /// The controllers that have the script (a handler name can be added only once).
    private let installed = NSHashTable<WKUserContentController>.weakObjects()

    /// WebEngine.configureFresh: every normal configuration, in Performance mode.
    static func install(on controller: WKUserContentController, isPrivate: Bool, chromium: Bool = false) {
        guard !isPrivate, Predict.mode.preloads, !shared.installed.contains(controller) else { return }
        shared.installed.add(controller)
        controller.add(shared, contentWorld: FeatureWorld.world, name: handlerName)
        controller.addUserScript(chromium ? chromiumUserScript : userScript)
    }

    private static let userScript = WKUserScript(source: script, injectionTime: .atDocumentEnd,
                                                 forMainFrameOnly: true, in: FeatureWorld.world)
    /// Chromium pages: the same script, which also takes the click on a link whose page is loaded hidden (WebKit
    /// does that in its navigation policy, which Chromium tabs have none of): `open`.
    private static let chromiumUserScript = WKUserScript(source: chromiumScript, injectionTime: .atDocumentEnd,
                                                         forMainFrameOnly: true, in: FeatureWorld.world)
    static let chromiumScript = script.replacingOccurrences(of: "const takesClicks = false;", with: "const takesClicks = true;")

    /// The mode became Performance: the open tabs' pages get the script now (their next pages
    /// through the user script).
    static func installInOpenTabs() {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] where !controller.model.isPrivate {
            for tab in controller.model.allTabs {
                guard let webView = tab.webView, !tab.isPrivate else { continue }
                let contents = webView.configuration.userContentController
                // Chromium can have navigated while Performance was off. The handler
                // still exists on the tab, but the new document needs its listener.
                guard webView.isChromium || !shared.installed.contains(contents) else { continue }
                install(on: contents, isPrivate: false, chromium: webView.isChromium)
                webView.evaluateJavaScript(webView.isChromium ? chromiumScript : script, in: nil, in: FeatureWorld.world, completionHandler: nil)
            }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        handle(PageMessage(message))
    }

    /// Chromium pages (ChromiumWebView.deliver).
    func receive(_ message: PageMessage) async throws -> Any? {
        handle(message)
        return nil
    }

    private func handle(_ message: PageMessage) {
        guard message.isMainFrame, let webView = message.webView,
              let body = message.body as? [String: Any], let kind = body["k"] as? String,
              !Preloader.isHidden(webView) else { return }
        // Recorded in every mode: the page reports its first input only once, and after a
        // switch back to Performance a preloaded page must still not replace the edited one.
        if kind == "edited" { Preloader.shared.documentEdited(webView); return }
        guard kind == "open" || Predict.mode.preloads, let href = body["href"] as? String, let url = URL(string: href),
              let tab = Features.tab(for: webView) else { return }
        switch kind {
        case "cand":
            guard Predict.allowed else { return }
            Preloader.shared.linkCandidate(url, kind: body["kind"] as? String == "next" ? .next : .result, in: webView, of: tab)
        case "off":
            Preloader.instance?.linkOffScreen(url, in: webView)
        case "open":
            // A new tab can take over the same hidden page as a click in this tab.
            guard let page = webView as? ChromiumWebView, tab.webView === page,
                  let model = tab.owner, ["http", "https"].contains(url.scheme?.lowercased()) else { return }
            if let background = body["background"] as? Bool {
                let opened = model.newTab(url: url, select: !background, after: tab)
                if background { opened.loadInBackground(size: page.bounds.size) }
                return
            }
            page.rememberPosition(body["position"])
            if !tab.adoptPreloadedLink(url) { tab.load(url, referrer: Preloader.referrer(for: url, from: webView.url)) }
            clicksTaken += 1
        default:
            break
        }
    }

    /// Clicks a Chromium page handed to Kite (`open`, self-tests).
    private(set) var clicksTaken = 0

    /// Tells `webView`'s page which of its links the Preloader holds a page for (it reports when
    /// one leaves the screen).
    static func watch(_ webView: WKWebView?) {
        guard let webView, let preloader = Preloader.instance else { return }
        let list = preloader.watchedLinks(in: webView).map { ["href": $0.url.absoluteString, "kind": $0.kind.rawValue] }
        guard let data = try? JSONSerialization.data(withJSONObject: list), let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kitePreload && window.__kitePreload.watch(\(json))", in: nil, in: FeatureWorld.world,
                                   completionHandler: nil)
    }

    /// The window shows `webView`'s page now (a tab switch): its candidates are offered again.
    static func shown(_ webView: WKWebView) {
        guard Predict.mode.preloads, Predict.allowed else { return }
        webView.evaluateJavaScript("window.__kitePreload && window.__kitePreload.scan(true)", in: nil, in: FeatureWorld.world,
                                   completionHandler: nil)
    }

    static let script = #"""
    (() => {
      if (window.__kitePreload) return;
      const post = (m) => { try { webkit.messageHandlers.kitePreload.postMessage(m); } catch (_) {} };
      const takesClicks = false;
      const bare = (u) => { const i = u.indexOf('#'); return i < 0 ? u : u.slice(0, i); };
      const isLink = (n) => n && n.nodeType === 1 && (n.localName === 'a' || n.localName === 'area') && typeof n.href === 'string' && n.href;
      // A web page other than this document (another fragment of it is no page load).
      const web = (a) => /^https?:/i.test(a.href) && !a.hasAttribute('download') && bare(a.href) !== bare(location.href);

      // The user typed into the page: nothing of it is loaded ahead of time or replaced any more
      // (its "unsaved changes" prompt and form state stay).
      let edited = false;
      addEventListener('input', (e) => {
        if (edited || !e.isTrusted) return;
        edited = true;
        post({ k: 'edited', href: location.href });
      }, true);

      const onScreen = (el) => {
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0 && r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth;
      };
      const nearEnd = () => {
        const doc = document.scrollingElement || document.documentElement;
        return doc.scrollHeight > 0 && doc.scrollTop + innerHeight >= doc.scrollHeight * 0.5;
      };

      // Links the Preloader holds a page for: report the ones that left the screen.
      let watched = [];
      let interval = 0;
      const check = () => {
        if (!watched.length) return;
        let links;
        for (const w of watched) {
          const a = w.visible;
          if (a && a.getRootNode() === document && a.hasAttribute('href') && a.href === w.href && onScreen(a)) continue;
          // A replacement or another copy of the same link may still be visible.
          // Do at most one full lookup, retaining only links we hold pages for.
          if (!links) {
            links = new Map(watched.map(item => [item.href, []]));
            for (const el of document.querySelectorAll('a[href], area[href]')) {
              links.get(el.href)?.push(el);
            }
          }
          const list = links.get(w.href);
          w.visible = list.find(onScreen);
          // A next page known only from <link rel=next>: wanted once half the page is read.
          const on = w.visible || (!list.length && w.kind === 'next' && nearEnd());
          if (!on) post({ k: 'off', href: w.href });
        }
      };

      // Candidates: the first result of a search results page, the next page.
      const engines = [
        [/(^|\.)google\.[a-z.]+$/, () => { const h = document.querySelector('#search a h3, #rso a h3'); return h && h.closest('a'); }],
        [/(^|\.)bing\.com$/, () => document.querySelector('#b_results > li.b_algo h2 a')],
        [/(^|\.)duckduckgo\.com$/, () => document.querySelector('a[data-testid="result-title-a"], a.result__a')],
        [/^search\.brave\.com$/, () => document.querySelector('#results .snippet[data-type="web"] a[href^="http"]')],
        [/(^|\.)kagi\.com$/, () => document.querySelector('a.__sri_title_link, .search-result h3 a')],
        [/(^|\.)startpage\.com$/, () => document.querySelector('a.result-title, a.w-gl__result-title')],
      ];
      const firstResult = () => {
        if (!/[?&](q|query)=/.test(location.search)) return null;
        for (const [host, find] of engines) {
          if (!host.test(location.hostname)) continue;
          const a = find();
          return a && web(a) ? a : null;
        }
        return null;
      };
      const nextPage = () => {
        const a = document.querySelector('a[rel~="next" i][href], a#pnnext[href], a.sb_pagN[href]');
        if (a && web(a)) return { href: a.href, a };
        const link = document.querySelector('link[rel~="next" i][href]');
        if (link && /^https?:/i.test(link.href) && bare(link.href) !== bare(location.href)) return { href: link.href, a: null };
        return null;
      };
      const offered = new Set();
      const scan = (again) => {
        if (again) offered.clear();
        if (document.visibilityState !== 'visible') return;
        const result = firstResult();
        if (result && onScreen(result) && !offered.has(result.href)) {
          offered.add(result.href);
          post({ k: 'cand', kind: 'result', href: result.href });
        }
        const next = nextPage();
        if (next && (next.a ? onScreen(next.a) : nearEnd()) && !offered.has(next.href)) {
          offered.add(next.href);
          post({ k: 'cand', kind: 'next', href: next.href });
        }
      };

      let pending = 0;
      const soon = () => {
        if (pending) return;
        pending = setTimeout(() => { pending = 0; check(); scan(false); }, 200);
      };
      addEventListener('scroll', soon, { capture: true, passive: true });
      addEventListener('resize', soon, { passive: true });
      document.addEventListener('visibilitychange', () => scan(false));
      // Results pages that fill in after load.
      scan(false);
      let rounds = 0;
      const early = setInterval(() => { scan(false); if (++rounds >= 6) clearInterval(early); }, 1500);

      // Chromium: a click on a link Kite holds a page for, that the page itself didn't handle, goes to Kite,
      // which shows that page (a listener on the window, after the page's own; the page sees its click as usual).
      if (takesClicks) {
        const takeClick = (e) => {
          if (!watched.length || !e.isTrusted || e.defaultPrevented || e.ctrlKey || e.altKey || !chrome.runtime?.id) return;
          const middle = e.type === 'auxclick' && e.button === 1;
          const newTab = middle || e.metaKey;
          if ((!middle && e.button !== 0) || (!newTab && e.shiftKey)) return;
          let a = null;
          for (const n of e.composedPath()) { if (isLink(n)) { a = n; break; } }
          if (!a || !web(a) || !watched.some((w) => w.href === a.href)) return;
          const target = (a.getAttribute('target') ?? document.querySelector('base[target]')?.target ?? '').toLowerCase();
          // A named window or a page needing its opener must be opened by Chromium.
          if (target && !['_self', '_top', '_blank'].includes(target)) return;
          if (target === '_blank' && a.relList.contains('opener')) return;
          e.preventDefault();
          if (newTab || target === '_blank') {
            post({ k: 'open', href: a.href, background: newTab && !e.shiftKey });
            return;
          }
          // A preload cloned the history at hover time. Carry the exact position
          // at the click, even during a scroll or if the old renderer closes now.
          const position = history.scrollRestoration === 'auto' ? [window.navigation?.currentEntry?.key, scrollX, scrollY] : null;
          post({ k: 'open', href: a.href, position });
        };
        addEventListener('click', takeClick);
        addEventListener('auxclick', takeClick);
      }

      Object.defineProperty(window, '__kitePreload', { value: Object.freeze({
        watch(list) {
          watched = Array.isArray(list) ? list : [];
          if (watched.length && !interval) interval = setInterval(check, 1000);
          if (!watched.length && interval) { clearInterval(interval); interval = 0; }
          if (watched.length) setTimeout(check, 0);
        },
        scan,
      }) });
    })();
    """#
}
