import UIKit
import WebKit

/// Reader (Safari's "Show Reader"), ported from the Mac app's ReaderMode:
///
/// - Detection: after a main-frame load of an http(s) page, Mozilla's tiny
///   `isProbablyReaderable` (Resources/Pages/reader, Apache-2.0) runs in Kite's isolated
///   world. That is the only cost on pages where Reader is unused.
/// - Showing: the full Readability.js runs once, on demand, on a clone of the document;
///   the article is rendered into the same tab with `loadSimulatedRequest` at the
///   article's own URL (relative images keep working, no page script runs: the reader
///   page forbids scripts by CSP).
/// - Text settings (size, theme, font) are native menu items (the page menu while Reader
///   is on); they apply live from the isolated world and persist in UserDefaults.
/// - "Use Reader Automatically" per site, like Safari.
@MainActor
enum Reader {
    private static let detector = "reader/Readability-readerable.js"
    private static let extractor = "reader/Readability.js"
    static let automatic = SiteValues<Bool>("kite.readerAutomatic")

    static func install() {
        Panels.reader = { browser in
            guard let tab = browser.store.selected else { return }
            toggle(tab)
        }
        Panels.readerAvailable = { isAvailable($0) }
        WebHooks.shared.didCommit.append { tab in didCommit(tab) }
        WebHooks.shared.didFinish.append { tab in didFinish(tab) }
        PageMenu.register(order: 10) { tab, _ in menu(for: tab) }
    }

    // MARK: Hooks

    static func didCommit(_ tab: Tab) {
        let state = tab.features
        // Any commit settles a pending reader load: it is the reader page only if the
        // committed URL is the one Reader loaded.
        let pending = state.readerPendingURL
        state.readerPendingURL = nil
        if let pending, tab.webView?.url == pending {
            state.readerActive = true
        } else if state.readerActive || state.isReaderable {
            state.readerActive = false
            state.readerSourceURL = nil
            state.isReaderable = false
            notify(tab)
        }
    }

    static func didFinish(_ tab: Tab) {
        let state = tab.features
        guard let webView = tab.webView else { return }
        if state.readerActive {
            notify(tab)
            return
        }
        guard let url = webView.url, let scheme = url.scheme, scheme == "http" || scheme == "https",
              let source = FeatureWorld.script(detector) else { return }
        let script = """
        (function(){ \(source)
        var r = false; try { r = isProbablyReaderable(document); } catch (e) {}
        return r; })()
        """
        FeatureWorld.run(script, in: webView) { [weak tab] value in
            guard let tab, tab.webView?.url == url else { return }
            let readerable = value as? Bool ?? false
            let state = tab.features
            if readerable != state.isReaderable {
                state.isReaderable = readerable
                notify(tab)
            }
            if readerable, let site = SiteKey.host(url), automatic.value(for: site, isPrivate: tab.isPrivate) == true {
                enter(tab)
            }
        }
    }

    /// Tells the chrome the page's state changed (its Reader button).
    private static func notify(_ tab: Tab) { tab.changed(.navigation) }

    // MARK: State

    static func isAvailable(_ tab: Tab?) -> Bool {
        guard let tab, let state = TabFeatures.existing(tab) else { return false }
        return state.isReaderable || state.readerActive
    }

    static func isActive(_ tab: Tab?) -> Bool {
        guard let tab else { return false }
        return TabFeatures.existing(tab)?.readerActive ?? false
    }

    static func toggle(_ tab: Tab) {
        if isActive(tab) { leave(tab) } else { enter(tab) }
    }

    // MARK: Enter / leave

