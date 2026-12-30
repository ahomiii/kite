import AppKit

/// Leo icons as CGPaths (parsed once from SVG path data, cached per size).
/// Drawn by `CAShapeLayer`s so they stay sharp at any scale and recolor for
/// free on appearance changes; `image(...)` gives template NSImages for menus.
@MainActor
enum BraveIcons {
    enum Name: Hashable {
        case back, forward, reload, close, home, bookmark, bookmarkAdded, plus, caratDown, caratRight, menu, tune
        case infoFilled, warning, lock, volumeOn, volumeOff, download
        case search, folder, privateWindow, apps, history, globe
        case shieldDone, shieldDisable, cookie, lockOpen, folderOpen, star, settings, trash, arrowLeft, caratUp
        case launch, warningOutline, key, newTab, window, privateWindowMenu, bookmarks, print, zoomIn, copy
        case cut, paste, share, tools, help, infoOutline, code, swap, fullscreen, minus
        case pause, play, retry, database, leoGlobe, listSettings, group
        case addTab, tabCloseMenu, pin, unpin, openInTab, file, handRaised, check, more
        case link, edit, filterSettings, bookmarkAdd
        /// Brave's sidebar button (window with a filled panel; Kite's panel docks left).
        case sidebar
        /// Chromium's tab close glyph: an 8 pt X with a 1.33 pt stroke (measured).
        case tabClose
        /// Kite's mark (docs/logo/kite-mark.svg): internal pages' icon in every preset.
        case kiteMark

        fileprivate var data: (String, Bool) {
            switch self {
            case .back: BraveIconData.back
            case .forward: BraveIconData.forward
            case .reload: BraveIconData.reload
            case .close: BraveIconData.close
            case .home: BraveIconData.home
            case .bookmark: BraveIconData.bookmark
            case .bookmarkAdded: BraveIconData.bookmarkAdded
            case .plus: BraveIconData.plus
            case .caratDown: BraveIconData.caratDown
            case .caratRight: BraveIconData.caratRight
            case .menu: BraveIconData.menu
            case .tune: BraveIconData.tune
            case .infoFilled: BraveIconData.infoFilled
            case .warning: BraveIconData.warning
            case .lock: BraveIconData.lock
            case .volumeOn: BraveIconData.volumeOn
            case .volumeOff: BraveIconData.volumeOff
            case .download: BraveIconData.download
            case .search: BraveIconData.search
            case .folder: BraveIconData.folder
            case .privateWindow: BraveIconData.privateWindow
            case .apps: BraveIconData.apps
            case .history: BraveIconData.history
            case .shieldDone: BraveIconData.shieldDone
            case .shieldDisable: BraveIconData.shieldDisable
            case .cookie: BraveIconData.cookie
            case .lockOpen: BraveIconData.lockOpen
            case .folderOpen: BraveIconData.folderOpen
            case .star: BraveIconData.star
            case .settings: BraveIconData.settings
            case .trash: BraveIconData.trash
            case .arrowLeft: BraveIconData.arrowLeft
            case .caratUp: BraveIconData.caratUp
            case .launch: BraveIconData.launch
            case .warningOutline: BraveIconData.warningOutline
            case .key: BraveIconData.key
            case .newTab: BraveIconData.newTab
            case .window: BraveIconData.window
            case .privateWindowMenu: BraveIconData.privateWindowMenu
            case .bookmarks: BraveIconData.bookmarks
            case .print: BraveIconData.print
            case .zoomIn: BraveIconData.zoomIn
            case .copy: BraveIconData.copy
            case .cut: BraveIconData.cut
            case .paste: BraveIconData.paste
            case .share: BraveIconData.share
            case .tools: BraveIconData.tools
            case .help: BraveIconData.help
            case .infoOutline: BraveIconData.infoOutline
            case .code: BraveIconData.code
            case .swap: BraveIconData.swap
            case .fullscreen: BraveIconData.fullscreen
            case .minus: BraveIconData.minus
            case .pause: BraveIconData.pause
            case .play: BraveIconData.play
            case .retry: BraveIconData.retry
            case .database: BraveIconData.database
            case .leoGlobe: BraveIconData.leoGlobe
            case .listSettings: BraveIconData.listSettings
            case .group: BraveIconData.group
            case .addTab: BraveIconData.addTab
            case .tabCloseMenu: BraveIconData.tabCloseMenu
            case .pin: BraveIconData.pin
            case .unpin: BraveIconData.unpin
            case .openInTab: BraveIconData.openInTab
            case .file: BraveIconData.file
            case .handRaised: BraveIconData.handRaised
            case .check: BraveIconData.check
            case .more: BraveIconData.more
            case .link: BraveIconData.link
            case .edit: BraveIconData.edit
            case .filterSettings: BraveIconData.filterSettings
            case .bookmarkAdd: BraveIconData.bookmarkAdd
            case .sidebar: ("M20 3.3a2 2 0 0 1 2 2v13.4a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5.3a2 2 0 0 1 2-2zM8.3 4.9V19.1H20a.4.4 0 0 0 .4-.4V5.3a.4.4 0 0 0-.4-.4z", true)
            case .tabClose, .kiteMark: ("", false)
            // Chromium's default favicon (Material "public" globe).
            case .globe: ("M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm-1 17.93c-3.95-.49-7-3.85-7-7.93 0-.62.08-1.21.21-1.79L9 15v1c0 1.1.9 2 2 2v1.93zm6.9-2.54c-.26-.81-1-1.39-1.9-1.39h-1v-3c0-.55-.45-1-1-1H8v-2h2c.55 0 1-.45 1-1V7h2c1.1 0 2-.9 2-2v-.41c2.93 1.19 5 4.06 5 7.41 0 2.08-.8 3.97-2.1 5.39z", false)
            }
        }
    }

