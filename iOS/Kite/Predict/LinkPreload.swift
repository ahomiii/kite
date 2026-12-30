import UIKit
import WebKit

/// The page side of preloading links on iPhone and iPad (docs/ios-preload.md, "Links"): a
/// script in Kite's content world, main frame of every normal tab's page in Performance mode,
/// that tells the Preloader
/// - `press` / `unpress`: a finger (or the pointer's button) went down on a link, or that touch
///   became a scroll (`Preloader.pressLink`, `pressCancelled`). The tap follows ~100 ms later;
///   the hidden page has that head start, and the tap takes it over.
/// - `hover`: iPad with a trackpad or mouse: the pointer rested 65 ms on a link, or left it
///   (`Preloader.hoverLink`, the Mac's rule; no pointer net on iOS).
/// - `cand`: a search results page's first result or the page's "next page" is on screen (the
///   Mac's scan, `Preloader.linkCandidate`).
/// - `visible`: the links on screen once scrolling stopped, with what `LinkRanking` scores them by.
/// - `off`: a link the Preloader loaded for is no longer on screen (`Preloader.linkOffScreen`).
/// - `edited`: the user typed into the page (`Preloader.documentEdited`).
/// - `selfnav`: a tap on a link changed the address without a page load (the site handles its
///   links itself: `Preloader.selfNavigated`).
/// The page cannot see or call any of it (another content world). In Efficiency mode no page has
/// the script: switching to Efficiency removes it and stops it in open pages.
///
/// Cost: passive listeners; the on-screen pass (one `getBoundingClientRect` per link, styles
/// only for the few dozen on screen, ~1 ms on a news front page) runs once 300 ms after
/// scrolling stopped, never while it scrolls.
@MainActor
final class LinkPreload: NSObject, WKScriptMessageHandler {
    static let shared = LinkPreload()
    static let handlerName = "kitePreload"

    /// The controllers that have the script (a handler name can be added only once).
    private let installed = NSHashTable<WKUserContentController>.weakObjects()
    private var userScripts: [ObjectIdentifier: WKUserScript] = [:]

    static func install() {
        PageScripts.register { controller, isPrivate in install(on: controller, isPrivate: isPrivate) }
        Predict.onModeChange { mode in mode.preloads ? installInOpenTabs() : removeEverywhere() }
        // A page whose web view was made before the switch to Performance (the spare web view).
        WebHooks.shared.didCommit.append { tab in
            guard Predict.mode.preloads, !tab.isPrivate, let webView = tab.webView,
                  !shared.installed.contains(webView.configuration.userContentController) else { return }
            install(on: webView.configuration.userContentController, isPrivate: false)
            webView.evaluateJavaScript(script, in: nil, in: FeatureWorld.world, completionHandler: nil)
        }
    }

