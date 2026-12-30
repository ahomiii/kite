import AppKit

// ⌘Z / ⇧⌘Z for browser actions (Edit ▸ Undo Close Tab, Redo Move Tab…).
//
// Every window has its own stack (`BrowserModel.undo`), private windows too
// (their stack, and the closed tabs it can bring back, go with the window). An
// entry is the *difference* a user action made to the window: which tabs it
// closed, moved, pinned, grouped, filed, muted or created, and which groups,
// folders, spaces and splits changed, never the whole window and never a web
// view. Closed tabs come back from a `TabRecord` (URL, title, back/forward
// list), the same lightweight record ⇧⌘T uses; their WKWebView is gone with
// them. Undo puts the tabs an action touched back where they were (next to the
// same neighbors), so tabs opened or moved since by something else (a link, an
// agent) stay where they are.
//
// How changes are caught: the window keeps a snapshot of its structure as of the
// last settled run-loop turn (ids and a few fields per tab: cheap). Model methods
// that are user actions call `note(_:)` with the action's name; at the end of the
// turn, if one did, the difference to the snapshot becomes an undo entry. Turns
// without a user action (pages opening tabs, agents, session restore, a layout
// switch) only move the snapshot on. One user action that changes the model many
// times in one turn (Close Other Tabs, Clear) is one entry.
//
// Not recorded: anything an AI agent does through the MCP tools (`AgentContext`),
// tabs a page closes itself (window.close), and agents' own tabs, groups and
// folders (never in a snapshot). Pages can't reach any of this: ⌘Z goes to the
// browser stack only when no text field and no editable page element has the
// focus (BrowserWindow.undo), and a ⌘Z an agent synthesizes never does.
//
// Global stores (bookmarks, reading list) register closures on the front
// window's stack; closing a window registers on the app's stack (`UndoCenter`),
// which ⌘Z in any normal window reaches when it is the most recent action.

/// Marks work done for an AI agent (AgentTools.call): nothing it changes lands on
/// the user's undo stack. A task local, so it follows the tool across awaits.
enum AgentContext {
    @TaskLocal static var isActive = false
}

/// One undoable action.
@MainActor
final class UndoEntry {
    let name: String
    /// Global order of actions (and of undos, for redo), across windows.
    var seq = 0
    /// A window-structure change (BrowserUndo), or…
    let diff: UndoDiff?
    /// Records of the tabs the entry may have to bring back (closed by the action,
    /// or by undoing / redoing it).
    var records: [UUID: TabRecord] = [:]
    /// Tabs the action moved to another window (redo moves them there again).
    var movedTo: [UUID: WeakModel] = [:]
    /// …a change outside the window structure (bookmarks, reading list, closed windows).
    let undoAction: (() -> Void)?
    let redoAction: (() -> Void)?
    /// The entry can no longer be applied (e.g. ⇧⌘T already reopened that window).
    let isStale: (() -> Bool)?

    init(name: String, diff: UndoDiff, records: [UUID: TabRecord], movedTo: [UUID: WeakModel]) {
        self.name = name
        self.diff = diff
        self.records = records
        self.movedTo = movedTo
        undoAction = nil
        redoAction = nil
        isStale = nil
    }

    init(name: String, undo: @escaping () -> Void, redo: @escaping () -> Void, isStale: (() -> Bool)? = nil) {
        self.name = name
        diff = nil
        undoAction = undo
        redoAction = redo
        self.isStale = isStale
    }
}

@MainActor
final class WeakModel {
    weak var model: BrowserModel?
    init(_ model: BrowserModel) { self.model = model }
}

// MARK: - Center

/// The app's part: action order across windows, the closed-windows stack, and
/// the rules for who may record or trigger an undo.
@MainActor
final class UndoCenter {
    static let shared = UndoCenter()
    /// Actions kept per stack (each window's, and the app's).
    static let limit = 50

    private(set) var seq = 0
    /// An undo or redo is being applied: what it changes is not a new action.
    private(set) var isApplying = false
    private var suppressDepth = 0
    /// Closed windows (normal windows only).
    private(set) var appUndo: [UndoEntry] = []
    private(set) var appRedo: [UndoEntry] = []

