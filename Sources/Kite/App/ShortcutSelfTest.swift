#if DEBUG
import AppKit
import Carbon.HIToolbox
import WebKit

/// Debug-only end-to-end check of every keyboard shortcut in every preset.
///
/// Keystrokes are real NSEvents posted to Kite's own event queue (never to
/// other apps), so they take the path a typed key takes: local monitors, the
/// window's `performKeyEquivalent:` (the page gets first crack, WebKit hands
/// back what it doesn't use), the menu bar, then `keyDown:`. Kite isn't active
/// in background test mode, so `KiteApplication.testKeyWindow` stands in for the
/// key window. Each shortcut is pressed with the focus in the page, a page text
/// field, a contenteditable editor, a Docs-like page, a page that swallows
/// every key, a PDF, the address field, the find bar, the command bar, a split
/// pane, the Peek, page fullscreen, a private window, a non-browser window and
/// with no window open, and on Hungarian / German / French layouts; mouse
/// buttons 4/5, ⌘-/⇧⌘-/middle-/⌥-click and ⌘Q hold-to-quit are checked too.
/// Commands that open modal panels or system windows (print, save, inspector…)
/// are checked up to the menu item they reach (`probe`).
///
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -agentAPIEnabled NO -KiteShortcutSelfTest YES
/// Prints "SHORTCUT SELFTEST <preset>: n passed, m failed" per preset, then the total, and quits.
@MainActor
enum ShortcutSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteShortcutSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app)
            await runner.run()
            for (preset, passed, failed) in runner.perPreset {
                print("SHORTCUT SELFTEST \(preset): \(passed) passed, \(failed) failed")
            }
            print("SHORTCUT SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    /// Stands in for a menu item's action (`Runner.probe`).
    final class Probe: NSObject, NSMenuItemValidation {
        var fired = 0
        @objc func fire(_ sender: Any?) { fired += 1 }
        func validateMenuItem(_ item: NSMenuItem) -> Bool { true }
    }

    struct Key {
        /// The US characters (menu lookups); a `hardware` key's events get theirs from the current layout.
        var chars: String
        var ignoring: String
        var code: UInt16
        var flags: NSEvent.ModifierFlags
        var label: String
        /// Made like the window server's events (CGEvent → NSEvent): AppKit derives the
        /// characters from the key code and the current layout, and matches menus that way.
        var hardware = false
    }

    @MainActor final class Runner {
        let app: AppDelegate
        var server: SelfTestHTTPServer!
        var base = ""
        var passed = 0
        var failed = 0
        var perPreset: [(String, Int, Int)] = []
        var preset: Interface = .brave
        var controller: BrowserWindowController!
        var model: BrowserModel { controller.model }
        var window: NSWindow { controller.window! }
        var kite: KiteApplication { NSApp as! KiteApplication }
        let probeTarget = Probe()
        var focusLabel = ""

        init(_ app: AppDelegate) { self.app = app }

        // MARK: Basics

        func check(_ condition: Bool, _ name: String) {
            let label = focusLabel.isEmpty ? name : "[\(focusLabel)] \(name)"
            if condition { passed += 1; print("  ok   \(label)") } else { failed += 1; print("  FAIL [\(preset.rawValue)] \(label)") }
            if let last = perPreset.indices.last {
                if condition { perPreset[last].1 += 1 } else { perPreset[last].2 += 1 }
            }
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        /// Waits until `condition` holds (polling, test only).
        func until(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if condition() { return true }
                await sleep(0.03)
            }
            return condition()
        }

        func js(_ webView: WKWebView?, _ body: String) async -> String {
            guard let webView else { return "no web view" }
            do { return "\(try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) ?? "nil")" }
            catch { return "error: \(error.localizedDescription)" }
        }

        func url(_ path: String) -> URL { URL(string: base + path)! }

        // MARK: Keys

        static let usCodes: [String: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
            "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
            "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
            "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "\t": 48, " ": 49, "`": 50, "\u{8}": 51, "\u{1b}": 53, "\r": 36,
            left: 123, right: 124, down: 125, up: 126, pageUp: 116, pageDown: 121,
        ]
        static let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!), right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        static let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        static let pageUp = String(UnicodeScalar(NSPageUpFunctionKey)!), pageDown = String(UnicodeScalar(NSPageDownFunctionKey)!)

        /// The key codes of the letters on the current layout (QWERTZ puts y and z elsewhere).
        static let letterCodes: [String: UInt16] = {
            var codes: [String: UInt16] = [:]
            guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return codes }
            let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
                for code in UInt16(0)..<UInt16(51) {
                    var dead: UInt32 = 0, length = 0
                    var buffer = [UniChar](repeating: 0, count: 4)
                    UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), UInt32(LMGetKbdType()),
                                   OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &buffer)
                    let char = String(utf16CodeUnits: buffer, count: length).lowercased()
                    if char.count == 1, ("a"..."z").contains(char), codes[char] == nil { codes[char] = code }
                }
            }
            return codes
        }()

        static var currentLayoutID: String {
            guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return "" }
            return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
        }

        /// A keystroke on the physical key that types `key` on a US keyboard (the
        /// letter's own key on the current layout), made like a real one.
        static func key(_ key: String, _ flags: NSEvent.ModifierFlags = [.command]) -> Key {
            var made = usKey(key, flags)
            if let code = letterCodes[key.lowercased()] { made.code = code }
            made.hardware = true
            return made
        }

        static func usKey(_ key: String, _ flags: NSEvent.ModifierFlags = [.command]) -> Key {
            var typed = key
            if flags.contains(.shift) {
                if key == "\t" { typed = "\u{19}" }
                else if let shifted = KeyStroke.unshifted.first(where: { $0.value == key })?.key { typed = shifted }
                else { typed = key.uppercased() }
            }
            if key == "\u{8}" { typed = "\u{7f}" }
            var flags = flags
            if [left, right, up, down].contains(key) { flags.formUnion([.function, .numericPad]) }
            if [pageUp, pageDown].contains(key) { flags.insert(.function) }
            let label = MenuKeys.display(KeyStroke(key, flags))
            return Key(chars: typed, ignoring: typed, code: usCodes[key] ?? 0, flags: flags, label: label)
        }

        /// A keystroke on another layout (`com.apple.keylayout.<name>`), with the
        /// characters AppKit would report (⌘ selects the layout's command keymap).
        static func layoutKey(_ layout: String, code: UInt16, _ flags: NSEvent.ModifierFlags, label: String) -> Key? {
            let filter = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(layout)"] as CFDictionary
            guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
                  let source = list.first, let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
            let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
            func translate(_ modifiers: UInt32) -> String {
                data.withUnsafeBytes { raw -> String in
                    guard let base = raw.baseAddress else { return "" }
                    let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
                    var dead: UInt32 = 0, length = 0
                    var buffer = [UniChar](repeating: 0, count: 4)
                    UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), (modifiers >> 8) & 0xFF, UInt32(LMGetKbdType()),
                                   OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &buffer)
                    return String(utf16CodeUnits: buffer, count: length)
                }
            }
            var withModifiers: UInt32 = flags.contains(.command) ? UInt32(cmdKey) : 0
            if flags.contains(.shift) { withModifiers |= UInt32(shiftKey) }
            if flags.contains(.option) { withModifiers |= UInt32(optionKey) }
            if flags.contains(.control) { withModifiers |= UInt32(controlKey) }
            let chars = translate(withModifiers)
            let ignoring = translate(flags.contains(.shift) ? UInt32(shiftKey) : 0)
            // On the current layout the real thing can be made; others are simulated.
            let hardware = currentLayoutID == "com.apple.keylayout.\(layout)"
            return Key(chars: chars, ignoring: ignoring, code: code, flags: flags,
                       label: "\(layout)\(hardware ? "" : " (simulated)") \(label)", hardware: hardware)
        }

        /// Posts the keystroke to Kite's event queue with `target` as the key window.
        func press(_ key: Key, in target: NSWindow?, settle: Double = 0.12, hold: Double = 0) async {
            kite.testKeyWindow = target
            let number = target?.windowNumber ?? 0
            func event(_ type: NSEvent.EventType, repeat isRepeat: Bool = false) -> NSEvent {
                if key.hardware {
                    let cg = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: type == .keyDown)!
                    var flags: CGEventFlags = []
                    if key.flags.contains(.command) { flags.insert(.maskCommand) }
                    if key.flags.contains(.shift) { flags.insert(.maskShift) }
                    if key.flags.contains(.option) { flags.insert(.maskAlternate) }
                    if key.flags.contains(.control) { flags.insert(.maskControl) }
                    if key.flags.contains(.function) { flags.insert(.maskSecondaryFn) }
                    if key.flags.contains(.numericPad) { flags.insert(.maskNumericPad) }
                    cg.flags = flags
                    if isRepeat { cg.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                    // The window the event is for, as the window server sets it (field 51).
                    if let target { cg.setIntegerValueField(Self.windowNumberField, value: Int64(target.windowNumber)) }
                    return NSEvent(cgEvent: cg)!
                }
                return NSEvent.keyEvent(with: type, location: .zero, modifierFlags: key.flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                 windowNumber: number, context: nil, characters: key.chars, charactersIgnoringModifiers: key.ignoring,
                                 isARepeat: isRepeat, keyCode: key.code)!
            }
            NSApp.postEvent(event(.keyDown), atStart: false)
            if hold > 0 {
                var held = 0.0
                await sleep(0.3)
                while held < hold {
                    NSApp.postEvent(event(.keyDown, repeat: true), atStart: false)
                    await sleep(0.1)
                    held += 0.1
                }
            }
            NSApp.postEvent(event(.keyUp), atStart: false)
            await sleep(settle)
        }

        func press(_ key: String, _ flags: NSEvent.ModifierFlags = [.command], settle: Double = 0.12) async {
            await press(Self.key(key, flags), in: window, settle: settle)
        }

        /// The layout's keys for shortcut `id` (`Shortcuts`), as pressable keystrokes.
        func shortcutKeys(_ id: String) -> [Key] {
            Shortcuts.combos(id).compactMap { $0 }.map { Self.key($0.stroke.key, $0.stroke.modifiers) }
        }

        /// Presses `key` and checks it reaches the menu item for `action`, with the
        /// real handler enabling it, without running it (modal panels, system windows).
        @discardableResult
        func probe(_ key: Key, _ action: Selector, _ name: String, in target: NSWindow? = nil) async -> Bool {
            let target = target ?? window
            kite.testKeyWindow = target
            guard let item = MenuKeys.item(typed: key.ignoring, modifiers: key.flags), item.action == action else {
                check(false, "\(key.label) → \(name): no menu item (found \(MenuKeys.item(typed: key.ignoring, modifiers: key.flags)?.title ?? "none"))")
                return false
            }
            let handler = NSApp.target(forAction: action, to: item.target, from: item)
            let enabled = handler != nil && ((handler as? NSMenuItemValidation)?.validateMenuItem(item) ?? true)
            let (savedTarget, savedAction) = (item.target, item.action)
            item.target = probeTarget
            item.action = #selector(Probe.fire(_:))
            let before = probeTarget.fired
            await press(key, in: target, settle: 0)
            let fired = await until(2) { probeTarget.fired > before }
            item.target = savedTarget
            item.action = savedAction
            check(enabled && fired, "\(key.label) → \(name)\(enabled ? "" : " (disabled)")")
            return enabled && fired
        }

        // MARK: Pages

        nonisolated static func page(_ name: String, script: String = "") -> String {
            """
            <!doctype html><html><head><meta charset=utf-8><title>\(name)</title></head>
            <body style="height:5000px;margin:0;font:16px -apple-system">
            <h1 id=top>\(name)</h1><p id=para>Lorem ipsum kite findme dolor</p>
            <input id=field value="text"> <div id=editor contenteditable style="border:1px solid">edit me</div>
            <p><a id=link href="/page/\(name)-next">next</a> <a id=blank href="/page/\(name)-blank" target=_blank>blank</a>
            <a id=dl href="/hang/\(name).bin">dl</a></p>
            <p id=bottom style="position:absolute;top:4500px">bottom text</p>
            <script>window.keys = []; addEventListener('keydown', e => keys.push((e.metaKey ? 'M' : '') + (e.ctrlKey ? 'C' : '') + e.key), true);
            window.clicks = []; for (const t of ['mousedown', 'click', 'auxclick']) addEventListener(t, e => clicks.push(t + e.button + (e.metaKey ? 'M' : '') + (e.altKey ? 'A' : '') + '@' + (e.target.id || e.target.localName)), true);
            \(script)</script></body></html>
            """
        }

        func startServer() async -> Bool {
            let pdf: Data = {
                let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 500))
                view.string = "Kite PDF page"
                return view.dataWithPDF(inside: view.bounds)
            }()
            let docs = "addEventListener('keydown', e => { if (e.metaKey && 'biuk'.includes(e.key)) e.preventDefault() }, true);"
            let swallow = "addEventListener('keydown', e => e.preventDefault(), true);"
            guard let server = try? SelfTestHTTPServer(route: { path in
                var response = SelfTestHTTPServer.Response()
                if path.hasPrefix("/page/") {
                    response.body = Data(Self.page(String(path.dropFirst(6))).utf8)
                } else if path == "/docs" {
                    response.body = Data(Self.page("docs", script: docs).utf8)
                } else if path == "/video" {
                    // F for full screen video (RealLaunchProbe).
                    response.body = Data(Self.page("video", script: "document.body.insertAdjacentHTML('afterbegin', '<div id=player style=\\'width:480px;height:270px;background:#222\\'><video id=v style=\\'width:100%;height:100%\\'></video></div>')").utf8)
                } else if path == "/swallow" {
                    response.body = Data(Self.page("swallow", script: swallow).utf8)
                } else if path.hasPrefix("/slow") {
                    response.body = Data(Self.page("slow").utf8)
                    response.delay = 8
                } else if path.hasPrefix("/hang") {
                    response.delay = nil
                } else if path == "/doc.pdf" {
                    response.type = "application/pdf"
                    response.body = pdf
                } else {
                    response.status = "404 Not Found"
                }
                return response
            }) else { return false }
            self.server = server
            let port = await server.start()
            base = "http://127.0.0.1:\(port)"
            return port != 0
        }

        /// A tab showing `path`, selected and loaded.
        @discardableResult
        func open(_ path: String, in controller: BrowserWindowController? = nil, select: Bool = true) async -> Tab {
            let controller = controller ?? self.controller!
            let tab = controller.model.newTab(url: url(path), select: select)
            let webView = tab.makeWebView()
            _ = await until(5) { !tab.isLoading && webView.url?.path == URL(string: path, relativeTo: URL(string: base))?.path }
            await sleep(0.05)
            return tab
        }

        func navigate(_ tab: Tab, _ path: String) async {
            tab.load(url(path))
            _ = await until(5) { !tab.isLoading && tab.webView?.url?.path == path }
            await sleep(0.05)
        }

        /// Puts the focus in `tab`'s page (and on `element` in it).
        func focusPage(_ tab: Tab, element: String? = nil) async {
            if model.selectedTab !== tab, model.contains(tab) { model.select(tab) }
            await sleep(0.05)
            window.makeFirstResponder(tab.webView)
            let id = element ?? ""
            _ = await js(tab.webView, id.isEmpty
                ? "document.activeElement && document.activeElement.blur(); window.getSelection().removeAllRanges(); return 1"
                : "document.getElementById('\(id)').focus(); return document.activeElement.id")
            await sleep(0.03)
        }

        var addressFocused: Bool { Self.addressFocused(in: controller) }

        /// The address field has the focus (Arc: its command bar, which stands in for one).
        static func addressFocused(in controller: BrowserWindowController) -> Bool {
            if Preferences.shared.interface.newTabOpensCommandBar { return controller.commandBarView != nil }
            guard let window = controller.window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
                  let field = editor.delegate as? NSView, controller.commandBarView == nil else { return false }
            return field.window === window && !field.isDescendant(of: controller.webContainer)
        }

        func resetFocusState() {
            controller.dismissCommandBar(restoreFocus: false)
            controller.finishSwitcher(commit: false)
            controller.closePeek(animated: false)
        }

        // MARK: Run

        func run() async {
            print("Shortcut self-test")
            guard await startServer() else { check(false, "test server starts"); return }
            QuitConfirmation.shared.terminate = { [weak self] in self?.terminated += 1 }
            Preferences.shared.searchSuggestions = false
            // -KiteShortcutPresets arc: only those presets (quicker runs).
            let only = LaunchArguments.string("KiteShortcutPresets")?.split(separator: ",").compactMap { Interface(named: String($0)) }
            for preset in Interface.allCases where only?.contains(preset) ?? true {
                self.preset = preset
                perPreset.append((preset.title, 0, 0))
                print("- \(preset.title)")
                Preferences.shared.interface = preset
                await sleep(0.3)
                await setUp()
                // -KiteShortcutSections page,peek: only those sections (quicker runs while debugging).
                let sections = LaunchArguments.string("KiteShortcutSections")?.split(separator: ",").map(String.init)
                let all: [(String, String, () async -> Void)] = [
                    ("menu", "menu", { self.menuBindings(); self.menuConflicts(); self.chromeMenuHints(); self.menuValidation() }),
                    ("custom", "custom shortcuts", { await self.customShortcuts() }),
                    ("page", "page", { await self.pageKeys() }),
                    ("scroll", "page", { await self.scrollingKeys() }),
                    ("probes", "page", { await self.probes() }),
                    ("field", "text field", { await self.focusedKeys(element: "field") }),
                    ("editor", "contenteditable", { await self.focusedKeys(element: "editor") }),
                    ("docs", "docs-like page", { await self.docsLikePage() }),
                    ("swallow", "page swallowing keys", { await self.swallowingPage() }),
                    ("pdf", "pdf", { await self.pdfKeys() }),
                    ("address", "address field", { await self.addressFieldKeys() }),
                    ("find", "find bar", { await self.findBarKeys() }),
                    ("bar", "command bar", { await self.commandBarKeys() }),
                    ("split", "split view", { await self.splitKeys() }),
                    ("peek", "peek", { await self.peekKeys() }),
                    ("fullscreen", "page fullscreen", { await self.fullscreenKeys() }),
                    ("private", "private window", { await self.privateWindowKeys() }),
                    ("layouts", "layouts", { await self.layoutKeys() }),
                    ("mouse", "mouse", { await self.mouseKeys() }),
                    ("quit", "quit", { await self.quitKeys() }),
                    ("other", "other window", { await self.otherWindowKeys() }),
                    ("nowindow", "no window", { await self.noWindowKeys() }),
                ]
                for (name, label, section) in all where sections?.contains(name) ?? true {
                    focusLabel = label
                    await section()
                }
                focusLabel = ""
            }
            kite.testKeyWindow = nil
            server.stop()
        }

        var terminated = 0

        /// A fresh window per preset: tabs a (with history a → a2), b, c.
        var tabA: Tab!
        var tabB: Tab!
        var tabC: Tab!

        func setUp() async {
            for controller in app.windows { controller.window?.close() }
            await sleep(0.1)
            controller = app.openWindow(model: BrowserModel(isPrivate: false))
            kite.testKeyWindow = window
            SiteSettings.shared.setZoom(1, for: "127.0.0.1")   // a zoom left by the previous preset
            tabA = await open("/page/a")
            await navigate(tabA, "/page/a2")
            tabB = await open("/page/b")
            tabC = await open("/page/c")
            // The window opens with a New Tab Page in tab strips: drop it.
            for tab in model.allTabs where ![tabA, tabB, tabC].contains(where: { $0 === tab }) { model.close(tab) }
            model.select(tabA)
            await sleep(0.1)
            check(model.stripTabs.count == 3 && tabA.canGoBack, "fixture: 3 tabs, first with history")
        }

        /// Selects A, focuses its page, closes overlays.
        func home(element: String? = nil) async {
            resetFocusState()
            if controller.splitsIfLoaded?.visible != nil { controller.closeSplitView(nil) }
            if let webView = tabA.webView, PageFullscreen.shared.isFullscreen(webView) { PageFullscreen.shared.exit(in: window) }
            if !model.contains(tabA) { tabA = await open("/page/a"); await navigate(tabA, "/page/a2") }
            model.select(tabA)
            if tabA.webView?.url?.path != "/page/a2" { await navigate(tabA, "/page/a2") }
            await focusPage(tabA, element: element)
        }

        /// A throwaway tab for ⌘W.
        func scratch(_ name: String) async -> Tab {
            let tab = await open("/page/\(name)")
            await focusPage(tab)
            return tab
        }

        // MARK: Menu checks

        func menuBindings() {
            typealias C = BrowserWindowController
            typealias F = FeatureCommands
            typealias A = AppDelegate
            // (action, Brave = Horizontal, Arc = Vertical); "" = no key in that preset.
            let table: [(Selector, String, String)] = [
                (#selector(C.newTab(_:)), "⌘T", "⌘T"),
                (#selector(A.newWindow(_:)), "⌘N", "⌘N"),
                (#selector(A.newPrivateWindow(_:)), "⇧⌘N", "⇧⌘N"),
                (#selector(C.reopenClosedTab(_:)), "⇧⌘T", "⇧⌘T"),
                (#selector(C.openLocation(_:)), "⌘L", "⌘L"),
                (#selector(C.openFile(_:)), "⌘O", "⌘O"),
                (#selector(C.openCommandBar(_:)), "⌘K", "⌘K"),
                (#selector(C.closeTab(_:)), "⌘W", "⌘W"),
                (#selector(C.closeOtherTabs(_:)), "", ""),
                (#selector(NSWindow.performClose(_:)), "⇧⌘W", "⇧⌘W"),
                (#selector(F.savePageAs(_:)), "⌘S", ""),
                (#selector(C.printPage(_:)), "⌘P", "⌘P"),
                (#selector(C.copyURL(_:)), "⇧⌘C", "⇧⌘C"),
                (#selector(C.copyURLAsMarkdown(_:)), "", "⌥⇧⌘C"),
                (#selector(C.showFindBar(_:)), "⌘F", "⌘F"),
                (#selector(C.findNextMatch(_:)), "⌘G", "⌘G"),
                (#selector(C.findPreviousMatch(_:)), "⇧⌘G", "⇧⌘G"),
                (#selector(C.useSelectionForFind(_:)), "⌘E", "⌘E"),
                (#selector(C.jumpToSelection(_:)), "⌘J", "⌘J"),
                (#selector(C.toggleSidebar(_:)), "", "⌘S"),
                (#selector(C.showAllTabs(_:)), "⇧⌘\\", "⇧⌘\\"),
                (#selector(C.toggleBookmarksBar(_:)), "⇧⌘B", "⇧⌘B"),
                (#selector(F.toggleBraveSidebar(_:)), "", "⇧⌘L"),   // side panel: Arc only
                (#selector(F.showReadingList(_:)), "", ""),
                (#selector(C.reloadPage(_:)), "⌘R", "⌘R"),
                (#selector(C.hardReload(_:)), "⇧⌘R", "⇧⌘R"),
                (#selector(C.stopLoading(_:)), "⌘.", "⌘."),
                (#selector(C.actualSize(_:)), "⌘0", "⌘0"),
                (#selector(C.zoomIn(_:)), "⌘+", "⌘+"),
                (#selector(C.zoomOut(_:)), "⌘−", "⌘−"),
                (#selector(F.toggleReaderMode(_:)), "⌥⌘R", "⌥⌘R"),
                (#selector(F.viewSource(_:)), "⌥⌘U", "⌥⌘U"),
                (#selector(F.toggleDeveloperTools(_:)), "⌥⌘I", "⌥⌘I"),
                (#selector(F.inspectElements(_:)), "⌥⌘C", "⌥⌘C"),
                (#selector(F.javaScriptConsole(_:)), "⌥⌘J", "⌥⌘J"),
                (#selector(C.goBack(_:)), "⌘[", "⌘["),
                (#selector(C.goForward(_:)), "⌘]", "⌘]"),
                (#selector(C.showHistoryPage(_:)), "⌘Y", "⌘Y"),
                (#selector(F.clearBrowsingData(_:)), "⇧⌘⌫", "⇧⌘⌫"),
                (#selector(C.bookmarkPage(_:)), "⌘D", ""),
                (#selector(C.bookmarkAllTabs(_:)), "⇧⌘D", ""),
                (#selector(C.showBookmarkManager(_:)), "⌥⌘B", "⌥⌘B"),
                (#selector(C.showBookmarksPanel(_:)), "", ""),
                (#selector(F.addToReadingList(_:)), "⌥⇧⌘D", "⌥⇧⌘D"),
                (#selector(C.showTabSearchPanel(_:)), "⇧⌘A", "⇧⌘A"),
                (#selector(C.showRecentTabs(_:)), "⌃`", "⌃⇥"),
                (#selector(C.togglePin(_:)), "", "⌘D"),
                (#selector(C.nextTab(_:)), "⌃⇥", "⌥⌘↓"),
                (#selector(C.previousTab(_:)), "⌃⇧⇥", "⌥⌘↑"),
                (#selector(C.addSplitView(_:)), "⌃⇧=", "⌃⇧="),
                (#selector(C.closeSplitView(_:)), "⌃⇧−", "⌃⇧−"),
                (#selector(C.nextSpace(_:)), "⌃⌘→", "⌥⌘→"),
                (#selector(C.previousSpace(_:)), "⌃⌘←", "⌥⌘←"),
                (#selector(C.clearUnpinnedTabs(_:)), "", "⇧⌘K"),
                (#selector(NSWindow.performMiniaturize(_:)), "⌘M", "⌘M"),
                (#selector(C.showDownloadsPage(_:)), "⌥⌘L", "⌥⌘L"),
                (#selector(F.showTaskManager(_:)), "⇧⎋", "⇧⎋"),
                (#selector(A.showSettings(_:)), "⌘,", "⌘,"),
                (#selector(A.showPasswords(_:)), "⌥⌘A", "⌥⌘A"),
                (#selector(A.toggleInterface(_:)), "⇧⌘U", "⇧⌘U"),
                (#selector(A.quitKite(_:)), "⌘Q", "⌘Q"),
                (#selector(NSApplication.hide(_:)), "⌘H", "⌘H"),
            ]
            var wrong: [String] = []
            for (action, brave, arc) in table {
                let expected = preset == .brave ? brave : arc
                let shown = MenuKeys.shortcut(for: action)
                if shown != expected { wrong.append("\(NSStringFromSelector(action)) \(shown.isEmpty ? "none" : shown) ≠ \(expected.isEmpty ? "none" : expected)") }
            }
            check(wrong.isEmpty, "\(table.count) menu shortcuts match the \(preset.title) map \(wrong)")
            // macOS shows Enter Full Screen as fn F (Globe F); ⌃⌘F still works (probes).
            let fullScreen = MenuKeys.shortcut(for: #selector(NSWindow.toggleFullScreen(_:)))
            check(fullScreen == "⌃⌘F" || fullScreen == "fn F", "Enter Full Screen \(fullScreen)")
            let tabs = (1...9).map { MenuKeys.shortcut(for: #selector(C.selectTabNumber(_:)), tag: $0) }
            check(tabs == (1...9).map { "⌘\($0)" }, "⌘1…⌘9 select tabs")
            // Keys only the window handles: ⌃1…⌃9 spaces, ⌘O for a Peek (shared handler).
            var unresolved: [String] = []
            let textActions: Set<String> = ["undo:", "redo:", "cut:", "copy:", "paste:", "pasteAsPlainText:", "selectAll:"]
            for item in MenuKeys.items(in: NSApp.mainMenu) where !item.keyEquivalent.isEmpty {
                guard let action = item.action, !textActions.contains(NSStringFromSelector(action)) else { continue }
                if NSApp.target(forAction: action, to: item.target, from: item) == nil { unresolved.append(item.title) }
            }
            check(unresolved.isEmpty, "every keyed menu item has a handler here \(unresolved)")
        }

        /// No keystroke means two different commands (hidden alternates and the
        /// window's own shortcuts included), and none takes a macOS system shortcut.
        func menuConflicts() {
            var seen: [KeyStroke: (String, String)] = [:]
            var clashes: [String] = []
            func add(_ stroke: KeyStroke, _ action: String, _ title: String) {
                if let other = seen[stroke], other.0 != action { clashes.append("\(stroke): \(other.1) / \(title)") }
                seen[stroke] = (action, title)
            }
            let ignored: Set<String> = ["orderFrontCharacterPalette:", "startDictation:"]
            for item in MenuKeys.items(in: NSApp.mainMenu) {
                guard let stroke = KeyStroke(item: item), !item.isHidden || item.allowsKeyEquivalentWhenHidden,
                      let action = item.action.map(NSStringFromSelector), !ignored.contains(action) else { continue }
                if stroke.modifiers.isEmpty && item.keyEquivalentModifierMask.contains(.function) { continue }
                add(stroke, action, item.title)
            }
            for (stroke, action) in MenuKeys.sharedKeys { add(stroke, NSStringFromSelector(action), "window shortcut \(stroke)") }
            check(clashes.isEmpty, "no two commands share a shortcut (\(seen.count) keys) \(clashes)")
            let system: [KeyStroke] = [
                KeyStroke(" ", [.command]), KeyStroke(" ", [.control]), KeyStroke(" ", [.command, .option]),
                KeyStroke("\t", [.command]), KeyStroke("`", [.command]), KeyStroke("3", [.command, .shift]),
                KeyStroke("4", [.command, .shift]), KeyStroke("5", [.command, .shift]), KeyStroke("q", [.command, .control]),
                KeyStroke("d", [.command, .option]), KeyStroke("\u{1b}", [.command, .option]), KeyStroke("q", [.command, .shift]),
                KeyStroke(Self.left, [.control]), KeyStroke(Self.right, [.control]), KeyStroke(Self.up, [.control]),
                KeyStroke(Self.down, [.control]), KeyStroke("/", [.command, .shift]),
            ]
            let taken = system.filter { seen[$0] != nil }.map { "\($0) (\(seen[$0]!.1))" }
            check(taken.isEmpty, "no macOS system shortcut is taken \(taken)")
        }

        /// Shortcuts the chrome's own menus show (Brave's app menu and tab menu,
        /// Arc's menus) are real menu-bar shortcuts in this preset.
        func chromeMenuHints() {
            var menus: [(String, NSMenu)] = []
            switch controller.chrome {
            case let arc as ArcChrome:
                menus = [("plus menu", arc.plusMenu()), ("tab menu", arc.contextMenu(for: tabA)),
                         ("space menu", arc.spaceMenu(for: model.currentSpace))]
            default:
                menus = [("app menu", AppMenu.build(controller: controller)), ("tab menu", TabContextMenu.build(for: tabA, controller: controller))]
            }
            func leaves(_ menu: NSMenu) -> [NSMenuItem] {
                if let lazy = menu as? LazyMenu { lazy.menuNeedsUpdate(lazy) }
                return menu.items.flatMap { $0.submenu.map(leaves) ?? [$0] }
            }
            var orphans: [String] = []
            var count = 0
            for (name, menu) in menus {
                for item in leaves(menu) where !item.keyEquivalent.isEmpty {
                    count += 1
                    if MenuKeys.item(typed: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask) == nil
                        && !MenuKeys.isSharedStroke(typed: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask) {
                        orphans.append("\(name): \(item.title) \(MenuKeys.display(KeyStroke(item: item)!))")
                    }
                }
            }
            check(orphans.isEmpty, "the \(count) shortcuts the \(preset.title) chrome's menus show all work \(orphans)")
        }

        func menuValidation() {
            typealias C = BrowserWindowController
            func enabled(_ action: Selector) -> Bool {
                guard let item = MenuKeys.items(in: NSApp.mainMenu).first(where: { $0.action == action }) else { return false }
                guard let target = NSApp.target(forAction: action, to: item.target, from: item) else { return false }
                return (target as? NSMenuItemValidation)?.validateMenuItem(item) ?? true
            }
            model.select(tabB)
            check(!enabled(#selector(C.goBack(_:))) && !enabled(#selector(C.goForward(_:))), "Back / Forward disabled without history")
            model.select(tabA)
            check(enabled(#selector(C.goBack(_:))) && !enabled(#selector(C.goForward(_:))), "Back enabled with history")
            check(!enabled(#selector(C.closeSplitView(_:))) && enabled(#selector(C.addSplitView(_:))), "split items follow the split state")
            check(!enabled(#selector(C.openPeekInTab(_:))), "Peek items disabled without a Peek")
            check(enabled(#selector(C.toggleSidebar(_:))) == preset.isSidebarStyle,
                  "Toggle Sidebar only in Arc")
            check(enabled(#selector(C.toggleBookmarksBar(_:))) == preset.hasTabStrip, "bookmarks bar only with a tab strip")
            check(enabled(#selector(C.closeOtherTabs(_:))), "Close Other Tabs with other tabs open")
            let quitWarning = MenuKeys.items(in: NSApp.mainMenu).first { $0.action == #selector(AppDelegate.toggleWarnBeforeQuitting(_:)) }
            if let quitWarning { _ = app.validateMenuItem(quitWarning) }
            check(quitWarning?.isHidden == false, "Warn Before Quitting shown")
        }

        // MARK: Custom shortcuts (Settings ▸ Keyboard shortcuts)

        /// The registry covers every key, the user's keys reach the menu and the window's own
        /// handlers, conflicts are found (and swapped), reset works, the keys persist, and the
        /// settings page records natively: ⌘W / ⌘Q while recording close or quit nothing.
        func customShortcuts() async {
            typealias C = BrowserWindowController
            func combo(_ text: String) -> KeyCombo { KeyCombo(text)! }
            Shortcuts.replaceAll([String: String]())
            // One registry: every keyed menu item is one of its shortcuts, every menu command has its item.
            let fixed: Set<String> = ["orderFrontCharacterPalette:", "startDictation:"]
            var stray: [String] = []
            let items = MenuKeys.items(in: NSApp.mainMenu)
            let attachedActions = Set(items.filter { Shortcuts.attachedID($0) != nil }.compactMap(\.action))
            for item in items where !item.keyEquivalent.isEmpty && Shortcuts.attachedID(item) == nil {
                if let action = item.action.map(NSStringFromSelector), fixed.contains(action) { continue }
                // AppKit's own: ⌥ alternates (Close All), Services, its copy of Enter Full Screen.
                if item.keyEquivalentModifierMask.contains(.function) || item.isAlternate || item.menu === NSApp.servicesMenu
                    || item.action.map(attachedActions.contains) == true { continue }
                stray.append("\(item.title) \(item.action.map(NSStringFromSelector) ?? "-") \(MenuKeys.display(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask)) alt=\(item.isAlternate) menu=\(item.menu?.title ?? "-")")
            }
            check(stray.isEmpty, "every menu key comes from the registry \(stray)")
            let unattached = Shortcuts.all.filter { !$0.handler && ($0.only == nil || $0.only == preset) && !Shortcuts.hasMenuItem($0.id) }.map(\.id)
            check(unattached.isEmpty, "every registry command has its menu item \(unattached)")
            // Defaults are today's keys: the menu table (menuBindings) and the window's own keys.
            let shared = Set(MenuKeys.sharedKeys.map { "\($0.0)" })
            let expectedShared: Set<String> = preset == .brave
                ? ["⌃`", "⌃⇧`", "⌃⇧=", "⌃⇧−"] : ["⌃⇥", "⌃⇧⇥", "⌃`", "⌃⇧`", "⌃⇧=", "⌃⇧−"]
            check(shared == expectedShared.union((1...9).map { "⌃\($0)" }), "window keys are today's \(shared.sorted())")
            check(Shortcuts.display("peekToTab") == "⌘O" && Shortcuts.display("back") == "⌘[" && Shortcuts.combos("back").count == 2,
                  "Peek ⌘O and Back's ⌘← are in the registry")

            // An override reaches the menu (and the old key is free).
            check(isDone(Shortcuts.change("newTab", to: combo("⌥⌘Y"))), "New tab can be ⌥⌘Y")
            check(MenuKeys.shortcut(for: #selector(C.newTab(_:))) == "⌥⌘Y" && MenuKeys.item(typed: "t", modifiers: [.command]) == nil,
                  "the menu shows ⌥⌘Y for New Tab and ⌘T is free")
            await home()
            await probe(Self.key("y", [.command, .option]), #selector(C.newTab(_:)), "⌥⌘Y (the user's key) → New Tab")
            // A shifted punctuation key (stored as ⇧⌘], typed as ⌘}).
            check(isDone(Shortcuts.change("showAllTabs", to: KeyCombo(KeyStroke("'", [.command, .shift])))), "Show all tabs can be ⇧⌘' (stored as ⌘\")")
            check(Shortcuts.display("showAllTabs") == "⌘\"", "a shifted symbol shows as its character (⌘\", like ⌘+)")
            await probe(Self.usKey("'", [.command, .shift]), #selector(C.showAllTabs(_:)), "⇧⌘' (the user's key, typed as ⌘\") → Show All Tabs")
            // …and the window's own handlers: split view, the recent-tabs switcher.
            check(isDone(Shortcuts.change("splitAdd", to: combo("⌃⌥S"))), "Add split view can be ⌃⌥S")
            await home()
            await press(Self.key("=", [.control, .shift]), in: window)
            check(controller.commandBarView == nil, "⌃⇧= no longer starts a split view")
            await press(Self.key("s", [.control, .option]), in: window)
            check(await until(2) { controller.commandBarView != nil }, "⌃⌥S (the user's key) starts a split view (picks its tab)")
            check(MenuKeys.shortcut(for: #selector(C.addSplitView(_:))) == "⌃⌥S", "the menu shows ⌃⌥S for Add Split View")
            controller.dismissCommandBar(restoreFocus: false)
            check(isDone(Shortcuts.change("recentTabs", to: combo("⌃⌥R"))), "Show recent tabs can be ⌃⌥R")
            await home()
            model.select(tabB)
            model.select(tabA)
            await press(Self.key("r", [.control, .option]), in: window)
            check(await until(2) { controller.tabSwitcherView != nil }, "⌃⌥R (the user's key) opens the switcher")
            controller.finishSwitcher(commit: false)

            // Conflicts: found, swappable, fixed keys and system keys refused.
            Shortcuts.replaceAll([String: String]())
            if case .conflict(let found, let swap) = Shortcuts.change("newTab", to: combo("⌘R")) {
                check(found.first?.entry?.id == "reload" && swap != nil, "⌘R for New tab collides with Reload page (swappable)")
            } else { check(false, "⌘R for New tab is a conflict") }
            check(Shortcuts.display("newTab") == "⌘T", "a conflict changes nothing")
            if case .conflict(let found, let swap) = Shortcuts.change("newTab", to: combo("⌘C")) {
                check(found.first?.entry?.id == "copy" && swap == nil, "⌘C collides with Copy, which can't move")
            } else { check(false, "⌘C for New tab is a conflict") }
            if case .conflict(let found, _) = Shortcuts.change("pinTab", to: combo("⇧⌘D")) {
                check(found.contains { $0.entry?.id == "bookmarkAllTabs" && $0.preset == .brave }, "⇧⌘D collides with Bookmark all tabs in Horizontal")
            } else { check(false, "⇧⌘D for Pin tab is a conflict") }
            for (text, name) in [("⌘Space", "⌘Space"), ("⌘⇥", "⌘Tab"), ("⇧⌘3", "⇧⌘3"), ("A", "a plain letter"), ("⇧A", "⇧A"), ("⌥A", "⌥A")] {
                if case .invalid = Shortcuts.change("newTab", to: combo(text)) { check(true, "\(name) is refused") } else { check(false, "\(name) is refused") }
            }
            check(isDone(Shortcuts.change("newTab", to: combo("⌘R"), swap: true)), "swap: New tab takes ⌘R")
            check(Shortcuts.display("newTab") == "⌘R" && Shortcuts.display("reload") == "⌘T"
                  && MenuKeys.shortcut(for: #selector(C.reloadPage(_:))) == "⌘T", "…and Reload page takes ⌘T")
            // Taking a hidden second key swaps only that one.
            Shortcuts.replaceAll([String: String]())
            check(isDone(Shortcuts.change("reload", to: KeyCombo(KeyStroke("}", [.command])), swap: true)), "Reload page takes Next tab's ⌘}")
            check(Shortcuts.combos("nextTab").first??.text == Shortcuts.entry("nextTab")!.defaults(in: preset).first??.text
                  && Shortcuts.combos("nextTab").contains { $0?.text == "⌘R" }, "Next tab keeps its own key and gets ⌘R as its second")

            // Reset one, reset all, and everything is today's again.
            if case .conflict(let found, let swap) = Shortcuts.change("reload", to: nil) {
                check(found.first?.entry?.id == "nextTab" && swap != nil, "resetting Reload page collides with Next tab's ⌘R")
            } else { check(false, "resetting Reload page is a conflict") }
            check(isDone(Shortcuts.change("reload", to: nil, swap: true)), "Reload page resets (swapping ⌘} back)")
            check(!Shortcuts.isCustomized("reload") && !Shortcuts.isCustomized("nextTab") && Shortcuts.display("reload") == "⌘R",
                  "…and both are Kite's own again")
            Shortcuts.replaceAll([String: String]())
            check(Shortcuts.overrides.isEmpty && UserDefaults.standard.object(forKey: Shortcuts.defaultsKey) == nil, "Reset all removes every change")
            menuBindings()

            // Stored: written to the defaults and read again as at launch.
            check(isDone(Shortcuts.change("newTab", to: combo("⌥⌘Y"))), "New tab ⌥⌘Y again")
            let stored = UserDefaults.standard.dictionary(forKey: Shortcuts.defaultsKey) as? [String: String]
            Shortcuts.reload()
            check(stored?["newTab"] == "⌥⌘Y" && MenuKeys.shortcut(for: #selector(C.newTab(_:))) == "⌥⌘Y", "the change is stored and read back")
            Shortcuts.replaceAll([String: String]())

            await recordingInSettings()
            Shortcuts.replaceAll([String: String]())
        }

        func isDone(_ change: Shortcuts.Change) -> Bool { if case .done = change { return true } else { return false } }

        /// Settings ▸ Keyboard shortcuts: clicking a shortcut records the next keys natively.
        func recordingInSettings() async {
            typealias C = BrowserWindowController
            controller.openSettings(section: "shortcuts")
            guard let tab = model.selectedTab, Settings.isSettings(tab.url) else { check(false, "settings open"); return }
            _ = await until(5) { tab.webView?.isLoading == false }
            let page = tab.webView
            var rows = 0
            for _ in 0..<30 where rows == 0 { rows = Int(await js(page, "return document.querySelectorAll('.sc-row').length")) ?? 0; await sleep(0.1) }
            check(rows > 60, "the shortcuts list shows (\(rows) rows)")
            let tabs = model.allTabs.count
            let quits = terminated
            func state() async -> String {
                await js(page, "const r = document.querySelector('.sc-row[data-id=newTab]'); return [r.querySelector('.sc-keys').textContent, r.querySelector('.sc-note').textContent, KiteSettings.shortcuts().recording || ''].join('|')")
            }
            func record() async { _ = await js(page, "document.querySelector('.sc-row[data-id=newTab] .sc-keys').click(); await new Promise(r => setTimeout(r, 150)); return 1") }
            func cancel() async { _ = await js(page, "[...document.querySelectorAll('.sc-row[data-id=newTab] .sc-note button')].pop()?.click(); return 1") }

            await record()
            check(ShortcutRecorder.isRecording, "clicking a shortcut starts recording")
            await press(Self.key("w"), in: window, hold: 0.7)
            await sleep(0.3)
            var now = await state()
            check(model.allTabs.count == tabs && model.selectedTab === tab && controller.window?.isVisible == true,
                  "⌘W (held) while recording closes nothing")
            check(now.contains("Close tab") && !ShortcutRecorder.isRecording, "⌘W is recorded and shows its conflict with Close tab (\(now))")
            await cancel()
            await record()
            await press(Self.key("q"), in: window)
            await sleep(0.3)
            now = await state()
            check(terminated == quits && now.contains("Quit Kite"), "⌘Q while recording doesn't quit (\(now))")
            await cancel()
            await record()
            await press(Self.key("\u{1b}", []), in: window)
            await sleep(0.2)
            now = await state()
            check(!ShortcutRecorder.isRecording && Shortcuts.display("newTab") == "⌘T" && now.hasSuffix("|"), "Esc cancels (\(now))")
            await record()
            await press(Self.key("a", []), in: window)
            await sleep(0.2)
            now = await state()
            check(ShortcutRecorder.isRecording && now.contains("⌘ or ⌃"), "a plain key is refused and recording goes on (\(now))")
            await press(Self.key("y", [.command, .option]), in: window)
            check(await until(2) { MenuKeys.shortcut(for: #selector(C.newTab(_:))) == "⌥⌘Y" }, "a recorded ⌥⌘Y becomes New tab's key")
            await sleep(0.3)
            now = await state()
            check(now.hasPrefix("⌥⌘Y|"), "the row shows ⌥⌘Y (\(now))")
            await record()
            await press(Self.key("\u{8}", []), in: window)
            check(await until(2) { Shortcuts.display("newTab").isEmpty && Shortcuts.isCustomized("newTab") }, "Delete removes the shortcut")
            _ = await js(page, "await new Promise(r => setTimeout(r, 200)); document.querySelector('.sc-row[data-id=newTab] .sc-reset').click(); return 1")
            check(await until(2) { Shortcuts.display("newTab") == "⌘T" && !Shortcuts.isCustomized("newTab") }, "the row's reset button brings ⌘T back")
            let filtered = await js(page, """
                const q = document.querySelector('#scq'); q.value = 'reopen'; q.dispatchEvent(new Event('input'));
                await new Promise(r => setTimeout(r, 50));
                const shown = [...document.querySelectorAll('.sc-row')].filter(r => r.offsetParent).map(r => r.dataset.id);
                q.value = ''; q.dispatchEvent(new Event('input'));
                return shown.join(',')
                """)
            check(filtered == "reopenClosedTab", "searching filters the actions (\(filtered))")
            model.close(tab)
        }

        // MARK: Page focus

        func pageKeys() async {
            await home()
            // ⌘L
            await press("l")
            check(await until(2) { addressFocused }, "⌘L focuses the \(preset.newTabOpensCommandBar ? "command bar" : "address field")")
            await home()
            // ⌘T
            let count = model.allTabs.count
            await press("t")
            if preset.newTabOpensCommandBar {
                check(await until(2) { controller.commandBarView != nil }, "⌘T opens the command bar")
            } else {
                check(await until(2) { model.allTabs.count == count + 1 && model.selectedTab?.isNewTabPage == true && addressFocused },
                      "⌘T opens a New Tab Page with the address field focused")
                if let new = model.selectedTab, new.isNewTabPage { model.close(new) }
            }
            await home()
            // ⌘W, ⇧⌘T
            let doomed = await scratch("w")
            await press("w")
            check(await until(2) { !model.contains(doomed) }, "⌘W closes the tab")
            await home()
            await press("t", [.command, .shift])
            check(await until(2) { model.selectedTab?.url?.path == "/page/w" }, "⇧⌘T reopens it")
            if let reopened = model.selectedTab, reopened.url?.path == "/page/w" { model.close(reopened) }
            await home()
            // ⌘N, ⇧⌘N
            let windows = app.windows.count
            await press("n")
            check(await until(2) { app.windows.count == windows + 1 }, "⌘N opens a window")
            if app.windows.count > windows, let new = app.windows.last, new !== controller { new.window?.close() }
            await home()
            await press("n", [.command, .shift])
            check(await until(2) { app.windows.count == windows + 1 && app.windows.last?.model.isPrivate == true }, "⇧⌘N opens a private window")
            if let new = app.windows.last, new !== controller { new.window?.close() }
            await home()
            // Reload, force reload
            let hits = server.hits("/page/a2")
            await press("r")
            check(await until(3) { server.hits("/page/a2") > hits }, "⌘R reloads")
            _ = await until(3) { !tabA.isLoading }
            await home()
            if let hard = shortcutKeys("hardReload").first {
                let before = server.hits("/page/a2")
                await press(hard, in: window)
                check(await until(3) { server.hits("/page/a2") > before }, "\(hard.label) reloads from the server")
                _ = await until(3) { !tabA.isLoading }
            }
            // Back / forward
            await home()
            await press("[")
            check(await until(3) { tabA.webView?.url?.path == "/page/a" }, "⌘[ goes back")
            await focusPage(tabA)
            await press("]")
            check(await until(3) { tabA.webView?.url?.path == "/page/a2" }, "⌘] goes forward")
            await home()
            await press(Self.left)
            check(await until(3) { tabA.webView?.url?.path == "/page/a" }, "⌘← goes back")
            await focusPage(tabA)
            await press(Self.right)
            check(await until(3) { tabA.webView?.url?.path == "/page/a2" }, "⌘→ goes forward")
            await home()
            await press(Self.left, [])
            check(await until(3) { tabA.webView?.url?.path == "/page/a" }, "← goes back on a normal page")
            await focusPage(tabA)
            await press(Self.right, [])
            check(await until(3) { tabA.webView?.url?.path == "/page/a2" }, "→ goes forward on a normal page")
            await home()
            await press("\u{8}", [])
            await sleep(0.4)
            check(tabA.webView?.url?.path == "/page/a2", "Backspace doesn't go back")
            // ⌘1…⌘9
            for (number, expected) in [(1, 0), (2, 1), (9, -1)] {
                await home()
                await press("\(number)")
                let strip = model.stripTabs
                let target = expected < 0 ? strip.last : strip[expected]
                check(await until(2) { model.selectedTab === target }, "⌘\(number) selects \(expected < 0 ? "the last" : "tab \(number)")")
            }
            // Next / previous tab, every key the preset has.
            let nextKeys = shortcutKeys("nextTab"), previousKeys = shortcutKeys("previousTab")
            check(nextKeys.count == (preset == .brave ? 4 : 3) && previousKeys.count == nextKeys.count, "next / previous tab have every key")
            for (keys, offset) in [(nextKeys, 1), (previousKeys, -1)] {
                for key in keys {
                    await home()
                    let strip = model.stripTabs
                    let index = strip.firstIndex(of: tabA) ?? 0
                    let expected = strip[(index + offset + strip.count) % strip.count]
                    await press(key, in: window)
                    check(await until(2) { model.selectedTab === expected }, "\(key.label) selects the \(offset > 0 ? "next" : "previous") tab")
                }
            }
            // Zoom
            await home()
            await press("=", [.command, .shift])
            check(await until(2) { (tabA.webView?.pageZoom ?? 1) > 1.05 }, "⌘+ zooms in")
            await press("0")
            check(await until(2) { abs((tabA.webView?.pageZoom ?? 0) - 1) < 0.01 }, "⌘0 resets zoom")
            await press("=")
            check(await until(2) { (tabA.webView?.pageZoom ?? 1) > 1.05 }, "⌘= zooms in")
            await press("-")
            await press("-")
            check(await until(2) { (tabA.webView?.pageZoom ?? 1) < 0.99 }, "⌘− zooms out")
            await press("0")
            // ⌘D
            await home()
            if preset.isSidebarStyle {
                await press("d")
                check(await until(2) { tabA.kind == .pinned }, "⌘D pins the tab")
                await focusPage(tabA)
                await press("d")
                check(await until(2) { tabA.kind == .normal }, "⌘D again unpins it")
            } else {
                let pageURL = tabA.url
                await press("d")
                check(await until(2) { BookmarkStore.shared.isBookmarked(pageURL) }, "⌘D bookmarks the page")
                await focusPage(tabA)
                await press("d")
                check(await until(2) { !BookmarkStore.shared.isBookmarked(pageURL) }, "⌘D again removes the bookmark")
            }
            // Find: ⌘F, ⌘E, ⌘G, ⌘J
            await home()
            await press("f")
            check(await until(2) { controller.webContainer.isFindBarVisible && (window.firstResponder as? NSTextView)?.delegate === controller.webContainer.findBar.field },
                  "⌘F opens the find bar")
            await press("\u{1b}", [])
            check(await until(2) { !controller.webContainer.isFindBarVisible }, "Esc closes the find bar")
            await home()
            _ = await js(tabA.webView, "const r = document.createRange(); const t = document.getElementById('para').firstChild; r.setStart(t, 17); r.setEnd(t, 23); getSelection().removeAllRanges(); getSelection().addRange(r); return String(getSelection())")
            await press("e")
            check(await until(2) { BrowserWindowController.findPasteboardString == "findme" }, "⌘E uses the selection for Find")
            await home()
            await press("g")
            check(await until(2) { controller.webContainer.isFindBarVisible && controller.webContainer.findBar.field.stringValue == "findme" },
                  "⌘G finds the last search (find bar opens)")
            await press("g", [.command, .shift])
            check(controller.webContainer.isFindBarVisible, "⇧⌘G finds backwards")
            await press("\u{1b}", [])
            await home()
            _ = await js(tabA.webView, "scrollTo(0, 0); const r = document.createRange(); r.selectNodeContents(document.getElementById('bottom')); getSelection().removeAllRanges(); getSelection().addRange(r); return 1")
            await press("j", settle: 0.5)
            let jumped = Int(await js(tabA.webView, "return Math.round(scrollY)")) ?? 0
            check(jumped > 1000, "⌘J jumps to the selection (\(jumped))")
            // Stop: ⌘. and Esc (page focus)
            for (key, name) in [(Self.key("."), "⌘. stops loading"), (Self.key("\u{1b}", []), "Esc stops loading")] {
                await home()
                tabA.load(url("/slow/\(name.count)"))
                _ = await until(2) { tabA.isLoading }
                await sleep(0.3)   // WebKit ignores a stop in the first instant of a navigation
                window.makeFirstResponder(tabA.webView)
                let loading = "loading \(tabA.isLoading)/\(tabA.webView?.isLoading ?? false) \(tabA.webView?.url?.path ?? "-")"
                await press(key, in: window)
                let stopped = await until(2) { !tabA.isLoading }
                check(stopped, "\(name)\(stopped ? "" : " (\(loading))")")
                await navigate(tabA, "/page/a2")
            }
            // ⌘K
            await home()
            await press("k")
            check(await until(2) { controller.commandBarView != nil }, "⌘K opens the command bar")
            await press("\u{1b}", [])
            check(await until(2) { controller.commandBarView == nil }, "Esc closes the command bar")
            // Side panel, bookmarks bar
            await home()
            let panel = BraveSidebar.isVisible(controller: controller)
            if preset.isSidebarStyle {
                await press("l", [.command, .shift])
                check(await until(2) { BraveSidebar.isVisible(controller: controller) != panel }, "⇧⌘L toggles the side panel")
                await focusPage(tabA)
                await press("l", [.command, .shift])
                check(await until(2) { BraveSidebar.isVisible(controller: controller) == panel }, "⇧⌘L again puts it back")
            } else {
                await press("l", [.command, .shift])
                check(!(await until(0.5) { BraveSidebar.isVisible(controller: controller) || controller.webContainer.sidePanel != nil }),
                      "⇧⌘L: no side panel outside Arc")
            }
            if preset.hasTabStrip {
                await home()
                let bar = Preferences.shared.showBookmarksBar
                await press("b", [.command, .shift])
                check(await until(2) { Preferences.shared.showBookmarksBar != bar }, "⇧⌘B toggles the bookmarks bar")
                Preferences.shared.showBookmarksBar = bar
            }
            // Pages: history, downloads, bookmarks, view source
            // History lives in Settings ▸ History (kite://settings#history), downloads under it
            // (kite://settings#downloads).
            func page(_ tab: Tab?) -> String { (tab?.url?.host ?? "") + (tab?.url?.fragment.map { "#" + $0 } ?? "") }
            for (key, flags, host) in [("y", NSEvent.ModifierFlags.command, "settings#history"), ("l", [.command, .option], "settings#downloads"),
                                       ("b", [.command, .option], "bookmarks")] {
                await home()
                await press(key, flags)
                check(await until(2) { page(model.selectedTab) == host }, "\(Self.key(key, flags).label) opens \(host)")
                if let tab = model.selectedTab, page(tab) == host { model.close(tab) }
            }
            await home()
            let tabs = model.allTabs.count
            await press("u", [.command, .option])
            check(await until(2) { model.allTabs.count == tabs + 1 && model.selectedTab?.url?.absoluteString.contains("source") == true }
                  || model.allTabs.count == tabs + 1, "⌥⌘U shows the page source")
            if model.allTabs.count == tabs + 1, let source = model.selectedTab, source !== tabA { model.close(source) }
            // Copy URL (Brave, Arc), as Markdown (Arc)
            if let copy = shortcutKeys("copyURL").first {
                await home()
                BrowserWindowController.clipboard.clearContents()
                await press(copy, in: window)
                check(await until(2) { BrowserWindowController.clipboard.string(forType: .string) == tabA.url?.absoluteString }, "\(copy.label) copies the URL")
            }
            if let markdown = shortcutKeys("copyURLMarkdown").first {
                await home()
                await press(markdown, in: window)
                check(await until(2) { BrowserWindowController.clipboard.string(forType: .string)?.hasPrefix("[a2](") == true },
                      "\(markdown.label) copies the URL as Markdown")
            }
            // Reading list
            if let add = shortcutKeys("addToReadingList").first {
                await home()
                await press(add, in: window)
                check(await until(2) { ReadingList.shared.contains(tabA.url) }, "\(add.label) adds the page to the reading list")
            }
            // Show All Tabs: tab search
            await home()
            await probe(Self.key("\\", [.command, .shift]), #selector(BrowserWindowController.showAllTabs(_:)), "show all tabs")
            // Recent-tab switcher
            await home()
            model.select(tabB)
            model.select(tabA)
            await focusPage(tabA)
            if let recent = shortcutKeys("recentTabs").first {
                await press(recent, in: window)
                if AppDelegate.isBackground {
                    check(await until(2) { controller.tabSwitcherView != nil }, "\(recent.label) shows the recent-tab switcher")
                    controller.finishSwitcher(commit: false)
                } else {
                    // A normal launch (RealLaunchProbe): the real ⌃ key isn't down, so this is a quick tap.
                    check(await until(2) { controller.tabSwitcherView == nil && model.selectedTab === tabB },
                          "\(recent.label) tapped switches to the last tab")
                }
            }
            // Split: ⌃⇧= asks for a page (command bar in split mode), ⌃⇧− closes.
            await home()
            await press("=", [.control, .shift])
            check(await until(2) { controller.commandBarView != nil }, "⌃⇧= starts a split")
            controller.dismissCommandBar(restoreFocus: false)
            controller.splits.makeSplit(tabA, tabB, focus: tabA)
            await focusPage(tabA)
            await press("-", [.control, .shift])
            check(await until(2) { controller.splitsIfLoaded?.visible == nil }, "⌃⇧− closes the split")
            // Sidebar (Arc ⌘S)
            if let arc = controller.chrome as? ArcChrome {
                await home()
                let hidden = arc.sidebarHidden
                await press("s")
                check(await until(2) { arc.sidebarHidden != hidden }, "⌘S toggles Arc's sidebar")
                await focusPage(tabA)
                await press("s")
                _ = await until(2) { arc.sidebarHidden == hidden }
            }
            // Spaces
            await home()
            let spaces = model.spaces.count
            controller.createSpace(named: "Keys")
            controller.switchToSpace(at: 0)
            model.select(tabA)
            await focusPage(tabA)
            if let next = shortcutKeys("nextSpace").first, let previous = shortcutKeys("previousSpace").first {
                await press(next, in: window)
                check(await until(2) { model.currentSpaceIndex == 1 }, "\(next.label) goes to the next space")
                window.makeFirstResponder(nil)
                await press(previous, in: window)
                check(await until(2) { model.currentSpaceIndex == 0 }, "\(previous.label) goes to the previous space")
            }
            await press("2", [.control])
            check(await until(2) { model.currentSpaceIndex == 1 }, "⌃2 switches to space 2")
            await press("1", [.control])
            _ = await until(2) { model.currentSpaceIndex == 0 }
            if model.spaces.count > spaces, let index = model.spaces.firstIndex(where: { $0.name == "Keys" }) {
                model.removeSpace(at: index)
                controller.spaceDidChange()
            }
            model.select(tabA)
        }

        /// Space, ⇧Space, ⌘↓, ⌘↑ scroll the page (WebKit's own handling).
        func scrollingKeys() async {
            await home()
            /// Waits for the page's scroll position to satisfy `condition` (smooth scrolling animates).
            func scroll(until condition: (Int) -> Bool) async -> Int {
                var y = -1
                for _ in 0..<40 {
                    y = Int(await js(tabA.webView, "return Math.round(scrollY)")) ?? -1
                    if condition(y) { break }
                    await sleep(0.05)
                }
                return y
            }
            _ = await js(tabA.webView, "scrollTo(0, 0); return 1")
            await press(" ", [])
            let y = await scroll { $0 > 100 }
            check(y > 100, "Space scrolls down (\(y))")
            _ = await scroll { _ in false }   // let the animation finish
            let settled = Int(await js(tabA.webView, "return Math.round(scrollY)")) ?? 0
            await press(" ", [.shift])
            let back = await scroll { $0 < settled }
            check(back < settled, "⇧Space scrolls up (\(back))")
            await press(Self.down)
            let bottom = await scroll { $0 > 3000 }
            check(bottom > 3000, "⌘↓ scrolls to the end (\(bottom))")
            await press(Self.up)
            let top = await scroll { $0 == 0 }
            check(top == 0, "⌘↑ scrolls to the top (\(top))")
        }

        /// Commands with modal panels or system windows: checked up to their menu item.
        func probes() async {
            typealias C = BrowserWindowController
            typealias F = FeatureCommands
            typealias A = AppDelegate
            await home()
            var list: [(Key, Selector, String)] = [
                (Self.key("p"), #selector(C.printPage(_:)), "Print"),
                (Self.key("o"), #selector(C.openFile(_:)), "Open File"),
                (Self.key("m"), #selector(NSWindow.performMiniaturize(_:)), "Minimize"),
                (Self.key("f", [.command, .control]), #selector(NSWindow.toggleFullScreen(_:)), "Full Screen"),
                (Self.key(","), #selector(A.showSettings(_:)), "Settings"),
                (Self.key("i", [.command, .option]), #selector(F.toggleDeveloperTools(_:)), "Web Inspector"),
                (Self.key("\u{1b}", [.shift]), #selector(F.showTaskManager(_:)), "Task Manager"),
                (Self.key("\u{8}", [.command, .shift]), #selector(F.clearBrowsingData(_:)), "Clear Browsing Data"),
                (Self.key("a", [.command, .option]), #selector(A.showPasswords(_:)), "Passwords"),
                (Self.key("a", [.command, .shift]), #selector(C.showTabSearchPanel(_:)), "Search Tabs"),
                (Self.key("u", [.command, .shift]), #selector(A.toggleInterface(_:)), "Next Interface"),
                (Self.key("w", [.command, .shift]), #selector(NSWindow.performClose(_:)), "Close Window"),
            ]
            if let key = shortcutKeys("savePage").first { list.append((key, #selector(F.savePageAs(_:)), "Save Page As")) }
            if let key = shortcutKeys("inspectElement").first { list.append((key, #selector(F.inspectElements(_:)), "Inspect Elements")) }
            if let key = shortcutKeys("jsConsole").first { list.append((key, #selector(F.javaScriptConsole(_:)), "JavaScript Console")) }
            if let key = shortcutKeys("bookmarkAllTabs").first { list.append((key, #selector(C.bookmarkAllTabs(_:)), "Bookmark All Tabs")) }
            if let key = shortcutKeys("clearUnpinned").first { list.append((key, #selector(C.clearUnpinnedTabs(_:)), "Clear Unpinned Tabs")) }
            for (key, action, name) in list {
                await focusPage(tabA)
                await probe(key, action, name)
            }
            // Reader needs an article: its key reaches the menu item (disabled here, so no probe).
            if let reader = shortcutKeys("readerMode").first {
                let item = MenuKeys.item(typed: reader.ignoring, modifiers: reader.flags)
                check(item?.action == #selector(F.toggleReaderMode(_:)), "\(reader.label) is Reader")
            }
        }

        // MARK: Focus in the page's text field / editor

        func focusedKeys(element: String) async {
            await home(element: element)
            check(await js(tabA.webView, "return document.activeElement.id") == element, "the \(element) has the focus")
            await press("l")
            check(await until(2) { addressFocused }, "⌘L")
            await home(element: element)
            await press(Self.left)
            await sleep(0.3)
            check(tabA.webView?.url?.path == "/page/a2", "⌘← moves the caret instead of going back")
            await home(element: element)
            await press(Self.left, [])
            await sleep(0.3)
            check(tabA.webView?.url?.path == "/page/a2", "← moves the caret instead of going back")
            await home(element: element)
            await press("\u{8}", [])
            await sleep(0.3)
            check(tabA.webView?.url?.path == "/page/a2", "Backspace edits instead of going back")
            await home(element: element)
            _ = await js(tabA.webView, "keys = []; return 1")
            await press("[")
            let wentBack = await until(3) { tabA.webView?.url?.path == "/page/a" }
            check(wentBack, "⌘[ goes back \(wentBack ? "" : await js(tabA.webView, "return keys.join() + ' ' + document.activeElement.id"))")
            await navigate(tabA, "/page/a2")
            await home(element: element)
            await press("2")
            check(await until(2) { model.selectedTab === model.stripTabs[1] }, "⌘2 selects tab 2")
            await home(element: element)
            let hits = server.hits("/page/a2")
            await press("r")
            check(await until(3) { server.hits("/page/a2") > hits }, "⌘R reloads")
            _ = await until(3) { !tabA.isLoading }
            await home(element: element)
            await press("f")
            check(await until(2) { controller.webContainer.isFindBarVisible }, "⌘F")
            await press("\u{1b}", [])
            await home(element: element)
            await press("k")
            check(await until(2) { controller.commandBarView != nil }, "⌘K")
            resetFocusState()
            await home(element: element)
            let count = model.allTabs.count
            await press("t")
            check(await until(2) { preset.newTabOpensCommandBar ? controller.commandBarView != nil : model.allTabs.count == count + 1 }, "⌘T")
            if !preset.newTabOpensCommandBar, let new = model.selectedTab, new.isNewTabPage { model.close(new) }
            let doomed = await scratch("w-\(element)")
            _ = await js(doomed.webView, "document.getElementById('\(element)').focus(); return 1")
            await press("w")
            check(await until(2) { !model.contains(doomed) }, "⌘W")
            await home(element: element)
            await press("t", [.command, .shift])
            check(await until(2) { model.selectedTab?.url?.path == "/page/w-\(element)" }, "⇧⌘T")
            if let reopened = model.selectedTab, reopened !== tabA { model.close(reopened) }
            await home(element: element)
            if let next = shortcutKeys("nextTab").first {
                let strip = model.stripTabs
                let expected = strip[((strip.firstIndex(of: tabA) ?? 0) + 1) % strip.count]
                await press(next, in: window)
                check(await until(2) { model.selectedTab === expected || controller.tabSwitcherView != nil }, "\(next.label) next tab")
                controller.finishSwitcher(commit: false)
            }
        }

        /// A Google Docs-like editor: it takes ⌘B/⌘I/⌘U/⌘K for itself, the browser's
        /// other shortcuts still work.
        func docsLikePage() async {
            resetFocusState()
            let docs = await open("/docs")
            await focusPage(docs, element: "editor")
            await press("l")
            check(await until(2) { addressFocused }, "⌘L")
            resetFocusState()
            await focusPage(docs, element: "editor")
            await press("1")
            check(await until(2) { model.selectedTab === model.stripTabs.first }, "⌘1")
            await focusPage(docs, element: "editor")
            await press("k")
            await sleep(0.4)
            check(controller.commandBarView == nil, "⌘K stays with the page that handles it (like Chrome and Safari)")
            await focusPage(docs, element: "editor")
            await press("w")
            check(await until(2) { !model.contains(docs) }, "⌘W closes the tab")
        }

        /// A page that cancels every keydown can't block the reserved shortcuts.
        func swallowingPage() async {
            resetFocusState()
            let page = await open("/swallow")
            await focusPage(page, element: "editor")
            let count = model.allTabs.count
            await press("t")
            check(await until(2) { preset.newTabOpensCommandBar ? controller.commandBarView != nil : model.allTabs.count == count + 1 }, "⌘T")
            resetFocusState()
            if !preset.newTabOpensCommandBar, let new = model.selectedTab, new.isNewTabPage { model.close(new) }
            await focusPage(page, element: "editor")
            if let next = shortcutKeys("nextTab").first {
                await press(next, in: window)
                check(await until(2) { model.selectedTab !== page }, "\(next.label)")
                controller.finishSwitcher(commit: true)
            }
            let windows = app.windows.count
            await focusPage(page, element: "editor")
            await press("n")
            check(await until(2) { app.windows.count == windows + 1 }, "⌘N")
            if let new = app.windows.last, new !== controller { new.window?.close() }
            await focusPage(page, element: "editor")
            await press("w")
            check(await until(2) { !model.contains(page) }, "⌘W")
            await home()
            await press("t", [.command, .shift])
            check(await until(2) { model.selectedTab?.url?.path == "/swallow" }, "⇧⌘T")
            if let reopened = model.selectedTab, reopened.url?.path == "/swallow" { model.close(reopened) }
        }

        func pdfKeys() async {
            resetFocusState()
            let tab = await open("/page/beforepdf")
            await navigate(tab, "/doc.pdf")
            await sleep(0.5)
            await focusPage(tab)
            await press("l")
            check(await until(2) { addressFocused }, "⌘L")
            resetFocusState()
            await focusPage(tab)
            await press("1")
            check(await until(2) { model.selectedTab === model.stripTabs.first }, "⌘1")
            await focusPage(tab)
            await press("[")
            check(await until(3) { tab.webView?.url?.path == "/page/beforepdf" }, "⌘[")
            await press("]")
            _ = await until(3) { tab.webView?.url?.path == "/doc.pdf" }
            await sleep(0.4)
            await focusPage(tab)
            await press("w")
            check(await until(2) { !model.contains(tab) }, "⌘W")
        }

        // MARK: Address field, find bar, command bar

        func addressFieldKeys() async {
            await home()
            controller.openLocation(nil)
            _ = await until(2) { addressFocused }
            if preset.newTabOpensCommandBar {
                // Arc: the command bar is the address field (see commandBarKeys).
                await press("\u{1b}", [])
                check(await until(2) { controller.commandBarView == nil }, "Esc closes Arc's address (command) bar")
                return
            }
            await press(Self.left)
            await sleep(0.2)
            check(tabA.webView?.url?.path == "/page/a2" && addressFocused, "⌘← moves the caret")
            await press("[")
            check(await until(3) { tabA.webView?.url?.path == "/page/a" }, "⌘[ goes back")
            await navigate(tabA, "/page/a2")
            controller.openLocation(nil)
            let hits = server.hits("/page/a2")
            await press("r")
            check(await until(3) { server.hits("/page/a2") > hits }, "⌘R reloads")
            _ = await until(3) { !tabA.isLoading }
            controller.openLocation(nil)
            await press("2")
            check(await until(2) { model.selectedTab === model.stripTabs[1] }, "⌘2 selects tab 2")
            await home()
            controller.openLocation(nil)
            await press("f")
            check(await until(2) { controller.webContainer.isFindBarVisible }, "⌘F")
            await press("\u{1b}", [])
            await home()
            controller.openLocation(nil)
            await press("k")
            check(await until(2) { controller.commandBarView != nil }, "⌘K")
            resetFocusState()
            let doomed = await scratch("w-address")
            controller.openLocation(nil)
            await press("w")
            check(await until(2) { !model.contains(doomed) }, "⌘W")
            await home()
            controller.openLocation(nil)
            await press("t", [.command, .shift])
            check(await until(2) { model.selectedTab?.url?.path == "/page/w-address" }, "⇧⌘T")
            if let reopened = model.selectedTab, reopened !== tabA { model.close(reopened) }
            await home()
            controller.openLocation(nil)
            let count = model.allTabs.count
            await press("t")
            check(await until(2) { model.allTabs.count == count + 1 && addressFocused }, "⌘T")
            if let new = model.selectedTab, new.isNewTabPage { model.close(new) }
            await home()
            controller.openLocation(nil)
            if let next = shortcutKeys("nextTab").first {
                await press(next, in: window)
                check(await until(2) { model.selectedTab !== tabA }, "\(next.label) next tab")
            }
        }

        func findBarKeys() async {
            await home()
            await press("f")
            controller.webContainer.findBar.field.stringValue = "findme"
            await press("g")
            check(await until(2) { BrowserWindowController.findPasteboardString == "findme" && controller.webContainer.isFindBarVisible },
                  "⌘G finds the next match")
            await press("g", [.command, .shift])
            check(controller.webContainer.isFindBarVisible, "⇧⌘G finds the previous match")
            await press("l")
            check(await until(2) { addressFocused }, "⌘L")
            resetFocusState()
            await home()
            await press("f")
            let doomed = await scratch("w-find")
            await press("f")
            await press("w")
            check(await until(2) { !model.contains(doomed) }, "⌘W closes the tab")
            await home()
            await press("f")
            await press("\u{1b}", [])
            check(await until(2) { !controller.webContainer.isFindBarVisible }, "Esc closes the find bar")
        }

        func commandBarKeys() async {
            await home()
            await press("k")
            _ = await until(2) { controller.commandBarView != nil }
            await press("2")
            check(await until(2) { model.selectedTab === model.stripTabs[1] }, "⌘2 selects tab 2")
            await home()
            await press("k")
            _ = await until(2) { controller.commandBarView != nil }
            await press("\u{1b}", [])
            check(await until(2) { controller.commandBarView == nil }, "Esc closes it")
            let doomed = await scratch("w-bar")
            await press("k")
            _ = await until(2) { controller.commandBarView != nil }
            await press("w")
            check(await until(2) { !model.contains(doomed) }, "⌘W closes the tab")
            resetFocusState()
            await home()
            await press("l")
            _ = await until(2) { addressFocused }
            await press("t")
            check(await until(2) { preset.newTabOpensCommandBar ? controller.commandBarView != nil : model.selectedTab?.isNewTabPage == true },
                  "⌘T")
            resetFocusState()
            if let new = model.selectedTab, new.isNewTabPage { model.close(new) }
        }

        // MARK: Split, Peek, fullscreen, private window

        func splitKeys() async {
            await home()
            await navigate(tabB, "/page/b")
            await navigate(tabB, "/page/b2")
            controller.splits.makeSplit(tabA, tabB, focus: tabB)
            await sleep(0.2)
            check(controller.splitsIfLoaded?.visible != nil, "split shown")
            for (pane, path) in [(tabB!, "/page/b2"), (tabA!, "/page/a2")] {
                model.select(pane)
                await focusPage(pane)
                let hits = server.hits(path), other = server.hits(path == "/page/b2" ? "/page/a2" : "/page/b2")
                await press("r")
                check(await until(3) { server.hits(path) > hits }, "⌘R reloads the focused pane (\(pane.title))")
                await sleep(0.2)
                check(server.hits(path == "/page/b2" ? "/page/a2" : "/page/b2") == other, "…and not the other pane")
                _ = await until(3) { !pane.isLoading }
            }
            model.select(tabB)
            await focusPage(tabB)
            await press("[")
            check(await until(3) { tabB.webView?.url?.path == "/page/b" && tabA.webView?.url?.path == "/page/a2" }, "⌘[ goes back in the focused pane")
            await focusPage(tabB)
            await press("l")
            check(await until(2) { addressFocused }, "⌘L")
            resetFocusState()
            await focusPage(tabB)
            await press("w")
            check(await until(2) { !model.contains(tabB) && model.selectedTab === tabA }, "⌘W closes the focused pane, its partner stays")
            tabB = await open("/page/b", select: false)
            model.move(tabB, to: .tabs, index: model.stripTabs.firstIndex(of: tabA).map { $0 + 1 } ?? 1)
        }

        func peekKeys() async {
            await home()
            func showPeek(_ name: String) async -> Tab {
                let preview = Tab(url: url("/page/\(name)"))
                preview.owner = model
                let webView = preview.makeWebView()
                controller.showPeek(preview, opener: tabA)
                _ = await until(3) { !preview.isLoading && webView.url != nil }
                window.makeFirstResponder(webView)
                return preview
            }
            var preview = await showPeek("peek")
            let hits = server.hits("/page/peek")
            await press("r")
            check(await until(3) { server.hits("/page/peek") > hits }, "⌘R reloads the Peek")
            _ = await until(3) { !preview.isLoading }
            window.makeFirstResponder(preview.webView)
            let count = model.allTabs.count
            await press("w")
            check(await until(2) { controller.peek == nil && model.allTabs.count == count }, "⌘W closes the Peek, not the tab")
            preview = await showPeek("peek2")
            await press("\u{1b}", [])
            check(await until(2) { controller.peek == nil }, "Esc closes the Peek")
            preview = await showPeek("peek3")
            await press("o")
            check(await until(2) { controller.peek == nil && model.contains(preview) }, "⌘O opens the Peek as a tab")
            if model.contains(preview) { model.close(preview) }
            preview = await showPeek("peek4")
            await press("l")
            check(await until(2) { addressFocused || controller.peek != nil }, "⌘L")
            resetFocusState()
        }

        func fullscreenKeys() async {
            await home()
            guard let webView = tabA.webView else { return }
            func enter() async -> Bool {
                _ = await js(webView, "await document.getElementById('editor').requestFullscreen(); await new Promise(r => setTimeout(r, 100)); return 1")
                window.makeFirstResponder(webView)
                return await until(2) { PageFullscreen.shared.isFullscreen(webView) }
            }
            check(await enter(), "page fullscreen")
            await press("l")
            check(await until(2) { !PageFullscreen.shared.isFullscreen(webView) && addressFocused }, "⌘L leaves fullscreen and focuses the \(preset.newTabOpensCommandBar ? "command bar" : "address field")")
            resetFocusState()
            _ = await enter()
            await press("f")
            check(await until(2) { !PageFullscreen.shared.isFullscreen(webView) && controller.webContainer.isFindBarVisible }, "⌘F leaves fullscreen and finds")
            await press("\u{1b}", [])
            _ = await enter()
            await press("2")
            check(await until(2) { model.selectedTab === model.stripTabs[1] && !PageFullscreen.shared.isFullscreen(webView) }, "⌘2 switches tabs")
            await home()
            _ = await enter()
            let hits = server.hits("/page/a2")
            await press("r")
            check(await until(3) { server.hits("/page/a2") > hits }, "⌘R reloads")
            _ = await until(3) { !tabA.isLoading }
            await home()
            _ = await enter()
            await press("\u{1b}", [])
            check(await until(2) { !PageFullscreen.shared.isFullscreen(webView) }, "Esc leaves fullscreen")
            let doomed = await scratch("w-full")
            if let doomedView = doomed.webView {
                _ = await js(doomedView, "await document.body.requestFullscreen(); return 1")
                window.makeFirstResponder(doomedView)
                _ = await until(2) { PageFullscreen.shared.isFullscreen(doomedView) }
            }
            await press("w")
            check(await until(2) { !model.contains(doomed) }, "⌘W closes the tab")
        }

        func privateWindowKeys() async {
            resetFocusState()
            let privateWindow = app.openWindow(model: BrowserModel(isPrivate: true))
            let privateModel = privateWindow.model
            let tab = await open("/page/private", in: privateWindow)
            for other in privateModel.allTabs where other !== tab { privateModel.close(other) }
            guard let target = privateWindow.window else { return }
            target.makeFirstResponder(tab.webView)
            await press(Self.key("t"), in: target)
            check(await until(2) { preset.newTabOpensCommandBar ? privateWindow.commandBarView != nil
                : privateModel.allTabs.count == 2 && privateModel.selectedTab?.isPrivate == true }, "⌘T opens a private tab")
            privateWindow.dismissCommandBar(restoreFocus: false)
            if let new = privateModel.selectedTab, new.isNewTabPage { privateModel.close(new) }
            let doomed = await open("/page/private-w", in: privateWindow)
            target.makeFirstResponder(doomed.webView)
            await press(Self.key("w"), in: target)
            check(await until(2) { !privateModel.contains(doomed) }, "⌘W")
            privateModel.select(tab)
            target.makeFirstResponder(tab.webView)
            await press(Self.key("t", [.command, .shift]), in: target)
            check(await until(2) { privateModel.selectedTab?.url?.path == "/page/private-w" && privateModel.selectedTab?.isPrivate == true },
                  "⇧⌘T reopens it as a private tab")
            target.makeFirstResponder(privateModel.selectedTab?.webView)
            await press(Self.key("l"), in: target)
            check(await until(2) {
                preset.newTabOpensCommandBar ? privateWindow.commandBarView != nil
                    : Self.addressFocused(in: privateWindow)
            }, "⌘L")
            privateWindow.dismissCommandBar(restoreFocus: false)
            let windows = app.windows.count
            target.makeFirstResponder(tab.webView)
            await press(Self.key("n"), in: target)
            check(await until(2) { app.windows.count == windows + 1 && app.windows.last?.model.isPrivate == false }, "⌘N opens a normal window")
            if let new = app.windows.last, new !== privateWindow, new !== controller { new.window?.close() }
            target.makeFirstResponder(tab.webView)
            await press(Self.key("w", [.command, .shift]), in: target)
            check(await until(2) { !app.windows.contains { $0 === privateWindow } }, "⇧⌘W closes the window")
            kite.testKeyWindow = window
        }

        // MARK: Keyboard layouts

        func layoutKeys() async {
            // (layout, key code, modifiers, label, what it should do)
            enum Effect { case back, forward, zoomIn, zoomOut, actualSize, nextTab, previousTab, tab(Int), recentTabs }
            var cases: [(String, UInt16, NSEvent.ModifierFlags, String, Effect)] = [
                ("Hungarian", 33, [.command], "⌘ő = ⌘[", .back),
                ("Hungarian", 30, [.command], "⌘ú = ⌘]", .forward),
                ("Hungarian", 28, [.command, .option], "⌘⌥8 ([) = ⌘[", .back),
                ("Hungarian", 25, [.command, .option], "⌘⌥9 (]) = ⌘]", .forward),
                ("Hungarian", 20, [.command, .shift], "⌘⇧3 (+) = ⌘+", .zoomIn),
                ("Hungarian", 44, [.command], "⌘- = ⌘−", .zoomOut),
                ("Hungarian", 10, [.command], "⌘0 = ⌘0", .actualSize),
                ("Hungarian", 29, [.command], "⌘ö = ⌘0", .actualSize),
                ("Hungarian", 30, [.command, .shift], "⌘⇧ú = ⇧⌘]", .nextTab),
                ("Hungarian", 33, [.command, .shift], "⌘⇧ő = ⇧⌘[", .previousTab),
                ("Hungarian", 18, [.command], "⌘1", .tab(1)),
                ("German", 33, [.command], "⌘ü = ⌘[", .back),
                ("German", 23, [.command, .option], "⌘⌥5 ([) = ⌘[", .back),
                ("German", 30, [.command], "⌘+ = ⌘+", .zoomIn),
                ("German", 27, [.command], "⌘ß = ⌘−", .zoomOut),
                ("French", 18, [.command], "⌘& = ⌘1", .tab(1)),
                ("French", 19, [.command], "⌘é = ⌘2", .tab(2)),
            ]
            if !preset.controlTabShowsRecentTabs { cases.append(("Hungarian", 50, [.control], "⌃í = ⌃`", .recentTabs)) }
            for (layout, code, flags, label, effect) in cases {
                guard let key = Self.layoutKey(layout, code: code, flags, label: label) else {
                    check(false, "\(layout) layout available"); continue
                }
                await home()
                if case .forward = effect {
                    await press("[")
                    _ = await until(3) { tabA.webView?.url?.path == "/page/a" }
                    await focusPage(tabA)
                }
                if case .actualSize = effect { tabA.webView?.pageZoom = 1.5 }
                model.select(tabB)
                model.select(tabA)
                await focusPage(tabA)
                let strip = model.stripTabs, index = strip.firstIndex(of: tabA) ?? 0
                await press(key, in: window)
                let ok: Bool
                switch effect {
                case .back: ok = await until(3) { tabA.webView?.url?.path == "/page/a" }
                case .forward: ok = await until(3) { tabA.webView?.url?.path == "/page/a2" }
                case .zoomIn: ok = await until(2) { (tabA.webView?.pageZoom ?? 1) > 1.05 }
                case .zoomOut: ok = await until(2) { (tabA.webView?.pageZoom ?? 1) < 0.95 }
                case .actualSize: ok = await until(2) { abs((tabA.webView?.pageZoom ?? 0) - 1) < 0.01 }
                case .nextTab: ok = await until(2) { model.selectedTab === strip[(index + 1) % strip.count] }
                case .previousTab: ok = await until(2) { model.selectedTab === strip[(index - 1 + strip.count) % strip.count] }
                case .tab(let number): ok = await until(2) { model.selectedTab === strip[number - 1] }
                case .recentTabs: ok = await until(2) { controller.tabSwitcherView != nil }
                }
                check(ok, "\(key.label) (chars \(key.chars.debugDescription))")
                model.select(tabA)
                controller.actualSize(nil)   // also forgets the site's zoom
                controller.finishSwitcher(commit: false)
                if tabA.webView?.url?.path != "/page/a2" { await navigate(tabA, "/page/a2") }
            }
        }

        // MARK: Mouse

        func mouseKeys() async {
            await home()
            guard let webView = tabA.webView else { return }
            let window = self.window
            func mouse(_ type: NSEvent.EventType, button: Int, at point: NSPoint, flags: NSEvent.ModifierFlags = []) -> NSEvent {
                if button == 0 {
                    return NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                }
                return Self.otherMouseEvent(type, button: button, at: point, in: window, flags: flags)
            }
            let center = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
            window.sendEvent(mouse(.otherMouseDown, button: 3, at: center))
            window.sendEvent(mouse(.otherMouseUp, button: 3, at: center))
            check(await until(3) { tabA.webView?.url?.path == "/page/a" }, "mouse button 4 goes back")
            _ = await until(2) { tabA.canGoForward }
            let forwardEvent = mouse(.otherMouseDown, button: 4, at: center)
            print("    (button event: number \(forwardEvent.buttonNumber), window \(forwardEvent.window === window), can go forward \(tabA.canGoForward))")
            window.sendEvent(forwardEvent)
            window.sendEvent(mouse(.otherMouseUp, button: 4, at: center))
            check(await until(3) { tabA.webView?.url?.path == "/page/a2" }, "mouse button 5 goes forward")
            // Gestures: swipe back/forward and pinch zoom are on for every page.
            let views = model.allTabs.compactMap(\.webView)
            check(!views.isEmpty && views.allSatisfy { $0.allowsBackForwardNavigationGestures && $0.allowsMagnification },
                  "trackpad swipe back/forward and pinch zoom on (\(views.count) pages)")
            // Link clicks with modifiers (WebKit's own click path).
            func click(_ id: String, flags: NSEvent.ModifierFlags, button: Int = 0) async {
                await focusPage(tabA)
                // The link covers the page, so the click lands on it whatever the insets and zoom.
                _ = await js(webView, """
                    for (const a of document.querySelectorAll('a')) a.style.cssText = '';
                    document.getElementById('\(id)').style.cssText = 'position:fixed;left:0;top:0;width:100vw;height:100vh;z-index:9;display:block';
                    return 1
                    """)
                let point = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
                let (down, up): (NSEvent.EventType, NSEvent.EventType) = button == 2 ? (.otherMouseDown, .otherMouseUp) : (.leftMouseDown, .leftMouseUp)
                let hit = window.contentView?.hitTest(window.contentView!.convert(point, from: nil)) ?? webView
                let downEvent = button == 2 ? Self.otherMouseEvent(down, button: 2, at: point, in: window, flags: flags, local: true)
                    : mouse(down, button: button, at: point, flags: flags)
                let upEvent = button == 2 ? Self.otherMouseEvent(up, button: 2, at: point, in: window, flags: flags, local: true)
                    : mouse(up, button: button, at: point, flags: flags)
                if button == 2 { hit.otherMouseDown(with: downEvent); hit.otherMouseUp(with: upEvent) }
                else { hit.mouseDown(with: downEvent); hit.mouseUp(with: upEvent) }
            }
            for (flags, button, name, foreground) in [(NSEvent.ModifierFlags.command, 0, "⌘-click", false),
                                                       ([.command, .shift], 0, "⇧⌘-click", true),
                                                       ([], 2, "middle-click", false)] {
                let count = model.allTabs.count
                await click("link", flags: flags, button: button)
                let opened = await until(3) { model.allTabs.count == count + 1 }
                let new = model.allTabs.first { $0.url?.path == "/page/a2-next" }
                let seen = opened ? "" : await js(webView, "return clicks.join()") + " hits \(server.hits("/page/a2-next")) url \(tabA.webView?.url?.path ?? "-")"
                check(opened && new != nil && (model.selectedTab === new) == foreground,
                      "\(name) opens the link in a \(foreground ? "foreground" : "background") tab \(seen)")
                if let new { model.close(new) }
                model.select(tabA)
                await sleep(0.1)
            }
            // ⌥-click opens the link in split view (the default); with that setting off it downloads.
            let before = model.allTabs.count
            await click("link", flags: [.option])
            let split = await until(3) { controller.splitsIfLoaded?.group(for: tabA)?.count == 2 && model.allTabs.count == before + 1 }
            check(split && tabA.webView?.url?.path == "/page/a2", "⌥-click opens the link in split view beside the page")
            if let pane = controller.splitsIfLoaded?.group(for: tabA)?.tabs.first(where: { $0 !== tabA }) { model.close(pane) }
            model.select(tabA)
            await sleep(0.1)
            UserDefaults.standard.set(false, forKey: SplitManager.optionClickKey)
            let downloads = DownloadManager.shared.items.count
            await click("dl", flags: [.option])
            let downloaded = await until(3) { DownloadManager.shared.items.count == downloads + 1 } && tabA.webView?.url?.path == "/page/a2"
            UserDefaults.standard.removeObject(forKey: SplitManager.optionClickKey)
            let seen = downloaded ? "" : await js(webView, "return clicks.join()") + " hits \(server.hits("/hang/a2.bin")) url \(tabA.webView?.url?.path ?? "-")"
            check(downloaded, "⌥-click downloads the link with split view's ⌥-click off \(seen)")
            for item in DownloadManager.shared.items where item.sourceURL?.path.hasPrefix("/hang") == true {
                _ = await item.download?.cancel()
            }
        }

        // MARK: ⌘Q

        func quitKeys() async {
            let savedWarning = QuitConfirmation.isEnabled
            defer { QuitConfirmation.isEnabled = savedWarning }
            QuitConfirmation.isEnabled = false
            terminated = 0
            await home()
            await press("q")
            check(await until(2) { terminated == 1 }, "⌘Q quits")
            QuitConfirmation.isEnabled = true
            terminated = 0
            await press("q", settle: 0.3)
            check(terminated == 0 && QuitConfirmation.shared.isArmed, "Warn Before Quitting: a quick ⌘Q only warns")
            await sleep(QuitConfirmation.holdDuration + 0.3)
            check(terminated == 0 && !QuitConfirmation.shared.isArmed, "…and doesn't quit")
            await press(Self.key("q"), in: window, settle: 0.1, hold: QuitConfirmation.holdDuration + 0.2)
            check(await until(1) { terminated == 1 }, "holding ⌘Q quits")
            terminated = 0
            await press("q", settle: 0.2)
            await press("q", settle: 0.2)
            check(terminated == 1, "pressing ⌘Q twice quits")
            terminated = 0
            app.quitKite(nil)   // a menu click: no ⌘Q keystroke
            check(terminated == 1, "Quit from the menu quits at once")
            terminated = 0
        }

        // MARK: Other windows

        /// A non-browser window in front (Settings, Task Manager, Web Inspector…).
        func otherWindowKeys() async {
            resetFocusState()
            let other = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 300, height: 200), styleMask: [.titled, .closable],
                                 backing: .buffered, defer: true)
            other.isReleasedWhenClosed = false
            let tabs = app.windows.reduce(0) { $0 + $1.model.allTabs.count }
            await press(Self.key("t"), in: other)
            check(await until(2) {
                preset.newTabOpensCommandBar ? app.windows.contains { $0.commandBarView != nil }
                    : app.windows.reduce(0) { $0 + $1.model.allTabs.count } == tabs + 1
            }, "⌘T opens a tab in the browser window")
            for controller in app.windows {
                controller.dismissCommandBar(restoreFocus: false)
                if let new = controller.model.selectedTab, new.isNewTabPage, controller.model.allTabs.count > 1 { controller.model.close(new) }
            }
            other.orderBack(nil)
            await press(Self.key("w"), in: other)
            check(await until(2) { !other.isVisible }, "⌘W closes that window")
            kite.testKeyWindow = window
        }

        /// No window open: ⌘N, ⌘T, ⌘L open one; ⇧⌘T brings the last one back.
        func noWindowKeys() async {
            resetFocusState()
            let urls = Set(model.allTabs.compactMap { $0.url?.path })
            for controller in app.windows { controller.window?.performClose(nil) }
            _ = await until(2) { app.windows.isEmpty }
            check(app.windows.isEmpty, "all windows closed")
            for (key, name) in [(Self.key("n"), "⌘N"), (Self.key("t"), "⌘T"), (Self.key("l"), "⌘L")] {
                await press(key, in: nil)
                let opened = await until(2) { app.windows.count == 1 }
                let target = NSApp.target(forAction: #selector(BrowserWindowController.newTab(_:)), to: nil, from: nil).map { String(describing: type(of: $0)) } ?? "none"
                check(opened, "\(name) opens a window\(opened ? "" : " (\(app.windows.count) windows, ⌘T goes to \(target))")")
                if name == "⌘L", let only = app.windows.first {
                    let focused = Self.addressFocused(in: only)
                    check(focused, "⌘L focuses its \(preset.newTabOpensCommandBar ? "command bar" : "address field")")
                }
                for controller in app.windows {
                    controller.dismissCommandBar(restoreFocus: false)
                    controller.window?.performClose(nil)
                }
                _ = await until(2) { app.windows.isEmpty }
            }
            // The test window was closed first; ⌘T/⌘N/⌘L windows had no pages (not kept).
            var reopened: Set<String> = []
            for _ in 0..<4 where reopened != urls {
                await press(Self.key("t", [.command, .shift]), in: nil)
                _ = await until(2) { !app.windows.isEmpty }
                reopened = Set(app.windows.last?.model.allTabs.compactMap { $0.url?.path } ?? [])
                if reopened != urls { for controller in app.windows { controller.window?.performClose(nil) } }
            }
            check(reopened == urls, "⇧⌘T reopens the closed window with its tabs (\(reopened.sorted()))")
            for controller in app.windows { controller.window?.close() }
            await sleep(0.1)
        }
    }
}

extension ShortcutSelfTest.Runner {
    /// An other-button mouse event (NSEvent's factory can't set the button) at
    /// `point` in `window`, made in-process and handed straight to Kite's views.
    /// The CGEvent field holding the event's window number (what NSEvent.windowNumber reads).
    static let windowNumberField = CGEventField(rawValue: 51)!

    /// `local`: for handing straight to a view. AppKit can't be given a window-local
    /// point for a CGEvent, so the event carries no window and its screen location
    /// is numerically `point` (what a view converts as a window location).
    static func otherMouseEvent(_ type: NSEvent.EventType, button: Int, at point: NSPoint, in window: NSWindow,
                                flags: NSEvent.ModifierFlags, local: Bool = false) -> NSEvent {
        let screen = local ? point : window.convertPoint(toScreen: point)
        let height = NSScreen.screens.first?.frame.height ?? 0
        let cgType: CGEventType = type == .otherMouseDown ? .otherMouseDown : .otherMouseUp
        let cg = CGEvent(mouseEventSource: nil, mouseType: cgType, mouseCursorPosition: CGPoint(x: screen.x, y: height - screen.y),
                         mouseButton: CGMouseButton(rawValue: UInt32(button)) ?? .center)!
        cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        if !local { cg.setIntegerValueField(windowNumberField, value: Int64(window.windowNumber)) }
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        cg.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
        return NSEvent(cgEvent: cg)!
    }
}
#endif