    static func enter(_ tab: Tab, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard let webView = tab.webView, let url = webView.url,
              url.scheme == "http" || url.scheme == "https",
              let source = FeatureWorld.script(extractor) else { completion?(false); return }
        let script = """
        (function(){ \(source)
        try {
          var doc = document.cloneNode(true);
          var a = new Readability(doc, { charThreshold: 250 }).parse();
          if (!a || !a.content) return null;
          var words = (a.textContent || '').trim().split(/\\s+/).length;
          return { title: a.title || document.title, byline: a.byline || '', site: a.siteName || '',
                   content: a.content, lang: a.lang || document.documentElement.lang || '',
                   dir: a.dir || '', words: words };
        } catch (e) { return null; } })()
        """
        FeatureWorld.run(script, in: webView) { [weak tab, weak webView] value in
            guard let tab, let webView, tab.webView === webView else { completion?(false); return }
            // The page may have navigated (or entered Reader) while Readability ran.
            let state = tab.features
            guard webView.url == url, !state.readerActive, state.readerPendingURL == nil,
                  let article = value as? [String: Any] else { completion?(false); return }
            let html = ReaderPage.html(article, url: url)
            state.readerSourceURL = url
            state.readerPendingURL = url
            webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
            completion?(true)
        }
    }

    static func leave(_ tab: Tab) {
        guard let webView = tab.webView else { return }
        let state = tab.features
        let source = state.readerSourceURL ?? webView.url
        state.readerActive = false
        state.readerSourceURL = nil
        if let back = webView.backForwardList.backItem, back.url == source {
            webView.go(to: back)
        } else if let source {
            webView.load(URLRequest(url: source))
        }
        notify(tab)
    }

    // MARK: Text settings

    enum Theme: String, CaseIterable {
        case automatic, light, sepia, gray, dark
        var title: String {
            switch self {
            case .automatic: "Automatic"
            case .light: "Light"
            case .sepia: "Sepia"
            case .gray: "Gray"
            case .dark: "Dark"
            }
        }
        var symbol: String {
            switch self {
            case .automatic: "circle.lefthalf.filled"
            case .light: "sun.max"
            case .sepia: "book"
            case .gray: "cloud"
            case .dark: "moon"
            }
        }
    }

    enum Font: String, CaseIterable {
        case sans, serif, rounded, mono
        var title: String {
            switch self {
            case .sans: "San Francisco"
            case .serif: "New York"
            case .rounded: "SF Rounded"
            case .mono: "SF Mono"
            }
        }
    }

    static let sizes = [70, 80, 90, 100, 115, 130, 150, 175, 200]

