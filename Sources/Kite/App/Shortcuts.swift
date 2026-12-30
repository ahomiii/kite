import AppKit
import WebKit

// MARK: - Key combos

/// A key combo the way menus store it: the key equivalent character and the
/// modifiers (⌘+ is "+" with ⌘, ⇧⌘T is "t" with ⇧⌘). Written as the glyph text
/// menus show: "⇧⌘T", "⌃⇥", "⌥⌘↓", "⌘Space", "F5". `stroke` compares combos the way
/// the keyboard types them (⌘+ and ⇧⌘= are one keystroke).
struct KeyCombo: Hashable, Sendable {
    let key: String
    private let modifierBits: UInt
    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierBits) }

    init(key: String, modifiers: NSEvent.ModifierFlags) {
        self.key = key
        self.modifierBits = modifiers.intersection(KeyStroke.relevant).rawValue
    }

    /// A typed keystroke in the form menus use: a shifted symbol as its own character
    /// (⇧⌘] is "}" with ⌘, like Kite's ⌘} and ⌘+): AppKit matches those reliably.
    init(_ stroke: KeyStroke) {
        if stroke.modifiers.contains(.shift), let shifted = Self.shifted[stroke.key] {
            self.init(key: shifted, modifiers: stroke.modifiers.subtracting(.shift))
        } else {
            self.init(key: stroke.key, modifiers: stroke.modifiers)
        }
    }

    private static let shifted: [String: String] = Dictionary(KeyStroke.unshifted.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })

    /// "⇧⌘T" → ("t", ⇧⌘). Modifier glyphs first (any order), then one key or a key name.
    init?(_ text: String) {
        var modifiers: NSEvent.ModifierFlags = []
        var rest = Substring(text)
        while let first = rest.first, let flag = Self.modifierGlyphs[first] {
            modifiers.insert(flag)
            rest.removeFirst()
        }
        let name = String(rest)
        guard let key = Self.named[name] ?? (name.count == 1 ? name.lowercased() : nil) else { return nil }
        self.init(key: key, modifiers: modifiers)
    }

    var stroke: KeyStroke { KeyStroke(key, modifiers) }
    /// The text menus show ("⇧⌘T").
    var text: String { MenuKeys.display(key: key, modifiers: modifiers) }
    /// One key cap per modifier and one for the key (the settings page draws them).
    var parts: [String] {
        let text = self.text
        var parts: [String] = []
        var rest = Substring(text)
        while let first = rest.first, Self.modifierGlyphs[first] != nil { parts.append(String(first)); rest.removeFirst() }
        return parts + [String(rest)]
    }

    /// A list of combos in slot order, "_" for an empty slot: "⌃⇥ ⌥⌘→ ⌘} ⌃⇟".
    static func list(_ text: String) -> [KeyCombo?] {
        text.split(separator: " ").map { $0 == "_" ? nil : KeyCombo(String($0)) }
    }

    static func text(_ combos: [KeyCombo?]) -> String {
        combos.map { $0?.text ?? "_" }.joined(separator: " ")
    }

    private static let modifierGlyphs: [Character: NSEvent.ModifierFlags] = ["⌃": .control, "⌥": .option, "⇧": .shift, "⌘": .command]

    private static func function(_ code: Int) -> String { String(UnicodeScalar(UInt32(code))!) }

    /// Key names → key equivalent characters (the reverse of `glyph(for:)`).
    static let named: [String: String] = {
        var map: [String: String] = [
            "⇥": "\t", "↩": "\r", "⎋": "\u{1b}", "⌫": "\u{8}", "Space": " ", "−": "-",
            "⌦": function(NSDeleteFunctionKey), "↖": function(NSHomeFunctionKey), "↘": function(NSEndFunctionKey),
            "←": function(NSLeftArrowFunctionKey), "→": function(NSRightArrowFunctionKey),
            "↑": function(NSUpArrowFunctionKey), "↓": function(NSDownArrowFunctionKey),
            "⇞": function(NSPageUpFunctionKey), "⇟": function(NSPageDownFunctionKey),
        ]
        for number in 1...20 { map["F\(number)"] = function(NSF1FunctionKey + number - 1) }
        return map
    }()

    /// The glyph or name a key shows as ("\t" → "⇥", F5's character → "F5"), nil for plain characters.
    static let glyphs: [String: String] = {
        var map: [String: String] = [:]
        for (name, key) in named where name != "−" { map[key] = name }
        map["-"] = "−"
        return map
    }()

    static func isFunctionKey(_ key: String) -> Bool {
        guard let scalar = key.unicodeScalars.first, key.unicodeScalars.count == 1 else { return false }
        return (NSF1FunctionKey...NSF35FunctionKey).contains(Int(scalar.value))
    }
}

// MARK: - The registry

