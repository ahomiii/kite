import AppKit
import WebKit

/// Trusted input for agents: NSEvents built in-process and handed straight to the
/// tab's WKWebView (`mouseDown(with:)`, `keyDown(with:)`, …). WebKit treats them as
/// real user gestures (popups, clipboard, media), yet they never go through the
/// window server, so they can't reach other apps, don't move the real pointer and
/// work while Kite is in the background.
@MainActor
enum AgentInput {
    private static var eventNumber = 0

    /// Native input needs the web view in a window (the selected tab of a window).
    static func available(_ webView: WKWebView) -> Bool {
        webView.window != nil && webView.superview != nil && !webView.isHiddenOrHasHiddenAncestor
    }

    /// CSS viewport point → window coordinates. `scale` is view points per CSS px
    /// (page zoom), measured as `bounds.width / innerWidth`.
    static func windowPoint(_ webView: WKWebView, css: CGPoint, viewportWidth: Double) -> NSPoint {
        let scale = viewportWidth > 0 ? webView.bounds.width / viewportWidth : 1
        var point = NSPoint(x: css.x * scale, y: css.y * scale)
        if !webView.isFlipped { point.y = webView.bounds.height - point.y }
        return webView.convert(point, to: nil)
    }

    private static func mouse(_ type: NSEvent.EventType, _ location: NSPoint, _ webView: WKWebView,
                              flags: NSEvent.ModifierFlags, clicks: Int) -> NSEvent? {
        eventNumber += 1
        return NSEvent.mouseEvent(with: type, location: location, modifierFlags: flags,
                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: webView.window?.windowNumber ?? 0, context: nil,
                                  eventNumber: eventNumber, clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0)
    }

    private static let simulateMove = NSSelectorFromString("_simulateMouseMove:")

    static func move(_ webView: WKWebView, to location: NSPoint, flags: NSEvent.ModifierFlags = []) {
        // WebKit's own entry for synthetic moves (SPI): reaches the page even in an
        // off-screen or inactive window, where AppKit drops mouse moves (a direct
        // mouseMoved(with:) is ignored too). Fallback: through Kite's own window.
        // In-process either way. CSS :hover also needs the window to be active
        // (headless windows are, see AgentHeadless.actsAsKey).
        guard let event = mouse(.mouseMoved, location, webView, flags: flags, clicks: 0) else { return }
        if webView.responds(to: simulateMove) { webView.perform(simulateMove, with: event) }
        else if let window = webView.window { window.sendEvent(event) } else { webView.mouseMoved(with: event) }
    }

    static func click(_ webView: WKWebView, at location: NSPoint, flags: NSEvent.ModifierFlags = [], count: Int = 1) {
        move(webView, to: location, flags: flags)
        for click in 1...max(1, min(count, 3)) {
            if let down = mouse(.leftMouseDown, location, webView, flags: flags, clicks: click) { webView.mouseDown(with: down) }
            if let up = mouse(.leftMouseUp, location, webView, flags: flags, clicks: click) { webView.mouseUp(with: up) }
        }
    }

    // MARK: Keys

    struct Key {
        var code: UInt16
        var characters: String
        var unmodified: String
        var flags: NSEvent.ModifierFlags = []
        var name: String       // DOM key name, for the JS fallback
        var domCode: String = ""
    }

    private static func fn(_ scalar: Int) -> String { String(UnicodeScalar(UInt16(scalar)).map(Character.init) ?? " ") }

