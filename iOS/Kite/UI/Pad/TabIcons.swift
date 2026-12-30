import UIKit

/// Site icons for the iPad tab bar and sidebar: the tab's favicon, else the data layer's
/// (`DataSources.favicon`, asked once per host), else a letter tile in one of a few muted
/// Kite tones. Everything is cached, so configuring a cell costs no drawing.
@MainActor
enum TabIcons {
    private static let favicons = NSCache<NSString, UIImage>()
    private static var requested: Set<String> = []
    private static var tiles: [String: UIImage] = [:]

    /// Muted tones (indigo, slate, teal, plum, amber, moss) on white letters.
    private static let tones: [UInt32] = [0x5B63D6, 0x5E6B85, 0x2F8F8A, 0x8A5BB5, 0xC07A2C, 0x5E8F4E]

    /// Posted when an icon arrived later (views showing letter tiles refresh).
    static let didUpdate = Notification.Name("KiteTabIconsDidUpdate")

    /// The icon for `tab` now (`didUpdate` is posted if a better one arrives later).
    static func icon(for tab: Tab, size: CGFloat = 16) -> UIImage {
        if let favicon = tab.favicon { return favicon }
        return icon(url: tab.isBlank ? nil : tab.url, title: tab.title, size: size)
    }

    static func icon(url: URL?, title: String, size: CGFloat = 16) -> UIImage {
        guard let url else { return blankIcon(size: size) }
        let host = url.host ?? url.absoluteString
        if let cached = favicons.object(forKey: host as NSString) { return cached }
        if !requested.contains(host) {
            requested.insert(host)
            requested.insert("sync:" + host)
            defer { requested.remove("sync:" + host) }
            DataSources.favicon(url) { image in
                guard let image else { return }
                let arrivedLater = !requested.contains("sync:" + host)
                favicons.setObject(image, forKey: host as NSString)
                if arrivedLater { NotificationCenter.default.post(name: didUpdate, object: nil) }
            }
            if let cached = favicons.object(forKey: host as NSString) { return cached }
        }
        return letterTile(for: host, title: title, size: size)
    }

    static func letter(for host: String, title: String) -> String {
        var name = host.lowercased()
        for prefix in ["www.", "m.", "mobile."] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
        let source = name.isEmpty ? title : name
        return source.first.map { String($0).uppercased() } ?? "•"
    }

    static func letterTile(for host: String, title: String, size: CGFloat) -> UIImage {
        let letter = letter(for: host, title: title)
        let tone = tones[Int(host.utf8.reduce(UInt32(5381)) { ($0 &* 33) &+ UInt32($1) } % UInt32(tones.count))]
        let key = "\(letter)-\(tone)-\(size)"
        if let tile = tiles[key] { return tile }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let image = renderer.image { _ in
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            Design.rgb(tone).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: size * 0.28).fill()
            let font = Design.rounded(size * 0.62, weight: .bold)
            let text = NSAttributedString(string: letter, attributes: [.font: font, .foregroundColor: UIColor.white])
            let textSize = text.size()
            text.draw(at: CGPoint(x: (size - textSize.width) / 2, y: (size - textSize.height) / 2))
        }
        tiles[key] = image
        return image
    }

    /// A blank tab: the Kite mark.
    static func blankIcon(size: CGFloat) -> UIImage {
        let key = "blank-\(size)"
        if let tile = tiles[key] { return tile }
        let image = KiteMark.image(size: size).withRenderingMode(.alwaysTemplate)
        tiles[key] = image
        return image
    }
}

/// The Kite mark (docs/logo/kite-mark.svg) drawn in code: the kite's quad with its two
/// spars cut out, and the tail. Template image (tinted by the view).
@MainActor
enum KiteMark {
    private static var cache: [CGFloat: UIImage] = [:]

    static func image(size: CGFloat) -> UIImage {
        if let image = cache[size] { return image }
        // SVG viewBox: 136.5 165.8 771 771.
        let scale = size / 771
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: (x - 136.5) * scale, y: (y - 165.8) * scale) }
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        let image = renderer.image { context in
            let cg = context.cgContext
            UIColor.black.setFill()
            let quad = UIBezierPath()
            quad.move(to: p(475.1, 189.8))
            quad.addLine(to: p(729.6, 326.2))
            quad.addLine(to: p(615.9, 754.5))
            quad.addLine(to: p(314.4, 429.8))
            quad.close()
            quad.fill()
            // Spars: cut out.
            cg.setBlendMode(.clear)
            cg.setLineWidth(max(20 * scale, 0.75))
            cg.move(to: p(475.1, 189.8)); cg.addLine(to: p(598.9, 686.6))
            cg.move(to: p(314.4, 429.8)); cg.addLine(to: p(729.6, 326.2))
            cg.strokePath()
            cg.setBlendMode(.normal)
            // Tail: a soft curve down to the left.
            let tail = UIBezierPath()
            tail.move(to: p(608.6, 725.4))
            tail.addCurve(to: p(384, 906), controlPoint1: p(600, 860), controlPoint2: p(520, 908))
            UIColor.black.setStroke()
            tail.lineWidth = max(22 * scale, 0.75)
            tail.lineCapStyle = .round
            tail.stroke()
        }
        cache[size] = image
        return image
    }
}
