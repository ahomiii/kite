import AppKit
import WebKit

/// Brave Speedreader-style reader mode.
///
/// - Detection: after a main-frame load of an http(s) page, Mozilla's tiny
///   `isProbablyReaderable` (Resources/Pages/reader, Apache-2.0) runs in an
///   isolated world. That is the only cost on pages where reader mode is unused.
/// - Activation: the full Readability.js runs once, on demand, on a clone of
///   the document; the article is rendered into the same tab with
///   `loadSimulatedRequest` at the article's own URL (relative images keep
///   working, no page script runs: the reader page forbids scripts by CSP).
/// - Controls (theme, font, size) run in the isolated world and persist in
///   UserDefaults.
@MainActor
enum ReaderMode {
    private static let detector = "reader/Readability-readerable.js"
    private static let extractor = "reader/Readability.js"

    // MARK: Hooks

    static func didCommit(tab: Tab, webView: WKWebView, navigation: WKNavigation?) {
        let state = TabFeatureState.of(tab)
        // Any commit settles a pending reader load: it is the reader page only if
        // it is that very navigation (WebKit may pass nil; then the URL decides).
        let pending = state.readerPending, pendingURL = state.readerPendingURL
        state.readerPending = nil
        state.readerPendingURL = nil
        if let pending, navigation.map({ $0 === pending }) ?? (webView.url == pendingURL) {
            state.readerActive = true
        } else {
            state.readerActive = false
            state.readerSourceURL = nil
            state.isReaderable = false
            state.hasVideo = false
        }
    }

    static func didFail(tab: Tab, navigation: WKNavigation?) {
        guard let state = TabFeatureState.existing(tab), let pending = state.readerPending,
              navigation.map({ $0 === pending }) ?? true else { return }
        state.readerPending = nil
        state.readerPendingURL = nil
        PageActions.refresh(for: tab)
    }

    static func didFinish(tab: Tab, webView: WKWebView) {
        let state = TabFeatureState.of(tab)
        if state.readerActive {
            installControls(in: webView)
            return
        }
        guard let scheme = webView.url?.scheme, scheme == "http" || scheme == "https",
              let source = FeatureWorld.script(detector) else { return }
        let script = """
        (function(){ \(source)
        var r = false; try { r = isProbablyReaderable(document); } catch (e) {}
        return { readerable: r, video: !!document.querySelector('video') }; })()
        """
        FeatureWorld.run(script, in: webView) { [weak tab] value in
            guard let tab, let result = value as? [String: Any] else { return }
            let state = TabFeatureState.of(tab)
            let readerable = result["readerable"] as? Bool ?? false
            state.hasVideo = result["video"] as? Bool ?? false
            if readerable != state.isReaderable {
                state.isReaderable = readerable
                PageActions.refresh(for: tab)
            }
        }
    }

    // MARK: State

    static func isAvailable(_ tab: Tab?) -> Bool {
        guard let tab, let state = TabFeatureState.existing(tab) else { return false }
        return state.isReaderable || state.readerActive
    }

    static func isActive(_ tab: Tab?) -> Bool {
        guard let tab else { return false }
        return TabFeatureState.existing(tab)?.readerActive ?? false
    }

    static func toggle(_ tab: Tab) {
        if isActive(tab) { leave(tab) } else { enter(tab) }
    }

    // MARK: Enter / exit