    func nextSeq() -> Int { seq += 1; return seq }

    /// Whether a change happening now may be recorded as the user's action.
    var mayRecord: Bool { !isApplying && suppressDepth == 0 && !AgentContext.isActive }

    /// Runs `body` without recording anything it changes (pages closing their own tab).
    func withoutRecording(_ body: () -> Void) {
        suppressDepth += 1
        defer { suppressDepth -= 1 }
        body()
    }

    func applying(_ body: () -> Void) {
        let was = isApplying
        isApplying = true
        defer { isApplying = was }
        body()
    }

    /// A new action anywhere: what was undone can't be redone any more in that window.
    func didRecord(in undo: BrowserUndo?) {
        undo?.clearRedo()
        appRedo.removeAll()
    }

    // MARK: Global stores

    /// A change to something all windows share (bookmarks, reading list): undone
    /// from the window the user did it in (the front one).
    func registerGlobal(_ name: String, undo: @escaping () -> Void, redo: @escaping () -> Void) {
        guard mayRecord else { return }
        let entry = UndoEntry(name: name, undo: undo, redo: redo)
        if let model = Self.frontUserModel() {
            model.undo.push(entry)
        } else {
            pushApp(entry)
        }
    }

    private static func frontUserModel() -> BrowserModel? {
        guard let controller = Features.frontController, !AgentHeadless.isHiddenWindow(controller.window),
              !AgentHeadless.isAgentModel(controller.model) else { return nil }
        return controller.model.undo.isStarted ? controller.model : nil
    }

    func pushApp(_ entry: UndoEntry) {
        entry.seq = nextSeq()
        appUndo.append(entry)
        if appUndo.count > Self.limit { appUndo.removeFirst() }
        didRecord(in: nil)
    }

    // MARK: Undo / redo

    /// The action ⌘Z would undo in `model`'s window (nil: no window is in front).
    func undoCandidate(in model: BrowserModel?) -> UndoEntry? {
        model?.undo.settle()
        dropStale()
        let local = model?.undo.undoStack.last
        // Private windows only undo their own actions (closed normal windows aren't theirs).
        let app = model?.isPrivate == true ? nil : appUndo.last
        if let local, let app { return local.seq > app.seq ? local : app }
        return local ?? app
    }

    func redoCandidate(in model: BrowserModel?) -> UndoEntry? {
        model?.undo.settle()
        let local = model?.undo.redoStack.last
        let app = model?.isPrivate == true ? nil : appRedo.last
        if let local, let app { return local.seq > app.seq ? local : app }
        return local ?? app
    }

    private func dropStale() {
        while let last = appUndo.last, last.isStale?() == true { appUndo.removeLast() }
    }

    func undo(in model: BrowserModel?) {
        guard let entry = undoCandidate(in: model) else { NSSound.beep(); return }
        if let model, model.undo.undoStack.last === entry {
            model.undo.undoStack.removeLast()
            model.undo.apply(entry, undo: true)
            entry.seq = nextSeq()
            model.undo.redoStack.append(entry)
        } else {
            appUndo.removeLast()
            applying { entry.undoAction?() }
            entry.seq = nextSeq()
            appRedo.append(entry)
        }
    }

    func redo(in model: BrowserModel?) {
        guard let entry = redoCandidate(in: model) else { NSSound.beep(); return }
        if let model, model.undo.redoStack.last === entry {
            model.undo.redoStack.removeLast()
            model.undo.apply(entry, undo: false)
            entry.seq = nextSeq()
            model.undo.undoStack.append(entry)
        } else {
            appRedo.removeLast()
            applying { entry.redoAction?() }
            guard entry.isStale?() != true else { return }
            entry.seq = nextSeq()
            appUndo.append(entry)
        }
    }

    func undoTitle(in model: BrowserModel?) -> String? { undoCandidate(in: model).map { "Undo \($0.name)" } }
    func redoTitle(in model: BrowserModel?) -> String? { redoCandidate(in: model).map { "Redo \($0.name)" } }

    // MARK: Closed windows