    static var theme: Theme {
        get { Theme(rawValue: UserDefaults.standard.string(forKey: "readerTheme") ?? "") ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "readerTheme") }
    }

    static var font: Font {
        get { Font(rawValue: UserDefaults.standard.string(forKey: "readerFont") ?? "") ?? .sans }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "readerFont") }
    }

    static var size: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: "readerSize")
            return value == 0 ? 100 : min(200, max(70, value))
        }
        set { UserDefaults.standard.set(min(200, max(70, newValue)), forKey: "readerSize") }
    }

    static func stepSize(_ direction: Int) -> Int {
        let current = size
        if direction > 0 { return sizes.first { $0 > current } ?? sizes.last! }
        return sizes.last { $0 < current } ?? sizes.first!
    }

    /// Applies the current settings to a reader page on screen (isolated world; the
    /// page's CSP doesn't apply to it).
    static func applySettings(to tab: Tab) {
        guard isActive(tab), let webView = tab.webView else { return }
        FeatureWorld.run("""
        (function(){ var r = document.documentElement;
          r.dataset.theme = '\(theme.rawValue)'; r.dataset.font = '\(font.rawValue)';
          r.style.setProperty('--kr-scale', '\(Double(size) / 100)'); })()
        """, in: webView)
    }

    // MARK: Menu

    static func menu(for tab: Tab) -> [UIMenuElement] {
        guard isAvailable(tab) else { return [] }
        let active = isActive(tab)
        var items: [UIMenuElement] = []
        let show = UIAction(title: active ? "Hide Reader" : "Show Reader",
                            image: UIImage(systemName: active ? "doc.plaintext.fill" : "doc.plaintext")) { [weak tab] _ in
            if let tab { toggle(tab) }
        }
        show.accessibilityIdentifier = "menu.reader"
        items.append(show)
        guard active else { return items }

        let smaller = UIAction(title: "Smaller", image: UIImage(systemName: "textformat.size.smaller")) { [weak tab] _ in
            size = stepSize(-1)
            if let tab { applySettings(to: tab) }
        }
        let current = UIAction(title: "\(size)%", attributes: size == 100 ? [.disabled] : []) { [weak tab] _ in
            size = 100
            if let tab { applySettings(to: tab) }
        }
        let larger = UIAction(title: "Larger", image: UIImage(systemName: "textformat.size.larger")) { [weak tab] _ in
            size = stepSize(1)
            if let tab { applySettings(to: tab) }
        }
        let sizeRow = UIMenu(title: "Text Size", options: .displayInline, children: [smaller, current, larger])
        sizeRow.preferredElementSize = .small
        items.append(sizeRow)

        let themes = Theme.allCases.map { option in
            UIAction(title: option.title, image: UIImage(systemName: option.symbol), state: option == theme ? .on : .off) { [weak tab] _ in
                theme = option
                if let tab { applySettings(to: tab) }
            }
        }
        items.append(UIMenu(title: "Theme", subtitle: theme.title, image: UIImage(systemName: "paintpalette"), children: themes))
        let fonts = Font.allCases.map { option in
            UIAction(title: option.title, state: option == font ? .on : .off) { [weak tab] _ in
                font = option
                if let tab { applySettings(to: tab) }
            }
        }
        items.append(UIMenu(title: "Font", subtitle: font.title, image: UIImage(systemName: "textformat"), children: fonts))
        if let site = SiteKey.host(tab.features.readerSourceURL ?? tab.url) {
            let on = automatic.value(for: site, isPrivate: tab.isPrivate) == true
            items.append(UIAction(title: "Use Reader Automatically", subtitle: site, image: UIImage(systemName: "wand.and.stars"),
                                  state: on ? .on : .off) { [weak tab] _ in
                automatic.set(on ? nil : true, for: site, isPrivate: tab?.isPrivate ?? false)
            })
        }
        return items
    }
}