    static let named: [String: Key] = {
        var keys: [String: Key] = [
            "enter": Key(code: 36, characters: "\r", unmodified: "\r", name: "Enter", domCode: "Enter"),
            "tab": Key(code: 48, characters: "\t", unmodified: "\t", name: "Tab", domCode: "Tab"),
            "space": Key(code: 49, characters: " ", unmodified: " ", name: " ", domCode: "Space"),
            "backspace": Key(code: 51, characters: "\u{7f}", unmodified: "\u{7f}", name: "Backspace", domCode: "Backspace"),
            "escape": Key(code: 53, characters: "\u{1b}", unmodified: "\u{1b}", name: "Escape", domCode: "Escape"),
            "delete": Key(code: 117, characters: fn(NSDeleteFunctionKey), unmodified: fn(NSDeleteFunctionKey), flags: .function, name: "Delete", domCode: "Delete"),
            "arrowleft": Key(code: 123, characters: fn(NSLeftArrowFunctionKey), unmodified: fn(NSLeftArrowFunctionKey), flags: [.function, .numericPad], name: "ArrowLeft", domCode: "ArrowLeft"),
            "arrowright": Key(code: 124, characters: fn(NSRightArrowFunctionKey), unmodified: fn(NSRightArrowFunctionKey), flags: [.function, .numericPad], name: "ArrowRight", domCode: "ArrowRight"),
            "arrowdown": Key(code: 125, characters: fn(NSDownArrowFunctionKey), unmodified: fn(NSDownArrowFunctionKey), flags: [.function, .numericPad], name: "ArrowDown", domCode: "ArrowDown"),
            "arrowup": Key(code: 126, characters: fn(NSUpArrowFunctionKey), unmodified: fn(NSUpArrowFunctionKey), flags: [.function, .numericPad], name: "ArrowUp", domCode: "ArrowUp"),
            "home": Key(code: 115, characters: fn(NSHomeFunctionKey), unmodified: fn(NSHomeFunctionKey), flags: .function, name: "Home", domCode: "Home"),
            "end": Key(code: 119, characters: fn(NSEndFunctionKey), unmodified: fn(NSEndFunctionKey), flags: .function, name: "End", domCode: "End"),
            "pageup": Key(code: 116, characters: fn(NSPageUpFunctionKey), unmodified: fn(NSPageUpFunctionKey), flags: .function, name: "PageUp", domCode: "PageUp"),
            "pagedown": Key(code: 121, characters: fn(NSPageDownFunctionKey), unmodified: fn(NSPageDownFunctionKey), flags: .function, name: "PageDown", domCode: "PageDown"),
        ]
        let fCodes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in fCodes.enumerated() {
            let c = fn(NSF1FunctionKey + i)
            keys["f\(i + 1)"] = Key(code: code, characters: c, unmodified: c, flags: .function, name: "F\(i + 1)", domCode: "F\(i + 1)")
        }
        for (alias, target) in ["return": "enter", "esc": "escape", "left": "arrowleft", "right": "arrowright",
                                "up": "arrowup", "down": "arrowdown", "del": "delete", " ": "space"] {
            keys[alias] = keys[target]
        }
        return keys
    }()

    /// ANSI key codes for the shortcut letters (layout-independent use only:
    /// with ⌘/⌃, AppKit and WebKit match on the characters).
    private static let letterCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    /// Parses "Enter", "a", "cmd+a", "Control+Shift+K", "Meta+ArrowLeft".
    static func parse(_ text: String, modifiers: [String]) -> Key? {
        var parts = text.count > 1 && text.contains("+") ? text.split(separator: "+").map(String.init) : [text]
        if text.hasSuffix("++") { parts = Array(parts.dropLast()) + ["+"] }
        guard let keyName = parts.last else { return nil }
        var flags: NSEvent.ModifierFlags = []
        for modifier in parts.dropLast() + modifiers {
            switch modifier.lowercased() {
            case "cmd", "command", "meta", "⌘": flags.insert(.command)
            case "ctrl", "control", "⌃": flags.insert(.control)
            case "alt", "option", "opt", "⌥": flags.insert(.option)
            case "shift", "⇧": flags.insert(.shift)
            default: break
            }
        }
        var key: Key
        if let named = named[keyName.lowercased()] {
            key = named
        } else if keyName.count == 1, let char = keyName.first {
            let lower = Character(char.lowercased())
            key = Key(code: letterCodes[lower] ?? 0, characters: String(char), unmodified: String(lower), name: String(char),
                      domCode: char.isLetter ? "Key" + char.uppercased() : "")
            if char.isUppercase { flags.insert(.shift) }
        } else {
            return nil
        }
        key.flags.formUnion(flags)
        if flags.contains(.shift), key.characters.count == 1, key.characters.first?.isLetter == true {
            key.characters = key.characters.uppercased()
        }
        return key
    }