    /// Every normal configuration, in Performance mode (PageScripts).
    static func install(on controller: WKUserContentController, isPrivate: Bool) {
        guard !isPrivate, Predict.mode.preloads, !shared.installed.contains(controller) else { return }
        shared.installed.add(controller)
        controller.add(shared, contentWorld: FeatureWorld.world, name: handlerName)
        let user = WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: FeatureWorld.world)
        shared.userScripts[ObjectIdentifier(controller)] = user
        controller.addUserScript(user)
    }

    /// The mode became Performance: the open tabs' pages get the script now (their next pages
    /// through the user script).
    private static func installInOpenTabs() {
        for browser in BrowserViewController.all {
            for tab in browser.store.allTabs where !tab.isPrivate {
                guard let webView = tab.webView, !shared.installed.contains(webView.configuration.userContentController) else { continue }
                install(on: webView.configuration.userContentController, isPrivate: false)
                webView.evaluateJavaScript(script, in: nil, in: FeatureWorld.world, completionHandler: nil)
            }
        }
    }

    /// The mode became Efficiency: no page keeps the script or its listeners.
    private static func removeEverywhere() {
        for browser in BrowserViewController.all {
            for tab in browser.store.allTabs {
                tab.webView?.evaluateJavaScript("window.__kitePreload && window.__kitePreload.stop()", in: nil, in: FeatureWorld.world,
                                                completionHandler: nil)
            }
        }
        for controller in shared.installed.allObjects {
            controller.removeScriptMessageHandler(forName: handlerName, contentWorld: FeatureWorld.world)
            if let user = shared.userScripts[ObjectIdentifier(controller)] {
                let others = controller.userScripts.filter { $0 !== user }
                controller.removeAllUserScripts()
                for other in others { controller.addUserScript(other) }
            }
        }
        shared.installed.removeAllObjects()
        shared.userScripts.removeAll()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let webView = message.webView as? KiteWebView,
              let tab = webView.tab, tab.webView === webView, !Preloader.isHidden(webView),
              let body = message.body as? [String: Any], let kind = body["k"] as? String else { return }
        // Recorded in every mode (as on the Mac): a page reports its first input only once and its
        // script outlives a switch to Efficiency, so after a switch back to Performance a
        // preloaded page must still not replace the edited one.
        if kind == "edited" { Preloader.shared.documentEdited(webView); return }
        guard Predict.mode.preloads else { return }
        let url = (body["href"] as? String).flatMap(URL.init(string:))
        switch kind {
        case "press":
            guard let url, Predict.allowed else { return }
            Preloader.shared.pressLink(url, in: webView, of: tab)
        case "unpress":
            if let url { Preloader.instance?.pressCancelled(url, in: webView) }
        case "hover":
            guard Predict.allowed || url == nil else { return }
            if url != nil || Preloader.instance != nil { Preloader.shared.hoverLink(url, in: webView, of: tab) }
        case "cand":
            guard let url, Predict.allowed else { return }
            Preloader.shared.linkCandidate(url, kind: body["kind"] as? String == "next" ? .next : .result, in: webView, of: tab)
        case "visible":
            guard Predict.allowed, let list = body["links"] as? [[String: Any]] else { return }
            let viewport = CGSize(width: body["vw"] as? Double ?? 0, height: body["vh"] as? Double ?? 0)
            Preloader.shared.visibleLinks(list.compactMap(LinkRanking.Link.init), viewport: viewport, in: webView, of: tab)
        case "off":
            if let url { Preloader.instance?.linkOffScreen(url, in: webView) }
        case "selfnav":
            Preloader.shared.selfNavigated(webView)
        default:
            break
        }
    }

    /// Tells `webView`'s page which of its links the Preloader holds a page for (it reports when
    /// one leaves the screen).
    static func watch(_ webView: WKWebView?) {
        guard let webView, let preloader = Preloader.instance else { return }
        let list = preloader.watchedLinks(in: webView).map { ["href": $0.url.absoluteString, "kind": $0.kind.rawValue] }
        guard let data = try? JSONSerialization.data(withJSONObject: list), let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.__kitePreload && window.__kitePreload.watch(\(json))", in: nil, in: FeatureWorld.world,
                                   completionHandler: nil)
    }

    static let script = #"""
    (() => {
      if (window.__kitePreload) { window.__kitePreload.start(); return; }
      const post = (m) => { try { webkit.messageHandlers.kitePreload.postMessage(m); } catch (_) {} };
      const bare = (u) => { const i = u.indexOf('#'); return i < 0 ? u : u.slice(0, i); };
      const linkOf = (n) => {
        const a = n && n.nodeType === 1 ? n.closest('a[href], area[href]') : null;
        return a && typeof a.href === 'string' && a.href ? a : null;
      };
      // A web page other than this document (another fragment of it is no page load).
      const web = (a) => /^https?:/i.test(a.href) && !a.hasAttribute('download') && bare(a.href) !== bare(location.href);
      let running = true;
      const on = [];
      const listen = (target, type, fn, options) => { target.addEventListener(type, fn, options); on.push([target, type, fn, options]); };

      // The user typed into the page: nothing of it is loaded ahead of time or replaced any more
      // (its "unsaved changes" prompt and form state stay).
      let edited = false;
      listen(window, 'input', (e) => {
        if (edited || !e.isTrusted) return;
        edited = true;
        post({ k: 'edited', href: location.href });
      }, true);

      // Pressed: the tap follows. A touch that turns into a scroll is cancelled by the browser.
      let pressed = null;
      listen(window, 'pointerdown', (e) => {
        if (!e.isTrusted || !e.isPrimary || e.button !== 0 || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) return;
        const a = linkOf(e.target);
        if (!a || !web(a) || (a.target && a.target !== '_self' && a.target !== '_top')) return;
        pressed = a.href;
        post({ k: 'press', href: a.href });
      }, { capture: true, passive: true });
      listen(window, 'pointercancel', () => {
        if (pressed) post({ k: 'unpress', href: pressed });
        pressed = null;
      }, { capture: true, passive: true });

      // A tap on a link that changed the address without loading a page: the site handles its
      // own links (nothing it links to is worth loading ahead of time).
      listen(window, 'click', (e) => {
        const a = e.isTrusted ? linkOf(e.target) : null;
        if (!a || !web(a)) return;
        const before = bare(location.href);
        setTimeout(() => { if (bare(location.href) !== before) post({ k: 'selfnav', href: location.href }); }, 600);
      }, { capture: true, passive: true });

      // A trackpad or mouse on iPad: the pointer rested 65 ms on a link (the Mac's rule).
      let hoverLink = null, hoverSent = null, hoverTimer = 0;
      listen(window, 'pointermove', (e) => {
        if (e.pointerType !== 'mouse') return;
        const a = linkOf(e.target);
        const href = a && web(a) ? a.href : null;
        clearTimeout(hoverTimer);
        if (href !== hoverLink && hoverSent) { post({ k: 'hover', href: null }); hoverSent = null; }
        hoverLink = href;
        if (href && href !== hoverSent) hoverTimer = setTimeout(() => { hoverSent = href; post({ k: 'hover', href }); }, 65);
      }, { capture: true, passive: true });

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
        const links = new Map();
        for (const a of document.querySelectorAll('a[href], area[href]')) {
          if (typeof a.href !== 'string') continue;
          const list = links.get(a.href);
          if (list) list.push(a); else links.set(a.href, [a]);
        }
        for (const w of watched) {
          const list = links.get(w.href) || [];
          // A next page known only from <link rel=next>: wanted once half the page is read.
          const shown = list.length ? list.some(onScreen) : (w.kind === 'next' && nearEnd());
          if (!shown) post({ k: 'off', href: w.href });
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

      // The links on screen, merged by address, with what the ranking needs (LinkRanking).
      const chrome = 'nav, header, footer, aside, [role="navigation"], [role="banner"], [role="contentinfo"], '
        + '[role="complementary"], [role="menu"], [role="menubar"], [role="tablist"], [role="dialog"]';
      const visible = () => {
        const all = document.links;
        if (!all.length || all.length > 5000) return [];
        const vw = innerWidth, vh = innerHeight, found = new Map();
        for (const a of all) {
          if (found.size >= 80) break;
          if (!web(a) || (a.target && a.target !== '_self' && a.target !== '_top')) continue;
          const r = a.getBoundingClientRect();
          if (r.width < 8 || r.height < 8 || r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) continue;
          const w = Math.min(r.right, vw) - Math.max(r.left, 0), h = Math.min(r.bottom, vh) - Math.max(r.top, 0);
          const style = getComputedStyle(a);
          if (style.visibility === 'hidden' || +style.opacity === 0) continue;
          const text = (a.textContent || '').trim().length;
          const link = {
            href: a.href, x: r.left, y: r.top, w: r.width, h: r.height, area: w * h,
            font: parseFloat(style.fontSize) || 16,
            headline: !!(a.closest('h1, h2, h3') || a.querySelector('h1, h2, h3')),
            chrome: !!a.closest(chrome), text, image: !!a.querySelector('img, picture, video'),
            full: w * h >= r.width * r.height * 0.9,
          };
          const seen = found.get(a.href);
          if (!seen) { found.set(a.href, link); continue; }
          seen.area += link.area;
          seen.font = Math.max(seen.font, link.font);
          seen.headline ||= link.headline; seen.image ||= link.image; seen.full ||= link.full;
          seen.chrome &&= link.chrome;
          seen.text = Math.max(seen.text, text);
          if (link.y < seen.y) { seen.y = link.y; seen.x = link.x; seen.h = link.h; seen.w = link.w; }
        }
        return [...found.values()];
      };

      const offered = new Set();
      let lastVisible = '';
      const scan = (again) => {
        if (!running || document.visibilityState !== 'visible') return;
        if (again) { offered.clear(); lastVisible = ''; }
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
        const links = visible();
        const key = links.map((l) => l.href).join(' ');
        if (key !== lastVisible) {
          lastVisible = key;
          post({ k: 'visible', links, vw: innerWidth, vh: innerHeight });
        }
      };

      // Once scrolling stopped (300 ms without a scroll event); never while it moves.
      let pending = 0;
      const settle = () => {
        clearTimeout(pending);
        pending = setTimeout(() => { pending = 0; check(); scan(false); }, 300);
      };
      let early = 0;
      const start = () => {
        if (!running) {
          running = true;
          for (const [target, type, fn, options] of on) target.addEventListener(type, fn, options);
        }
        scan(false);
        let rounds = 0;
        clearInterval(early);
        // Results pages and feeds that fill in after load.
        early = setInterval(() => { if (!pending) scan(false); if (++rounds >= 4) clearInterval(early); }, 1500);
      };
      listen(window, 'scroll', settle, { capture: true, passive: true });
      listen(window, 'resize', settle, { passive: true });
      // Back on screen (a tab switch): its links are offered again.
      listen(document, 'visibilitychange', () => scan(true));

      Object.defineProperty(window, '__kitePreload', { value: Object.freeze({
        watch(list) {
          watched = Array.isArray(list) ? list : [];
          if (watched.length && !interval) interval = setInterval(check, 1000);
          if (!watched.length && interval) { clearInterval(interval); interval = 0; }
          if (watched.length) setTimeout(check, 0);
        },
        scan,
        start,
        stop() {
          running = false;
          for (const [target, type, fn, options] of on) target.removeEventListener(type, fn, options);
          clearTimeout(pending); clearTimeout(hoverTimer); clearInterval(early); clearInterval(interval);
          interval = 0; watched = [];
        },
      }) });
      start();
    })();
    """#
}

/// Which links on screen load hidden (`.visible`): fixed rules, no net (docs/ios-preload.md,
/// "Ranking links on screen"). A link may load only if it cannot be an action (`hoverLoads`:
/// the page's own site without a query, or a result on a search page), is not in the page's
/// chrome (navigation, header, footer, sidebars, menus, dialogs) and is not a page of the tab's
/// back/forward list (the user just came from there). Among those, what the eye goes to first:
///
///     score = log2(1 + area / 2000)            size: a card or a headline, not an inline link
///           + 1.5 if it is or holds a headline (h1 to h3)
///           + 0.5 if its text is 20 characters or more (an article title)
///           - 1   if its text is under 4 characters and it holds no picture ("1", "»", an icon)
///           + clamp((font size - 16) / 8, -0.5, 1)
///           - 1.5 * |center height / screen height - 0.4|   where the eye rests
///           - 0.5 if partly off screen
///
/// The best one loads if it scores 1.5 or more (a plain inline link of 2000 px² in the middle
/// scores 1, a list entry with a title 3.3, a news card 5 to 7); the second one only at 2.5 or
/// more. The next four get their connection opened.
@MainActor
enum LinkRanking {
    struct Link {
        var url: URL
        var rect: CGRect
        var area: Double
        var font: Double
        var headline: Bool
        var chrome: Bool
        var text: Int
        var image: Bool
        var full: Bool

        init(url: URL, rect: CGRect, area: Double, font: Double = 16, headline: Bool = false, chrome: Bool = false,
             text: Int = 0, image: Bool = false, full: Bool = true) {
            (self.url, self.rect, self.area, self.font, self.headline) = (url, rect, area, font, headline)
            (self.chrome, self.text, self.image, self.full) = (chrome, text, image, full)
        }

        /// From the page script's message.
        init?(_ body: [String: Any]) {
            guard let href = body["href"] as? String, let url = URL(string: href) else { return nil }
            func number(_ key: String) -> Double { (body[key] as? NSNumber)?.doubleValue ?? 0 }
            self.init(url: url, rect: CGRect(x: number("x"), y: number("y"), width: number("w"), height: number("h")),
                      area: number("area"), font: body["font"] == nil ? 16 : number("font"),
                      headline: body["headline"] as? Bool ?? false, chrome: body["chrome"] as? Bool ?? false,
                      text: Int(number("text")), image: body["image"] as? Bool ?? false, full: body["full"] as? Bool ?? true)
        }
    }

    struct Ranked {
        let url: URL
        let score: Double
    }

    static let firstThreshold = 1.5
    static let secondThreshold = 2.5

    static func score(_ link: Link, viewport: CGSize) -> Double {
        var score = log2(1 + link.area / 2000)
        if link.headline { score += 1.5 }
        if link.text >= 20 { score += 0.5 }
        if link.text < 4, !link.image { score -= 1 }
        score += min(1, max(-0.5, (link.font - 16) / 8))
        if viewport.height > 0 { score -= 1.5 * abs(Double(link.rect.midY / viewport.height) - 0.4) }
        if !link.full { score -= 0.5 }
        return score
    }

    /// The links that may load, best first. `visited`: the tab's back/forward pages (no fragment).
    static func rank(_ links: [Link], viewport: CGSize, page: URL, visited: Set<String>) -> [Ranked] {
        links.filter { link in
            !link.chrome && Preloader.hoverLoads(link.url, from: page)
                && !visited.contains(Preloader.withoutFragment(link.url))
                && Preloader.withoutFragment(link.url) != Preloader.withoutFragment(page)
        }
        .map { Ranked(url: $0.url, score: score($0, viewport: viewport)) }
        .sorted { $0.score > $1.score }
    }

    /// What loads hidden: the best one at `firstThreshold`, the second at `secondThreshold`.
    static func picks(_ ranked: [Ranked]) -> [Ranked] {
        var picks: [Ranked] = []
        if let first = ranked.first, first.score >= firstThreshold { picks.append(first) }
        if picks.count == 1, ranked.count > 1, ranked[1].score >= secondThreshold { picks.append(ranked[1]) }
        return picks
    }
}