    /// AppDelegate.windowDidClose: a normal window closed by the user. Undo reopens
    /// it (its tabs come back from records, like ⇧⌘T: no web view was kept).
    func windowDidClose(_ controller: BrowserWindowController, closedEntry: UUID?, lastTabs: UndoEntry?) {
        let model = controller.model
        guard mayRecord, !model.isPrivate, !AgentHeadless.isAgentModel(model),
              !AgentHeadless.isHiddenWindow(controller.window) else { return }
        let state = ClosedWindowState(closedEntry: closedEntry, lastTabs: lastTabs,
                                      frame: controller.window?.frame)
        guard closedEntry != nil || lastTabs != nil else { return }
        let entry = UndoEntry(name: lastTabs?.name ?? "Close Window", undo: { state.reopen() }, redo: { state.close() },
                              isStale: { state.isStale })
        pushApp(entry)
    }

    #if DEBUG
    /// Self-tests: Edit ▸ Undo reached by an agent's synthesized ⌘Z (and refused).
    var blockedAgentUndos = 0

    /// Self-tests: forget everything (between checks).
    func resetForTesting() {
        appUndo.removeAll()
        appRedo.removeAll()
    }
    #endif
}

/// A closed window the app's stack can bring back: either the window as saved
/// (ClosedWindows, shared with ⇧⌘T) or, when it closed with its last tab(s), those
/// tabs' close (undone into a new window).
@MainActor
private final class ClosedWindowState {
    var closedEntry: UUID?
    var lastTabs: UndoEntry?
    var frame: NSRect?
    weak var controller: BrowserWindowController?

    init(closedEntry: UUID?, lastTabs: UndoEntry?, frame: NSRect?) {
        self.closedEntry = closedEntry
        self.lastTabs = lastTabs
        self.frame = frame
    }

    /// ⇧⌘T reopened the window in the meantime.
    var isStale: Bool { lastTabs == nil && closedEntry.map { !ClosedWindows.contains($0) } ?? true }

    func reopen() {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        if let lastTabs {
            if let id = closedEntry { ClosedWindows.remove(id) }   // not twice (⇧⌘T)
            let model = BrowserModel(isPrivate: false)
            controller = app.openWindow(model: model, frame: frame)
            model.undo.apply(lastTabs, undo: true)
            if let empty = model.allTabs.first(where: { $0.isNewTabPage && $0.url == nil }), model.allTabs.count > 1 {
                model.close(empty)
            }
        } else if let id = closedEntry {
            controller = ClosedWindows.reopen(id: id, app)
        }
        closedEntry = nil
    }

    func close() {
        guard let controller, let window = controller.window else { return }
        frame = window.frame
        if let lastTabs {
            controller.model.undo.apply(lastTabs, undo: false)
        }
        window.close()   // ClosedWindows records it again (for ⇧⌘T)
        closedEntry = lastTabs == nil ? ClosedWindows.lastID : nil
        if lastTabs == nil && closedEntry == nil { self.controller = nil }
    }
}

// MARK: - Per window

/// One window's undo stack (`BrowserModel.undo`).
@MainActor
final class BrowserUndo {
    unowned let model: BrowserModel
    fileprivate(set) var undoStack: [UndoEntry] = []
    fileprivate(set) var redoStack: [UndoEntry] = []
    private(set) var isStarted = false

    private var baseline: UndoSnapshot?
    private var dirty = false
    private var scheduled = false
    /// The name of the user action in this turn (the first one noted: outer actions
    /// note before calling inner ones).
    private var intent: String?
    /// Records of tabs closed in this turn.
    private var records: [UUID: TabRecord] = [:]
    /// Tabs the action created (duplicate, ⇧⌘T): undo closes them.
    private var created: Set<UUID> = []

    /// The window's split view pairs (SplitManager), and how to restore them.
    var splitsProvider: (() -> [[UUID]])?
    var splitsApplier: (([[UUID]]) -> Void)?

    init(model: BrowserModel) { self.model = model }

