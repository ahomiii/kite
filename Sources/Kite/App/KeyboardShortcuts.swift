import AppKit

/// A shortcut as the menu bar sees it, normalized to the US layout's unshifted
/// key plus explicit modifiers: ⌘{ and ⇧⌘[ are the same keystroke, ⌘T (capital)
/// is ⇧⌘T. Used to find the menu item an event means, to rewrite non-US
/// keystrokes (`KeyLayoutFallback`), to check that no two commands share a key,
/// and to show shortcuts (`MenuKeys.display`).
struct KeyStroke: Hashable, CustomStringConvertible {
    let key: String
    private let modifierBits: UInt
    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierBits) }

    static let relevant: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    init(_ key: String, _ modifiers: NSEvent.ModifierFlags) {
        var modifiers = modifiers.intersection(Self.relevant)
        var key = Self.canonical(key)
        if key.count == 1, let base = Self.unshifted[key] {
            key = base
            modifiers.insert(.shift)
        } else if key.count == 1, key.lowercased() != key {
            key = key.lowercased()
            modifiers.insert(.shift)
        }
        self.key = key
        self.modifierBits = modifiers.rawValue
    }

    init?(item: NSMenuItem) {
        guard !item.keyEquivalent.isEmpty else { return nil }
        self.init(item.keyEquivalent, item.keyEquivalentModifierMask)
    }

    /// Characters AppKit reports differently from the ones menu items use.
    private static func canonical(_ key: String) -> String {
        switch key {
        case "\u{19}": "\t"          // ⇧Tab arrives as backtab
        case "\u{7f}": "\u{8}"       // the Delete key types DEL; menus use backspace
        case "\u{3}": "\r"           // keypad Enter
        case "−": "-"                // a minus sign some layouts type
        default: key
        }
    }

    /// US-layout shifted characters → (unshifted key). Menu key equivalents are
    /// defined in these terms, whatever layout the user types with.
    static let unshifted: [String: String] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    var description: String { MenuKeys.display(self) }
}

@MainActor
enum MenuKeys {
    /// Every leaf item of `menu` (lazily built menus excluded: their items come
    /// and go; the keys they show are handled by `sharedStrokes`).
    static func items(in menu: NSMenu?) -> [NSMenuItem] {
        (menu?.items ?? []).flatMap { item -> [NSMenuItem] in
            if let sub = item.submenu { return sub is LazyMenu ? [] : items(in: sub) }
            return [item]
        }
    }

    /// Shortcuts the window handles before the menu bar (`handleSharedKeyEquivalent`),
    /// with the menu command each stands for: they count as taken (`Shortcuts`, `handler: true`).
    static var sharedKeys: [(KeyStroke, Selector)] { Shortcuts.sharedKeys }

    static var sharedStrokes: [KeyStroke] { sharedKeys.map(\.0) }

    /// The menu item a key event means, the way NSMenu matches it: by the typed
    /// character, allowing ⇧ when the character needs it on the user's layout
    /// (Hungarian ⇧3 types "+": ⌘+). Hidden items count only if they take keys.
    static func item(for event: NSEvent, in menu: NSMenu? = nil) -> NSMenuItem? {
        guard let typed = event.charactersIgnoringModifiers, !typed.isEmpty else { return nil }
        return item(typed: typed, modifiers: event.modifierFlags, in: menu)
    }

    static func item(typed: String, modifiers: NSEvent.ModifierFlags, in menu: NSMenu? = nil) -> NSMenuItem? {
        let keyed = items(in: menu ?? NSApp.mainMenu).compactMap { item -> (KeyStroke, NSMenuItem)? in
            guard !item.keyEquivalent.isEmpty, !item.isHidden || item.allowsKeyEquivalentWhenHidden,
                  let stroke = KeyStroke(item: item) else { return nil }
            return (stroke, item)
        }
        // The exact keystroke first (⌃⇧⇥ is Previous Tab, not ⌃⇥ typed with ⇧).
        for candidate in strokes(typed: typed, modifiers: modifiers) {
            if let match = keyed.first(where: { $0.0 == candidate }) { return match.1 }
        }
        return nil
    }

    /// Whether `typed` + `modifiers` is one of the shortcuts the window handles itself.
    static func isSharedStroke(typed: String, modifiers: NSEvent.ModifierFlags) -> Bool {
        let candidates = strokes(typed: typed, modifiers: modifiers)
        return sharedStrokes.contains { candidates.contains($0) } || candidates.contains(KeyStroke("\t", [.control]))
            || candidates.contains(KeyStroke("\t", [.control, .shift]))
    }

