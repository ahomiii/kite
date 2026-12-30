import AppKit

/// Where the tabs are on screen, for the pointer predictor (docs/predictive-preload.md,
/// "Net B"): one interface, implemented by both layouts' chromes. Everything is read live
/// from the views at the moment it is asked (scrolling, collapsing, dragging, a sidebar
/// shown or hidden change it at any time); nothing is cached.
@MainActor
protocol PointerTabStrip: AnyObject {
    /// Vertical layout (a sidebar: "along" runs down it); otherwise the Horizontal tab strip
    /// on top ("along" runs left to right).
    var pointerStripIsVertical: Bool { get }
    /// A vertical strip on the window's right side (the page on its left). Asked with
    /// `pointerStripFrame`, on every pointer event: constant work.
    var pointerStripIsTrailing: Bool { get }
    /// The visible tab strip / sidebar in window coordinates; nil when there is none on
    /// screen (Vertical sidebar hidden, or only shown as the hover overlay). Asked on every
    /// pointer event: constant work, no allocation.
    var pointerStripFrame: NSRect? { get }
    /// Every tab with a clickable row or tile right now, with the part of it that is
    /// visible (window coordinates). Tabs of collapsed groups and folders, rows scrolled out
    /// of sight, and everything when `pointerStripFrame` is nil, are left out. Asked only
    /// when a decision is made or a click is labelled.
    func pointerTabFrames() -> [PointerTabFrame]
}

extension PointerTabStrip {
    var pointerStripIsTrailing: Bool { false }
}

struct PointerTabFrame {
    let tab: Tab
    let frame: NSRect
}

@MainActor
enum PointerGeometry {
    /// The part of `view` that is on screen, in its own coordinates, never more than its
    /// bounds. `visibleRect` alone is not enough: a view that doesn't clip to its bounds (the
    /// default since macOS 14) reports what its ancestors show, which for Kite's sidebar is
    /// the whole window (measured: a 228 pt sidebar's `visibleRect` was 1280 × 820). With that
    /// as the strip every pointer position was "inside" it and the pre-gate never passed.
    static func visibleBounds(of view: NSView) -> NSRect {
        view.visibleRect.intersection(view.bounds)
    }
}

extension BrowserWindowController {
    /// The current chrome's tab geometry (the chrome is replaced when the layout changes).
    var pointerTabStrip: PointerTabStrip? { chrome as? PointerTabStrip }
}

// MARK: Horizontal

extension BraveChrome: PointerTabStrip {
    var pointerStripIsVertical: Bool { false }

    /// The scrolling tabs' clip (pinned tabs included; not the "+" and tab-search buttons).
    var pointerStripFrame: NSRect? {
        guard let strip, strip.window != nil, !strip.isHiddenOrHasHiddenAncestor else { return nil }
        let clip = strip.tabsClip.intersection(PointerGeometry.visibleBounds(of: strip))
        guard clip.width > 0, clip.height > 0 else { return nil }
        return strip.convert(clip, to: nil)
    }

    func pointerTabFrames() -> [PointerTabFrame] {
        guard let strip, pointerStripFrame != nil else { return [] }
        let clip = strip.tabsClip.intersection(PointerGeometry.visibleBounds(of: strip))
        var frames: [PointerTabFrame] = []
        for tab in strip.order {
            // A collapsed group's tabs are 0 wide; `tabLayer(at:)` hits 2 pt inside each side
            // (neighbours overlap by 2 pt) and ignores tabs up to 4 pt wide.
            guard let frame = strip.frame(of: tab), frame.width > 4 else { continue }
            let hit = frame.insetBy(dx: 2, dy: 0).intersection(clip)
            guard hit.width > 0, hit.height > 0 else { continue }
            frames.append(PointerTabFrame(tab: tab, frame: strip.convert(hit, to: nil)))
        }
        return frames
    }
}

// MARK: Vertical

extension ArcChrome: PointerTabStrip {
    var pointerStripIsVertical: Bool { true }

    /// The sidebar sits right of the window's middle (it can be placed on either side).
    var pointerStripIsTrailing: Bool {
        guard let sidebar, let window = sidebar.window, let content = window.contentView else { return false }
        return sidebar.convert(sidebar.bounds, to: nil).midX > content.bounds.midX
    }

    /// The docked sidebar (nav row and address pill included: "along" is its full height).
    var pointerStripFrame: NSRect? {
        guard !sidebarHidden, let sidebar, sidebar.window != nil, !sidebar.isHiddenOrHasHiddenAncestor else { return nil }
        let visible = PointerGeometry.visibleBounds(of: sidebar)
        guard visible.width > 0, visible.height > 0 else { return nil }
        return sidebar.convert(visible, to: nil)
    }

    func pointerTabFrames() -> [PointerTabFrame] {
        guard pointerStripFrame != nil, let sidebar else { return [] }
        var frames: [PointerTabFrame] = []
        for tab in model.favorites {
            if let tile = sidebar.favoriteTile(for: tab), let frame = Self.clickableFrame(of: tile) {
                frames.append(PointerTabFrame(tab: tab, frame: frame))
            }
        }
        guard let spaceView = sidebar.currentSpace else { return frames }
        let space = spaceView.space
        for tab in space.pinned + space.tabs {
            if let split = spaceView.splitRow(for: tab), let frame = Self.clickableFrame(of: split) {
                // A split's row shows its tabs side by side, left half first.
                let tabs = split.group.tabs
                guard let index = tabs.firstIndex(where: { $0 === tab }) else { continue }
                let width = frame.width / CGFloat(tabs.count)
                frames.append(PointerTabFrame(tab: tab, frame: NSRect(x: frame.minX + CGFloat(index) * width, y: frame.minY,
                                                                      width: width, height: frame.height)))
            } else if let row = spaceView.row(for: tab), let frame = Self.clickableFrame(of: row) {
                frames.append(PointerTabFrame(tab: tab, frame: frame))
            }
        }
        return frames
    }

    /// The visible part of a row or tile in window coordinates; nil when it is hidden (a
    /// collapsed folder's or group's rows, a fading row) or scrolled out of the sidebar.
    private static func clickableFrame(of view: NSView) -> NSRect? {
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, view.alphaValue > 0.01 else { return nil }
        let visible = PointerGeometry.visibleBounds(of: view)
        guard visible.width > 0, visible.height > 0 else { return nil }
        return view.convert(visible, to: nil)
    }
}