    /// From now on (the window exists), user actions are recorded.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        baseline = snapshot()
    }

    /// The window is closing: nothing more to record (its tabs are being torn down).
    func stop() {
        settle()
        isStarted = false
        baseline = nil
    }

    // MARK: Recording

    /// A user action is changing the model (call before or right after the change).
    func note(_ name: String) {
        guard isStarted, UndoCenter.shared.mayRecord else { return }
        if intent == nil { intent = name }
        markDirty()
    }

    /// The model changed (any reason).
    func markDirty() {
        guard isStarted else { return }
        dirty = true
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.settle() }
    }

    func noteRecord(_ record: TabRecord) {
        guard isStarted else { return }
        records[record.id] = record
    }

    /// Tab.close: keeps what brings the tab back, if the turn's action needs it.
    func tabWillClose(_ tab: Tab) {
        guard isStarted, records[tab.id] == nil, baseline?.tabs[tab.id] != nil else { return }
        records[tab.id] = tab.record
    }

    func noteCreated(_ tab: Tab) {
        guard isStarted, UndoCenter.shared.mayRecord else { return }
        created.insert(tab.id)
    }

    /// Ends the turn: a user action's changes become an entry; the snapshot moves on.
    func settle() {
        scheduled = false
        guard isStarted, dirty else { return }
        dirty = false
        let now = snapshot()
        defer {
            baseline = now
            intent = nil
            records = [:]
            created = []
        }
        guard let name = intent, let before = baseline, !AgentHeadless.isAgentModel(model) else { return }
        var movedTo: [UUID: WeakModel] = [:]
        var records = self.records
        // Tabs gone without being closed went to another window (drag, Move to New Window).
        for id in before.tabs.keys where now.tabs[id] == nil && records[id] == nil {
            if let (tab, other) = Self.liveTab(id, outside: model) {
                movedTo[id] = WeakModel(other)
                records[id] = tab.record
            }
        }
        let diff = UndoDiff(before: before, after: now, records: records, created: created)
        guard !diff.isEmpty else { return }
        let kept = records.filter { diff.tabs[$0.key] != nil }
        var label = name
        if name == "Close Tab", diff.removedCount > 1 { label = "Close Tabs" }
        push(UndoEntry(name: label, diff: diff, records: kept, movedTo: movedTo.filter { diff.tabs[$0.key] != nil }))
    }

    func push(_ entry: UndoEntry) {
        if entry.diff == nil { settle() }   // pending tab changes come first
        entry.seq = UndoCenter.shared.nextSeq()
        undoStack.append(entry)
        if undoStack.count > UndoCenter.limit { undoStack.removeFirst() }
        UndoCenter.shared.didRecord(in: self)
    }

    func clearRedo() { redoStack.removeAll() }

    /// The window's lists changed what they hold (Separate favorites for each space): earlier
    /// actions could no longer be put back as they were.
    func forgetActions() {
        settle()
        undoStack.removeAll()
        redoStack.removeAll()
    }

    var canUndo: Bool { settle(); return !undoStack.isEmpty }

    /// The last entry, when it is the window's closing action (AppDelegate: a window
    /// that closed with its last tabs reopens through it).
    func takeClosingEntry() -> UndoEntry? {
        settle()
        guard let last = undoStack.last, last.diff?.removedCount ?? 0 > 0, last.seq == UndoCenter.shared.seq else { return nil }
        undoStack.removeLast()
        return last
    }

    #if DEBUG
    func resetForTesting() {
        settle()
        undoStack.removeAll()
        redoStack.removeAll()
    }
    #endif

    // MARK: Snapshot

    func snapshot() -> UndoSnapshot {
        UndoSnapshot(model: model, splits: splitsProvider?() ?? [])
    }

    static func liveTab(_ id: UUID, outside model: BrowserModel) -> (Tab, BrowserModel)? {
        guard let app = NSApp.delegate as? AppDelegate else { return nil }
        for controller in app.windows where controller.model !== model && controller.model.isPrivate == model.isPrivate {
            if let tab = controller.model.tab(id: id), !controller.model.isAgentTab(tab) { return (tab, controller.model) }
        }
        return nil
    }

    // MARK: Applying

    /// Puts the window back to the entry's state before (`undo`) or after (redo) the action.
    func apply(_ entry: UndoEntry, undo: Bool) {
        settle()
        UndoCenter.shared.applying {
            if let diff = entry.diff {
                diff.apply(to: model, entry: entry, toBefore: undo, splits: splitsApplier)
            } else if undo {
                entry.undoAction?()
            } else {
                entry.redoAction?()
            }
        }
        // What the undo changed is the new starting point, not an action.
        dirty = false
        intent = nil
        records = [:]
        created = []
        if isStarted { baseline = snapshot() }
    }
}

