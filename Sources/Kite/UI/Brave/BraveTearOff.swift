import AppKit

/// Chrome's tab tear-off, shared by both tab strips: a tab (or a whole group,
/// dragged by its chip) dragged out of its strip moves into a new window that
/// follows the mouse; released over a Chromium-style tab strip (any window on
/// the same data store), it attaches there instead. A window's only tab (or a
/// group that is the whole window) drags the window itself, and can be merged
/// into another strip the same way. A single tab leaves its group; dropped
/// between two tabs of a group in the target strip it joins that group. A
/// group keeps its name, color and id. Uses `BrowserModel.release(_:)` +
/// `AppDelegate.openWindow`.
@MainActor
final class BraveTearOff {
    /// The window being dragged (new for a torn-off tab, the source for a lone tab).
    private(set) var window: BrowserWindowController
    private let isNewWindow: Bool
    /// The group being dragged (by id: it lives in `window`'s model while dragged).
    private let groupID: UUID?
    private let grab: NSPoint
    private let startMouse: NSPoint
    private let startOrigin: NSPoint

    private init(window: BrowserWindowController, isNewWindow: Bool, groupID: UUID? = nil, grab: NSPoint, mouse: NSPoint) {
        self.window = window
        self.isNewWindow = isNewWindow
        self.groupID = groupID
        self.grab = grab
        startMouse = mouse
        startOrigin = window.window?.frame.origin ?? .zero
    }

    /// Starts tearing `tab` off `source`. `grab` is where the mouse should sit
    /// in the new window (from its bottom-left), `mouse` is in screen coordinates.
    static func begin(_ tab: Tab, from source: BrowserWindowController, grab: NSPoint, mouse: NSPoint) -> BraveTearOff? {
        // The tab may have closed while it was being dragged.
        guard let app = NSApp.delegate as? AppDelegate, let sourceWindow = source.window,
              source.model.stripTabs.contains(tab) else { return nil }
        if source.model.stripTabs.count <= 1 && source.model.allTabs.count <= 1 {
            return BraveTearOff(window: source, isNewWindow: false, grab: grab, mouse: mouse)
        }
        let size = sourceWindow.frame.size
        let origin = NSPoint(x: mouse.x - grab.x, y: mouse.y - grab.y)
        source.model.release(tab)
        tab.kind = .normal
        tab.homeURL = nil
        tab.groupID = nil
        source.model.pruneGroups()
        // Same data store as the tab's web view: private group included.
        let model = BrowserModel(isPrivate: source.model.isPrivate, privateGroup: source.model.privateGroup)
        model.insert(tab, select: true)
        let controller = app.openWindow(model: model, frame: NSRect(origin: origin, size: size))
        place(controller, at: origin)
        source.closeIfOutOfTabs()
        return BraveTearOff(window: controller, isNewWindow: true, grab: grab, mouse: mouse)
    }

    /// Starts tearing a whole group off `source` (its chip was dragged out).
    static func begin(group: TabGroup, from source: BrowserWindowController, grab: NSPoint, mouse: NSPoint) -> BraveTearOff? {
        guard let sourceWindow = source.window, !source.model.tabs(in: group).isEmpty else { return nil }
        // The group is the whole window: drag the window.
        if !source.model.stripTabs.contains(where: { $0.groupID != group.id }) && source.model.allTabs.count == source.model.tabs(in: group).count {
            return BraveTearOff(window: source, isNewWindow: false, groupID: group.id, grab: grab, mouse: mouse)
        }
        let origin = NSPoint(x: mouse.x - grab.x, y: mouse.y - grab.y)
        let frame = NSRect(origin: origin, size: sourceWindow.frame.size)
        guard let controller = TabGroupActions.moveGroupToNewWindow(group, from: source, frame: frame) else { return nil }
        place(controller, at: origin)
        return BraveTearOff(window: controller, isNewWindow: true, groupID: group.id, grab: grab, mouse: mouse)
    }