    static func enter(_ tab: Tab) {
        guard let webView = tab.webView, let url = webView.url,
              url.scheme == "http" || url.scheme == "https",
              let source = FeatureWorld.script(extractor) else { return }
        let script = """
        (function(){ \(source)
        try {
          var doc = document.cloneNode(true);
          var a = new Readability(doc, { charThreshold: 250 }).parse();
          if (!a || !a.content) return null;
          var tmp = document.implementation.createHTMLDocument('');
          tmp.body.innerHTML = a.content;
          tmp.body.querySelectorAll('iframe,object,embed,script,style,link,meta,base,form').forEach(function (el) { el.remove(); });
          var words = (a.textContent || '').trim().split(/\\s+/).length;
          return { title: a.title || document.title, byline: a.byline || '', site: a.siteName || '',
                   content: tmp.body.innerHTML, lang: a.lang || document.documentElement.lang || '',
                   dir: a.dir || '', words: words, published: a.publishedTime || '' };
        } catch (e) { return null; } })()
        """
        FeatureWorld.run(script, in: webView) { [weak tab, weak webView] value in
            guard let tab, let webView, tab.webView === webView else { return }
            // The page may have navigated (or entered reader mode) while Readability ran.
            let state = TabFeatureState.of(tab)
            guard webView.url == url, !state.readerActive, !state.readerEntering, state.readerPending == nil else { return }
            guard let article = value as? [String: Any] else { NSSound.beep(); return }
            let html = ReaderPage.html(article, url: url)
            if let page = webView as? ChromiumWebView { enterInPlace(html, page: page, tab: tab, url: url); return }
            state.readerSourceURL = url
            state.readerPendingURL = url
            state.readerPending = webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
            PageActions.refresh(for: tab)
        }
    }

    /// Chromium can't load a page of ours at the article's address (a `data:` page has another address and
    /// no Kite scripts), so the reader page replaces the article's document. `document.open` drops the
    /// site's listeners and the reader page's CSP stops further scripts. The styles go in as a constructed
    /// sheet: the site's own CSP stays in force and may refuse inline ones.
    private static func enterInPlace(_ html: String, page: ChromiumWebView, tab: Tab, url: URL) {
        let state = TabFeatureState.of(tab)
        let document = page.documentNumber
        state.readerEntering = true
        Task { @MainActor [weak tab, weak page] in
            defer { state.readerEntering = false }
            // The site's scripts still live in this window. Without their timers they add nothing to the reader page.
            _ = try? await page?.evaluatePage(expression: """
                (() => {
                  const last = setTimeout(() => {}, 0), frame = requestAnimationFrame(() => {});
                  for (let i = 1; i <= last; i++) clearTimeout(i);
                  for (let i = 1; i <= frame; i++) cancelAnimationFrame(i);
                  window.setTimeout = window.setInterval = window.requestAnimationFrame = () => 0;
                })()
                """, awaitPromise: false, timeout: 3)
            let shown = try? await page?.kiteCallAsync("""
                document.open(); document.write(html); document.close();
                const sheet = new CSSStyleSheet(); sheet.replaceSync(css);
                document.adoptedStyleSheets = [sheet];
                const root = document.documentElement;
                root.style.setProperty('--kr-scale', root.dataset.size / 100);
                scrollTo(0, 0);
                return !!document.querySelector('.kr-page');
                """, arguments: ["html": html, "css": ReaderPage.css], world: PageWorld(FeatureWorld.world)) as? Bool
            guard let tab, let page, tab.webView === page, page.documentNumber == document else { return }
            guard shown == true else { NSSound.beep(); return }
            state.readerSourceURL = url
            state.readerActive = true
            installControls(in: page)
            PageActions.refresh(for: tab)
        }
    }

    static func leave(_ tab: Tab) {
        guard let webView = tab.webView else { return }
        let state = TabFeatureState.of(tab)
        let source = state.readerSourceURL ?? webView.url
        state.readerActive = false
        if webView.isChromium { tab.reload(); PageActions.refresh(for: tab); return }
        if let back = webView.backForwardList.backItem, back.url == source {
            webView.go(to: back)
        } else if let source {
            tab.load(source)
        }
        PageActions.refresh(for: tab)
    }

    // MARK: Controls

    private static let handler = ReaderMessageHandler()
    private static let controllers = NSHashTable<WKUserContentController>.weakObjects()

