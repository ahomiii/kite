#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of the colorful sidebar, on the pixels the window server really composes.
///
/// Each capture holds the page and the sidebar of one and the same frame. So the main check
/// needs no timing: in every frame, also in the middle of a scroll, a load or a tab switch, the
/// sidebar must be the page's own edge, blurred and color mapped, and change evenly from top to
/// bottom (no line, no band), and every label must be readable on what is behind it.
///
///   Kite -KiteBackground YES -KiteDataDir "$(mktemp -d)" -restoreSession NO -interface arc \
///        -KiteArcGlassSelfTest YES [-KiteArcGlassShots <folder>] [-KiteArcGlassPage <http url>]
///
/// `-KiteArcGlassShots` keeps the captures; `-KiteArcGlassPage` scrolls a real page and captures
/// it on the way. Prints "ARC GLASS SELFTEST: n passed, m failed" and quits.
@MainActor
enum ArcGlassSelfTest {
    private static var started = false

    static func runIfRequested(_ chrome: ArcChrome) {
        guard LaunchArguments.bool("KiteArcGlassSelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        let runner = Runner(chrome)
        Task { @MainActor in
            await runner.sleep(0.4)
            await runner.run()
            print(runner.log.joined(separator: "\n"))
            print("ARC GLASS SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    /// One frame of the window, as sRGB bytes.
    struct Frame {
        let width: Int, height: Int, scale: CGFloat
        let bytes: [UInt8]
        let image: CGImage

        subscript(x: Int, y: Int) -> ArcRGB {
            let i = (min(height - 1, max(0, y)) * width + min(width - 1, max(0, x))) * 4
            return ArcRGB(CGFloat(bytes[i]) / 255, CGFloat(bytes[i + 1]) / 255, CGFloat(bytes[i + 2]) / 255)
        }

        /// The mean of columns `x` (points), for each point of the height.
        func column(_ x: ClosedRange<CGFloat>) -> [ArcRGB] {
            let from = Int(x.lowerBound * scale), to = max(from, Int(x.upperBound * scale))
            return (0..<Int(CGFloat(height) / scale)).map { y in
                ArcRGB.average((from...to).map { self[$0, Int((CGFloat(y) + 0.5) * scale)] })
            }
        }

        private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        private static let capture: Capture? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
            return unsafeBitCast(symbol, to: Capture.self)
        }()

        /// The app's own window needs no screen recording permission, and may be off screen.
        @MainActor static func capture(_ window: NSWindow) -> Frame? {
            guard let captured = capture?(.null, 8, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue(),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let shot = trimmed(captured), width = shot.width, height = shot.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let image = bytes.withUnsafeMutableBytes { buffer -> CGImage? in
                let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                context?.draw(shot, in: CGRect(x: 0, y: 0, width: width, height: height))
                return context?.makeImage()
            }
            guard let image else { return nil }
            return Frame(width: width, height: height, scale: CGFloat(width) / window.frame.width, bytes: bytes, image: image)
        }

        func save(_ name: String, in folder: URL) {
            let file = folder.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-") + ".png")
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: file)
        }

        /// Without the clear rim a hidden window can get in a capture.
        private static func trimmed(_ shot: CGImage) -> CGImage {
            let width = shot.width, height = shot.height
            var alpha = [UInt8](repeating: 0, count: width * height)
            alpha.withUnsafeMutableBytes { buffer in
                CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)?
                    .draw(shot, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            let column = (0..<height).filter { alpha[$0 * width + width / 2] > 250 }, row = (0..<width).filter { alpha[height / 2 * width + $0] > 250 }
            guard let top = column.first, let bottom = column.last, let left = row.first, let right = row.last else { return shot }
            return shot.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)) ?? shot
        }
    }

    @MainActor final class Runner {
        let c: ArcChrome
        var m: BrowserModel { c.model }
        var log: [String] = []
        var passed = 0, failed = 0
        private let shots = LaunchArguments.string("KiteArcGlassShots").map { URL(fileURLWithPath: $0) }

        init(_ chrome: ArcChrome) { c = chrome }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }
        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
        func until(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            let end = CACurrentMediaTime() + seconds
            while !condition() { if CACurrentMediaTime() > end { return false }; await sleep(0.01) }
            return true
        }

        // MARK: Pages

        func data(_ html: String) -> URL {
            URL(string: "data:text/html;charset=utf-8," + html.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!
        }
        /// Opens a page in front and waits until it is drawn and read.
        func open(_ html: String) async -> Tab {
            let tab = m.newTab(url: data(html), select: true)
            _ = await until(6) { !tab.isLoading && tab.hasBeenPresented }
            await sleep(0.25)
            return tab
        }
        func js(_ script: String, in tab: Tab) { tab.webView?.evaluateJavaScript(script) }
        func set(_ on: Bool) { set(on ? .page : .neutral) }
        func set(_ color: ArcSidebarColor) {
            Preferences.shared.arcSidebarColor = color
            NotificationCenter.default.post(name: .arcSidebarSettingsDidChange, object: nil)
        }

        // MARK: Frames

        /// The app's own window needs no screen recording permission, and may be off screen.
        func frame(_ name: String? = nil) -> Frame? {
            guard let window = c.root.window, let frame = Frame.capture(window) else { return nil }
            if let shots, let name { frame.save(name, in: shots) }
            return frame
        }

        /// The sidebar's bare ground, between the rows' ends and the page.
        func ground(_ frame: Frame) -> [ArcRGB] { frame.column(c.sheet.zone - 5...c.sheet.zone - 2) }

        struct Verdict {
            /// Largest distance from what the page beside it should look like.
            var off: CGFloat = 0
            /// Steepest change from one point of the height to the next, and the sharpest bend.
            var step: CGFloat = 0, bend: CGFloat = 0
            var text: String { String(format: "off %.1f, step %.2f, bend %.2f of 255", off * 255, step * 255, bend * 255) }
        }

        /// The sidebar of `frame` against the page in the same frame.
        func judge(_ frame: Frame, with shown: ArcGlassRead? = nil) -> Verdict {
            let card = c.card.frame
            // What the mirror shows at that column: the page's first points.
            // The blur reaches over the page's first points, the nearest the most.
            let columns = stride(from: CGFloat(0.25), to: 7, by: 0.5).map { x -> (colors: [ArcRGB], weight: CGFloat) in
                let distance = x * ArcPageSheet.stretch - 3.5
                return (frame.column(card.minX + x...card.minX + x), exp(-distance * distance / (2 * ArcSidebarGround.blur * ArcSidebarGround.blur)))
            }
            let total = columns.reduce(0) { $0 + $1.weight }, top = Int(card.minY), tall = Int(card.height)
            let page = stride(from: 0, to: tall, by: 2).map { row -> ArcRGB in
                let y = top + min(tall - 8, max(7, row))   // without the rounded corners
                var sum = ArcRGB(gray: 0)
                for (colors, weight) in columns {
                    sum.r += colors[y].r * weight / total; sum.g += colors[y].g * weight / total; sum.b += colors[y].b * weight / total
                }
                return sum
            }
            let read = shown ?? c.palette.glass ?? .uniform(dark: false), seen = ground(frame)
            let blurred = ArcGlassRead.blurred(page, sigma: ArcSidebarGround.blur / 2 * card.height / CGFloat(seen.count))
            var verdict = Verdict()
            for (i, color) in blurred.enumerated() {
                // The mirror spreads the card over the window's height.
                let y = (CGFloat(i * 2) + 0.5) / card.height * CGFloat(seen.count)
                let there = seen[min(seen.count - 1, Int(y))], want = read.map(color)
                verdict.off = max(verdict.off, abs(there.r - want.r), abs(there.g - want.g), abs(there.b - want.b))
            }
            // Over 4 points, so the dither's noise does not count.
            let calm = stride(from: 0, to: seen.count - 4, by: 4).map { ArcRGB.average(Array(seen[$0..<$0 + 4])) }
            for i in 1..<calm.count {
                for k in [\ArcRGB.r, \.g, \.b] {
                    verdict.step = max(verdict.step, abs(calm[i][keyPath: k] - calm[i - 1][keyPath: k]) / 4)
                    if i > 1 { verdict.bend = max(verdict.bend, abs(calm[i][keyPath: k] - 2 * calm[i - 1][keyPath: k] + calm[i - 2][keyPath: k]) / 4) }
                }
            }
            return verdict
        }

        /// The lowest contrast of the sidebar's labels on the ground behind them.
        func legibility(_ frame: Frame) -> (ratio: CGFloat, label: String) {
            // The mirror runs across the sidebar: a label lies between what shows at its two sides.
            let far = c.sheet.edge == .trailing ? c.root.bounds.width - 4 : 3
            let seen = zip(ground(frame), frame.column(far...far + 1)).map { ArcRGB.average([$0, $1]) }, side = c.sidebar!
            var worst: (CGFloat, String) = (99, "")
            func visit(_ view: NSView) {
                guard !view.isHidden, view.alphaValue > 0.01 else { return }
                if let field = view as? NSTextField, !field.stringValue.isEmpty, !field.visibleRect.isEmpty, let color = field.textColor {
                    var ink = color
                    field.effectiveAppearance.performAsCurrentDrawingAppearance { ink = color.usingColorSpace(.sRGB) ?? color }
                    let y = field.convert(field.bounds, to: c.root).midY
                    guard let solid = ArcRGB(ink), y > 0, Int(y) < seen.count else { return }
                    let back = seen[Int(y)], alpha = ink.alphaComponent * field.alphaValue
                    let mixed = ArcRGB(back.r + (solid.r - back.r) * alpha, back.g + (solid.g - back.g) * alpha, back.b + (solid.b - back.b) * alpha)
                    let a = mixed.luminance, b = back.luminance, ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                    if ratio < worst.0 { worst = (ratio, field.stringValue) }
                }
                view.subviews.forEach(visit)
            }
            visit(side)
            return worst
        }

        /// The tab titles as they are on screen, fades included: those whose strongest pixel is under `ratio`
        /// against the ground, and how far the farthest of them is from the nearest dark/light boundary.
        func unread(_ frame: Frame, ratio: CGFloat = 2.5) -> (count: Int, of: Int, distance: CGFloat) {
            let far = c.sheet.edge == .trailing ? c.root.bounds.width - 4 : 3
            let seen = zip(ground(frame), frame.column(far...far + 1)).map { ArcRGB.average([$0, $1]).luminance }
            let edges = seen.indices.dropFirst().filter { (seen[$0] < 0.18) != (seen[$0 - 1] < 0.18) }
            var count = 0, total = 0, distance: CGFloat = 0
            func visit(_ view: NSView) {
                guard !view.isHidden else { return }
                if let field = view as? NSTextField, field.stringValue.hasPrefix("about:blank"), field.visibleRect.height > 12 {
                    let box = field.convert(field.bounds, to: c.root)
                    guard box.minY > 0, Int(box.maxY) < seen.count else { return }
                    // The ends of the list fade on purpose.
                    let list = c.sidebar.currentSpace!.convert(c.sidebar.currentSpace!.bounds, to: c.root)
                    guard box.minY > list.minY + 34, box.maxY < list.maxY - 34 else { return }
                    var best: CGFloat = 1
                    for y in Int(box.midY - 6)...Int(box.midY + 6) {
                        for x in stride(from: box.minX, to: min(box.maxX, box.minX + 80), by: 0.5) {
                            let l = frame[Int(x * frame.scale), Int((CGFloat(y) + 0.5) * frame.scale)].luminance, g = seen[y]
                            best = max(best, (max(l, g) + 0.05) / (min(l, g) + 0.05))
                        }
                    }
                    total += 1
                    if best < ratio { count += 1; distance = max(distance, edges.map { abs(CGFloat($0) - box.midY) }.min() ?? 999) }
                }
                view.subviews.forEach(visit)
            }
            visit(c.sidebar)
            return (count, total, distance)
        }

        /// Waits until the window server composes the window as it is now (a hidden one can lag by a second).
        func fresh() async {
            let end = CACurrentMediaTime() + 3
            while CACurrentMediaTime() < end, let frame = frame(), judge(frame).off >= 0.06 { await sleep(0.1) }
        }

        /// One frame, all checks. `legible`: the lowest contrast allowed.
        @discardableResult
        func expect(_ name: String, legible: CGFloat = 4.5, readable: Bool = true) -> Verdict? {
            guard let frame = frame(name) else { check(false, "\(name): captured"); return nil }
            let verdict = judge(frame), read = legibility(frame)
            check(verdict.off < 0.06, "\(name): the sidebar is the page beside it (\(verdict.text))")
            check(verdict.step < 0.02 && verdict.bend < 0.011, "\(name): no line, no band (\(verdict.text))")
            if readable { check(read.ratio >= legible, "\(name): readable (\(String(format: "%.1f", read.ratio)):1 at “\(read.label)”)") }
            return verdict
        }

        // MARK: Scenarios

        func run() async {
            log.append("Colorful sidebar")
            maps()
            readings()
            c.setSidebarHidden(false, animated: false)
            c.dismissCommandBar(restoreFocus: false)
            let filler = (1...12).map { m.newTab(url: URL(string: "about:blank#Tab \($0)"), select: false) }
            m.createGroup(with: Array(filler[2...5]), title: "Essentials", color: .red)
            m.createGroup(with: Array(filler[6...8]), title: "dev", color: .yellow)
            set(true)
            if let address = LaunchArguments.string("KiteArcGlassPage").flatMap({ URL(string: $0) }) {
                await realPage(address)
            } else {
                await sections()
                await busyEdge()
                await photo()
                await unseenPicture()
                await loads()
                await switches()
                await asleep()
                await styles()
                await darkWebsites()
                await revealed()
                await changesAlone()
            }
            set(false)
            check(!c.sheet.mirrors && c.palette.glass == nil && (c.palette == .light || c.palette == .dark), "turned off: plain white or black again")
            await sidebarColors()
        }

        /// Settings ▸ Sidebar color: black and white, page colors, space colors; and the old switch's migration.
        func sidebarColors() async {
            log.append("Sidebar color")
            let defaults = UserDefaults.standard, before = Preferences.shared.arcSidebarColor, oldSwitch = Preferences.shared.arcColorfulSidebar
            for (colorful, want) in [(true, ArcSidebarColor.page), (false, .space)] {
                defaults.removeObject(forKey: ArcSidebarColor.key)
                Preferences.shared.arcColorfulSidebar = colorful
                check(Preferences.shared.arcSidebarColor == want && defaults.string(forKey: ArcSidebarColor.key) == want.rawValue,
                      "the old switch \(colorful ? "on" : "off") becomes \(want.title), kept from then on")
            }
            Preferences.shared.arcColorfulSidebar = oldSwitch
            check(SettingsStore.entries.contains { $0.key == ArcSidebarColor.key }, "Sidebar color is a setting")
            let space = m.currentSpace, oldColor = space.color
            space.color = .blue
            m.updateSpace(space)
            for dark in [false, true] {
                c.controller.window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let page = await open(dark ? "<body style='margin:0;background:#101820;height:3000px'>" : "<body style='margin:0;background:#fff;height:3000px'>")
                let look = dark ? "dark" : "light"
                set(.neutral)
                await sleep(0.3)
                check(c.palette.glass == nil && c.palette.background == ArcPalette.make(dark: dark).background,
                      "\(look), black and white: plain \(dark ? "black" : "white"), no tint")
                if let frame = frame("colors-\(look)-neutral") { check(legibility(frame).ratio >= 4.5, "\(look), black and white: readable (\(String(format: "%.1f", legibility(frame).ratio)):1 at \(legibility(frame).label))") }
                set(.space)
                await sleep(0.3)
                check(c.palette.glass == nil && c.palette.background == SpaceColor.blue.ground(dark: dark), "\(look), space colors: the space's blue ground")
                if let frame = frame("colors-\(look)-space") { check(legibility(frame).ratio >= 4.5, "\(look), space colors: readable (\(String(format: "%.1f", legibility(frame).ratio)):1 at \(legibility(frame).label))") }
                set(.page)
                _ = await until(3) { c.palette.glass != nil }
                await fresh()
                check(c.palette.glass != nil && c.sheet.mirrors, "\(look), page colors: the sidebar mirrors the page")
                if let frame = frame("colors-\(look)-page") { check(legibility(frame).ratio >= 4.5, "\(look), page colors: readable (\(String(format: "%.1f", legibility(frame).ratio)):1 at \(legibility(frame).label))") }
                m.close(page)
            }
            c.controller.window?.appearance = nil
            space.color = oldColor
            m.updateSpace(space)
            set(before)
        }

        /// Every color a page can have, through every map.
        func maps() {
            func contrast(_ ink: NSColor, _ dark: Bool, on ground: ArcRGB, alpha: CGFloat = 1) -> CGFloat {
                var color = ink
                NSAppearance(named: dark ? .vibrantDark : .vibrantLight)?.performAsCurrentDrawingAppearance { color = ink.usingColorSpace(.sRGB) ?? ink }
                let solid = ArcRGB(color)!, a = color.alphaComponent * alpha
                let mixed = ArcRGB(ground.r + (solid.r - ground.r) * a, ground.g + (solid.g - ground.g) * a, ground.b + (solid.b - ground.b) * a)
                return (max(mixed.luminance, ground.luminance) + 0.05) / (min(mixed.luminance, ground.luminance) + 0.05)
            }
            var worst: (title: CGFloat, muted: CGFloat, sleeping: CGFloat) = (99, 99, 99)
            for dark in [true, false] {
                let map: ArcGlassMap = dark ? .dark : .light
                for r in 0...8 { for g in 0...8 { for b in 0...8 {
                    let ground = map(ArcRGB(CGFloat(r) / 8, CGFloat(g) / 8, CGFloat(b) / 8))
                    worst.title = min(worst.title, contrast(ArcColor.titleSelected, dark, on: ground))
                    worst.muted = min(worst.muted, contrast(ArcColor.muted, dark, on: ground))
                    worst.sleeping = min(worst.sleeping, contrast(ArcColor.title, dark, on: ground, alpha: 0.86))
                } } }
            }
            check(worst.title >= 7 && worst.muted >= 4.5 && worst.sleeping >= 4.45,
                  String(format: "any page color is readable: titles %.1f:1, muted %.1f:1, sleeping tabs %.1f:1", worst.title, worst.muted, worst.sleeping))
            var middle: CGFloat = 99
            for step in 0...400 {
                let ground = ArcGlassMap.live(ArcRGB(gray: CGFloat(step) / 400))
                middle = min(middle, contrast(ArcColor.titleSelected, ground.level < ArcGlassMap.middle, on: ground))
            }
            check(middle >= 4, String(format: "live map: titles read on every gray (%.1f:1)", middle))
            for map in ArcGlassMap.allCases {
                let levels = (0...1000).map { map.level(CGFloat($0) / 1000) }
                let slopes = zip(levels.dropFirst(), levels).map { ($0 - $1) * 1000 }
                let jumps = zip(slopes.dropFirst(), slopes).map { abs($0 - $1) }
                check(slopes.min()! >= 0 && slopes.max()! <= 2.6 && jumps.max()! < 0.05,
                      "\(map.rawValue): even, in order, no corner (steepest \(String(format: "%.2f", slopes.max()!)))")
            }
            let navy = ArcRGB(0x14 / 255.0, 0x26 / 255.0, 0x49 / 255.0), page = ArcRGB(0xF6 / 255.0, 0xF8 / 255.0, 0xFA / 255.0)
            check(ArcGlassMap.dark(navy).near(navy) && ArcGlassMap.light(page).near(page) && ArcGlassMap.live(ArcRGB(gray: 0.1)).near(ArcRGB(gray: 0.1)) && ArcGlassMap.live(page).near(page),
                  "a color the ink reads on stays the page's own")
        }

        func readings() {
            func rows(_ parts: [(CGFloat, Int)]) -> [ArcRGB] { parts.flatMap { part in (0..<part.1).map { _ in ArcRGB(gray: part.0) } } }
            let hero = ArcGlassRead.make(ArcGlassRead.blurred(rows([(0.08, 18), (0.95, 18)]), sigma: 1.6))
            check(hero.map == .live && hero.darkRows.first == true && hero.darkRows.last == false, "black above white: both inks at once")
            check(ArcGlassRead.make(rows([(0.40, 36)])).darkRows.allSatisfy { $0 } && ArcGlassRead.make(rows([(0.6, 36)])).darkRows.allSatisfy { !$0 }, "a dark gray gets light ink, a light gray dark ink")
            // Dark rises over a white page: the ground's map never changes, and each row changes sides once, one after the other.
            var step = ArcGlassRead.make(rows([(0.95, 36)])), most = 0, changes = 0
            for dark in 0...36 {
                let next = ArcGlassRead.make(ArcGlassRead.blurred(rows([(0.95, 36 - dark), (0.07, dark)]), sigma: 1.6), previous: step)
                let changed = zip(next.darkRows, step.darkRows).filter { $0 != $1 }.count
                most = max(most, changed); changes += changed
                if next.map != step.map { most = 99 }
                step = next
            }
            check(most <= 3 && changes == 36, "a boundary changes the rows it passes, not half the sidebar (\(most) of 36 at most at once)")
            // Back and forth around the tipping point: the ink stays where it is.
            var read = ArcGlassRead.make(rows([(0.30, 36)])), flips = 0
            for i in 0..<40 {
                let next = ArcGlassRead.make(rows([(0.575 + (i % 2 == 0 ? 0.012 : -0.012), 36)]), previous: read)
                if next.isDark != read.isDark { flips += 1 }
                read = next
            }
            check(flips <= 1, "a page on the edge between light and dark does not flicker (\(flips) changes)")
        }

        /// Black, white, navy, gray, red: every boundary crosses the sidebar, in small scroll steps.
        func sections() async {
            let html = "<style>body{margin:0}div{height:60vh}</style>" + ["#000", "#fff", "#1f3a93", "#808080", "#f6f8fa", "#c0392b", "#101014", "#fff"]
                .map { "<div style='background:\($0)'></div>" }.joined()
            let tab = await open(html)
            await fresh()
            expect("black over white", legible: 3)   // a row right on the boundary is mid gray
            check(c.palette.glass?.map == .live && c.sidebar.pill.effectiveAppearance.arcIsDark && !c.sidebar.bottomBar.effectiveAppearance.arcIsDark,
                  "black and white at once: light ink on black, dark ink on white")
            let shots = c.pageInk.sampleCount
            var worst = Verdict(), low: (CGFloat, String) = (99, ""), count = 0
            js("(() => { const s = performance.now(); (function f() { const t = performance.now() - s; scrollTo(0, t * 1.2); if (t < 3000) requestAnimationFrame(f); })(); })()", in: tab)
            let end = CACurrentMediaTime() + 3.2
            while CACurrentMediaTime() < end {
                if let frame = frame(count % 12 == 0 ? "scroll \(String(format: "%02d", count / 12))" : nil) {
                    let v = judge(frame)
                    worst.off = max(worst.off, v.off); worst.step = max(worst.step, v.step); worst.bend = max(worst.bend, v.bend)
                    count += 1
                }
                await sleep(0.004)
            }
            check(count > 20 && worst.off < 0.07, "scrolling: the sidebar matches the page in each of \(count) frames (\(worst.text))")
            check(worst.step < 0.02 && worst.bend < 0.012, "scrolling: no line, no band in any frame (\(worst.text))")
            // Captures hold up the main thread, so the ink is checked with the page at rest at each
            // step, and its delay without any capture.
            js("scrollTo(0, 0)", in: tab)
            await sleep(0.1)
            for step in 1...40 {
                js("scrollTo(0, \(step * 23))", in: tab)
                await sleep(0.06)
                if let frame = frame() { let l = legibility(frame); if l.ratio < low.0 { low = (l.ratio, l.label) } }
            }
            check(low.0 >= 2.6, "labels stay readable wherever a boundary is (\(String(format: "%.1f", low.0)):1 at “\(low.1)”)")
            var delay = 0.0
            for i in 0..<10 {
                let dark = i % 2 == 1, start = CACurrentMediaTime()
                js("scrollTo(0, innerHeight * 0.6 * \(dark ? 6 : 4) + 1)", in: tab)
                _ = await until(1) { (c.pageInk.rows.first?.level ?? 0.5) < 0.2 ? dark : !dark }
                delay = max(delay, CACurrentMediaTime() - start)
                await sleep(0.03)
            }
            check(delay < 0.05, "the ink follows a scroll at once (\(Int(delay * 1000)) ms at most, script and two processes included)")
            check(c.pageInk.sampleCount <= shots + 1, "plain colors are read without snapshots (\(c.pageInk.sampleCount - shots), \(c.pageInk.checkCount) checks)")
            m.close(tab)
        }

        /// Text, rules, borders and icons touching the page's left edge: nothing of it may show as a line.
        func busyEdge() async {
            let lines = (0..<60).map { "<p>Row \($0) of the list, right at the edge</p><hr>" }.joined()
            let tab = await open("<style>body{margin:0;background:#fff;border-left:2px solid #111;font:700 26px/1.1 system-ui}p{margin:0}hr{border:0;height:3px;background:#000;margin:6px 0}</style>" + lines)
            expect("busy light edge")
            js("document.body.style.cssText = 'background:#0b132b;color:#fff;border-color:#e67e22'", in: tab)
            _ = await until(2) { c.palette.isDark }
            await sleep(0.15)
            expect("busy dark edge")
            m.close(tab)
        }

        /// A picture at the edge (the Kite website's hero): hills of different blues over black.
        func photo() async {
            let html = """
            <style>body{margin:0;background:#000}svg{display:block;width:100vw;height:130vh}main{height:200vh}</style>
            <svg viewBox="0 0 100 100" preserveAspectRatio="none"><rect width="100" height="100" fill="#22376e"/>
            <path d="M0 34L9 40L22 30L60 60L100 40V100H0Z" fill="#8f93d8"/><path d="M0 58L14 50L50 70L100 55V100H0Z" fill="#16306b"/>
            <path d="M0 74L20 66L100 80V100H0Z" fill="#2f7a80"/><path d="M0 88L30 82L100 92V100H0Z" fill="#05070d"/></svg><main></main>
            """
            let tab = await open(html)
            expect("picture")
            check(c.palette.glass?.map == .live, "a picture: the same map as any page")
            var worst = Verdict(), low: CGFloat = 99, inks = Set<Bool>()
            for step in 1...30 {
                js("scrollTo(0, \(step * 14))", in: tab)
                await sleep(0.02)
                guard let frame = frame(step % 10 == 0 ? "picture scrolled \(step)" : nil) else { continue }
                let v = judge(frame)
                worst.off = max(worst.off, v.off); worst.step = max(worst.step, v.step); worst.bend = max(worst.bend, v.bend)
                low = min(low, legibility(frame).ratio)
                inks.insert(c.palette.isDark)
            }
            check(worst.off < 0.07 && worst.step < 0.016 && worst.bend < 0.010, "a picture scrolls through without a line or a delay (\(worst.text))")
            check(low >= 3, "…and its labels stay readable (\(String(format: "%.1f", low)):1)")
            m.close(tab)
        }

        /// A picture that takes no clicks over a light page (anthropic.com's footer, 2026-12-21): the styles say
        /// cream where the screen is black.
        func unseenPicture() async {
            let html = """
            <style>body{margin:0;background:#f5f4ee;height:4000px}
            i{position:absolute;left:0;right:0;top:1100px;height:1500px;pointer-events:none;background:linear-gradient(#0b3d3a,#111 30%)}</style><i></i>
            """
            let tab = await open(html)
            check(!c.palette.isDark, "unseen picture: the light page above it has dark ink")
            var low: (CGFloat, String) = (99, ""), jump: CGFloat = 0, last: [ArcRGB] = [], since = 0
            for step in 1...55 {
                js("scrollTo(0, \(step * 24))", in: tab)
                await sleep(0.06)
                guard let frame = frame(step % 11 == 0 ? "unseen \(step)" : nil) else { continue }
                let l = legibility(frame)
                // It takes a check or two, once per document, to find it.
                if 1100 - step * 24 < Int(c.card.frame.height) { since += 1 }
                if since > 8, l.ratio < low.0 { low = (l.ratio, l.label) }
                // Far from the boundary nothing may change: that was the whole sidebar switching at once.
                let seen = ground(frame), edge = Int(c.card.frame.minY) + 1100 - step * 24
                if last.count == seen.count {
                    for y in stride(from: 10, to: seen.count - 10, by: 10) where abs(y - edge) > 260 { jump = max(jump, abs(seen[y].level - last[y].level)) }
                }
                last = seen
            }
            check(low.0 >= 2.6, "unseen picture: the ink is right where the styles are wrong (\(String(format: "%.1f", low.0)):1 at “\(low.1)”)")
            check(jump < 0.06, "unseen picture: away from the boundary the ground stays as it is (\(String(format: "%.2f", jump)))")
            check(c.palette.isDark, "unseen picture: black all the way ends with light ink")
            m.close(tab)
        }

        /// A navigation in the tab: the old page, then the new one, and nothing else in between.
        func loads() async {
            let tab = await open("<style>html{background:#0f172a}</style>")
            expect("before the load")
            var flat = 0, worst = Verdict(), low: CGFloat = 99, count = 0, matched = 0, lateFrom: CFTimeInterval?, late = 0.0
            let before = c.pageInk.read
            tab.load(data("<style>html{background:#fdf6e3}</style><h1>Next</h1>"))
            let end = CACurrentMediaTime() + 1
            while CACurrentMediaTime() < end {
                if c.palette.glass == nil || !c.sheet.mirrors { flat += 1 }
                if let frame = frame() {
                    // The window server may still show a hidden window's last frame: then all of it
                    // is the old page, its glass and its ink.
                    let new = judge(frame), v = new.off < 0.07 ? new : judge(frame, with: before)
                    count += 1
                    if v.off < 0.07 { matched += 1 }
                    worst.off = max(worst.off, v.off); worst.step = max(worst.step, v.step)
                    // The new page is on screen: how long until its ink is.
                    if new.off < 0.07 {
                        let ratio = legibility(frame).ratio, now = CACurrentMediaTime()
                        if ratio < 4 { lateFrom = lateFrom ?? now } else {
                            low = min(low, ratio)
                            if let from = lateFrom { late = max(late, now - from); lateFrom = nil }
                        }
                    }
                }
                await sleep(0.004)
            }
            check(flat == 0, "a load never drops the sidebar to plain white or black")
            check(matched == count && low >= 4 && late < 0.15 && lateFrom == nil,
                  "…each of \(count) frames shows the page beside it, its ink \(Int(late * 1000)) ms later at most (\(worst.text), \(String(format: "%.1f", low)):1)")
            check(!c.palette.isDark, "…and the light page ends up with dark ink")
            await fresh()
            expect("after the load")
            m.close(tab)
        }

        /// Between tabs: the ink is the tab's own in the same turn of the run loop.
        func switches() async {
            let night = await open("<style>html{background:#0a0a0a}</style>")
            let day = await open("<style>html{background:#ffffff}</style>")
            var right = 0, matched = 0, worst: CGFloat = 0
            for i in 0..<8 {
                let target = i % 2 == 0 ? night : day
                m.select(target)
                if c.palette.isDark == (i % 2 == 0), c.sidebar.effectiveAppearance.arcIsDark == (i % 2 == 0), c.sheet.mirrors { right += 1 }
                CATransaction.flush()
                await sleep(0.05)
                if let frame = frame() { let v = judge(frame); worst = max(worst, v.off); if v.off < 0.07 { matched += 1 } }
            }
            check(right == 8, "a tab switch brings its ink at once (\(right) of 8)")
            check(matched == 8, "…and the sidebar shows that page (\(matched) of 8, off \(String(format: "%.1f", worst * 255)))")
            // Away and back twice while the page is busy: its first reading is still under way when it is told to
            // stop, and the last switch back must still turn it on again.
            m.select(night)
            await sleep(0.5)
            js("setTimeout(() => { const end = performance.now() + 1500; while (performance.now() < end) {} }, 0)", in: night)
            await sleep(0.1)
            m.select(day)
            m.select(night)
            m.select(day)
            m.select(night)
            await sleep(2.5)
            js("document.documentElement.style.background = '#fff'", in: night)
            check(await until(1.5) { !c.palette.isDark }, "away and back while the page was busy: the ink still follows it")
            // A white page that calls itself dark.
            let liar = await open("<meta name=theme-color content='#000'><style>html{background:#fff}</style>")
            check(!c.palette.isDark, "the page decides, not its theme-color")
            for tab in [night, day, liar] { m.close(tab) }
        }

        /// A tab that never loaded comes to the front and its site takes its time: the window's blank is on screen until
        /// the page draws, dark in dark mode, and the ink must be the blank's (2026-12-24: black on black).
        func asleep() async {
            // Takes the connection and never answers.
            let server = socket(AF_INET, SOCK_STREAM, 0)
            defer { Darwin.close(server) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let listening = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, length) == 0 && listen(server, 8) == 0 && getsockname(server, $0, &length) == 0 }
            }
            let url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/")!
            let window = c.controller.window
            defer { window?.appearance = nil }
            for dark in [true, false] {
                window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let look = dark ? "dark" : "light"
                // From a page of the other brightness, whose ink must not stay either.
                let other = await open("<style>html{background:\(dark ? "#fff" : "#000")}</style>")
                let tab = m.newTab(url: url, select: false)
                check(listening && !tab.isLive, "\(look): a tab that never loaded")
                m.select(tab)
                var wrong = 0, count = 0, low: (CGFloat, String) = (99, "")
                let end = CACurrentMediaTime() + 1.5
                while CACurrentMediaTime() < end {
                    count += 1
                    if c.palette.isDark != dark { wrong += 1 }
                    await sleep(0.03)
                }
                if let frame = frame("asleep-\(look)") { let l = legibility(frame); low = (l.ratio, l.label) }
                check(tab.isLoading && wrong == 0, "\(look): while it loads the ink is the blank page's (\(wrong) of \(count) wrong)")
                check(low.0 >= 4.5 && low.0 < 99, "\(look): …and every label is readable (\(String(format: "%.1f", low.0)):1 at “\(low.1)”)")
                tab.load(data("<style>html{background:\(dark ? "#fff" : "#000")}</style><p>there"))
                check(await until(3) { c.palette.isDark != dark }, "\(look): the page that arrives brings its own ink")
                m.close(tab)
                m.close(other)
            }
        }

        /// Colors only some syntax or some element says.
        func styles() async {
            let shots = c.pageInk.sampleCount
            let modern = await open("""
            <style>html,body{margin:0;background-color:color-mix(in srgb, #1b1b1b, transparent 0%)}section{height:100vh}
            .a{background:color(srgb 0.12 0.12 0.12 / 0.5)}.b{background:oklch(0.28 0.11 255)}.c{background:color-mix(in srgb, #f5f5f5, transparent 0%)}</style>
            <section class=a></section><section class=b></section><section class=c></section>
            """)
            check(c.palette.isDark, "color-mix and translucent color(srgb): dark")
            js("scrollTo(0, innerHeight)", in: modern)
            check(await until(2) { (c.pageInk.rows.first.map { $0.b > $0.r + 0.08 } ?? false) && c.palette.isDark }, "oklch blue")
            js("scrollTo(0, innerHeight * 2)", in: modern)
            check(await until(2) { !c.palette.isDark }, "light color-mix")
            check(c.pageInk.sampleCount <= shots + 1, "modern color syntax needs no snapshot")
            // Black drawn by a pseudo-element over a white body: only the pixels know.
            let hidden = await open("<style>body{margin:0;background:#fff}body::before{content:'';position:fixed;inset:0;background:#050505}</style>")
            check(await until(3) { c.palette.isDark }, "a background the styles do not show is found in the pixels")
            await sleep(0.1)
            expect("pseudo-element")
            let inner = await open("""
            <style>body{margin:0}main{overflow:auto;height:100vh}section{height:100vh;background:linear-gradient(to right,#080818,#eee)}
            section+section{background:linear-gradient(to right,#fafafa,#333)}</style><main><section></section><section></section></main>
            """)
            check(await until(2) { c.palette.isDark }, "a gradient is read from the pixels")
            js("document.querySelector('main').scrollTop = innerHeight", in: inner)
            check(await until(2) { !c.palette.isDark }, "…and followed in a scroller inside the page")
            let hero = await open("""
            <style>html,body{margin:0;background:#f6f8fa}header{height:10vh;background:#fff}.hero{height:34vh;background:linear-gradient(180deg,#dfa87c,#5d341f 45%,#9b3c0b)}main{height:120vh}</style>
            <header></header><div class=hero></div><main></main>
            """)
            check(!c.palette.isDark, "a light page with a dark banner stays light")
            await fresh()
            expect("light page with a banner", legible: 2.2)
            for tab in [modern, hidden, inner, hero] { m.close(tab) }
        }

        /// "Force dark mode": light ink whatever is sampled, and the live edge like everywhere.
        func darkWebsites() async {
            let tab = await open("<style>html{background:#fff}</style>")
            WebsiteDarkMode.setEnabled(true)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            tab.webView?.loadHTMLString("<style>body{margin:0;background:white}</style><nav>Dashboard</nav>", baseURL: URL(string: "https://sidebar.invalid/"))
            check(await until(5) { !tab.isLoading && tab.url?.host == "sidebar.invalid" && c.palette.isDark }, "a darkened website: light ink")
            if let page = tab.webView {
                c.pageInk.edgeRead(Array(repeating: ArcRGB(gray: 1), count: ArcGlassRead.rowCount), in: page)
                check(c.palette.isDark && c.palette.glass?.map == .dark, "a late white reading cannot turn it")
            }
            await sleep(0.4)
            expect("dark mode for websites")
            WebsiteDarkMode.setEnabled(false)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            m.close(tab)
        }

        /// The page recolors its edge with no scroll: the ink must follow.
        func changesAlone() async {
            let tab = await open("<style>body{margin:0;background:#fff}div{position:fixed;inset:0;background:#fff;transition:background-color .3s}</style><div></div>")
            await sleep(1.5)   // the reads after the load are done
            check(!c.palette.isDark, "a white element at the edge: dark ink")
            js("document.querySelector('div').style.background = '#111'", in: tab)
            check(await until(1.5) { c.palette.isDark }, "it fades to black on its own: light ink")
            await sleep(1.5)
            js("""
                document.querySelector('div').style.transition = 'none';
                document.body.dispatchEvent(new PointerEvent('pointerup', { bubbles: true }));
                setTimeout(() => { document.querySelector('div').style.background = '#fff'; }, 700);
                """, in: tab)
            check(await until(2) { !c.palette.isDark }, "it turns white 0.7 s after a click: dark ink")
            await sleep(1.5)
            js("""
                document.body.dispatchEvent(new KeyboardEvent('keydown', { key: 'd', bubbles: true }));
                setTimeout(() => { document.querySelector('div').style.background = '#111'; }, 400);
                """, in: tab)
            check(await until(2) { c.palette.isDark }, "it turns black 0.4 s after a key: light ink")
            m.close(tab)
        }

        /// The hidden sidebar slid in over the page.
        func revealed() async {
            let tab = await open("<style>body{margin:0;background:#fff}div{height:100vh;background:repeating-linear-gradient(#000 0 40px,#fff 40px 80px)}</style><div></div>")
            c.setSidebarHidden(true, animated: false)
            c.root.layoutSubtreeIfNeeded()
            c.showOverlay()
            await sleep(0.4)
            check(!c.sheet.mirrors && c.sidebar.superview is ArcSidebarOverlay, "revealed, it lies over the page itself")
            check(c.palette.glass != nil && c.sidebar.subviews.allSatisfy { $0.appearance == nil || $0 is ArcWindowControls }, "…with one ink")
            _ = frame("revealed")
            c.setSidebarHidden(false, animated: false)
            c.root.layoutSubtreeIfNeeded()
            let layers = c.root.subviews, glass = layers.firstIndex { $0 is ArcSidebarGround }
            check(c.sheet.mirrors && glass.map { layers.firstIndex(of: c.sidebar) == $0 + 1 } == true, "docked again, it lies on the glass")
            m.close(tab)
        }

        func realPage(_ address: URL) async {
            let tab = m.newTab(url: address, select: true)
            _ = await until(15) { !tab.isLoading && tab.hasBeenPresented }
            await sleep(1.5)
            let steps = Int(LaunchArguments.string("KiteArcGlassSteps") ?? "") ?? 24
            var slowestInk: CFTimeInterval = 0
            for step in 0...steps {
                js("scrollTo({top: \(step * 60), behavior: 'instant'})", in: tab)
                let jumped = CACurrentMediaTime()
                await sleep(0.03)
                let name = "page \(String(format: "%02d", step))"
                expect(name, readable: false)
                // The ground moves with the page; after a jump the ink may take a moment.
                var read: (ratio: CGFloat, label: String) = (0, ""), late: CFTimeInterval = 0
                repeat {
                    late = CACurrentMediaTime() - jumped
                    if let frame = frame() { let seen = legibility(frame); read = (seen.ratio, seen.label) }
                    if read.ratio < 3 { await sleep(0.02) }
                } while read.ratio < 3 && late < 1
                slowestInk = max(slowestInk, late)
                check(read.ratio >= 3 && late < 0.35, "\(name): readable after \(Int(late * 1000)) ms (\(String(format: "%.1f", read.ratio)):1 at “\(read.label)”)")
            }
            log.append("  note ink on screen \(Int(slowestInk * 1000)) ms after a jump at the latest")
            // A steady scroll without captures (they hold up the main thread): how far the ink trails.
            js("scrollTo({top: 0, behavior: 'instant'})", in: tab)
            await sleep(0.8)
            c.pageInk.slowest = 0
            let samples = c.pageInk.sampleCount, start = CACurrentMediaTime()
            js("(() => { const s = performance.now(); (function f() { const t = performance.now() - s; scrollTo({top: t, behavior: 'instant'}); if (t < 2000) requestAnimationFrame(f); })(); })()", in: tab)
            await sleep(2.3)
            // One look at the screen in each of many scrolls (a capture holds up the main thread after it).
            for speed in [400, 1000, 2000] {
                var missed = 0, of = 0, distance: CGFloat = 0, saved = 0
                for look in 0..<10 {
                    let from = look % 2 == 0 ? 500 : 1300, sign = look % 2 == 0 ? 1 : -1
                    js("scrollTo({top: \(from), behavior: 'instant'})", in: tab)
                    await sleep(0.35)
                    js("(() => { const s = performance.now(); (function f() { const t = performance.now() - s; scrollTo({top: \(from) + \(sign) * t * \(Double(speed) / 1000), behavior: 'instant'}); if (t < 900 && t * \(Double(speed) / 1000) < 900) requestAnimationFrame(f); })(); })()", in: tab)
                    await sleep(Double(150 + look * 45) * min(1, 1000 / Double(speed)) / 1000 + 0.05)
                    guard let frame = frame() else { continue }
                    let seen = unread(frame)
                    missed += seen.count; of += seen.of; distance = max(distance, seen.distance)
                    if let shots, seen.count > 0, saved < 2 { saved += 1; frame.save("scroll \(speed) look \(look)", in: shots) }
                }
                check(CGFloat(missed) <= (speed > 1000 ? 0.1 : 0.06) * CGFloat(of), "scrolling \(speed) pt/s: titles read on screen (\(missed) of \(of) under 2.5:1, at most \(Int(distance)) pt from the boundary)")
            }
            log.append(String(format: "  note a 2 s scroll: %d snapshots in %.1f s, the slowest %.0f ms, %d checks", c.pageInk.sampleCount - samples, CACurrentMediaTime() - start, c.pageInk.slowest * 1000, c.pageInk.checkCount))
        }
    }
}
#endif
