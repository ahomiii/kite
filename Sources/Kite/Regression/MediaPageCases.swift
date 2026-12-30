#if DEBUG
import AppKit
import WebKit

/// MediaDataRegression: error pages, dialogs, View Source, Save Page As, reader mode.
@MainActor
enum MediaPageCases {
    private typealias Media = MediaDataRegression

    private static let article = "<!doctype html><title>Article</title><article><h1>An article</h1>"
        + String(repeating: "<p>" + String(repeating: "Kite reads this paragraph as an article, with enough words to pass the check. ", count: 4) + "</p>", count: 12) + "</article>"

    private static func fetch(_ url: URL, _ store: WKWebsiteDataStore) async -> (SourceFetcher.Result?, String?) {
        await withCheckedContinuation { done in SourceFetcher.fetch(url, dataStore: store) { done.resume(returning: ($0, $1)) } }
    }

    private static func texts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + ((view as? NSTextView).map { [$0.string] } ?? []) + view.subviews.flatMap(texts)
    }

    static let cases: [RegressionCase] = MediaDataRegression.patient([
        RegressionCase("61753d23 certificate-bypass", "A site with an invalid certificate had no way to continue to it", engine: .webkit) { t in
            guard let identity = SelfTestHTTPServer.selfSignedIdentity(),
                  let server = try? SelfTestHTTPServer(tls: identity, routeWithHeaders: { _, _ in .init(body: Data("<!doctype html><title>Self-signed</title>".utf8)) }) else {
                t.check(false, "a server with a certificate of its own"); return
            }
            t.afterwards { server.stop() }
            let port = await server.start()
            var asked: [String] = [], answer = false
            ErrorPage.confirmHook = { asked.append($0); return answer }
            t.afterwards { ErrorPage.confirmHook = nil; CertificateExceptions.reset() }
            guard let tab = await t.tab("https://localhost:\(port)/", in: t.window(), timeout: 40) else { return }
            let selector = "a[href^=\"\(ErrorPage.proceedScheme):\"]"
            @MainActor func click() async { _ = await t.js(tab, "document.querySelector('\(selector)')?.click(); 1") }
            var offered = false
            for _ in 0..<600 where !offered { offered = await t.js(tab, "!!document.querySelector('\(selector)')") as? Bool == true; await t.sleep(0.05) }
            guard t.check(offered, "the error page offers to visit the site anyway") else { return }
            _ = await t.js(tab, "location.href = '\(ErrorPage.proceedScheme):forged'; 1")
            await t.sleep(0.3)
            t.check(asked.isEmpty, "a forged link does nothing")
            await click()
            t.check(await t.until(30) { asked == ["localhost"] }, "the link asks first", "\(asked)")
            t.check(!CertificateExceptions.isBypassed(host: "localhost", isPrivate: false), "Go Back allows nothing")
            answer = true
            await click()
            t.check(await t.until(30) { tab.webView?.title == "Self-signed" }, "Visit Website opens the site", tab.webView?.title ?? "")
            t.check(tab.security == .insecure, "it is shown as not secure", "\(tab.security)")
            t.check(!CertificateExceptions.isBypassed(host: "localhost", isPrivate: true), "private windows ask for themselves")
        },

        RegressionCase("63761a26 kite-page-download", "After a link on a Kite page became a download, the page's own buttons stopped working", engine: .webkit) { t in
            guard let (_, port) = await t.server({ _, _ in Media.file("linked.bin", Data("x".utf8)) }),
                  let tab = await t.tab("kite://bookmarks", in: t.window(), timeout: 40) else { return }
            let before = DownloadManager.shared.items.first
            t.check(await Media.call(tab, "return Array.isArray(await kite.call('bookmarks.tree'))") as? Bool == true, "the page's commands work")
            _ = await t.js(tab, "kite.call('open', { url: 'http://127.0.0.1:\(port)/linked' }); 1")
            _ = await t.until(30) { DownloadManager.shared.items.first !== before && DownloadManager.shared.items.first?.finished == true }
            let item = DownloadManager.shared.items.first
            t.check(item !== before, "the link becomes a download")
            if item !== before { t.afterwards { Media.forget(item) } }
            await t.sleep(0.2)
            t.equal(tab.webView?.url?.absoluteString ?? "", "kite://bookmarks", "the page stays")
            t.check(await Media.call(tab, "return Array.isArray(await kite.call('bookmarks.tree'))") as? Bool == true, "its commands still work")
        },

        RegressionCase("63761a26 huge-alert", "A page's alert with megabytes of text froze every window", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><title>a</title>"), window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: window, timeout: 40) else { return }
            _ = await t.js(tab, "setTimeout(() => alert('word '.repeat(40000)), 0); 1")
            guard t.check(await t.until(30) { window.window?.attachedSheet != nil }, "the alert shows"), let sheet = window.window?.attachedSheet else { return }
            let longest = texts(in: sheet.contentView).map(\.count).max() ?? 0
            t.check((1000...4001).contains(longest), "its text is cut", "\(longest) characters")
            window.window?.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        },

        RegressionCase("a74eed27 save-large-page", "Save Page As HTML silently cut pages over 8 MB", engine: .webkit) { t in
            let port = await t.pages("<!doctype html><title>Large</title><p>" + String(repeating: "Kite saves all of a page. ", count: 340_000) + "</p><b>THE END</b>")
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window(), timeout: 40), let view = tab.webView else { return }
            _ = await t.until(30) { !view.isLoading }
            let file = t.folder().appendingPathComponent("large.html")
            let ok = await withCheckedContinuation { done in SavePage.write(view, as: .html, to: file) { done.resume(returning: $0) } }
            let saved = (try? Data(contentsOf: file)) ?? Data()
            t.check(ok && saved.range(of: Data("THE END".utf8)) != nil, "the file has the end of the page", "\(saved.count) bytes")
        },

        RegressionCase("b5d84686 saved-page-name", "A page's title could give its saved file a misleading or hidden name") { t in
            let port = await t.pages("<!doctype html><meta charset=utf-8><title>..photo\u{202E}gnp\\x/y:z\u{7}</title>")
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window(), timeout: 40), let view = tab.webView else { return }
            _ = await t.until(30) { view.title?.isEmpty == false }
            t.equal(SavePage.suggestedName(for: view), "photognp-x-y-z", "the name")
        },

        // MARK: View Source

        RegressionCase("b5d84686 source-cookies", "View Source sent the cookies of a similarly named folder") { t in
            guard let (_, port) = await t.server({ _, headers in .init(body: Data((headers["cookie"] ?? "none").utf8)) }),
                  let store = await t.tab("kite://bookmarks", in: t.window(isPrivate: true), timeout: 40)?.webView?.configuration.websiteDataStore else { return }
            for (name, path) in [("root", "/"), ("app", "/app")] {
                guard let cookie = HTTPCookie(properties: [.name: name, .value: "1", .domain: "127.0.0.1", .path: path]) else { continue }
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in store.httpCookieStore.setCookie(cookie) { done.resume() } }
            }
            @MainActor func sent(_ path: String) async -> String { await fetch(URL(string: "http://127.0.0.1:\(port)\(path)")!, store).0?.text ?? "nothing" }
            t.equal(await sent("/apple"), "root=1", "/apple gets the site's cookie, not /app's")
            t.check(await sent("/app/page").contains("app=1"), "/app/page gets /app's")
            t.check(await sent("/app").contains("app=1"), "and so does /app")
        },

        RegressionCase("b5d84686 source-of-fifo", "View Source of a pipe or device file hung") { t in
            let pipe = t.folder().appendingPathComponent("pipe")
            guard t.check(mkfifo(pipe.path, 0o600) == 0, "a pipe") else { return }
            // Lets a reader that did open it go on.
            t.afterwards { let fd = open(pipe.path, O_RDWR | O_NONBLOCK); if fd >= 0 { close(fd) } }
            var answer: (SourceFetcher.Result?, String?)?
            SourceFetcher.fetch(pipe, dataStore: .nonPersistent()) { answer = ($0, $1) }
            t.check(await t.until(30) { answer != nil }, "it answers")
            t.check(answer?.0 == nil && answer?.1 != nil, "with an error")
        },

        RegressionCase("f5e3fc4c source-of-large-page", "View Source froze on a broken tag with many attributes, and colored even huge pages") { t in
            // An unfinished tag with many attributes among ordinary ones; and a page too large to color.
            let hostile = String(repeating: "<div " + String(repeating: "a=\"1\" ", count: 60) + "\"\n", count: 40) + String(repeating: "<p class=\"c\" id='i'>text</p>\n", count: 300) + "<b>THE END</b>"
            let large = String(repeating: String(repeating: "<p>text</p>", count: 200) + "\n", count: 1000) + "<b>THE END</b>"
            guard let (_, port) = await t.server({ path, _ in .init(body: Data((path == "/hostile" ? hostile : large).utf8)) }) else { return }
            let window = t.window()
            for (path, source) in [("hostile", hostile), ("large", large)] {
                guard let tab = await t.tab("kite://source?url=http://127.0.0.1:\(port)/\(path)", in: window, timeout: 40) else { return }
                var length = 0
                for _ in 0..<600 where length < source.count {
                    length = await t.js(tab, "document.querySelector('.code')?.textContent.length ?? 0") as? Int ?? 0
                    await t.sleep(0.05)
                }
                t.equal(length, source.count, "all of the \(path) page's source shows")
                let colored = await t.js(tab, "document.querySelector('.code').childElementCount") as? Int ?? -1
                t.check((colored > 0) == (path == "hostile"), "\(path): colored only when it isn't too large", "\(colored)")
            }
        },

        // MARK: Reader mode

        RegressionCase("f5e3fc4c reader-left-page", "Reader mode could show the article of the page just left", engine: .webkit) { t in
            guard let (_, port) = await t.server({ path, _ in .init(body: Data((path == "/article" ? article : "<!doctype html><title>Other</title>").utf8)) }) else { return }
            let window = t.window(), other = URL(string: "http://127.0.0.1:\(port)/other")!
            // Left while the article is being read, and while the reader page is on its way.
            for late in [false, true] {
                guard let tab = await t.tab("http://127.0.0.1:\(port)/article", in: window, timeout: 40) else { return }
                let state = TabFeatureState.of(tab)
                ReaderMode.enter(tab)
                if late {
                    let end = Date().addingTimeInterval(5)
                    while state.readerPending == nil, Date() < end { try? await Task.sleep(nanoseconds: 200_000) }
                    t.check(state.readerPending != nil, "the reader page is on its way")
                }
                tab.load(other)
                t.check(await t.until(30) { tab.committedURL == other && tab.webView?.title == "Other" }, "the next page loads")
                await t.sleep(0.4)
                t.check(!ReaderMode.isActive(tab) && state.readerPending == nil, "the reader isn't on there")
                t.check(tab.webView?.url == other && tab.webView?.title == "Other", "and that page stays", tab.webView?.title ?? "")
            }
        },

        RegressionCase("b5d84686 reader-buttons", "Buttons inside an article changed the reader's own settings") { t in
            t.setDefault("readerTheme", "light")
            t.setDefault("readerFont", "sans")
            t.setDefault("readerSize", 100)
            let port = await t.pages(article)
            guard let tab = await t.tab("http://127.0.0.1:\(port)/", in: t.window(), timeout: 40) else { return }
            await t.sleep(0.2)
            ReaderMode.enter(tab)
            t.check(await t.until(30) { ReaderMode.isActive(tab) && tab.webView?.isLoading == false }, "the reader shows")
            @MainActor func look() async -> String {
                await t.js(tab, "[document.documentElement.dataset.theme, document.documentElement.dataset.font, document.documentElement.dataset.size].join()") as? String ?? ""
            }
            // The reader's own button first: its handler is there.
            var changed = ""
            for _ in 0..<600 where changed != "sepia,sans,100" {
                _ = await t.js(tab, "document.querySelector('.kr-bar [data-theme=sepia]')?.click(); 1")
                await t.sleep(0.05)
                changed = await look()
            }
            t.equal(changed, "sepia,sans,100", "the bar's button changes the theme")
            _ = await t.js(tab, """
                for (const [name, value] of [['theme', 'dark'], ['font', 'mono'], ['step', '1']]) {
                  const button = document.createElement('button'); button.dataset[name] = value;
                  document.querySelector('.kr-page').append(button); button.click();
                } 1
                """)
            await t.sleep(0.1)
            t.equal(await look(), "sepia,sans,100", "an article's buttons don't")
            t.equal(UserDefaults.standard.string(forKey: "readerFont") ?? "", "sans", "nor what is stored")
        },

        // MARK: Crashes

        RegressionCase("e9393900 crash-loop", "A page that crashes at every load was reloaded forever", engine: .webkit) { t in
            guard let (server, port) = await t.server({ _, _ in .init(body: Data("<!doctype html><title>Crashy</title>".utf8)) }),
                  let tab = await t.tab("http://127.0.0.1:\(port)/crashy", in: t.window(), timeout: 40), let view = tab.webView else { return }
            for loads in 2...4 {
                guard t.check(await t.until(30) { !view.isLoading && TaskManager.webProcessID(view) != nil }, "the page has a process"),
                      let pid = TaskManager.webProcessID(view) else { return }
                kill(pid, SIGKILL)
                if loads < 4 { t.check(await t.until(30) { server.hits("/crashy") == loads && !view.isLoading }, "crash \(loads - 1): the page loads again", "\(server.hits("/crashy")) loads") }
            }
            var text = ""
            for _ in 0..<600 where text != "This page crashed" { text = await t.js(tab, "document.querySelector('h1')?.textContent ?? ''") as? String ?? ""; await t.sleep(0.05) }
            t.equal(text, "This page crashed", "the third crash shows a page that says so")
            t.equal(server.hits("/crashy"), 3, "and the site isn't loaded again")
        },
    ])
}
#endif