    private static func installControls(in webView: WKWebView) {
        let controller = webView.configuration.userContentController
        if !controllers.contains(controller) {
            controller.add(handler, contentWorld: FeatureWorld.world, name: "kiteReader")
            controllers.add(controller)
        }
        FeatureWorld.run("""
        (function(){
          if (window.__kiteReader) return; window.__kiteReader = 1;
          var root = document.documentElement;
          var post = function (m) { try { webkit.messageHandlers.kiteReader.postMessage(m); } catch (e) {} };
          var sizeLabel = document.getElementById('kr-size');
          function sync() {
            document.querySelectorAll('[data-theme]').forEach(function (b) { b.setAttribute('aria-pressed', String(b.dataset.theme === root.dataset.theme)); });
            document.querySelectorAll('[data-font]').forEach(function (b) { b.setAttribute('aria-pressed', String(b.dataset.font === root.dataset.font)); });
            if (sizeLabel) sizeLabel.textContent = root.dataset.size + '%';
          }
          var bar = document.querySelector('.kr-bar');
          if (bar) bar.addEventListener('click', function (e) {
            var b = e.target.closest('button'); if (!b) return;
            if (b.dataset.theme) root.dataset.theme = b.dataset.theme;
            else if (b.dataset.font) root.dataset.font = b.dataset.font;
            else if (b.dataset.step) {
              var s = Math.max(70, Math.min(200, parseInt(root.dataset.size, 10) + parseInt(b.dataset.step, 10) * 10));
              root.dataset.size = String(s); root.style.setProperty('--kr-scale', s / 100);
            } else if (b.dataset.action === 'exit') { post({ exit: true }); return; }
            else return;
            sync();
            post({ theme: root.dataset.theme, font: root.dataset.font, size: parseInt(root.dataset.size, 10) });
          });
          sync();
        })()
        """, in: webView)
    }

    fileprivate static func handle(_ body: [String: Any], webView: WKWebView?) {
        if body["exit"] as? Bool == true {
            if let webView, let tab = Features.tab(for: webView) { leave(tab) }
            return
        }
        let defaults = UserDefaults.standard
        if let theme = body["theme"] as? String, ReaderPage.themes.contains(theme) { defaults.set(theme, forKey: "readerTheme") }
        if let font = body["font"] as? String, ReaderPage.fonts.contains(font) { defaults.set(font, forKey: "readerFont") }
        if let size = body["size"] as? Int, (70...200).contains(size) { defaults.set(size, forKey: "readerSize") }
    }
}

private final class ReaderMessageHandler: NSObject, WKScriptMessageHandler, PageMessageReceiver {
    /// The same from a Chromium tab (ChromiumWebView.deliver).
    func receive(_ message: PageMessage) async throws -> Any? {
        guard let body = message.body as? [String: Any] else { return nil }
        let webView = message.webView
        await MainActor.run { ReaderMode.handle(body, webView: webView) }
        return nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        let webView = message.webView
        MainActor.assumeIsolated { ReaderMode.handle(body, webView: webView) }
    }
}

/// The reader page: Brave Speedreader-like typography, four themes, three fonts.
@MainActor
enum ReaderPage {
    static let themes = ["system", "light", "sepia", "dark"]
    static let fonts = ["sans", "serif", "mono"]