// MARK: - Snapshot and difference

/// The structure of a window at one moment: ids and a few fields, no web state.
struct UndoSnapshot {
    enum Container: Hashable {
        case favorites
        /// A space's own favorites ("Separate favorites for each space").
        case spaceFavorites(UUID)
        case pinned(UUID)   // space id
        case tabs(UUID)
    }

    struct TabInfo: Equatable {
        var container: Container
        var index: Int
        var kind: Tab.Kind
        var homeURL: URL?
        var groupID: UUID?
        var folderID: UUID?
        var muted: Bool
        var customTitle: String? = nil

        func sameState(_ other: TabInfo) -> Bool {
            container == other.container && kind == other.kind && homeURL == other.homeURL && groupID == other.groupID
                && folderID == other.folderID && muted == other.muted && customTitle == other.customTitle
        }
    }

    struct GroupInfo: Equatable {
        var title: String
        var color: TabGroupColor
        var collapsed: Bool
        var surface: TabGroupSurface = .color
        var icon: String? = nil
    }

    struct FolderInfo: Equatable {
        var space: UUID
        var name: String
        var collapsed: Bool
        var position: Int
    }

    struct SpaceInfo: Equatable {
        var index: Int
        var name: String
        var icon: String
        var theme: SpaceTheme
        var color: SpaceColor
    }

    var tabs: [UUID: TabInfo] = [:]
    var lists: [Container: [UUID]] = [:]
    var groups: [UUID: GroupInfo] = [:]
    var folders: [UUID: FolderInfo] = [:]
    var spaces: [UUID: SpaceInfo] = [:]
    var selected: [UUID: UUID] = [:]
    var currentSpace: UUID?
    var splits: [[UUID]] = []

    @MainActor
    init(model: BrowserModel, splits: [[UUID]]) {
        // This runs after every selection change too: sized once, not grown.
        var count = model.sharedFavorites.count
        for space in model.spaces { count += space.pinned.count + space.tabs.count + (space.ownFavorites?.count ?? 0) }
        tabs.reserveCapacity(count)
        func add(_ list: [Tab], _ container: Container) {
            var ids: [UUID] = []
            ids.reserveCapacity(list.count)
            for tab in list where !model.isAgentTab(tab) {
                tabs[tab.id] = TabInfo(container: container, index: ids.count, kind: tab.kind, homeURL: tab.homeURL,
                                       groupID: tab.groupID, folderID: tab.folderID, muted: tab.isMuted,
                                       customTitle: tab.customTitle)
                ids.append(tab.id)
            }
            lists[container] = ids
        }
        if !model.separatesFavorites { add(model.sharedFavorites, .favorites) }
        for (index, space) in model.spaces.enumerated() {
            if model.separatesFavorites { add(space.ownFavorites ?? [], .spaceFavorites(space.id)) }
            add(space.pinned, .pinned(space.id))
            add(space.tabs, .tabs(space.id))
            spaces[space.id] = SpaceInfo(index: index, name: space.name, icon: space.icon, theme: space.theme, color: space.color)
            for folder in space.folders where folder.agentClient == nil {
                folders[folder.id] = FolderInfo(space: space.id, name: folder.name, collapsed: folder.isCollapsed, position: folder.position)
            }
        }
        for space in model.spaces {
            if let id = space.selectedTabID, tabs[id] != nil { selected[space.id] = id }
        }
        for group in model.groups where group.agentClient == nil {
            groups[group.id] = GroupInfo(title: group.title, color: group.color, collapsed: group.isCollapsed,
                                         surface: group.surface, icon: group.icon)
        }
        currentSpace = model.currentSpace.id
        self.splits = splits.filter { $0.allSatisfy { tabs[$0] != nil } }
    }

}