    static func press(_ webView: WKWebView, _ key: Key) {
        // ⌘-editing shortcuts go to the responder actions WKWebView implements;
        // they're menu key equivalents, not something the page receives as text.
        if key.flags.contains(.command), !key.flags.contains(.control), !key.flags.contains(.option) {
            let actions: [String: Selector] = ["a": #selector(NSText.selectAll(_:)), "c": #selector(NSText.copy(_:)),
                                               "x": #selector(NSText.cut(_:)), "v": #selector(NSText.paste(_:)),
                                               "z": key.flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))]
            if let action = actions[key.unmodified], webView.responds(to: action) {
                send(webView, key, type: .keyDown, performEquivalent: true)
                NSApp.sendAction(action, to: webView, from: nil)
                send(webView, key, type: .keyUp)
                return
            }
        }
        send(webView, key, type: .keyDown)
        send(webView, key, type: .keyUp)
    }

    /// Key events agents synthesized lately. WebKit re-sends a key the page didn't use
    /// through NSApp (menu shortcuts): Edit ▸ Undo checks `isSynthesized` so an agent's
    /// ⌘Z never undoes the user's browser actions.
    private static var synthesized: [NSEvent] = []

    #if DEBUG
    static var lastSynthesizedKeyDown: NSEvent? { synthesized.last { $0.type == .keyDown } }
    #endif

    static func isSynthesized(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown || event.type == .keyUp else { return false }
        // The same object (WebKit re-sends it), or a copy of it (same key, same moment).
        return synthesized.contains { $0 === event || (abs($0.timestamp - event.timestamp) < 1e-6 && $0.keyCode == event.keyCode) }
    }

    /// An agent's key event is being handled right now (sent to the page, or re-sent by
    /// WebKit through `KiteApplication.sendEvent` to the menu bar).
    private(set) static var isDispatching = false

    /// Runs `body` (the dispatch of `event`) marked as agent input when it is.
    static func dispatch(_ event: NSEvent, _ body: () -> Void) {
        guard !isDispatching, isSynthesized(event) else { return body() }
        isDispatching = true
        defer { isDispatching = false }
        body()
    }

    /// Edit ▸ Undo / Redo: whether the keystroke behind it is an agent's.
    static var isAgentKeystroke: Bool { isDispatching || isSynthesized(NSApp.currentEvent) }

    private static func send(_ webView: WKWebView, _ key: Key, type: NSEvent.EventType, performEquivalent: Bool = false) {
        let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.flags,
                                     timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: webView.window?.windowNumber ?? 0, context: nil,
                                     characters: key.characters, charactersIgnoringModifiers: key.unmodified,
                                     isARepeat: false, keyCode: key.code)
        guard let event else { return }
        synthesized.append(event)
        if synthesized.count > 16 { synthesized.removeFirst() }
        let wasDispatching = isDispatching
        isDispatching = true
        defer { isDispatching = wasDispatching }
        if type == .keyDown {
            if performEquivalent { _ = webView.performKeyEquivalent(with: event) } else { webView.keyDown(with: event) }
        } else {
            webView.keyUp(with: event)
        }
    }

    /// Types text into the focused element. Text goes through WKWebView's
    /// NSTextInputClient (`insertText`), the path IMEs, dictation and the emoji
    /// picker use: trusted `beforeinput`/`input` events, independent of the
    /// user's keyboard layout. Newlines and tabs are real key presses.
    static func type(_ webView: WKWebView, _ text: String) {
        var run = ""
        func flush() {
            guard !run.isEmpty else { return }
            webView.insertText(run)
            run = ""
        }
        for char in text {
            if char == "\n" || char == "\r" { flush(); press(webView, named["enter"]!) }
            else if char == "\t" { flush(); press(webView, named["tab"]!) }
            else { run.append(char) }
        }
        flush()
    }
}