/// One keyboard shortcut of Kite: what Settings ▸ Keyboard shortcuts lists.
struct Shortcut {
    enum Category: String, CaseIterable {
        case tabs, window, page, find, view, bookmarks, spaces, split, developer, app, editing

        var title: String {
            switch self {
            case .tabs: "Tabs"
            case .window: "Windows"
            case .page: "Page"
            case .find: "Find"
            case .view: "View"
            case .bookmarks: "Bookmarks and history"
            case .spaces: "Spaces"
            case .split: "Split view and Peek"
            case .developer: "Developer"
            case .app: "Kite"
            case .editing: "Editing"
            }
        }
    }

    /// Where the shortcut works: the browser window, or only while a Peek is open
    /// (there it goes before the window's own keys, so it may share one).
    enum Scope { case window, peek }

    let id: String
    let title: String
    let category: Category
    /// Keys per layout, in slot order: slot 0 is the one menus show, the others are
    /// hidden second keys (`MainMenu.keyed(_:_:alternate:)` puts each on its menu item).
    let brave: [KeyCombo?]
    let arc: [KeyCombo?]
    /// Custom code matches it (`Shortcuts.matches`, `Shortcuts.handlerIDs`), before the page.
    var handler = false
    var scope = Scope.window
    /// Shared with every text field on the Mac (Copy, Paste…): shown, never changed.
    var locked = false
    /// Only in this layout (Vertical's sidebar).
    var only: Interface?
    /// The menu command a window-handled shortcut stands for (conflict checks of the self-test).
    var action: Selector?

    /// `keys`: the same keys in both layouts, or `brave:` / `arc:` per layout.
    init(_ id: String, _ title: String, _ category: Category, _ keys: String = "", brave: String? = nil, arc: String? = nil,
         handler: Bool = false, scope: Scope = .window, locked: Bool = false, only: Interface? = nil, action: Selector? = nil) {
        self.id = id
        self.title = title
        self.category = category
        self.brave = KeyCombo.list(brave ?? keys)
        self.arc = KeyCombo.list(arc ?? keys)
        self.handler = handler
        self.scope = scope
        self.locked = locked
        self.only = only
        self.action = action
    }

    func defaults(in preset: Interface) -> [KeyCombo?] {
        guard only == nil || only == preset else { return [] }
        return preset == .arc ? arc : brave
    }
}

/// Every keyboard shortcut of Kite, the user's changes to them (Settings ▸ Keyboard
/// shortcuts, stored in the `keyboardShortcuts` default), and how they are applied.
///
/// To add a shortcut, add one line to `all`, then either
///   - make its menu item with `MainMenu.keyed("id", item(...))` (menu commands), or
///   - mark it `handler: true` and ask `Shortcuts.matches("id", event)` in your key
///     handler (keys a view or the window handles before the menu bar).
/// The settings page, conflict checks, non-US layouts and the self-test pick it up.
/// Keys: "⌘T", "⇧⌘T", "⌥⌘↓", "⌃⇥", "⌘Space", "F5"; several keys (hidden second
/// keys) separated by spaces, "_" for an empty slot; "" for none until the user sets one.
@MainActor
enum Shortcuts {
    typealias S = Shortcut
    typealias C = BrowserWindowController