/// What one action changed, both ways: the tabs it touched (closed, created, moved,
/// pinned, grouped, filed, muted), the order of the lists they were in, and the
/// groups, folders, spaces, splits and selection it changed.
struct UndoDiff {
    typealias Pair<T> = (before: T?, after: T?)
    typealias Container = UndoSnapshot.Container

    var tabs: [UUID: Pair<UndoSnapshot.TabInfo>] = [:]
    /// Full order (ids) of each list the action reordered or took tabs from / put tabs in.
    var orders: [Container: Pair<[UUID]>] = [:]
    var groups: [UUID: Pair<UndoSnapshot.GroupInfo>] = [:]
    var folders: [UUID: Pair<UndoSnapshot.FolderInfo>] = [:]
    var spaces: [UUID: Pair<UndoSnapshot.SpaceInfo>] = [:]
    var selected: [UUID: Pair<UUID>] = [:]
    var currentSpace: Pair<UUID>?
    var splits: Pair<[[UUID]]>?
    var removedCount = 0

    var isEmpty: Bool { tabs.isEmpty && orders.isEmpty && groups.isEmpty && folders.isEmpty && spaces.isEmpty && splits == nil }

    init(before b: UndoSnapshot, after a: UndoSnapshot, records: [UUID: TabRecord], created: Set<UUID>) {
        for (id, before) in b.tabs {
            if let after = a.tabs[id] {
                if !before.sameState(after) { tabs[id] = (before, after) }
            } else if records[id] != nil {
                tabs[id] = (before, nil)
                removedCount += 1
            }
        }
        for id in created where b.tabs[id] == nil {
            if let after = a.tabs[id] { tabs[id] = (nil, after) }
        }
        // Lists whose order changed among the tabs on both sides (a tab opened or closed
        // next to others is not a move), or that the touched tabs left or joined.
        var touched = Set<Container>()
        for (_, pair) in tabs where pair.before?.container != pair.after?.container {
            if let container = pair.before?.container { touched.insert(container) }
            if let container = pair.after?.container { touched.insert(container) }
        }
        for container in Set(b.lists.keys).union(a.lists.keys) {
            func reordered() -> Bool {
                let x = b.lists[container] ?? [], y = a.lists[container] ?? []
                return x != y && x.filter { a.tabs[$0] != nil } != y.filter { b.tabs[$0] != nil }
            }
            if touched.contains(container) || reordered() {
                // Tabs that arrived from another window (not created here) are that window's action.
                let keep = { (id: UUID) in b.tabs[id] != nil || created.contains(id) }
                orders[container] = (b.lists[container], a.lists[container]?.filter(keep))
            }
        }
        for id in Set(b.groups.keys).union(a.groups.keys) {
            let x = b.groups[id], y = a.groups[id]
            let changed = (x == nil) != (y == nil) || x?.title != y?.title || x?.color != y?.color
            guard changed else { continue }
            if x == nil {
                let members = a.tabs.filter { $0.value.groupID == id }.map(\.key)
                // Arrived from another window with its tabs.
                if !members.isEmpty && members.allSatisfy({ b.tabs[$0] == nil && !created.contains($0) }) { continue }
            }
            groups[id] = (x, y)
        }
        for id in Set(b.folders.keys).union(a.folders.keys) {
            let x = b.folders[id], y = a.folders[id]
            if (x == nil) != (y == nil) || x?.name != y?.name || x?.position != y?.position || x?.space != y?.space {
                folders[id] = (x, y)
            }
        }
        for id in Set(b.spaces.keys).union(a.spaces.keys) where b.spaces[id] != a.spaces[id] {
            spaces[id] = (b.spaces[id], a.spaces[id])
        }
        for id in Set(b.selected.keys).union(a.selected.keys) where b.selected[id] != a.selected[id] {
            selected[id] = (b.selected[id], a.selected[id])
        }
        if b.currentSpace != a.currentSpace { currentSpace = (b.currentSpace, a.currentSpace) }
        if Set(b.splits) != Set(a.splits) { splits = (b.splits, a.splits) }
    }

    // MARK: Apply