    static func html(_ article: [String: Any], url: URL) -> String {
        let defaults = UserDefaults.standard
        let theme = defaults.string(forKey: "readerTheme").flatMap { themes.contains($0) ? $0 : nil } ?? "system"
        let font = defaults.string(forKey: "readerFont").flatMap { fonts.contains($0) ? $0 : nil } ?? "sans"
        let size = defaults.integer(forKey: "readerSize") == 0 ? 100 : min(200, max(70, defaults.integer(forKey: "readerSize")))
        let title = article["title"] as? String ?? ""
        let byline = article["byline"] as? String ?? ""
        let site = (article["site"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (url.host ?? "")
        let content = article["content"] as? String ?? ""
        let words = article["words"] as? Int ?? 0
        let minutes = max(1, Int((Double(words) / 230).rounded()))
        let lang = (article["lang"] as? String ?? "").filter { $0.isLetter || $0 == "-" }
        let dir = (article["dir"] as? String) == "rtl" ? "rtl" : "ltr"
        var meta = [htmlEscape(site)]
        if !byline.isEmpty { meta.append(htmlEscape(byline)) }
        meta.append("\(minutes) min read")
        let themeButtons = themes.map { name in
            "<button class=\"kr-swatch kr-\(name)\" data-theme=\"\(name)\" aria-label=\"\(name.capitalized) theme\" title=\"\(name == "system" ? "Match system" : name.capitalized)\"></button>"
        }.joined()
        let fontButtons = [("sans", "Sans"), ("serif", "Serif"), ("mono", "Mono")].map {
            "<button class=\"kr-text kr-f-\($0.0)\" data-font=\"\($0.0)\">\($0.1)</button>"
        }.joined()
        return """
        <!doctype html>
        <html lang="\(lang)" dir="\(dir)" data-theme="\(theme)" data-font="\(font)" data-size="\(size)" style="--kr-scale:\(Double(size) / 100)">
        <head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: http: data:; media-src https: http:; style-src 'unsafe-inline'; frame-src 'none'; form-action 'none'; base-uri 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="color-scheme" content="light dark">
        <title>\(htmlEscape(title))</title>
        <style>\(css)</style></head>
        <body>
        <div class="kr-bar" role="toolbar" aria-label="Reader mode">
          <span class="kr-brand">Reader mode</span>
          <div class="kr-group" role="group" aria-label="Theme">\(themeButtons)</div>
          <div class="kr-group" role="group" aria-label="Font">\(fontButtons)</div>
          <div class="kr-group" role="group" aria-label="Text size"><button class="kr-text" data-step="-1" aria-label="Smaller text">A&#8722;</button><span id="kr-size">\(size)%</span><button class="kr-text" data-step="1" aria-label="Larger text">A+</button></div>
          <button class="kr-text kr-exit" data-action="exit">Exit</button>
        </div>
        <main class="kr-page">
          <header class="kr-head"><div class="kr-meta">\(meta.joined(separator: " · "))</div>
          <h1>\(htmlEscape(title))</h1></header>
          <article class="kr-content">\(content)</article>
          <footer class="kr-foot"><a href="\(htmlEscape(url.absoluteString))">View original page</a></footer>
        </main>
        </body></html>
        """
    }

    fileprivate static let css = """
    :root { --bg:#fff; --fg:#1c1c1d; --fg2:#5e5e62; --link:#434fcf; --rule:#e4e4e5; --bar:rgba(255,255,255,.92); --chip:#f2f2f3;
      --sans:-apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif; --serif:"New York","Iowan Old Style",Charter,Georgia,serif;
      --mono:"SF Mono",ui-monospace,Menlo,monospace; color-scheme: light; }
    :root[data-theme=sepia] { --bg:#f4ecd8; --fg:#433422; --fg2:#7a6a53; --link:#8a4b1c; --rule:#e2d6bb; --bar:rgba(244,236,216,.94); --chip:#eadfc4; }
    :root[data-theme=dark] { --bg:#1c1c1d; --fg:#e4e4e5; --fg2:#a1a1a5; --link:#bcc6f3; --rule:#303032; --bar:rgba(28,28,29,.92); --chip:#303032; color-scheme: dark; }
    @media (prefers-color-scheme: dark) { :root[data-theme=system] { --bg:#1c1c1d; --fg:#e4e4e5; --fg2:#a1a1a5; --link:#bcc6f3; --rule:#303032; --bar:rgba(28,28,29,.92); --chip:#303032; color-scheme: dark; } }
    html { background: var(--bg); color: var(--fg); -webkit-text-size-adjust: none; }
    body { margin: 0; font: calc(19px * var(--kr-scale)) / 1.6 var(--sans); }
    :root[data-font=serif] body { font-family: var(--serif); }
    :root[data-font=mono] body { font-family: var(--mono); font-size: calc(16px * var(--kr-scale)); }
    .kr-bar { position: sticky; top: 0; z-index: 2; display: flex; align-items: center; gap: 14px; padding: 8px 16px; font: 13px/1 var(--sans);
      background: var(--bar); -webkit-backdrop-filter: blur(12px); backdrop-filter: blur(12px); border-bottom: 1px solid var(--rule); color: var(--fg2); }
    .kr-brand { font-weight: 600; color: var(--fg); margin-right: auto; }
    .kr-group { display: flex; align-items: center; gap: 4px; padding-left: 14px; border-left: 1px solid var(--rule); }
    .kr-bar button { font: inherit; color: var(--fg); background: none; border: 0; border-radius: 8px; padding: 6px 9px; cursor: pointer; }
    .kr-bar button:hover { background: var(--chip); }
    .kr-bar button[aria-pressed=true].kr-text { background: var(--chip); font-weight: 600; }
    .kr-f-serif { font-family: var(--serif) !important; } .kr-f-mono { font-family: var(--mono) !important; }
    .kr-swatch { width: 22px; height: 22px; padding: 0 !important; border-radius: 50% !important; box-shadow: inset 0 0 0 1px rgba(128,128,128,.45); }
    .kr-swatch[aria-pressed=true] { box-shadow: 0 0 0 2px var(--link); }
    .kr-system { background: linear-gradient(135deg, #fff 50%, #1c1c1d 50%) !important; }
    .kr-light { background: #fff !important; } .kr-sepia { background: #f4ecd8 !important; } .kr-dark { background: #1c1c1d !important; }
    #kr-size { min-width: 40px; text-align: center; font-variant-numeric: tabular-nums; }
    .kr-exit { margin-left: 4px; border: 1px solid var(--rule) !important; }
    .kr-page { max-width: 42em; margin: 0 auto; padding: 40px 24px 80px; }
    .kr-meta { font: 600 13px/1.4 var(--sans); color: var(--fg2); text-transform: uppercase; letter-spacing: .04em; }
    .kr-head h1 { font-size: 1.9em; line-height: 1.2; margin: 10px 0 28px; letter-spacing: -.01em; }
    .kr-content { overflow-wrap: break-word; }
    .kr-content a { color: var(--link); }
    .kr-content img, .kr-content video, .kr-content svg, .kr-content iframe { max-width: 100%; height: auto; border-radius: 6px; }
    .kr-content figure { margin: 1.4em 0; } .kr-content figcaption { font-size: .8em; color: var(--fg2); margin-top: 6px; }
    .kr-content pre, .kr-content code { font-family: var(--mono); font-size: .85em; background: var(--chip); border-radius: 6px; }
    .kr-content pre { padding: 12px 14px; overflow-x: auto; } .kr-content code { padding: 1px 4px; } .kr-content pre code { padding: 0; background: none; }
    .kr-content blockquote { margin: 1.2em 0; padding-left: 1em; border-left: 3px solid var(--rule); color: var(--fg2); }
    .kr-content table { border-collapse: collapse; max-width: 100%; display: block; overflow-x: auto; font-size: .85em; }
    .kr-content td, .kr-content th { border: 1px solid var(--rule); padding: 4px 8px; }
    .kr-content hr { border: 0; border-top: 1px solid var(--rule); }
    .kr-foot { margin-top: 48px; padding-top: 16px; border-top: 1px solid var(--rule); font: 14px var(--sans); }
    .kr-foot a { color: var(--link); text-decoration: none; }
    @media (max-width: 720px) { .kr-brand { display: none; } .kr-group { padding-left: 8px; } }
    """
}