    private struct Key: Hashable { let name: Name; let size: CGFloat }
    private static var unit: [Name: CGPath] = [:]
    private static var cache: [Key: CGPath] = [:]
    private static var images: [Key: NSImage] = [:]

    /// Path in a `size`×`size` box with a y-down (flipped) origin.
    static func path(_ name: Name, size: CGFloat) -> CGPath {
        let key = Key(name: name, size: size)
        if let path = cache[key] { return path }
        let base: CGPath
        if let cached = unit[name] { base = cached } else if name == .tabClose {
            // 24-unit box: diagonals from 7.1 to 16.9 with a 2-unit round-capped stroke.
            let cross = CGMutablePath()
            cross.move(to: CGPoint(x: 7.1, y: 7.1)); cross.addLine(to: CGPoint(x: 16.9, y: 16.9))
            cross.move(to: CGPoint(x: 16.9, y: 7.1)); cross.addLine(to: CGPoint(x: 7.1, y: 16.9))
            base = cross.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
            unit[name] = base
        } else if name == .kiteMark {
            base = KiteMark.unitPath
            unit[name] = base
        } else {
            base = SVGPath.parse(name.data.0)
            unit[name] = base
        }
        var transform = CGAffineTransform(scaleX: size / 24, y: size / 24)
        let path = base.copy(using: &transform) ?? base
        cache[key] = path
        return path
    }

    static func evenOdd(_ name: Name) -> Bool { name.data.1 }

    /// Template image for menus and other AppKit controls.
    static func image(_ name: Name, size: CGFloat = 16) -> NSImage {
        let key = Key(name: name, size: size)
        if let image = images[key] { return image }
        let path = Self.path(name, size: size)
        let rule: CGPathFillRule = evenOdd(name) ? .evenOdd : .winding
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(path)
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath(using: rule)
            return true
        }
        image.isTemplate = true
        images[key] = image
        return image
    }
}

/// A shape layer showing one Leo icon.
final class IconLayer: CAShapeLayer {
    private(set) var icon: BraveIcons.Name?
    private var iconSize: CGFloat = 0

    @MainActor
    func set(_ icon: BraveIcons.Name, size: CGFloat) {
        guard icon != self.icon || size != iconSize else { return }
        self.icon = icon
        iconSize = size
        path = BraveIcons.path(icon, size: size)
        fillRule = BraveIcons.evenOdd(icon) ? .evenOdd : .nonZero
    }

    override func action(forKey event: String) -> CAAction? {
        // Icons swap instantly; only explicit transactions animate frames.
        if event == "path" || event == "fillColor" || event == "contents" { return NSNull() }
        return super.action(forKey: event)
    }
}

