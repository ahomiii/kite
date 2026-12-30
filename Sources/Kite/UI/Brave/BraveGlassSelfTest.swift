#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of the colorful tab strip and toolbar, on the pixels the window server composes
/// (as `ArcGlassSelfTest` does for the sidebar).
///
///   Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -interface brave \
///        -KiteBraveGlassSelfTest YES [-KiteBraveGlassShots <folder>] [-KiteBraveGlassPage <http url>]
///
/// Prints "BRAVE GLASS SELFTEST: n passed, m failed" and quits.
@MainActor
enum BraveGlassSelfTest {
    private static var started = false

    static func runIfRequested(_ chrome: BraveChrome) {
        guard LaunchArguments.bool("KiteBraveGlassSelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(chrome)
        Task { @MainActor in
            await runner.sleep(0.4)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("BRAVE GLASS SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor final class Runner {
        let c: BraveChrome
        var m: BrowserModel { c.controller.model }
        var log = ["Colorful tabs and toolbar"]
        var passed = 0, failed = 0
        private let shots = LaunchArguments.string("KiteBraveGlassShots").map { URL(fileURLWithPath: $0) }

        init(_ chrome: BraveChrome) { c = chrome }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func until(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            let end = CACurrentMediaTime() + seconds
            while !condition() { if CACurrentMediaTime() > end { return false }; await sleep(0.01) }
            return true
        }
        func open(_ html: String) async -> Tab {
            let tab = m.newTab(url: URL(string: "data:text/html;charset=utf-8," + html.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!,
                               select: true)
            _ = await until(6) { !tab.isLoading && tab.hasBeenPresented }
            await sleep(0.25)
            return tab
        }
        func set(_ on: Bool) {
            Preferences.shared.arcColorfulSidebar = on
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }

        /// The bars' bare ground: the toolbar's rim under its buttons, left to right.
        func ground(_ frame: ArcGlassSelfTest.Frame) -> [ArcRGB] {
            let y = Int((c.toolbar.frame.maxY - 3) * frame.scale)
            return (0..<Int(c.view.bounds.width)).map { frame[Int((CGFloat($0) + 0.5) * frame.scale), y] }
        }

        func contrast(_ ink: NSColor, on ground: ArcRGB) -> CGFloat {
            guard let color = ink.usingColorSpace(.sRGB), let solid = ArcRGB(color) else { return 0 }
            let a = color.alphaComponent
            let mixed = ArcRGB(ground.r + (solid.r - ground.r) * a, ground.g + (solid.g - ground.g) * a, ground.b + (solid.b - ground.b) * a)
            return (max(mixed.luminance, ground.luminance) + 0.05) / (min(mixed.luminance, ground.luminance) + 0.05)
        }

        /// One frame: the ink's side, the bars' color against the page's top edge, and the labels on it.
        func expect(_ name: String, dark: Bool) async {
            guard let glass = c.palette.glass else { check(false, "\(name): colorful"); return }
            check(glass.isDark == dark && c.strip.effectiveAppearance.arcIsDark == dark && c.toolbar.effectiveAppearance.arcIsDark == dark,
                  "\(name): \(dark ? "light" : "dark") ink")
            // The window server may show a hidden window's last frame for a moment.
            var off: CGFloat = 1, step: CGFloat = 1, seen: [ArcRGB] = []
            let end = CACurrentMediaTime() + 3
            repeat {
                await sleep(0.1)
                guard let window = c.view.window, let frame = ArcGlassSelfTest.Frame.capture(window) else { continue }
                if let shots { frame.save(name, in: shots) }
                seen = ground(frame)
                // What the mirror shows there: the page's first points.
                let top = c.controller.webContainer.frame.minY
                let page = (0..<seen.count).map { x in
                    ArcRGB.average([0.75, 1.75, 2.75, 3.75].map { frame[Int((CGFloat(x) + 0.5) * frame.scale), Int((top + $0) * frame.scale)] })
                }
                let want = ArcGlassRead.blurred(page, sigma: ArcSidebarGround.topBlur).map { (dark ? ArcGlassMap.dark : .light)($0) }
                off = zip(seen, want).map { max(abs($0.r - $1.r), abs($0.g - $1.g), abs($0.b - $1.b)) }.max() ?? 1
                step = zip(seen.dropFirst(6), seen).map { max(abs($0.r - $1.r), abs($0.g - $1.g), abs($0.b - $1.b)) / 6 }.max() ?? 1
            } while (off >= 0.07 || step >= 0.018) && CACurrentMediaTime() < end
            check(off < 0.07, "\(name): the bars are the page's top edge (off \(Int(off * 255)) of 255)")
            check(step < 0.018, "\(name): no line, no band")
            let worst = seen.map { min(contrast(c.palette.inactiveTabForeground, on: $0), contrast(c.palette.toolbarIcon, on: $0)) }.min() ?? 0
            check(worst >= 4.5, "\(name): readable (\(String(format: "%.1f", worst)):1)")
        }

        func run() async {
            maps()
            let filler = (1...9).map { m.newTab(url: URL(string: "about:blank#Tab \($0)"), select: false) }
            m.createGroup(with: Array(filler[1...3]), title: "Essentials", color: .red)
            m.createGroup(with: Array(filler[5...6]), title: "dev", color: .purple)
            set(true)
            if let address = LaunchArguments.string("KiteBraveGlassPage").flatMap({ URL(string: $0) }) {
                let tab = m.newTab(url: address, select: true)
                _ = await until(20) { !tab.isLoading && tab.hasBeenPresented }
                await sleep(1.5)
                for step in 0...8 {
                    _ = try? await tab.webView?.evaluateJavaScript("scrollTo({top: \(step * 160), behavior: 'instant'}); 1")
                    await sleep(0.3)
                    await expect("page \(step)", dark: c.palette.glass?.isDark ?? false)
                }
                return
            }
            let white = await open("<style>html{background:#fff}</style>")
            await expect("white", dark: false)
            let black = await open("<style>html{background:#0a0a0a}</style>")
            await expect("black", dark: true)
            m.select(white)
            check(c.palette.glass?.isDark == false, "a tab switch brings its ink at once")
            m.select(black)
            check(c.palette.glass?.isDark == true, "…and back")
            _ = await open("<style>body{margin:0}header{position:sticky;top:0;height:60px;background:#1f6f5c}main{height:300vh;background:#f4f1ea}</style><header></header><main></main>")
            await expect("green header", dark: true)
            let halves = await open("<style>body{margin:0;height:100vh;background:linear-gradient(90deg,#17203f,#7a2f5d 55%,#c8643c)}</style>")
            await expect("gradient", dark: true)
            _ = try? await halves.webView?.evaluateJavaScript("document.body.style.background = 'linear-gradient(90deg,#cfe4ff,#ffe9d6)'; 1")
            _ = await until(2) { c.palette.glass?.isDark == false }
            await expect("light gradient", dark: false)
            _ = await open("<style>body{margin:0}b{display:block;height:100vh;width:50vw;background:#000}</style><b></b>")
            check(c.palette.glass != nil, "half black, half white: one ink")
            await expect("halves", dark: c.palette.glass?.isDark ?? false)
            let scrolled = await open("<style>body{margin:0}div{height:100vh}</style><div style='background:#fff'></div><div style='background:#101a33'></div><div></div>")
            _ = try? await scrolled.webView?.evaluateJavaScript("scrollTo(0, innerHeight + 5); 1")
            check(await until(2) { c.palette.glass?.isDark == true }, "scrolled onto a dark section: light ink")
            await expect("scrolled", dark: true)
            c.controller.openNewTabPage()
            _ = await until(3) { c.palette.glass != nil && Wallpaper.picture != nil }
            await sleep(0.4)
            await expect("new tab page", dark: true)
            c.controller.splits.makeSplit(black, white, focus: black)
            await sleep(0.4)
            check(c.palette.glass?.isDark == true && c.view.subviews.contains { $0 is ArcSidebarGround && $0.isHidden },
                  "split view: the focused page's color, flat")
            if let shots, let window = c.view.window { ArcGlassSelfTest.Frame.capture(window)?.save("split", in: shots) }
            c.controller.splits.endAll()
            check(c.view.subviews.contains { $0 is ArcSidebarGround && !$0.isHidden }, "…and the page's edge again after it")
            // Back in the flat chrome.
            set(false)
            check(c.palette.glass == nil && c.strip.appearance == nil && c.toolbar.appearance == nil, "turned off: the plain bars again")
            if let shots, let window = c.view.window { await sleep(0.3); ArcGlassSelfTest.Frame.capture(window)?.save("off", in: shots) }
        }

        /// Every ink on every ground a page can give.
        func maps() {
            for dark in [true, false] {
                var palette = BravePalette(isPrivate: false)
                palette.glass = .init(isDark: dark, ground: ArcRGB(gray: 0))
                let map: ArcGlassMap = dark ? .dark : .light
                var worst: CGFloat = 99
                for r in 0...6 { for g in 0...6 { for b in 0...6 {
                    let ground = map(ArcRGB(CGFloat(r) / 6, CGFloat(g) / 6, CGFloat(b) / 6))
                    for ink in [palette.tabForeground, palette.inactiveTabForeground, palette.toolbarIcon, palette.stripIcon, palette.textPrimary] {
                        worst = min(worst, contrast(ink, on: ground))
                    }
                    // The address in its well, and the suggestions, mixed with the page's color.
                    let a: CGFloat = dark ? 0.08 : 0.06, over: CGFloat = dark ? 1 : 0
                    let well = ArcRGB(ground.r + (over - ground.r) * a, ground.g + (over - ground.g) * a, ground.b + (over - ground.b) * a)
                    worst = min(worst, contrast(palette.omniboxPath, on: well))
                    palette.glass?.ground = ground
                    NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                        guard let popup = palette.popup.usingColorSpace(.sRGB).flatMap(ArcRGB.init) else { worst = 0; return }
                        for ink in [palette.popupText, palette.popupSecondary, palette.popupURL] { worst = min(worst, contrast(ink, on: popup)) }
                    }
                } } }
                check(worst >= 4.5, "\(map.rawValue): every label is readable on any page (\(String(format: "%.1f", worst)):1)")
            }
        }
    }
}
#endif