    /// The keystrokes a typed character can stand for: itself, and without ⇧
    /// when ⇧ only produced the character (not a letter).
    static func strokes(typed: String, modifiers: NSEvent.ModifierFlags) -> [KeyStroke] {
        var result = [KeyStroke(typed, modifiers)]
        let isLetter = typed.count == 1 && typed.lowercased() != typed.uppercased()
        if modifiers.contains(.shift), !isLetter { result.append(KeyStroke(typed, modifiers.subtracting(.shift))) }
        return result
    }

    /// "⇧⌘T"-style text for a keystroke (Apple's modifier order).
    nonisolated static func display(_ stroke: KeyStroke) -> String { display(key: stroke.key, modifiers: stroke.modifiers) }

    /// The text a menu shows for a key equivalent (⌘+ stays ⌘+, not ⇧⌘=).
    nonisolated static func display(key: String, modifiers: NSEvent.ModifierFlags) -> String {
        var modifiers = modifiers
        if key.count == 1, key.lowercased() != key { modifiers.insert(.shift) }
        let stroke = (key: key, modifiers: modifiers)
        var text = modifiers.contains(.function) && modifiers.intersection(KeyStroke.relevant).isEmpty ? "fn " : ""
        if stroke.modifiers.contains(.control) { text += "⌃" }
        if stroke.modifiers.contains(.option) { text += "⌥" }
        if stroke.modifiers.contains(.shift) { text += "⇧" }
        if stroke.modifiers.contains(.command) { text += "⌘" }
        return text + (KeyCombo.glyphs[stroke.key] ?? stroke.key.uppercased())
    }

    /// The shortcut the menu bar shows for `action` right now ("" if none): the
    /// command bar and other lists show the same keys as the menus, per preset.
    static func shortcut(for action: Selector, tag: Int? = nil) -> String {
        // Visible items first; AppKit's own Globe-key (fn) variants last.
        let candidates = items(in: NSApp.mainMenu).filter {
            $0.action == action && !$0.keyEquivalent.isEmpty && !$0.isHidden && (tag == nil || $0.tag == tag)
        }
        let item = candidates.first { !$0.keyEquivalentModifierMask.intersection(KeyStroke.relevant).isEmpty } ?? candidates.first
        return item.map { display(key: $0.keyEquivalent, modifiers: $0.keyEquivalentModifierMask) } ?? ""
    }

    /// Commands a web page never gets first (Chromium's reserved accelerators):
    /// a page can't keep the user from opening or closing tabs and windows,
    /// switching tabs or quitting, even with a text field or editor focused.
    static let reservedActions: Set<Selector> = [
        #selector(BrowserWindowController.newTab(_:)),
        #selector(BrowserWindowController.closeTab(_:)),
        #selector(BrowserWindowController.reopenClosedTab(_:)),
        #selector(BrowserWindowController.nextTab(_:)),
        #selector(BrowserWindowController.previousTab(_:)),
        #selector(AppDelegate.newWindow(_:)),
        #selector(AppDelegate.newPrivateWindow(_:)),
        #selector(NSWindow.performClose(_:)),
        #selector(AppDelegate.quitKite(_:)),
        #selector(NSApplication.terminate(_:)),
    ]

