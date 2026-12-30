#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of Settings ▸ Force dark mode (WebsiteDarkMode), judged by the pixels a page shows, so the
/// same checks hold for both engines. Run invisibly:
///
///   Kite -KiteBackground YES -KiteDataDir <tmp> -restoreSession NO -KitePasswordStore memory -KiteMuteAll YES -KiteDarkSelfTest YES
///   scripts/chromium-test.sh -KiteDarkSelfTest YES
///
/// Pages come from a loopback server (127.0.0.1, and localhost as a second site). `-KiteDarkSelfTestShots <folder>`
/// also saves what each page looked like; with `-KiteDarkSelfTestSites "name=address …"` it only does that, for
/// those sites with the setting as launched (`-websiteDarkMode YES`). Prints "DARK MODE SELFTEST: n passed, m failed" and quits.
@MainActor
enum WebsiteDarkSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, AppPaths.isOverridden, LaunchArguments.bool("KiteDarkSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            if let sites = LaunchArguments.string("KiteDarkSelfTestSites") { await runner.visit(sites) } else { await runner.run() }
            print("DARK MODE SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    /// A color on screen, 0 to 1.
    private struct Pixel: CustomStringConvertible {
        var r = 0.0, g = 0.0, b = 0.0
        var description: String { String(format: "#%02x%02x%02x", Int(r * 255 + 0.5), Int(g * 255 + 0.5), Int(b * 255 + 0.5)) }
        var luminance: Double {
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func contrast(_ other: Pixel) -> Double {
            (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
        }
        func isNear(_ hex: UInt32) -> Bool {
            let wanted = [hex >> 16 & 255, hex >> 8 & 255, hex & 255].map { Double($0) / 255 }
            return zip([r, g, b], wanted).allSatisfy { abs($0 - $1) < 0.03 }
        }
        var isDark: Bool { max(r, g, b) < 0.25 }
        var isLight: Bool { min(r, g, b) > 0.7 }
    }

    /// One frame of a page, read in CSS pixels.
    private struct Shot {
        private let bytes: [UInt8]
        private let width: Int, height: Int
        private let scale: Double

        /// Drawn in sRGB, the page's own numbers (a snapshot comes in the display's color space).
        init?(_ image: CGImage, pageWidth: Double) {
            width = image.width
            height = image.height
            scale = Double(width) / pageWidth
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            self.bytes = bytes
        }

        func at(_ x: Double, _ y: Double) -> Pixel {
            let column = Int(x * scale), row = Int(y * scale)
            guard column < width, row < height else { return Pixel(r: -1, g: -1, b: -1) }
            let i = (row * width + column) * 4
            return Pixel(r: Double(bytes[i]) / 255, g: Double(bytes[i + 1]) / 255, b: Double(bytes[i + 2]) / 255)
        }
    }

    /// Every hard case in one light page, each at a known place. "█" samples a text color.
    nonisolated private static let page = """
        <!doctype html><meta charset="utf-8"><title>Light</title><style>
        :root { --panel: #ececec }
        body { margin: 0; background: #fff; color: #222; height: 700px; font: 40px/40px Menlo }
        body > * { position: absolute }
        i { font-style: normal }
        .box { width: 200px; height: 80px }
        </style>
        <header style="left:0;top:0;width:100%;height:60px;background:#131921;color:#fff"><i style="position:absolute;left:20px;top:10px">███</i></header>
        <i style="left:20px;top:80px">███</i>
        <i style="left:120px;top:80px;color:#767676">███</i>
        <i style="left:220px;top:80px;color:#0645ad">███</i>
        <i style="left:320px;top:80px;color:#c62828">███</i>
        <div class="box" style="left:20px;top:140px;background:#f3f3f3"></div>
        <div class="box" style="left:240px;top:140px;background:var(--panel)"></div>
        <div class="box" style="left:460px;top:140px;background:linear-gradient(#fff,#e4e4e4)"></div>
        <div class="box" id="host" style="left:20px;top:240px"></div>
        <svg style="left:240px;top:240px" width="80" height="80"><rect width="80" height="80"/></svg>
        <img style="left:340px;top:240px" width="80" height="80" src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAFAAAABQCAIAAAABc2X6AAAAaElEQVR42u3PAQ0AAAgDoEczmtGMZg9lowCZrlciLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsfMkCjoWCLJgaUycAAAAASUVORK5CYII=">
        <img style="left:440px;top:240px" width="80" height="80" src="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='80' height='80'%3E%3Crect width='80' height='30'/%3E%3C/svg%3E">
        <input style="left:540px;top:240px;width:120px;height:78px;box-sizing:border-box;border:1px solid #ccc;background:#fff;color:#222" value="">
        <div class="box" style="left:20px;top:340px;color:#fff;background:center/cover url(data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAFAAAABQCAIAAAABc2X6AAAAaElEQVR42u3PAQ0AAAgDoHcyi1msbw9lowCpnlciLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsLCwsfMkCNBXoafJ21k4AAAAASUVORK5CYII=)"><i>███</i></div>
        <div class="box" id="shadow" style="left:680px;top:140px;background:#fff;box-shadow:0 8px 20px #0009"></div>
        <iframe style="left:240px;top:340px;border:0" width="200" height="80" src="/frame"></iframe>
        <iframe style="left:460px;top:340px;border:0" width="200" height="80" src="http://localhost:PORT/frame"></iframe>
        <script>host.attachShadow({mode:'open'}).innerHTML = '<style>div{height:80px;background:#ededed}</style><div></div>'</script>
        """

    /// Dark by itself when the system is, with a light panel a site forgot.
    nonisolated private static let own = """
        <!doctype html><meta charset="utf-8"><title>Own</title><style>
        body { margin: 0; height: 700px; background: #fff; color: #111 }
        @media (prefers-color-scheme: dark) { body { background: #1b2435; color: #eee } }
        div { position: absolute; left: 20px; top: 100px; width: 400px; height: 200px; background: #fff; color: #111 }
        button { position: absolute; left: 500px; top: 100px; width: 100px; height: 40px; background: #eee; border: 0 }
        </style><div></div><button></button>
        """

    /// Dark only through `color-scheme`, which it sets to light.
    nonisolated private static let scheme = """
        <!doctype html><meta charset="utf-8"><title>Scheme</title><style>
        :root { color-scheme: light }
        body { margin: 0; height: 700px; background: light-dark(#fff, #112233); color: light-dark(#111, #eee) }
        </style>
        """

    /// Asks a dark mode to keep out, whole (a style sheet, a meta tag) and in one block, and fades small enough to be
    /// taken for icons: on a pseudo-element, and in a style sheet from another server.
    nonisolated private static let only = """
        <!doctype html><meta charset="utf-8"><title>Only</title><link rel="stylesheet" href="http://localhost:PORT/other.css"><style>
        :root { color-scheme: light only }
        body { margin: 0; height: 700px; background: #fff; color: #222 }
        body > * { position: absolute }
        #block { color-scheme: only light; background: #fff; left: 20px; top: 20px; width: 200px; height: 80px }
        #row { left: 20px; top: 140px; width: 200px; height: 40px }
        #row::after { content: ''; position: absolute; right: 0; width: 24px; height: 40px; background: linear-gradient(to right, transparent, #fff) }
        #red { left: 340px; top: 140px; width: 24px; height: 40px; background: linear-gradient(#e02020, #e02020) }
        #sale { left: 20px; top: 240px; width: 300px; height: 80px; background: #ffdb00; font: 40px/40px Menlo }
        #hero { left: 20px; top: 360px; width: 400px; height: 200px; background: center/cover url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='400' height='200'%3E%3Crect width='400' height='200' fill='%23f4ffe0'/%3E%3C/svg%3E") }
        #hero h2 { margin: 40px 0 0 40px; font: 40px/40px Menlo; color: #1d1d1f }
        </style><div id="sale">███</div><div id="hero"><h2>███</h2></div><div id="block"></div><div id="row"></div><div id="other"></div><div id="red"></div>
        """
    nonisolated private static let otherSheet = "#other{left:260px;top:140px;width:24px;height:40px;background:linear-gradient(to right,rgba(255,255,255,0),#fff)}"

    @MainActor private final class Runner {
        let app: AppDelegate
        let shots = LaunchArguments.string("KiteDarkSelfTestShots").map { URL(fileURLWithPath: $0, isDirectory: true) }
        var passed = 0, failed = 0
        init(_ app: AppDelegate) { self.app = app }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func until(_ timeout: Double = 6, _ condition: () async -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if await condition() { return true }; await sleep(0.05) }
            return await condition()
        }

        func shot(_ view: WKWebView, _ name: String? = nil) async -> Shot? {
            let image: NSImage? = await withCheckedContinuation { done in
                view.takeSnapshot(with: nil) { image, _ in done.resume(returning: image) }
            }
            guard let image = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            if let name, let shots {
                try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent(name + ".png"))
            }
            return Shot(image, pageWidth: Double(view.bounds.width))
        }
        func pixel(_ view: WKWebView, _ x: Double, _ y: Double) async -> Pixel { await shot(view)?.at(x, y) ?? Pixel(r: -1, g: -1, b: -1) }

        func js(_ view: WKWebView, _ body: String) async -> String {
            await withCheckedContinuation { done in
                view.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                    switch result {
                    case .success(let value): done.resume(returning: "\(value)")
                    case .failure(let error): done.resume(returning: "error: \(error.localizedDescription)")
                    }
                }
            }
        }

        func run() async {
            guard let browser = app.windows.first else { return check(false, "a window") }
            let server: SelfTestHTTPServer
            let port = Port()
            do {
                server = try SelfTestHTTPServer(route: { path in
                    var answer = SelfTestHTTPServer.Response(body: Data())
                    switch path {
                    case "/frame": answer.body = Data("<!doctype html><title>f</title><style>body{background:#fff;color:#222}</style>frame".utf8)
                    case "/own": answer.body = Data(WebsiteDarkSelfTest.own.utf8)
                    case "/scheme": answer.body = Data(WebsiteDarkSelfTest.scheme.utf8)
                    case "/only": answer.body = Data(WebsiteDarkSelfTest.only.replacingOccurrences(of: "PORT", with: port.text).utf8)
                    case "/meta": answer.body = Data(WebsiteDarkSelfTest.only.replacingOccurrences(of: ":root { color-scheme: light only }", with: "")
                        .replacingOccurrences(of: "<style>", with: "<meta name=\"color-scheme\" content=\"only light\"><style>")
                        .replacingOccurrences(of: "PORT", with: port.text).utf8)
                    case "/other.css":
                        answer.body = Data(WebsiteDarkSelfTest.otherSheet.utf8)
                        answer.headers["Content-Type"] = "text/css"
                    case "/slow":
                        answer.body = Data(WebsiteDarkSelfTest.page.replacingOccurrences(of: "PORT", with: port.text).utf8)
                        answer.delay = 0.6
                    default: answer.body = Data(WebsiteDarkSelfTest.page.replacingOccurrences(of: "PORT", with: port.text).utf8)
                    }
                    return answer
                })
                _ = await server.start()
            } catch { return check(false, "the page server", "\(error)") }
            port.text = "\(server.port)"
            let site = "http://127.0.0.1:\(server.port)"
            check(!WebsiteDarkMode.enabled, "forced dark mode is off by default")

            let tab = browser.model.newTab(url: URL(string: site + "/page"))
            browser.showSelectedTab()
            let view = tab.makeWebView()
            func open(_ path: String) async {
                view.load(URLRequest(url: URL(string: site + path)!))
                _ = await until { view.url?.path == path && !view.isLoading }
                await sleep(0.3)
            }
            _ = await until { !view.isLoading && view.url?.path == "/page" }
            check(await until { await self.pixel(view, 700, 500).isNear(0xffffff) }, "off: a light page stays light")
            await sleep(1)
            let before = await shot(view, "off"), html = await js(view, "return document.documentElement.outerHTML")

            // On, in the open page.
            WebsiteDarkMode.setEnabled(true)
            check(await until { await self.pixel(view, 700, 500).isDark }, "turning it on darkens the open page")
            check(await until { await self.js(view, "return matchMedia('(prefers-color-scheme: dark)').matches") != "false" }, "sites see a dark system")
            await sleep(0.6)
            await hardCases(view, "live")
            await open("/page")
            await hardCases(view, "a new load")

            if !view.isChromium {
                // Looking again must change nothing.
                _ = await js(view, "window.marks = 0; new MutationObserver(l => { marks += l.length }).observe(document, { subtree: true, attributes: true, attributeFilter: ['data-kite-dark'] })")
                for _ in 0..<3 {
                    _ = await js(view, "document.body.style.height = (document.body.offsetHeight + 1) + 'px'")
                    await sleep(0.6)
                }
                let marks = await js(view, "return String(marks) + ' ' + shadow.dataset.kiteDark")
                check(marks == "0 flat", "looking at a page again changes no marks", marks)
            }

            // New content is dark in the first frame it is in.
            _ = await js(view, "document.body.insertAdjacentHTML('beforeend', '<div class=box id=late style=\"left:20px;top:440px;background:#fafafa\"><i>███</i></div>'); await new Promise(requestAnimationFrame); return 1")
            if let late = await shot(view) {
                check(late.at(180, 480).isDark && late.at(180, 480).contrast(late.at(40, 460)) > 7, "late content is dark from its first frame",
                      "\(late.at(180, 480)) \(late.at(40, 460))")
            }

            // The site's own theme switch.
            _ = await js(view, "document.body.style.cssText = 'background:#10202f;color:#eee'")
            check(await until { await self.pixel(view, 700, 500).isNear(0x10202f) }, "a page that turns dark itself is left alone")
            _ = await js(view, "document.body.style.cssText = ''")
            check(await until { let p = await self.pixel(view, 700, 500); return p.isDark && !p.isNear(0x10202f) }, "and darkened again when it turns light")

            await open("/scheme")
            await sleep(0.8)
            let scheme = await pixel(view, 700, 500)
            check(view.isChromium ? scheme.isDark : scheme.isNear(0x112233), "a page dark through color-scheme only", "\(scheme)")

            // Pages that ask to stay light.
            for path in ["/only", "/meta"] {
                await open(path)
                let html = await js(view, "return document.documentElement.outerHTML")
                check(await until { await self.pixel(view, 700, 500).isDark }, "\(path): a page that asks for light only is dark")
                await sleep(1.2)
                guard let s = await shot(view, "on " + path.dropFirst()) else { check(false, "a snapshot"); continue }
                check(s.at(120, 60).isDark, "\(path): a block that asks for it", "\(s.at(120, 60))")
                check(s.at(216, 160).isDark, "\(path): a small white fade", "\(s.at(216, 160))")
                check(s.at(280, 160).isDark, "\(path): one from another server's style sheet", "\(s.at(280, 160))")
                check(s.at(350, 160).r > s.at(350, 160).b + 0.3, "\(path): a small red gradient stays red", "\(s.at(350, 160))")
                if view.isChromium {
                    check(s.at(200, 300).contrast(s.at(40, 260)) > 7, "\(path): dark text on yellow stays readable", "\(s.at(200, 300)) \(s.at(40, 260))")
                    check(s.at(350, 500).contrast(s.at(80, 420)) > 7, "\(path): a dark headline on a light picture", "\(s.at(350, 500)) \(s.at(80, 420))")
                }
                if path == "/only" {
                    WebsiteDarkMode.setEnabled(false)
                    check(await until { let s = await self.shot(view); return s.map { [$0.at(700, 500), $0.at(216, 160), $0.at(280, 160)].allSatisfy { $0.isNear(0xffffff) } } ?? false },
                          "off: light again, fades too")
                    if view.isChromium { check(await js(view, "return String(document.querySelectorAll('[data-kite-fade], html[style]').length)") == "0", "off leaves nothing in it", html) }
                    WebsiteDarkMode.setEnabled(true)
                }
            }

            // A slow page: nothing white while it is awaited or comes in, nor going back and forward.
            await open("/own")
            await neverLight(view, "a slow navigation") { view.load(URLRequest(url: URL(string: site + "/slow")!)) }
            await neverLight(view, "going back") { view.goBack() }
            _ = await until { view.url?.path == "/own" && !view.isLoading }
            if let own = await shot(view, "own") {
                check(own.at(700, 500).isNear(0x1b2435), "a site's own dark style is untouched", "\(own.at(700, 500))")
                if !view.isChromium {
                    check(own.at(200, 200).isDark, "a light panel in a dark page is darkened", "\(own.at(200, 200))")
                    check(own.at(550, 120).isNear(0xeeeeee), "a light button in a dark page stays", "\(own.at(550, 120))")
                }
            }

            // Off again, also for the page kept for Forward.
            WebsiteDarkMode.setEnabled(false)
            view.goForward()
            _ = await until { view.url?.path == "/slow" && !view.isLoading }
            check(await until { await self.pixel(view, 700, 500).isNear(0xffffff) }, "off: a page from the history is light again")
            WebsiteDarkMode.setEnabled(true)
            await open("/page")
            check(await until { await self.pixel(view, 700, 500).isDark }, "on again")
            WebsiteDarkMode.setEnabled(false)
            check(await until { await self.pixel(view, 700, 500).isNear(0xffffff) }, "turning it off lights the open page")
            await sleep(0.6)
            check(await js(view, "return document.documentElement.outerHTML") == html, "off leaves nothing in the page")
            if let before, let after = await shot(view) {
                let points = stride(from: 5.0, to: 700, by: 15).flatMap { x in stride(from: 5.0, to: 440, by: 15).map { (x, $0) } }
                let changed = points.filter { p in
                    let a = before.at(p.0, p.1), b = after.at(p.0, p.1)
                    return max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b)) > 0.02
                }
                check(changed.isEmpty, "off restores every pixel", "\(changed.prefix(5))")
            }
        }

        /// One site after the other, each in a tab of its own, saved once it had time to settle.
        func visit(_ list: String) async {
            guard let browser = app.windows.first else { return check(false, "a window") }
            for item in list.split(separator: " ") {
                let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2, let url = URL(string: parts[1]) else { check(false, "\(item)"); continue }
                let tab = browser.model.newTab(url: url)
                browser.showSelectedTab()
                let view = tab.makeWebView()
                _ = await until(20) { !view.isLoading && view.url?.host != nil }
                await sleep(3)
                check(await shot(view, parts[0]) != nil, parts[0])
                browser.model.close(tab)
            }
        }

        private final class Port: @unchecked Sendable { var text = "" }

        /// `page` darkened.
        func hardCases(_ view: WKWebView, _ when: String) async {
            guard let s = await shot(view, "on " + when) else { return check(false, "\(when): a snapshot") }
            let ground = s.at(700, 500)
            check(ground.isDark && ground.r > 0.03, "\(when): a calm dark ground, not black", "\(ground)")
            check(s.at(40, 100).contrast(ground) > 7, "\(when): body text", "\(s.at(40, 100))")
            check(s.at(140, 100).contrast(ground) > 4.5, "\(when): gray text", "\(s.at(140, 100))")
            let link = s.at(240, 100), red = s.at(340, 100)
            check(link.contrast(ground) > 4.5 && link.b > link.r + 0.15, "\(when): links stay blue", "\(link)")
            check(red.contrast(ground) > 4.5 && red.r > red.b + 0.15, "\(when): red stays red", "\(red)")
            check(s.at(400, 30).isDark && s.at(40, 30).isLight, "\(when): a dark header stays dark with light text", "\(s.at(400, 30)) \(s.at(40, 30))")
            for (x, y, name) in [(120.0, 180.0, "a gray card"), (340, 180, "a card colored by a variable"), (120, 280, "shadow DOM")] {
                let p = s.at(x, y)
                check(p.isDark && p.luminance > ground.luminance, "\(when): \(name) is a step lighter than the ground", "\(p)")
            }
            check(s.at(560, 145).isDark && s.at(560, 215).isDark, "\(when): a gradient", "\(s.at(560, 145)) \(s.at(560, 215))")
            check(s.at(600, 280).isDark, "\(when): a field", "\(s.at(600, 280))")
            check(s.at(280, 280).isLight, "\(when): a black icon turns light", "\(s.at(280, 280))")
            check(s.at(380, 280).isNear(0xc08040), "\(when): a picture keeps its colors", "\(s.at(380, 280))")
            check(s.at(480, 255).isLight, "\(when): a black logo turns light", "\(s.at(480, 255))")
            check(s.at(180, 380).isNear(0x335577) && s.at(40, 360).isLight, "\(when): white text on a photo", "\(s.at(180, 380)) \(s.at(40, 360))")
            check(s.at(400, 380).isDark && s.at(620, 380).isDark, "\(when): frames, same site and other", "\(s.at(400, 380)) \(s.at(620, 380))")
        }

        /// Looks at the page as fast as it can while `start` loads something else.
        func neverLight(_ view: WKWebView, _ name: String, _ start: () -> Void) async {
            start()
            var lightest = Pixel(), looks = 0
            let end = Date().addingTimeInterval(1.6)
            while Date() < end {
                let p = await pixel(view, 700, 500)
                looks += 1
                if p.luminance > lightest.luminance { lightest = p }
            }
            check(looks > 3 && lightest.isDark, "\(name) never shows a light frame", "lightest of \(looks): \(lightest)")
        }
    }
}
#endif