    @MainActor
    func apply(to model: BrowserModel, entry: UndoEntry, toBefore: Bool, splits applySplits: (([[UUID]]) -> Void)?) {
        func target<T>(_ pair: Pair<T>) -> T? { toBefore ? pair.before : pair.after }
        func source<T>(_ pair: Pair<T>) -> T? { toBefore ? pair.after : pair.before }

        // 1. Spaces that must exist, with their names and themes.
        for (id, pair) in spaces.sorted(by: { (target($0.value)?.index ?? 0) < (target($1.value)?.index ?? 0) }) {
            guard let info = target(pair) else { continue }
            if let space = model.spaces.first(where: { $0.id == id }) {
                space.name = info.name
                space.icon = info.icon
                space.theme = info.theme
                space.color = info.color
                if let index = model.spaces.firstIndex(where: { $0 === space }), index != info.index {
                    model.undoMoveSpace(space, to: info.index)
                }
            } else {
                let space = Space(id: id, name: info.name, icon: info.icon, theme: info.theme, color: info.color)
                if model.separatesFavorites { space.ownFavorites = [] }
                model.undoInsertSpace(space, at: info.index)
            }
        }

        // 2. Groups and folders that must exist.
        for (id, pair) in groups {
            guard let info = target(pair) else { continue }
            if let group = model.group(id: id) {
                group.title = info.title
                group.color = info.color
                group.surface = info.surface
                group.icon = info.icon
            } else {
                model.groups.append(TabGroup(id: id, title: info.title, color: info.color, isCollapsed: info.collapsed,
                                             surface: info.surface, icon: info.icon))
            }
        }
        for (id, pair) in folders {
            guard let info = target(pair) else { continue }
            let space = model.spaces.first { $0.id == info.space } ?? model.currentSpace
            if let folder = space.folders.first(where: { $0.id == id }) {
                folder.name = info.name
            } else {
                space.folders.append(PinnedFolder(id: id, name: info.name, isCollapsed: info.collapsed, position: info.position))
            }
        }

        // 3. Tabs the target state doesn't have: closed again (or moved to their other window).
        for (id, pair) in tabs where target(pair) == nil {
            guard let tab = model.tab(id: id), !model.isAgentTab(tab) else { continue }
            if !toBefore, let destination = entry.movedTo[id] {
                Self.move(tab, from: model, to: destination, entry: entry)
                continue
            }
            entry.records[id] = tab.record
            model.undoRemove(tab, record: entry.records[id]!)
        }

        // 4. Tabs the target state has: found here, in another window (only the action's
        //    own tabs), or reopened from their record; then their fields.
        var resolved: [UUID: Tab] = [:]
        var fresh = Set<UUID>()
        func resolve(_ id: UUID) -> Tab? {
            if let tab = resolved[id] { return tab }
            var tab = model.tab(id: id)
            if let found = tab, model.isAgentTab(found) { return nil }
            if tab == nil, tabs[id] != nil {
                if let (other, owner) = BrowserUndo.liveTab(id, outside: model) {
                    owner.release(other)
                    Self.closeIfEmpty(owner)
                    tab = other
                } else if let record = entry.records[id] {
                    model.takeClosedRecord(id)
                    tab = Tab(record: record, isPrivate: model.isPrivate)
                }
                if tab != nil { fresh.insert(id) }
            }
            resolved[id] = tab
            return tab
        }
        for (id, pair) in tabs {
            guard let info = target(pair), let tab = resolve(id) else { continue }
            let from = fresh.contains(id) ? nil : source(pair)
            if from?.kind != info.kind { tab.kind = info.kind }
            if from?.homeURL != info.homeURL { tab.homeURL = info.homeURL }
            if from?.groupID != info.groupID { tab.groupID = info.groupID }
            if from?.folderID != info.folderID { tab.folderID = info.folderID }
            if from?.muted != info.muted, tab.isMuted != info.muted { tab.setMuted(info.muted) }
            if from?.customTitle != info.customTitle { tab.customTitle = info.customTitle }
        }

        // 5. The lists in their target order. Tabs not in it (opened since, agents' tabs)
        //    stay right after the tab they follow now.
        var wanted: [Container: [Tab]] = [:]
        for (container, pair) in orders {
            wanted[container] = (target(pair) ?? []).compactMap(resolve)
        }
        var current: [Container: [Tab]] = [:]
        for container in wanted.keys { current[container] = model.undoList(container) }
        model.undoDetach(Set(wanted.values.joined().map(ObjectIdentifier.init)))
        for (container, list) in wanted {
            var result = list
            let placed = Set(list.map(ObjectIdentifier.init))
            let staying = Set(model.undoList(container).map(ObjectIdentifier.init))
            var cursor = 0
            for tab in current[container] ?? [] {
                if placed.contains(ObjectIdentifier(tab)) {
                    // Most tabs follow the one before them: search only for the others.
                    let isNext = placed.count == list.count && cursor < result.count && result[cursor] === tab
                    cursor = (isNext ? cursor : result.position(of: tab) ?? cursor) + 1
                } else if staying.contains(ObjectIdentifier(tab)) {
                    result.insert(tab, at: min(cursor, result.count))
                    cursor += 1
                }
            }
            model.undoSetList(container, result)
        }

        // 6. Folders: positions as they were; folders the target doesn't have go (their tabs stay pinned).
        for (id, pair) in folders {
            if let info = target(pair) {
                let space = model.spaces.first { $0.id == info.space } ?? model.currentSpace
                space.folders.first { $0.id == id }?.position = info.position
            } else {
                for space in model.spaces where space.folders.contains(where: { $0.id == id }) {
                    for tab in space.pinned where tab.folderID == id { tab.folderID = nil }
                    space.folders.removeAll { $0.id == id }
                }
            }
        }

        // 7. Groups the target doesn't have.
        for (id, pair) in groups where target(pair) == nil {
            for tab in model.allTabs where tab.groupID == id { tab.groupID = nil }
            model.groups.removeAll { $0.id == id }
        }
        model.pruneGroups()

        // 8. Spaces the target doesn't have (only once empty).
        for (id, pair) in spaces where target(pair) == nil {
            if let space = model.spaces.first(where: { $0.id == id }), space.pinned.isEmpty, space.tabs.isEmpty,
               !model.separatesFavorites || space.ownFavorites?.isEmpty != false, model.spaces.count > 1 {
                model.undoRemoveSpace(space)
            }
        }

        // 9. Split view.
        if let splits, let wanted = target(splits) { applySplits?(wanted) }

        // 10. Selection and current space, when the action changed them.
        if let currentSpace, let id = target(currentSpace), let space = model.spaces.first(where: { $0.id == id }) {
            model.undoSetCurrentSpace(space)
        }
        var noSelection = Set<UUID>()
        for (spaceID, pair) in selected {
            guard let space = model.spaces.first(where: { $0.id == spaceID }) else { continue }
            if let id = target(pair) {
                if model.tab(id: id) != nil { space.selectedTabID = id }
            } else {
                space.selectedTabID = nil   // e.g. Clear left nothing selected
                noSelection.insert(spaceID)
            }
        }
        model.undoDidApply(keepingNoSelection: noSelection.contains(model.currentSpace.id))
    }
    @MainActor
    private static func move(_ tab: Tab, from model: BrowserModel, to destination: WeakModel, entry: UndoEntry) {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let frame = app.windows.first { $0.model === model }?.window?.frame.offsetBy(dx: 30, dy: -30)
        model.release(tab)
        if let other = destination.model, app.windows.contains(where: { $0.model === other }) {
            other.insert(tab, select: true)
        } else {
            let other = BrowserModel(isPrivate: model.isPrivate, privateGroup: model.privateGroup)
            other.insert(tab, select: true)
            app.openWindow(model: other, frame: frame)
            entry.movedTo[tab.id] = WeakModel(other)
        }
    }

    /// A window emptied by taking its tab back (Move Tab to New Window undone) goes.
    @MainActor
    private static func closeIfEmpty(_ model: BrowserModel) {
        guard model.allTabs.isEmpty, let app = NSApp.delegate as? AppDelegate,
              let controller = app.windows.first(where: { $0.model === model }) else { return }
        controller.window?.close()
    }
}