    /// Reserved only while the page loads: WebKit turns ⌘. into a cancel the
    /// page swallows, so Stop must not wait for the page.
    static let reservedWhileLoading: Set<Selector> = [#selector(BrowserWindowController.stopLoading(_:))]

    /// Runs `item` the way the menu bar would for `event`: validated by its
    /// target in the responder chain, then sent. For shortcuts Kite matches itself.
    static func perform(_ item: NSMenuItem, for event: NSEvent) -> Bool {
        guard let action = item.action, let target = NSApp.target(forAction: action, to: item.target, from: item) else { return false }
        if let validator = target as? NSMenuItemValidation, !validator.validateMenuItem(item) { return false }
        return NSApp.sendAction(action, to: target, from: item)
    }

    /// Turns off macOS's automatic key-equivalent remapping for non-US layouts:
    /// Kite maps those keystrokes itself (`KeyLayoutFallback`), so what the menu
    /// shows and what matches stays the same on every layout.
    static func disableAutomaticLocalization(_ menu: NSMenu?) {
        for item in menu?.items ?? [] {
            item.allowsAutomaticKeyEquivalentLocalization = false
            if let sub = item.submenu { disableAutomaticLocalization(sub) }
        }
    }
}

/// Shortcuts on non-US keyboard layouts, the way Safari and Chrome make them work.
///
/// Menu key equivalents are US characters; many layouts can't type them without
/// ⌥ (Hungarian: [ is ⌥8, ` is ⌥ű; German: [ is ⌥5) or put other letters on those
/// keys (Hungarian ő/ú where US has [ ]). A keystroke that matches no command as
/// typed is retried, in order, as:
///   1. the US key at the same physical position (Hungarian ⌘ő → ⌘[, ⌘⇧ű → ⇧⌘\,
///      French ⌘& → ⌘1), digits and punctuation only, never letters;
///   2. the character it types with ⌥, without the ⌥ (Hungarian ⌘⌥8 types "[" → ⌘[).
/// If one of them is a command, the event is rewritten to exactly that menu
/// item's keystroke before anything sees it, so the page, the menus and the
/// window's own handlers all treat it as that shortcut. Keystrokes that already
/// mean something (⌘+ via Hungarian ⇧3, ⌘- …) are left alone.
@MainActor
enum KeyLayoutFallback {
    /// keyCode → (unshifted, shifted) on the US (ANSI) layout.
    static let usKeys: [UInt16: (String, String)] = [
        18: ("1", "!"), 19: ("2", "@"), 20: ("3", "#"), 21: ("4", "$"), 23: ("5", "%"), 22: ("6", "^"),
        26: ("7", "&"), 28: ("8", "*"), 25: ("9", "("), 29: ("0", ")"), 27: ("-", "_"), 24: ("=", "+"),
        33: ("[", "{"), 30: ("]", "}"), 42: ("\\", "|"), 41: (";", ":"), 39: ("'", "\""), 43: (",", "<"),
        47: (".", ">"), 44: ("/", "?"), 50: ("`", "~"),
    ]

    /// The last rewritten event (`TabSwitcher.typedKey` reads its characters
    /// instead of re-translating the key code with the user's layout).
    private(set) static var lastRewritten: NSEvent?

    static func isRewritten(_ event: NSEvent) -> Bool { lastRewritten === event }

    static func rewrite(_ event: NSEvent) -> NSEvent? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection(KeyStroke.relevant)
        guard !flags.intersection([.command, .control]).isEmpty, let us = usKeys[event.keyCode],
              let typed = event.charactersIgnoringModifiers, !typed.isEmpty else { return nil }
        let usTyped = flags.contains(.shift) ? us.1 : us.0
        // Already a command: nothing to do.
        if MenuKeys.item(typed: typed, modifiers: flags) != nil || MenuKeys.isSharedStroke(typed: typed, modifiers: flags) {
            return nil
        }
        var candidates: [(String, NSEvent.ModifierFlags)] = typed == usTyped ? [] : [(usTyped, flags)]
        if flags.contains(.option), let withOption = event.characters, withOption.count == 1,
           let scalar = withOption.unicodeScalars.first, scalar.isASCII, !CharacterSet.alphanumerics.contains(scalar),
           scalar.value > 0x20, scalar.value < 0x7f {
            candidates.append((withOption, flags.subtracting(.option)))
        }
        for (character, modifiers) in candidates {
            let stroke: (String, NSEvent.ModifierFlags)
            if let item = MenuKeys.item(typed: character, modifiers: modifiers) {
                stroke = (item.keyEquivalent, item.keyEquivalentModifierMask)
            } else if MenuKeys.isSharedStroke(typed: character, modifiers: modifiers) {
                let normalized = KeyStroke(character, modifiers)
                stroke = (normalized.key, normalized.modifiers)
            } else {
                continue
            }
            let extra = event.modifierFlags.subtracting(KeyStroke.relevant)
            guard let rewritten = NSEvent.keyEvent(with: .keyDown, location: event.locationInWindow,
                                                   modifierFlags: stroke.1.union(extra), timestamp: event.timestamp,
                                                   windowNumber: event.windowNumber, context: nil, characters: stroke.0,
                                                   charactersIgnoringModifiers: stroke.0, isARepeat: event.isARepeat,
                                                   keyCode: event.keyCode) else { return nil }
            lastRewritten = rewritten
            return rewritten
        }
        return nil
    }
}
