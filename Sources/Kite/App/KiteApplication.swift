import AppKit

/// Kite's NSApplication: rewrites keystrokes from non-US layouts into the
/// shortcuts they stand for before anything else sees them (`KeyLayoutFallback`).
/// Everything else is AppKit's.
final class KiteApplication: NSApplication {
    /// Agent prompts on screen (AgentUI): they may ask for attention but never take the
    /// keyboard from the app the user is in.
    static var agentPresentations = 0
    /// Self-activations refused (self-tests read it).
    private(set) static var droppedActivations = 0
    private static let activateSelector = NSSelectorFromString("_activateWithInfo:")
    private static let appKitActivate: IMP? = class_getInstanceMethod(NSApplication.self, activateSelector).map(method_getImplementation)

    /// Every self-activation ends here: `activate()`, `activateIgnoringOtherApps:`, and the
    /// one AppKit makes on its own for each modal NSAlert (sheet or panel), which no public
    /// override sees. A background Kite (self-tests, headless agents) and agent prompts
    /// never come forward by themselves: no Space switch, no stolen keyboard. Activation
    /// by the user (Dock, click, `open`) comes from the window server and isn't affected.
    @objc(_activateWithInfo:) func kiteActivate(withInfo info: NSDictionary?) {
        guard Self.allowsActivation(self) else { return }
        guard let imp = Self.appKitActivate else { return }
        typealias Activate = @convention(c) (NSApplication, Selector, NSDictionary?) -> Void
        unsafeBitCast(imp, to: Activate.self)(self, Self.activateSelector, info)
    }

    /// Whether a self-activation may go ahead (see `kiteActivate`); counts the refused ones.
    static func allowsActivation(_ app: NSApplication) -> Bool {
        if AppDelegate.isBackground || (agentPresentations > 0 && !app.isActive) {
            droppedActivations += 1
            return false
        }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        Self.handle(event, in: self) { super.sendEvent($0) }
    }

    /// Kite's event handling in front of AppKit's, for Kite's own NSApplication and for Chromium's when the
    /// Chromium engine runs the app (KiteApplicationHooks). `pass` hands the event on to AppKit.
    static func handle(_ event: NSEvent, in app: NSApplication, pass: @escaping (NSEvent) -> Void) {
        // An agent's keystroke WebKit hands back (the page didn't use it) is still the
        // agent's: Edit ▸ Undo must not take it for the user's (AgentInput.isAgentKeystroke).
        if event.type == .keyDown || event.type == .keyUp {
            // Agents type straight into their page (AgentInput.send), never through here: an
            // agent's keystroke that arrives here is one the page didn't use, handed back by
            // WebKit. It goes no further, so it can't reach the menu bar (⌘W, ⌘Q, ⌘Z…) or
            // the user's window.
            if MainActor.assumeIsolated({ AgentInput.isSynthesized(event) }) { return }
            // Settings ▸ Keyboard shortcuts is recording: the key is the recording's, before
            // any shortcut (⌘W, ⌘Q…) or the page sees it.
            if MainActor.assumeIsolated({ ShortcutRecorder.capture(event) }) { return }
            MainActor.assumeIsolated { AgentInput.dispatch(event) { route(event, in: app, pass: pass) } }
            return
        }
        route(event, in: app, pass: pass)
    }

    private static func route(_ event: NSEvent, in app: NSApplication, pass: (NSEvent) -> Void) {
        let keyWindow = app.keyWindow
        // A plain key the page didn't use, which WebKit hands back (`doneWithKeyEvent`): no
        // menu item has a plain key, but AppKit would populate the whole menu bar to look
        // for one (tens of ms on the main thread, as F asks for full screen video), so it
        // goes straight to the window, as AppKit does after finding nothing.
        if event.type == .keyDown, event === lastKeyDown, isPlainKey(event), let window = event.window ?? keyWindow {
            window.sendEvent(event)
            return
        }
        var event = event
        if event.type == .keyUp || event.type == .flagsChanged, QuitConfirmation.shared.isArmed {
            QuitConfirmation.shared.observe(event)   // hold ⌘Q to quit: let go early
        }
        if event.type == .keyDown, let rewritten = KeyLayoutFallback.rewrite(event) {
            // AppKit and WebKit read the current event while handling it.
            let setCurrent = NSSelectorFromString("_setCurrentEvent:")
            if app.responds(to: setCurrent) { app.perform(setCurrent, with: rewritten) }
            event = rewritten
        }
        if PageFullscreen.shared.swallows(event) { return }
        KeyboardFocus.willType(event, in: event.window ?? keyWindow)
        if event.type == .keyDown { lastKeyDown = event }
        if (event.type == .keyDown || event.type == .keyUp),
           PageFullscreen.shared.forwardPlayerKey(event, from: event.window ?? keyWindow) { return }
        #if DEBUG
        if Self.logsKeys, event.type == .keyDown {
            print("    key: \(event.charactersIgnoringModifiers?.debugDescription ?? "-") chars \(event.characters?.debugDescription ?? "-") code \(event.keyCode) flags \(event.modifierFlags.intersection([.command, .shift, .option, .control]).rawValue >> 16) window \(event.window.map { "\($0.windowNumber)" } ?? "nil") key \(keyWindow.map { "\($0.windowNumber)" } ?? "nil") responder \(keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "-")")
        }
        if let kite = app as? KiteApplication, let window = kite.testKeyWindow, isKeyboard(event),
           event.windowNumber == window.windowNumber || event.windowNumber == 0 {
            kite.routeAsKeyWindow(event, window)
            return
        }
        #endif
        pass(event)
    }