    /// Mouse moved (screen coordinates): the window follows.
    func follow(_ mouse: NSPoint) {
        Self.place(window, at: NSPoint(x: startOrigin.x + mouse.x - startMouse.x, y: startOrigin.y + mouse.y - startMouse.y))
    }

    /// Moves a dragged window. Background tests keep every window off the
    /// screens: a position that would show it is skipped.
    static func place(_ controller: BrowserWindowController, at origin: NSPoint) {
        guard let window = controller.window else { return }
        if AppDelegate.isBackground {
            let frame = NSRect(origin: origin, size: window.frame.size)
            guard !NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else { return }
        }
        window.setFrameOrigin(origin)
    }

    /// Mouse released: attach to the tab strip under the mouse, if any.
    func finish(_ mouse: NSPoint) {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let source = window
        for target in app.windows where target !== source {
            guard let chrome = target.chrome, Self.canMove(from: source.model, to: target.model),
                  let index = chrome.dropIndex(atScreenPoint: mouse) else { continue }
            if let groupID, let group = source.model.group(id: groupID) {
                TabGroupActions.moveGroup(group, from: source, to: target, at: index)
                return
            }
            guard let tab = source.model.stripTabs.first else { continue }
            Self.attach(tab, from: source, to: target, at: index)
            return
        }
        if !AppDelegate.isBackground { source.window?.makeKeyAndOrderFront(nil) }
    }

    /// Moves `tab` into `target`'s strip at `index` (of its current space's
    /// tabs); between two tabs of an expanded group it joins that group.
    static func attach(_ tab: Tab, from source: BrowserWindowController, to target: BrowserWindowController, at index: Int) {
        // Hidden Arc spaces may still hold tabs: the window only goes with its last tab.
        let closesSource = source.model.allTabs.count == 1
        source.model.release(tab)
        tab.kind = .normal
        tab.homeURL = nil
        tab.groupID = nil
        let model = target.model
        let tabs = model.currentSpace.tabs
        let position = min(max(index, 0), tabs.count)
        var joins: TabGroup?
        if position > 0, position < tabs.count, let id = tabs[position - 1].groupID, tabs[position].groupID == id,
           let group = model.group(id: id), !group.isCollapsed {
            joins = group
        }
        model.insert(tab, select: false)
        model.move(tab, to: .tabs, index: joins == nil ? model.groupBoundary(atOrAfter: position) : position)
        if let joins { model.setGroup(joins, for: tab) }
        model.select(tab)
        if closesSource { source.window?.performClose(nil) } else { source.closeIfOutOfTabs() }
        if !AppDelegate.isBackground { target.window?.makeKeyAndOrderFront(nil) }
    }

    /// Tabs (and their live web views) may only move between windows on the same
    /// data store: both normal, or both private in the same private group.
    static func canMove(from source: BrowserModel, to target: BrowserModel) -> Bool {
        source.isPrivate == target.isPrivate && (!source.isPrivate || source.privateGroup == target.privateGroup)
    }

    /// Screen location of a mouse event.
    static func screenPoint(_ event: NSEvent, in view: NSView) -> NSPoint {
        (event.window ?? view.window)?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }
}

extension BrowserWindowController {
    /// After tabs were closed or moved out (Chromium-style chromes): the window
    /// closes with its last tab, but not while hidden Arc spaces still hold
    /// tabs; then a space that has tabs is shown instead of an empty strip.
    func closeIfOutOfTabs() {
        let model = self.model
        if model.allTabs.isEmpty { window?.performClose(nil); return }
        guard model.stripTabs.isEmpty,
              let index = model.spaces.firstIndex(where: { !$0.pinned.isEmpty || !$0.tabs.isEmpty }) else { return }
        model.selectSpace(at: index)
        if model.selectedTab == nil, let tab = model.stripTabs.first { model.select(tab) }
    }
}
