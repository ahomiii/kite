#if DEBUG
import AppKit
import WebKit

/// BlockerPreloadRegression's cases for Settings ▸ Force dark mode in WebKit tabs (WebsiteDarkMode, website-dark.js).
@MainActor
enum BlockerPreloadDark {
    /// `pages` in a tab with dark mode forced on.
    private static func tab(_ t: RegressionTest, _ route: @escaping @Sendable (String) -> SelfTestHTTPServer.Response) async -> Tab? {
        let was = WebsiteDarkMode.enabled
        t.afterwards { WebsiteDarkMode.setEnabled(was) }
        WebsiteDarkMode.setEnabled(true)
        guard let (_, port) = await t.server({ path, _ in route(path) }) else { return nil }
        return await t.tab("http://127.0.0.1:\(port)/", in: t.window())
    }

    private nonisolated static func html(_ body: String) -> SelfTestHTTPServer.Response {
        BlockerPreloadRules.html("<!doctype html><meta charset=utf-8><style>body{margin:0;height:700px;background:#fff;color:#222}</style>\(body)")
    }

    /// `script` in the world the dark script runs in.
    private static func kite(_ tab: Tab, _ script: String) async -> Any? {
        try? await tab.webView?.callAsyncJavaScript(script, contentWorld: FeatureWorld.world)
    }