/// The reader page: Kite's typography (SF Pro / New York / SF Rounded), indigo links,
/// four themes, safe-area aware, Dynamic Type-independent size steps.
@MainActor
enum ReaderPage {
    static func html(_ article: [String: Any], url: URL) -> String {
        let title = article["title"] as? String ?? ""
        let byline = article["byline"] as? String ?? ""
        let site = (article["site"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (SiteKey.host(url) ?? url.host ?? "")
        let content = article["content"] as? String ?? ""
        let words = article["words"] as? Int ?? 0
        let minutes = max(1, Int((Double(words) / 230).rounded()))
        let lang = (article["lang"] as? String ?? "").filter { $0.isLetter || $0 == "-" }
        let dir = (article["dir"] as? String) == "rtl" ? "rtl" : "ltr"
        var meta = [htmlEscape(site)]
        if !byline.isEmpty { meta.append(htmlEscape(byline)) }
        meta.append("\(minutes) min read")
        return """
        <!doctype html>
        <html lang="\(lang)" dir="\(dir)" data-theme="\(Reader.theme.rawValue)" data-font="\(Reader.font.rawValue)" data-kite-reader="1" style="--kr-scale:\(Double(Reader.size) / 100)">
        <head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="script-src 'none'; object-src 'none'; base-uri 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        <title>\(htmlEscape(title))</title>
        <style>\(css)</style></head>
        <body>
        <main class="kr-page">
          <header class="kr-head"><div class="kr-meta">\(meta.joined(separator: " · "))</div>
          <h1>\(htmlEscape(title))</h1></header>
          <article class="kr-content">\(content)</article>
          <footer class="kr-foot"><a href="\(htmlEscape(url.absoluteString))">View Original Page</a></footer>
        </main>
        </body></html>
        """
    }

    static let css = """
    :root { --bg:#fff; --fg:#1c1c1d; --fg2:#6b6b70; --link:#434fcf; --rule:#e6e6ea; --chip:#f2f2f5;
      --sans:-apple-system,system-ui,sans-serif; --serif:ui-serif,"New York",Georgia,serif;
      --rounded:ui-rounded,-apple-system,system-ui,sans-serif; --mono:ui-monospace,"SF Mono",Menlo,monospace; color-scheme: light; }
    :root[data-theme=sepia] { --bg:#f6eedb; --fg:#3f3122; --fg2:#7a6a53; --link:#8a4b1c; --rule:#e4d8bd; --chip:#ece1c7; }
    :root[data-theme=gray] { --bg:#4a4b52; --fg:#ececef; --fg2:#b9b9c0; --link:#c3c8ff; --rule:#5d5e66; --chip:#55565e; color-scheme: dark; }
    :root[data-theme=dark] { --bg:#15161c; --fg:#e6e6ea; --fg2:#a0a0a8; --link:#9da3ff; --rule:#2a2c35; --chip:#24262e; color-scheme: dark; }
    @media (prefers-color-scheme: dark) { :root[data-theme=automatic] { --bg:#15161c; --fg:#e6e6ea; --fg2:#a0a0a8; --link:#9da3ff; --rule:#2a2c35; --chip:#24262e; color-scheme: dark; } }
    html { background: var(--bg); color: var(--fg); -webkit-text-size-adjust: none; transition: background .2s, color .2s; }
    body { margin: 0; font: calc(19px * var(--kr-scale)) / 1.58 var(--sans); }
    :root[data-font=serif] body { font-family: var(--serif); font-size: calc(20px * var(--kr-scale)); }
    :root[data-font=rounded] body { font-family: var(--rounded); }
    :root[data-font=mono] body { font-family: var(--mono); font-size: calc(16px * var(--kr-scale)); }
    .kr-page { max-width: 38em; margin: 0 auto; padding: 28px max(22px, env(safe-area-inset-right)) 64px max(22px, env(safe-area-inset-left)); }
    .kr-meta { font: 600 13px/1.4 var(--rounded); color: var(--fg2); text-transform: uppercase; letter-spacing: .05em; }
    .kr-head h1 { font-size: 1.62em; line-height: 1.18; margin: 8px 0 24px; letter-spacing: -.012em; font-weight: 700; }
    :root[data-font=sans] .kr-head h1, :root[data-font=rounded] .kr-head h1 { font-family: var(--rounded); }
    .kr-content { overflow-wrap: break-word; hyphens: auto; -webkit-hyphens: auto; }
    .kr-content a { color: var(--link); text-decoration-thickness: 1px; text-underline-offset: 2px; }
    .kr-content img, .kr-content video, .kr-content svg, .kr-content iframe { max-width: 100%; height: auto; border-radius: 10px; }
    .kr-content figure { margin: 1.4em 0; } .kr-content figcaption { font-size: .78em; color: var(--fg2); margin-top: 6px; }
    .kr-content pre, .kr-content code { font-family: var(--mono); font-size: .84em; background: var(--chip); border-radius: 6px; }
    .kr-content pre { padding: 12px 14px; overflow-x: auto; } .kr-content code { padding: 1px 4px; } .kr-content pre code { padding: 0; background: none; }
    .kr-content blockquote { margin: 1.2em 0; padding-left: 1em; border-left: 3px solid var(--link); color: var(--fg2); }
    .kr-content table { border-collapse: collapse; max-width: 100%; display: block; overflow-x: auto; font-size: .85em; }
    .kr-content td, .kr-content th { border: 1px solid var(--rule); padding: 4px 8px; }
    .kr-content hr { border: 0; border-top: 1px solid var(--rule); }
    .kr-content h2, .kr-content h3 { line-height: 1.25; margin-top: 1.6em; }
    .kr-foot { margin-top: 44px; padding-top: 16px; border-top: 1px solid var(--rule); font: 600 15px var(--rounded); }
    .kr-foot a { color: var(--link); text-decoration: none; }
    """
}
