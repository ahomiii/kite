import UIKit

/// Sizes of the start page grid. The tile is the Mac's Horizontal new tab tile
/// (`TopSiteTile`: 72 × 82, a 56 pt glass square with radius 16 and a 32 pt icon, the title
/// 8 pt below in 12 pt semibold) scaled for touch. Everything follows the page's own size,
/// never the device: 64 pt squares in phone-sized pages (a phone, a landscape phone, the
/// iPhone Duo's outer display, narrow iPad splits and Slide Over), 72 pt in pages at least
/// 640 pt wide and 600 pt tall (iPad, wide splits, Stage Manager, the Duo's inner display).
/// Columns follow Safari's start page: four across on a phone in portrait, as many as fit
/// (up to eight) elsewhere, the grid centered.
struct StartPageMetrics: Equatable {
    var columns: Int
    var columnWidth: CGFloat
    /// The glass square, its corner radius and the icon inside it.
    var box: CGFloat
    var boxRadius: CGFloat
    var icon: CGFloat
    /// Box to title.
    var titleGap: CGFloat
    var rowSpacing: CGFloat
    /// The grid's width and its left edge in the page.
    var contentWidth: CGFloat
    var contentX: CGFloat
    var regular: Bool

    var titlePointSize: CGFloat { regular ? 13 : 12 }
    /// From a column's edge to its square: section titles and reading list rows line up
    /// with the squares, not with the columns.
    var squareInset: CGFloat { ((columnWidth - box) / 2).rounded() }

    static let maxColumns = 8

    static func isRegular(width: CGFloat, height: CGFloat) -> Bool { width >= 640 && height >= 600 }

    /// The page's size and its safe area at the left and right (landscape iPhone, the Duo).
    static func make(width: CGFloat, height: CGFloat, safeLeft: CGFloat = 0, safeRight: CGFloat = 0) -> StartPageMetrics {
        let regular = isRegular(width: width - safeLeft - safeRight, height: height)
        let box: CGFloat = regular ? 72 : 64
        let margin: CGFloat = regular ? 24 : 16
        // The Mac's 72 pt column around a 56 pt square, widened for fingers.
        let minColumn: CGFloat = regular ? 100 : 84
        let maxColumn = minColumn * 1.25
        let available = max(0, width - safeLeft - safeRight - margin * 2)
        let columns = min(maxColumns, max(4, Int(available / minColumn)))
        let columnWidth = floor(min(available / CGFloat(columns), maxColumn))
        let contentWidth = columnWidth * CGFloat(columns)
        return StartPageMetrics(
            columns: columns, columnWidth: columnWidth, box: box,
            boxRadius: (box * 16 / 56).rounded(), icon: (box * 32 / 56 / 2).rounded() * 2,
            titleGap: 8, rowSpacing: regular ? 20 : 16,
            contentWidth: contentWidth,
            contentX: (safeLeft + (width - safeLeft - safeRight - contentWidth) / 2).rounded(),
            regular: regular)
    }
}

/// Where the start page's picture sits: aspect fill, cropped around a focus point. Kite's
/// picture is a tall painting (786 × 1180): a night sky with the moon at the top right,
/// lit peaks at the left a little below the middle, the sea and a river below.
///
/// - Wide windows (landscape, iPad) crop it vertically. The Mac keeps 62 % of the cut above
///   the picture (`Wallpaper.focusY`): the lit peaks, the sea and the river stay, the empty
///   top of the sky goes.
/// - Tall windows (a phone in portrait, narrow splits) crop it sideways. The peaks are at the
///   left, so the crop leans left (a quarter of the cut on the left side); the moon is then
///   either wholly in view or wholly out of it, never cut in half by the edge: the crop moves
///   the shorter way to whichever side keeps it whole. On an iPhone in portrait that drops the
///   moon and keeps the lit peaks and the whole river bend, with calm sky under the tiles.
/// - The user's own photo stays centered, like the Mac.
struct StartPageCrop {
    var focusX: CGFloat = 0.5
    var focusY: CGFloat = 0.5
    /// A feature (x range, as fractions of the width) that must not be cut by a side edge.
    var keepWhole: ClosedRange<CGFloat>?

    static let kite = StartPageCrop(focusX: 0.25, focusY: 0.62, keepWhole: 0.80...0.94)
    static let centered = StartPageCrop()

    /// The picture's frame in a view of `bounds` size (may extend past it on two sides).
    func frame(image: CGSize, in bounds: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return CGRect(origin: .zero, size: bounds) }
        let scale = max(bounds.width / image.width, bounds.height / image.height)
        let width = image.width * scale, height = image.height * scale
        var x = (bounds.width - width) * focusX
        if let keepWhole, width > bounds.width + 0.5 {
            // Visible part of the picture as fractions of its width.
            let visible = bounds.width / width
            let slack = 1 - visible
            var left = -x / width
            let right = left + visible
            if right > keepWhole.lowerBound, right < keepWhole.upperBound {
                let showWhole = min(slack, keepWhole.upperBound - visible)   // right edge past the feature
                let hideWhole = keepWhole.lowerBound - visible                // right edge before it
                // Hiding needs the left edge at hideWhole ≥ 0; else the feature is shown whole.
                left = hideWhole >= 0 && abs(hideWhole - left) < abs(showWhole - left) ? hideWhole : showWhole
                x = -left * width
            }
        }
        let y = (bounds.height - height) * focusY
        return CGRect(x: x.rounded(), y: y.rounded(), width: width.rounded(.up), height: height.rounded(.up))
    }
}