/// Minimal SVG path-data parser (M L H V C S Q T A Z, absolute and relative).
enum SVGPath {
    static func parse(_ d: String) -> CGPath {
        let path = CGMutablePath()
        var scanner = Tokens(Array(d.utf8))
        var current = CGPoint.zero, start = CGPoint.zero
        var lastControl: CGPoint?
        var lastQuad: CGPoint?
        var command: UInt8 = 0
        while let next = scanner.nextCommand(current: command) {
            command = next
            let relative = command >= 97
            let base = relative ? current : .zero
            func point() -> CGPoint {
                let x = scanner.number(), y = scanner.number()
                return CGPoint(x: base.x + x, y: base.y + y)
            }
            switch command | 0x20 {   // lowercase
            case UInt8(ascii: "m"):
                current = point(); start = current
                path.move(to: current)
                // Subsequent pairs are implicit line-tos.
                command = relative ? UInt8(ascii: "l") : UInt8(ascii: "L")
                lastControl = nil; lastQuad = nil
            case UInt8(ascii: "l"):
                current = point(); path.addLine(to: current); lastControl = nil; lastQuad = nil
            case UInt8(ascii: "h"):
                let x = scanner.number()
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current); lastControl = nil; lastQuad = nil
            case UInt8(ascii: "v"):
                let y = scanner.number()
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current); lastControl = nil; lastQuad = nil
            case UInt8(ascii: "c"):
                let c1 = point(), c2 = point(), end = point()
                path.addCurve(to: end, control1: c1, control2: c2)
                lastControl = c2; current = end; lastQuad = nil
            case UInt8(ascii: "s"):
                let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let c2 = point(), end = point()
                path.addCurve(to: end, control1: c1, control2: c2)
                lastControl = c2; current = end; lastQuad = nil
            case UInt8(ascii: "q"):
                let c = point(), end = point()
                path.addQuadCurve(to: end, control: c)
                lastQuad = c; current = end; lastControl = nil
            case UInt8(ascii: "t"):
                let c = lastQuad.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                let end = point()
                path.addQuadCurve(to: end, control: c)
                lastQuad = c; current = end; lastControl = nil
            case UInt8(ascii: "a"):
                let rx = scanner.number(), ry = scanner.number(), rotation = scanner.number()
                let large = scanner.flag(), sweep = scanner.flag()
                let end = point()
                addArc(path, from: current, to: end, rx: rx, ry: ry, angle: rotation, large: large, sweep: sweep)
                current = end; lastControl = nil; lastQuad = nil
            case UInt8(ascii: "z"):
                path.closeSubpath(); current = start; lastControl = nil; lastQuad = nil
            default:
                return path
            }
        }
        return path
    }

    /// SVG endpoint arc → cubic Béziers.
    private static func addArc(_ path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, rx: CGFloat, ry: CGFloat,
                               angle: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(rx), ry = abs(ry)
        if rx == 0 || ry == 0 || p0 == p1 { path.addLine(to: p1); return }
        let phi = angle * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosPhi * dx + sinPhi * dy, y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 { rx *= sqrt(lambda); ry *= sqrt(lambda) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var coef = sqrt(max(0, num / den))
        if large == sweep { coef = -coef }
        let cx1 = coef * rx * y1 / ry, cy1 = -coef * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (p0.x + p1.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (p0.y + p1.y) / 2
        func angleOf(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dot = ux * vx + uy * vy
            let len = sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy)
            var a = acos(max(-1, min(1, dot / len)))
            if ux * vy - uy * vx < 0 { a = -a }
            return a
        }
        let theta1 = angleOf(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var delta = angleOf((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep && delta > 0 { delta -= 2 * .pi } else if sweep && delta < 0 { delta += 2 * .pi }
        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / CGFloat(segments)
        let t = 4.0 / 3.0 * tan(step / 4)
        var theta = theta1
        func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: cosPhi * rx * x - sinPhi * ry * y + cx, y: sinPhi * rx * x + cosPhi * ry * y + cy)
        }
        for _ in 0..<segments {
            let c0 = cos(theta), s0 = sin(theta)
            let c1 = cos(theta + step), s1 = sin(theta + step)
            path.addCurve(to: map(c1, s1), control1: map(c0 - t * s0, s0 + t * c0), control2: map(c1 + t * s1, s1 - t * c1))
            theta += step
        }
    }

    private struct Tokens {
        let bytes: [UInt8]
        var i = 0
        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func skipSeparators() {
            while i < bytes.count, bytes[i] == 32 || bytes[i] == 44 || bytes[i] == 10 || bytes[i] == 9 || bytes[i] == 13 { i += 1 }
        }

        /// Next command letter, or the current one repeated when a number follows.
        mutating func nextCommand(current: UInt8) -> UInt8? {
            skipSeparators()
            guard i < bytes.count else { return nil }
            let b = bytes[i]
            if (b >= 65 && b <= 90) || (b >= 97 && b <= 122) { i += 1; return b }
            return current == 0 ? nil : current
        }

        mutating func flag() -> Bool {
            skipSeparators()
            guard i < bytes.count else { return false }
            let value = bytes[i] == UInt8(ascii: "1")
            i += 1
            return value
        }

        mutating func number() -> CGFloat {
            skipSeparators()
            let begin = i
            if i < bytes.count, bytes[i] == 45 || bytes[i] == 43 { i += 1 }
            var seenDot = false, seenExp = false
            while i < bytes.count {
                let b = bytes[i]
                if b >= 48 && b <= 57 { i += 1 }
                else if b == 46 && !seenDot && !seenExp { seenDot = true; i += 1 }
                else if (b == 101 || b == 69) && !seenExp {
                    seenExp = true; i += 1
                    if i < bytes.count, bytes[i] == 45 || bytes[i] == 43 { i += 1 }
                } else { break }
            }
            guard i > begin, let text = String(bytes: bytes[begin..<i], encoding: .ascii), let value = Double(text) else { return 0 }
            return CGFloat(value)
        }
    }
}