    /// The key going to the views (WebKit may hand it back once the page has seen it).
    private static weak var lastKeyDown: NSEvent?

    /// A printable character typed without ⌘, ⌃, ⌥ or fn (Shift is fine).
    static func isPlainKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option, .function]).isEmpty,
              let chars = event.charactersIgnoringModifiers, chars.count == 1, let scalar = chars.unicodeScalars.first else { return false }
        return scalar.value >= 0x20 && scalar.value != 0x7f && !(0xF700...0xF8FF).contains(scalar.value)
    }

    /// A link opened from another app (Kite as the default browser): Kite comes to the
    /// front with the window that got the tab, as Chrome and Brave do. macOS 14's
    /// cooperative `activate()` is refused whenever the app the link came from didn't
    /// yield activation (many don't), which left the tab opening behind that app.
    /// Chromium activates ignoring other apps here; so does Kite. The selector is
    /// called through the runtime only to keep its deprecation warning out of the build.
    func bringForward(_ window: NSWindow?) { kiteBringForward(window) }

    #if DEBUG
    /// Self-tests run in the background (`-KiteBackground YES`), where Kite is
    /// never active and has no key window, so AppKit would route keystrokes
    /// nowhere. A test sets the window it types into; keystrokes then go where
    /// they would go if that window were key: `performKeyEquivalent:` on the
    /// window (views, the page), then the menu bar, then `keyDown:` to the first
    /// responder. Menus validate against it too (`keyWindow` / `mainWindow`).
    var testKeyWindow: NSWindow?

    /// The real-launch probe runs a normal (not background) Kite that must never take
    /// the user's focus: activation is recorded instead (App/RealLaunchProbe.swift).
    @available(macOS 14, *)
    override func activate() {
        if RealLaunchProbe.isRunning { RealLaunchProbe.activationRequests += 1; return }
        super.activate()
    }

    /// Ventura's activation (NSApp.activateKite), recorded the same way.
    override func activate(ignoringOtherApps flag: Bool) {
        if #unavailable(macOS 14), RealLaunchProbe.isRunning { RealLaunchProbe.activationRequests += 1; return }
        super.activate(ignoringOtherApps: flag)
    }

    override var keyWindow: NSWindow? { testKeyWindow ?? super.keyWindow }
    override var mainWindow: NSWindow? { testKeyWindow ?? super.mainWindow }

    fileprivate static func isKeyboard(_ event: NSEvent) -> Bool {
        event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged
    }

    /// `-KiteKeyLog YES`: prints every keystroke and where it went (debugging the self-test).
    static let logsKeys = LaunchArguments.bool("KiteKeyLog")

    fileprivate func routeAsKeyWindow(_ event: NSEvent, _ window: NSWindow) {
        if event.type == .keyDown {
            if window.performKeyEquivalent(with: event) { if Self.logsKeys { print("      → window") }; return }
            if mainMenu?.performKeyEquivalent(with: event) == true { if Self.logsKeys { print("      → menu") }; return }
            if Self.logsKeys {
                let item = MenuKeys.item(for: event)
                let target = item.flatMap { item in item.action.flatMap { target(forAction: $0, to: item.target, from: item) } }
                let valid = item.map { (target as? NSMenuItemValidation)?.validateMenuItem($0) ?? true }
                print("      → keyDown (menu item \(item?.title ?? "none"), target \(target.map { String(describing: type(of: $0)) } ?? "none"), enabled \(valid.map(String.init) ?? "-"))")
            }
        }
        window.sendEvent(event)
    }
    #endif
}

extension NSApplication {
    /// KiteApplication.bringForward, for whichever NSApplication runs Kite (Chromium's too).
    func kiteBringForward(_ window: NSWindow?) {
        #if DEBUG
        if RealLaunchProbe.isRunning { activateKite(); return }   // recorded, never takes focus
        #endif
        if isHidden { unhide(nil) }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        let selector = NSSelectorFromString("activateIgnoringOtherApps:")
        if responds(to: selector) {
            typealias Activate = @convention(c) (NSApplication, Selector, ObjCBool) -> Void
            unsafeBitCast(method(for: selector), to: Activate.self)(self, selector, true)
        } else {
            activateKite()
        }
    }
}