    static let all: [Shortcut] = [
        // Tabs
        S("newTab", "New tab", .tabs, "⌘T"),
        S("reopenClosedTab", "Reopen closed tab", .tabs, "⇧⌘T"),
        S("closeTab", "Close tab", .tabs, "⌘W"),
        S("closeOtherTabs", "Close other tabs", .tabs),
        S("duplicateTab", "Duplicate tab", .tabs),
        S("muteTab", "Mute tab", .tabs),
        S("pinTab", "Pin tab", .tabs, brave: "", arc: "⌘D"),
        S("searchTabs", "Search tabs", .tabs, "⇧⌘A"),
        S("showAllTabs", "Show all tabs", .tabs, "⇧⌘\\"),
        S("recentTabs", "Show recent tabs", .tabs, brave: "⌃`", arc: "⌃⇥", handler: true, action: #selector(C.showRecentTabs(_:))),
        S("recentTabsBack", "Show recent tabs backward", .tabs, brave: "⌃⇧`", arc: "⌃⇧⇥ ⌃` ⌃⇧`", handler: true,
          action: #selector(C.showRecentTabs(_:))),
        S("nextTab", "Next tab", .tabs, brave: "⌃⇥ ⌥⌘→ ⌘} ⌃⇟", arc: "⌥⌘↓ _ ⌘} ⌃⇟"),
        S("previousTab", "Previous tab", .tabs, brave: "⌃⇧⇥ ⌥⌘← ⌘{ ⌃⇞", arc: "⌥⌘↑ _ ⌘{ ⌃⇞"),
        S("tab1", "Select tab 1", .tabs, "⌘1"), S("tab2", "Select tab 2", .tabs, "⌘2"), S("tab3", "Select tab 3", .tabs, "⌘3"),
        S("tab4", "Select tab 4", .tabs, "⌘4"), S("tab5", "Select tab 5", .tabs, "⌘5"), S("tab6", "Select tab 6", .tabs, "⌘6"),
        S("tab7", "Select tab 7", .tabs, "⌘7"), S("tab8", "Select tab 8", .tabs, "⌘8"), S("tab9", "Select last tab", .tabs, "⌘9"),
        S("clearUnpinned", "Clear unpinned tabs", .tabs, brave: "", arc: "⇧⌘K"),

        // Windows
        S("newWindow", "New window", .window, "⌘N"),
        S("newPrivateWindow", "New private window", .window, "⇧⌘N"),
        S("closeWindow", "Close window", .window, "⇧⌘W"),
        S("minimize", "Minimize", .window, "⌘M"),
        S("fullScreen", "Enter full screen", .window, "⌃⌘F"),
        S("nextLayout", "Switch tab layout", .window, "⇧⌘U"),
        S("downloads", "Downloads", .window, "⌥⌘L"),
        S("taskManager", "Task manager", .window, "⇧⎋"),

        // Page
        S("openLocation", "Open location", .page, "⌘L"),
        S("commandBar", "Command bar", .page, "⌘K"),
        S("openFile", "Open file", .page, "⌘O"),
        S("back", "Back", .page, "⌘[ ⌘←"),
        S("forward", "Forward", .page, "⌘] ⌘→"),
        S("reload", "Reload page", .page, "⌘R"),
        S("hardReload", "Force reload", .page, "⇧⌘R"),
        S("stop", "Stop loading", .page, "⌘."),
        S("print", "Print", .page, "⌘P"),
        S("savePage", "Save page as", .page, brave: "⌘S", arc: ""),
        S("exportPDF", "Export as PDF", .page),
        S("addToReadingList", "Add page to reading list", .page, "⌥⇧⌘D"),
        S("copyURL", "Copy URL", .page, "⇧⌘C"),
        S("copyURLMarkdown", "Copy URL as Markdown", .page, brave: "", arc: "⌥⇧⌘C"),
        S("readerMode", "Reader mode", .page, "⌥⌘R"),
        S("pictureInPicture", "Picture in picture", .page),

        // Find
        S("find", "Find", .find, "⌘F"),
        S("findNext", "Find next", .find, "⌘G"),
        S("findPrevious", "Find previous", .find, "⇧⌘G"),
        S("useSelectionForFind", "Use selection for find", .find, "⌘E"),
        S("jumpToSelection", "Jump to selection", .find, "⌘J"),

        // View
        S("toggleSidebar", "Show or hide sidebar", .view, "⌘S", only: .arc),
        S("sidePanel", "Show side panel", .view, "⇧⌘L", only: .arc),
        S("readingList", "Show reading list", .view),
        S("bookmarksBar", "Always show bookmarks bar", .view, "⇧⌘B"),
        S("actualSize", "Actual size", .view, "⌘0"),
        S("zoomIn", "Zoom in", .view, "⌘+ ⌘="),
        S("zoomOut", "Zoom out", .view, "⌘-"),

        // Bookmarks and history
        S("bookmark", "Bookmark this page", .bookmarks, brave: "⌘D", arc: ""),
        S("bookmarkAllTabs", "Bookmark all tabs", .bookmarks, brave: "⇧⌘D", arc: ""),
        S("bookmarkManager", "Bookmark manager", .bookmarks, "⌥⌘B"),
        S("showBookmarks", "Show bookmarks", .bookmarks),
        S("history", "Show full history", .bookmarks, "⌘Y"),
        S("clearBrowsingData", "Clear browsing data", .bookmarks, "⇧⌘⌫"),

        // Spaces
        S("nextSpace", "Next space", .spaces, brave: "⌃⌘→", arc: "⌥⌘→ ⌃⌘→"),
        S("previousSpace", "Previous space", .spaces, brave: "⌃⌘←", arc: "⌥⌘← ⌃⌘←"),
        S("newSpace", "New space", .spaces),
        S("space1", "Switch to space 1", .spaces, "⌃1", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space2", "Switch to space 2", .spaces, "⌃2", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space3", "Switch to space 3", .spaces, "⌃3", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space4", "Switch to space 4", .spaces, "⌃4", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space5", "Switch to space 5", .spaces, "⌃5", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space6", "Switch to space 6", .spaces, "⌃6", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space7", "Switch to space 7", .spaces, "⌃7", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space8", "Switch to space 8", .spaces, "⌃8", handler: true, action: #selector(C.selectSpaceItem(_:))),
        S("space9", "Switch to space 9", .spaces, "⌃9", handler: true, action: #selector(C.selectSpaceItem(_:))),

        // Split view and Peek
        S("splitAdd", "Add split view", .split, "⌃⇧=", handler: true, action: #selector(C.addSplitView(_:))),
        S("splitClose", "Close split view", .split, "⌃⇧-", handler: true, action: #selector(C.closeSplitView(_:))),
        S("peekToTab", "Open Peek as tab", .split, "⌘O", handler: true, scope: .peek),

        // Developer
        S("viewSource", "View source", .developer, "⌥⌘U"),
        S("devTools", "Developer tools", .developer, "⌥⌘I"),
        S("inspectElement", "Inspect elements", .developer, "⌥⌘C"),
        S("jsConsole", "JavaScript console", .developer, "⌥⌘J"),

        // Kite
        S("settings", "Settings", .app, "⌘,"),
        S("passwords", "Passwords", .app, "⌥⌘A"),
        S("hide", "Hide Kite", .app, "⌘H"),
        S("hideOthers", "Hide others", .app, "⌥⌘H"),
        S("quit", "Quit Kite", .app, "⌘Q"),

        // Editing: the same keys as every text field on the Mac.
        S("undo", "Undo", .editing, "⌘Z", locked: true),
        S("redo", "Redo", .editing, "⇧⌘Z", locked: true),
        S("cut", "Cut", .editing, "⌘X", locked: true),
        S("copy", "Copy", .editing, "⌘C", locked: true),
        S("paste", "Paste", .editing, "⌘V", locked: true),
        S("pasteAndMatchStyle", "Paste and match style", .editing, "⌥⇧⌘V", locked: true),
        S("selectAll", "Select all", .editing, "⌘A", locked: true),
    ]

    private static let byID: [String: Shortcut] = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

    static func entry(_ id: String) -> Shortcut? {
        let entry = byID[id]
        #if DEBUG
        if entry == nil { assertionFailure("no shortcut \(id) in Shortcuts.all") }
        #endif
        return entry
    }

    // MARK: Overrides

    /// UserDefaults: the user's keys in slot order ("" = none) by id, for every layout, or by
    /// "id@brave" / "id@arc" for one layout (a swap in that layout). Absent = Kite's own keys.
    static let defaultsKey = "keyboardShortcuts"

    private static var cachedOverrides: [String: String]?

    static var overrides: [String: String] {
        if let cachedOverrides { return cachedOverrides }
        let stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        let valid = stored.filter { isValidOverride(key: $0.key, text: $0.value) }
        cachedOverrides = valid
        return valid
    }

    /// "newTab" or "newTab@arc" with keys that parse.
    private static func isValidOverride(key: String, text: String) -> Bool {
        let parts = key.split(separator: "@", maxSplits: 1).map(String.init)
        guard let id = parts.first, let entry = byID[id], !entry.locked,
              parts.count == 1 || Interface(rawValue: parts[1]) != nil else { return false }
        return text.split(separator: " ").allSatisfy { $0 == "_" || KeyCombo(String($0)) != nil }
    }

    private static func store(_ new: [String: String]) {
        // Kite's own keys need no override (a swap that put them back).
        let new = new.filter { key, text in
            let parts = key.split(separator: "@").map(String.init)
            guard let entry = byID[parts[0]] else { return false }
            if parts.count == 2, let preset = Interface(rawValue: parts[1]) {
                return text != KeyCombo.text(preset == .arc ? entry.arc : entry.brave)
            }
            return !(text == KeyCombo.text(entry.brave) && text == KeyCombo.text(entry.arc))
        }
        cachedOverrides = new
        if new.isEmpty { UserDefaults.standard.removeObject(forKey: defaultsKey) } else { UserDefaults.standard.set(new, forKey: defaultsKey) }
        version += 1
        apply()
        NotificationCenter.default.post(name: .shortcutsDidChange, object: nil)
    }

    /// Reads the stored keys again, as at launch.
    static func reload() {
        cachedOverrides = nil
        version += 1
        apply()
    }

    /// The keys `entry` has in `preset`, in slot order (the user's, else Kite's).
    static func combos(_ entry: Shortcut, in preset: Interface, overrides: [String: String]? = nil) -> [KeyCombo?] {
        guard entry.only == nil || entry.only == preset else { return [] }
        let overrides = overrides ?? self.overrides
        if !entry.locked, let text = overrides[entry.id + "@" + preset.rawValue] ?? overrides[entry.id] { return KeyCombo.list(text) }
        return entry.defaults(in: preset)
    }

    /// The override keys that belong to `id`.
    private static func overrideKeys(_ id: String, in overrides: [String: String]) -> [String] {
        overrides.keys.filter { $0 == id || $0.hasPrefix(id + "@") }
    }

    static var preset: Interface { Preferences.shared.interface }

    static func combos(_ id: String) -> [KeyCombo?] { entry(id).map { combos($0, in: preset) } ?? [] }

    /// The key menus show for `id` in the current layout.
    static func primary(_ id: String) -> KeyCombo? { combos(id).compactMap { $0 }.first }

    /// "⇧⌘T", or "" without a key.
    static func display(_ id: String) -> String { primary(id)?.text ?? "" }

    static func isCustomized(_ id: String) -> Bool { !overrideKeys(id, in: overrides).isEmpty }

    // MARK: Menus

    private struct Attachment {
        let id: String
        let slot: Int
        weak var item: NSMenuItem?
    }

    private static var attachments: [Attachment] = []
    private static weak var root: NSMenu?
    private static var observer: NSObjectProtocol?

    /// Gives `item` the key of `id` (slot `alternate`), now and whenever the layout or the user's keys change.
    static func attach(_ item: NSMenuItem, _ id: String, alternate: Int = 0) {
        guard entry(id) != nil else { return }
        attachments.removeAll { $0.item == nil }
        attachments.append(Attachment(id: id, slot: alternate, item: item))
        set(item, combos(id), slot: alternate)
    }

    #if DEBUG
    /// The shortcut a menu item shows (self-tests).
    static func attachedID(_ item: NSMenuItem) -> String? { attachments.first { $0.item === item }?.id }
    static func hasMenuItem(_ id: String) -> Bool { attachments.contains { $0.id == id && $0.slot == 0 && $0.item != nil } }
    #endif

    private static func set(_ item: NSMenuItem, _ combos: [KeyCombo?], slot: Int) {
        let combo = slot < combos.count ? combos[slot] : nil
        item.keyEquivalent = combo?.key ?? ""
        item.keyEquivalentModifierMask = combo?.modifiers ?? []
    }

    /// Puts every attached menu item's key in place for the current layout and the user's keys.
    static func apply(_ menu: NSMenu? = nil) {
        if let menu { root = menu }
        let preset = self.preset
        for attachment in attachments {
            guard let item = attachment.item, let entry = byID[attachment.id] else { continue }
            set(item, combos(entry, in: preset), slot: attachment.slot)
        }
        // Sidebar and side panel exist only in Vertical: elsewhere their items (and keys) go.
        let sidebarOnly: Set<Selector> = [#selector(BrowserWindowController.toggleSidebar(_:)),
                                          #selector(FeatureCommands.toggleBraveSidebar(_:))]
        for item in MenuKeys.items(in: root ?? NSApp.mainMenu) where item.action.map(sidebarOnly.contains) == true {
            item.isHidden = !preset.isSidebarStyle
        }
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: .interfaceDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    version += 1
                    apply()
                }
            }
        }
    }

    /// A key shown in the chrome's own menus (Horizontal's app menu, tab menu, Vertical's
    /// menus), written as Kite's default: shows the key that command has now instead.
    static func remapHint(_ item: NSMenuItem) {
        guard !item.keyEquivalent.isEmpty else { return }
        let shown = KeyStroke(item.keyEquivalent, item.keyEquivalentModifierMask)
        let preset = self.preset
        guard let entry = all.first(where: { $0.defaults(in: preset).contains { $0?.stroke == shown } }),
              isCustomized(entry.id) else { return }
        let now = combos(entry, in: preset).compactMap { $0 }.first
        item.keyEquivalent = now?.key ?? ""
        item.keyEquivalentModifierMask = now?.modifiers ?? []
    }

    // MARK: Matching key events

    /// The key an event stands for, as menus write it: Tab, Esc, Return, Space and
    /// Delete by key code, everything else by the character it types in the current
    /// layout with only Shift applied (`BrowserWindowController.typedKey`).
    static func typedKey(_ event: NSEvent) -> String {
        switch event.keyCode {
        case 48: "\t"
        case 53: "\u{1b}"
        case 36, 76: "\r"
        case 49: " "
        case 51: "\u{8}"
        default: BrowserWindowController.typedKey(event)
        }
    }

    /// The keystrokes an event can stand for (see `MenuKeys.strokes`).
    static func strokes(for event: NSEvent) -> [KeyStroke] {
        MenuKeys.strokes(typed: typedKey(event), modifiers: event.modifierFlags.intersection(KeyStroke.relevant))
    }

    /// Whether `event` is one of `id`'s keys in the current layout.
    static func matches(_ id: String, _ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let keys = Set(combos(id).compactMap { $0?.stroke })
        return !keys.isEmpty && strokes(for: event).contains { keys.contains($0) }
    }

    private static var version = 0
    private static var handlerCache: (version: Int, preset: Interface, map: [KeyStroke: [String]])?

    /// The `handler: true` shortcuts in the current layout, by keystroke.
    private static var handlerMap: [KeyStroke: [String]] {
        let preset = self.preset
        if let cache = handlerCache, cache.version == version, cache.preset == preset { return cache.map }
        var map: [KeyStroke: [String]] = [:]
        for entry in all where entry.handler {
            for combo in combos(entry, in: preset).compactMap({ $0 }) { map[combo.stroke, default: []].append(entry.id) }
        }
        handlerCache = (version, preset, map)
        return map
    }

    /// The window-handled shortcuts `event` is (most often none): cheap, every keystroke asks.
    static func handlerIDs(for event: NSEvent) -> [String] {
        guard event.type == .keyDown else { return [] }
        let map = handlerMap
        var ids: [String] = []
        for stroke in strokes(for: event) { for id in map[stroke] ?? [] where !ids.contains(id) { ids.append(id) } }
        return ids
    }

    /// Window-handled keys of the window scope with the menu command each stands for.
    static var sharedKeys: [(KeyStroke, Selector)] {
        all.filter { $0.handler && $0.scope == .window && $0.action != nil }.flatMap { entry in
            combos(entry, in: preset).compactMap { $0 }.map { ($0.stroke, entry.action!) }
        }
    }

    /// The modifiers that must stay down for a held shortcut (the tab switcher, hold ⌘Q to
    /// quit): the primary key's, without ⇧. Empty for a key without modifiers.
    static func holdModifiers(_ id: String) -> NSEvent.ModifierFlags {
        (primary(id)?.modifiers ?? []).intersection([.command, .control, .option])
    }

    // MARK: Checking and changing keys

    /// Keys macOS keeps for itself (they never reach Kite, or do something system-wide).
    static let systemKeys: Set<KeyStroke> = Set([
        "⌘Space", "⌃Space", "⌥⌘Space", "⌃⌥Space", "⌃⌘Space", "⌘⇥", "⇧⌘⇥", "⌘`", "⇧⌘`", "⇧⌘3", "⇧⌘4", "⇧⌘5", "⇧⌘6",
        "⌃⌘Q", "⇧⌘Q", "⌥⇧⌘Q", "⌥⌘D", "⌥⌘⎋", "⌃←", "⌃→", "⌃↑", "⌃↓", "⇧⌘/", "⌥⌘8", "⌃⌥⌘8", "⌃F2", "⌃F3",
    ].compactMap { KeyCombo($0)?.stroke })

    /// Why `combo` can't be a shortcut ("" if it can).
    static func problem(with combo: KeyCombo) -> String {
        if systemKeys.contains(combo.stroke) { return "macOS uses \(combo.text)." }
        let mods = combo.modifiers
        if KeyCombo.isFunctionKey(combo.key) { return "" }
        // ⌥ alone types characters (å, ü, [ on many layouts): printable keys need ⌘ or ⌃.
        let printable = combo.key.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f && !(0xF700...0xF8FF).contains($0.value) }
        if mods.intersection([.command, .control]).isEmpty && (printable || mods.intersection([.option]).isEmpty) {
            return "Shortcuts need ⌘ or ⌃."
        }
        return ""
    }

    struct Conflict {
        /// nil: a menu item outside the registry (or one AppKit adds).
        let entry: Shortcut?
        let title: String
        let preset: Interface
    }

    /// Commands that already have a key of `id` under `proposed`, in every layout `id` has.
    static func conflicts(_ id: String, overrides proposed: [String: String]) -> [Conflict] {
        guard let entry = byID[id] else { return [] }
        var found: [Conflict] = []
        for preset in Interface.allCases {
            let mine = Set(combos(entry, in: preset, overrides: proposed).compactMap { $0?.stroke })
            guard !mine.isEmpty else { continue }
            for other in all where other.id != id && other.scope == entry.scope {
                if combos(other, in: preset, overrides: proposed).contains(where: { $0.map { mine.contains($0.stroke) } == true }) {
                    found.append(Conflict(entry: other, title: other.title, preset: preset))
                }
            }
            // Menu items Kite or AppKit made with a fixed key (Emoji & Symbols…), in this layout.
            if preset == self.preset, entry.scope == .window {
                let attached = Set(attachments.compactMap { $0.item.map(ObjectIdentifier.init) })
                for item in MenuKeys.items(in: root ?? NSApp.mainMenu) where !item.keyEquivalent.isEmpty
                    && !attached.contains(ObjectIdentifier(item)) && (!item.isHidden || item.allowsKeyEquivalentWhenHidden)
                    && !item.keyEquivalentModifierMask.contains(.function) {
                    if let stroke = KeyStroke(item: item), mine.contains(stroke) {
                        found.append(Conflict(entry: nil, title: item.title, preset: preset))
                    }
                }
            }
        }
        return found
    }

    enum Change {
        case done
        case invalid(String)
        /// Taken by other commands; `swap`: the overrides that give them this command's old key instead.
        case conflict([Conflict], swap: [String: String]?)
    }

    /// Sets `id`'s keys: `combo` alone, none (`clear`), or Kite's own (`combo` nil, not `clear`),
    /// in every layout. With `swap`, a command that has the key takes `id`'s old key in its place.
    @discardableResult
    static func change(_ id: String, to combo: KeyCombo?, clear: Bool = false, swap: Bool = false) -> Change {
        guard let entry = byID[id], !entry.locked else { return .invalid("This shortcut can’t be changed.") }
        if let combo {
            let problem = problem(with: combo)
            if !problem.isEmpty { return .invalid(problem) }
        }
        var proposed = overrides
        for key in overrideKeys(id, in: proposed) { proposed.removeValue(forKey: key) }
        if clear {
            proposed[id] = ""
        } else if let combo, !(KeyCombo.text(entry.brave) == combo.text && KeyCombo.text(entry.arc) == combo.text) {
            proposed[id] = combo.text   // (Kite's own key in every layout needs no override)
        }
        let conflicts = conflicts(id, overrides: proposed)
        if conflicts.isEmpty {
            store(proposed)
            return .done
        }
        let swapped = swapOverrides(id, conflicts: conflicts, proposed: proposed)
        if swap, let swapped {
            store(swapped)
            return .done
        }
        return .conflict(conflicts, swap: swapped)
    }

    /// `proposed` plus each colliding command taking `id`'s current key (in that layout) in the
    /// slot that collides. nil when that can't work: a fixed key, or a new collision elsewhere.
    private static func swapOverrides(_ id: String, conflicts found: [Conflict], proposed: [String: String]) -> [String: String]? {
        guard let entry = byID[id] else { return nil }
        var result = proposed
        for conflict in found {
            guard let other = conflict.entry, !other.locked else { return nil }
            let old = combos(entry, in: conflict.preset).compactMap { $0 }.first
            let mine = Set(combos(entry, in: conflict.preset, overrides: proposed).compactMap { $0?.stroke })
            var theirs = combos(other, in: conflict.preset, overrides: result)
            for (index, combo) in theirs.enumerated() where combo.map({ mine.contains($0.stroke) }) == true { theirs[index] = old }
            while let last = theirs.last, last == nil { theirs.removeLast() }
            result[other.id + "@" + conflict.preset.rawValue] = KeyCombo.text(theirs)
        }
        guard conflicts(id, overrides: result).isEmpty,
              found.allSatisfy({ conflicts($0.entry!.id, overrides: result).isEmpty }) else { return nil }
        return result
    }

    /// Replaces every override at once (Reset all, its Undo, `settings.set`); false if they
    /// don't parse or two commands would share a key.
    static func replaceAll(_ value: Any?) -> Bool {
        guard let dict = value as? [String: Any] else { return false }
        var new: [String: String] = [:]
        for (key, raw) in dict {
            guard let text = raw as? String, isValidOverride(key: key, text: text) else { return false }
            new[key] = text
        }
        let ids = Set(new.keys.map { String($0.split(separator: "@")[0]) })
        for id in ids where !conflicts(id, overrides: new).isEmpty { return false }
        store(new)
        return true
    }

    // MARK: Settings page

    /// Settings ▸ Keyboard shortcuts: every command of the current layout, by category.
    static func settingsList() -> [String: Any] {
        let preset = self.preset
        let items: [[String: Any]] = all.filter { $0.only == nil || $0.only == preset }.map { entry in
            let combo = combos(entry, in: preset).compactMap { $0 }.first
            let original = entry.defaults(in: preset).compactMap { $0 }.first
            return ["id": entry.id, "title": entry.title, "category": entry.category.rawValue,
                    "keys": combo?.text ?? "", "parts": combo?.parts ?? [],
                    "defaultKeys": original?.text ?? "", "defaultParts": original?.parts ?? [], "customized": isCustomized(entry.id), "locked": entry.locked]
        }
        return ["layout": preset.rawValue, "items": items,
                "categories": Shortcut.Category.allCases.map { ["id": $0.rawValue, "title": $0.title] }]
    }

    private static func reply(_ change: Change) -> [String: Any] {
        switch change {
        case .done: return ["ok": true]
        case .invalid(let message): return ["error": message]
        case .conflict(let conflicts, let swap):
            // Each command once; "(Horizontal layout)" only when it collides in the other layout alone.
            var titles: [String] = []
            for name in conflicts.map(\.title) where !titles.contains(where: { $0 == name || $0.hasPrefix(name + " (") }) {
                let here = conflicts.contains { $0.title == name && $0.preset == preset }
                let other = conflicts.first { $0.title == name }!.preset
                titles.append(here ? name : "\(name) (\(other.title) layout)")
            }
            return ["conflict": ["ids": conflicts.compactMap { $0.entry?.id }, "title": titles.joined(separator: " and "), "canSwap": swap != nil]]
        }
    }

    /// The settings page's `shortcuts.*` commands, only from a kite://settings page no agent drove.
    static func handle(_ cmd: String, _ args: [String: Any], webView: WKWebView?,
                       reply: @escaping @MainActor (Any?, String?) -> Void) -> Bool {
        guard cmd.hasPrefix("shortcuts.") else { return false }
        guard let webView, Settings.isSettings(webView.url), !AgentHooks.isControlled(webView) else { reply(nil, "forbidden"); return true }
        let id = args["id"] as? String ?? ""
        switch cmd {
        case "shortcuts.list":
            reply(settingsList(), nil)
        case "shortcuts.set":
            // keys: "⇧⌘T", "" (none) or null (Kite's own).
            let keys = args["keys"] as? String
            let combo = keys.flatMap { $0.isEmpty ? nil : KeyCombo($0) }
            if let keys, !keys.isEmpty, combo == nil { reply(["error": "Kite can’t use that key."], nil); return true }
            reply(self.reply(change(id, to: combo, clear: keys?.isEmpty == true, swap: args["swap"] as? Bool ?? false)), nil)
        case "shortcuts.record":
            if args["on"] as? Bool ?? true, byID[id].map({ !$0.locked }) == true {
                ShortcutRecorder.start(id: id, in: webView)
            } else {
                ShortcutRecorder.stop()
            }
            reply(true, nil)
        default:
            reply(nil, "unknown command")
        }
        return true
    }
}

extension Notification.Name {
    /// The user changed a keyboard shortcut (Settings ▸ Keyboard shortcuts).
    static let shortcutsDidChange = Notification.Name("KiteShortcutsDidChange")
}

// MARK: - Recording a shortcut

/// Settings ▸ Keyboard shortcuts records a new key natively: while it records, every
/// key press in the settings page's window comes here first (`KiteApplication.sendEvent`),
/// before Kite's own shortcuts, the menu bar or the page, so ⌘W, ⌘Q or ⌘T are recorded
/// instead of closing the tab or quitting. The page only gets the result
/// (`kite:shortcutKey`). Esc cancels, Delete removes the shortcut; a key that can't be a
/// shortcut is reported and recording goes on. Key repeats of a recorded key are dropped.
@MainActor
enum ShortcutRecorder {
    private static weak var webView: WKWebView?
    private static var id: String?
    /// The recorded key, until it is let go: its repeats go nowhere.
    private static var heldKeyCode: UInt16?
    private static var observers: [NSObjectProtocol] = []

    static var isRecording: Bool { id != nil }

    static func start(id: String, in webView: WKWebView) {
        if let old = self.id { send(["id": old, "cancel": true]) }   // (the page already moved on)
        self.id = id
        self.webView = webView
        if observers.isEmpty {
            let stop: @Sendable (Notification) -> Void = { _ in MainActor.assumeIsolated { ShortcutRecorder.stop(notify: true) } }
            observers = [NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                                                queue: .main, using: stop)]
        }
    }

    static func stop(notify: Bool = false) {
        guard let id else { return }
        if notify { send(["id": id, "cancel": true]) }
        self.id = nil
        webView = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// true: the event was a recording's and goes no further.
    static func capture(_ event: NSEvent) -> Bool {
        if let held = heldKeyCode {
            if event.keyCode == held, event.type == .keyUp { heldKeyCode = nil; return true }
            if event.keyCode == held, event.type == .keyDown, event.isARepeat { return true }
            if event.type == .keyDown, !event.isARepeat { heldKeyCode = nil }   // (its key-up got lost)
        }
        guard event.type == .keyDown, let id else { return false }
        guard let webView, let window = webView.window, webView.superview != nil else { stop(); return false }
        guard event.windowNumber == window.windowNumber || event.window === window else {
            stop(notify: true)
            return false
        }
        if event.isARepeat { return true }
        heldKeyCode = event.keyCode
        let flags = event.modifierFlags.intersection(KeyStroke.relevant)
        if flags.isEmpty && event.keyCode == 53 {   // Esc
            send(["id": id, "cancel": true])
            stop()
            return true
        }
        if flags.isEmpty && (event.keyCode == 51 || event.keyCode == 117) {   // Delete, forward delete
            send(["id": id, "clear": true])
            stop()
            return true
        }
        let typed = Shortcuts.typedKey(event)
        guard typed.count == 1 else {
            send(["id": id, "invalid": "Kite can’t use that key."])
            return true
        }
        let combo = KeyCombo(KeyStroke(typed, flags))
        let problem = Shortcuts.problem(with: combo)
        if !problem.isEmpty {
            send(["id": id, "invalid": problem, "keys": combo.text, "parts": combo.parts])
            return true
        }
        send(["id": id, "keys": combo.text, "parts": combo.parts])
        stop()
        return true
    }

    private static func send(_ detail: [String: Any]) {
        guard let webView, let data = try? JSONSerialization.data(withJSONObject: detail),
              let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("dispatchEvent(new CustomEvent('kite:shortcutKey', { detail: \(json) }))")
    }
}