    private static func until(_ t: RegressionTest, _ tab: Tab, _ condition: String, _ timeout: Double = 5) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await t.js(tab, "!!(\(condition))") as? Bool == true { return true }
            await t.sleep(0.05)
        }
        return false
    }

    /// Counts the dark script's looks at the page: each starts by reading the root's style.
    private static func countLooks(_ tab: Tab) async {
        _ = await kite(tab, """
            const read = globalThis.getComputedStyle;
            globalThis.looks = 0;
            globalThis.getComputedStyle = (el, ...rest) => { if (el === document.documentElement) looks++; return read(el, ...rest); };
            """)
    }

    /// Runs the page's `work` (a promise) and returns the looks taken meanwhile, with the seconds it took.
    private static func looks(_ tab: Tab, during work: String) async -> (looks: Int, seconds: Double) {
        _ = await kite(tab, "globalThis.looks = 0")
        let start = Date()
        _ = try? await tab.webView?.callAsyncJavaScript(work, contentWorld: .page)
        return (await kite(tab, "return looks") as? Int ?? -1, Date().timeIntervalSince(start))
    }

    static let cases: [RegressionCase] = [
        RegressionCase("92ce373d styled-twice", "Forced dark mode restyled each page twice while loading", engine: .webkit) { t in
            guard let tab = await tab(t, { _ in html("""
                <script>marks = []; new MutationObserver(() => marks.push(document.documentElement.getAttribute('data-kite-dark')))
                .observe(document.documentElement, { attributes: true, attributeFilter: ['data-kite-dark'] })</script><p>A plain light page</p>
                """) }) else { return }
            t.check(await until(t, tab, "document.documentElement.getAttribute('data-kite-dark') === 'on'"), "the page is darkened")
            await t.sleep(0.9)
            t.equal(await t.js(tab, "marks.join()") as? String, "", "changes of the mark once the page has begun")
        },
        RegressionCase("9a9a497b picture-behind-headline", "Forced dark mode made the headline over a light or late picture unreadable", engine: .webkit) { t in
            guard let tab = await tab(t, { path in
                if path == "/picture.svg" || path == "/late.svg" {
                    var response = html("")
                    response.type = "image/svg+xml"
                    response.body = Data("<svg xmlns='http://www.w3.org/2000/svg' width='600' height='200'><rect width='600' height='200' fill='#eee'/></svg>".utf8)
                    if path == "/late.svg" { response.delay = 2.1 }   // after the looks that follow the page's load by 0.7 and 2 s
                    return response
                }
                return html("""
                    <style>div { position: relative; width: 600px; height: 200px; overflow: hidden } h1 { position: absolute; left: 20px; top: 60px; width: 400px; margin: 0; color: #111 }
                    video { width: 600px; height: 200px }</style>
                    <div><img id=early src=/picture.svg><h1 id=fades style="opacity:0">Fades in</h1></div>
                    <div><video id=video muted></video><h1>Over a silent video</h1></div>
                    <div id=box><h1>Waits for its picture</h1></div>
                    <script>
                    setTimeout(() => fades.style.opacity = 1, 500);
                    onload = () => { const img = new Image(); img.id = 'late'; img.onload = () => arrived = performance.now(); img.src = '/late.svg'; box.prepend(img);
                      new MutationObserver(() => shaded ??= performance.now()).observe(img, { attributes: true, attributeFilter: ['data-kite-dark'] }); };
                    var arrived = null, shaded = null;
                    </script>
                    """)
            }) else { return }
            t.check(await until(t, tab, "video.getAttribute('data-kite-dark') === 'shade'", 2), "a silent video behind a headline is dimmed")
            t.check(await until(t, tab, "early.getAttribute('data-kite-dark') === 'shade'", 3), "so is a picture whose headline fades in")
            t.check(await until(t, tab, "arrived && window.late && late.getAttribute('data-kite-dark') === 'shade'", 6), "and one that comes late")
            let wait = await t.js(tab, "shaded - arrived") as? Double ?? 1e9
            t.check(wait < 2000, "soon after it came", "\(Int(wait)) ms")
        },
        RegressionCase("ab608e51 shadow-back", "Forced dark: a hidden shadow came back", engine: .webkit) { t in
            guard let tab = await tab(t, { _ in
                html("<div id=card style='position:absolute;left:40px;top:40px;width:400px;height:200px;background:#fff;box-shadow:0 8px 20px #0009'>card</div>")
            }) else { return }
            let hidden = "/flat/.test(card.getAttribute('data-kite-dark')) && getComputedStyle(card).boxShadow === 'none'"
            t.check(await until(t, tab, hidden), "the dark glow around a card is hidden")
            for look in 2...3 {
                _ = await kite(tab, "kiteDark()")
                t.equal(await t.js(tab, "!!(\(hidden))") as? Bool, true, "still after look \(look) at the page")
            }
        },
        RegressionCase("cdf4da75 busy-page", "Forced dark mode kept examining busy pages, also at every click made by the page itself", engine: .webkit) { t in
            guard let tab = await tab(t, { _ in html("<button id=b>b</button><div id=list></div>") }) else { return }
            await countLooks(tab)
            // Quiet but for its own clicks: only the looks that follow every page's load (0.7 and 2 s after it) are left.
            let clicks = await looks(tab, during: "for (const end = performance.now() + 2200; performance.now() < end; await new Promise(r => setTimeout(r, 10))) b.click()")
            t.check((0...3).contains(clicks.looks), "the page's own clicks are no reason to look", "\(clicks)")
            let busy = await looks(tab, during: """
                for (const end = performance.now() + 1500; performance.now() < end; await new Promise(r => setTimeout(r, 10))) {
                  const div = document.createElement('div'); div.style.height = '40px'; list.append(div); document.body.style.height = 700 + list.children.length + 'px';
                }
                """)
            t.check((1...(Int(busy.seconds / 0.4) + 3)).contains(busy.looks), "a page that changes all the time is looked at a few times", "\(busy)")
        },
        RegressionCase("1c36cfdf thousands-of-items", "With Force dark mode on, busy pages ran at about half speed", engine: .webkit) { t in
            guard let tab = await tab(t, { _ in html("<ul id=list></ul>") }) else { return }
            await countLooks(tab)
            let work = await looks(tab, during: """
                document.body.style.height = 'auto';
                for (let frame = 0; frame < 100; frame++) {
                  if (frame < 50) list.insertAdjacentHTML('beforeend', '<li style="height:40px">item</li>'.repeat(100));
                  else for (let i = 0; i < 100; i++) list.lastElementChild.remove();
                  await new Promise(requestAnimationFrame);
                }
                """)
            t.check((1...(Int(work.seconds / 0.4) + 3)).contains(work.looks), "5,000 items coming and going cost a few looks", "\(work)")
        },
    ]
}
#endif
