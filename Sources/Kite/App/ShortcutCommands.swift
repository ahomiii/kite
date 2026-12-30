import AppKit
import WebKit

/// Menu commands and key routing added for the keyboard shortcuts
/// (docs/presets.md ▸ Menu bar). The window controller answers them for its
/// window; `AppDelegate` answers the same selectors when no browser window is
/// key (nothing open, or Settings / Task Manager / Web Inspector in front).
extension BrowserWindowController {
    // MARK: File

    /// ⌘O: opens local files (Safari, Chrome): in this tab if it's empty, else in new tabs.
    @objc func openFile(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose a file to open"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self else { return }
            for (index, url) in panel.urls.enumerated() {
                self.open(url, newTab: index > 0 || !(self.model.selectedTab?.isNewTabPage ?? true))
            }
        }
    }

    /// File ▸ Close Other Tabs: closes the other unpinned tabs of the strip.
    @objc func closeOtherTabs(_ sender: Any?) {
        guard let tab = model.selectedTab else { return }
        model.undoNote("Close Other Tabs")
        for other in otherClosableTabs(than: tab) { model.close(other) }
    }

    private func otherClosableTabs(than tab: Tab) -> [Tab] {
        model.stripTabs.filter { $0 !== tab && $0.kind == .normal && model.currentSpace.tabs.contains($0) }
    }

    // MARK: Edit

    /// Arc's ⌥⇧⌘C: `[title](url)`.
    @objc func copyURLAsMarkdown(_ sender: Any?) {
        guard let tab = targetTab, let url = tab.url ?? tab.webView?.url else { return }
        let title = tab.displayTitle.replacingOccurrences(of: "]", with: "\\]")
        Self.clipboard.clearContents()
        Self.clipboard.setString("[\(title)](\(url.absoluteString))", forType: .string)
    }

    /// The pasteboard Copy URL writes to: the general one, or a private one in
    /// background self-tests (they never touch the user's clipboard).
    static var clipboard: NSPasteboard {
        usesTestPasteboards ? NSPasteboard(name: NSPasteboard.Name("com.kite.selftest.clipboard")) : .general
    }

    /// Self-tests, also the real-launch probe's normal launch, keep off the user's pasteboards.
    private static var usesTestPasteboards: Bool {
        #if DEBUG
        if RealLaunchProbe.isRunning { return true }
        #endif
        return AppDelegate.isTestBackground
    }

    /// ⌘E: the page's selection becomes the search text (the shared find pasteboard,
    /// like Safari and Chrome; ⌘G then finds it).
    @objc func useSelectionForFind(_ sender: Any?) {
        guard let webView = targetTab?.webView else { return }
        webView.evaluateJavaScript("String(window.getSelection())") { [weak self] result, _ in
            guard let text = result as? String, !text.isEmpty else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                // Private windows never leak selected text into the system-wide NSFindPboard.
                if !self.model.isPrivate { Self.findPasteboardString = text }
                if self.webContainer.isFindBarVisible { self.webContainer.findBar.field.stringValue = text }
            }
        }
    }

    /// ⌘J: scrolls the selection into view.
    @objc func jumpToSelection(_ sender: Any?) {
        targetTab?.webView?.evaluateJavaScript("""
            (() => { const s = window.getSelection(); if (!s.rangeCount) return;
              const n = s.getRangeAt(0).startContainer; (n.nodeType === 1 ? n : n.parentElement)?.scrollIntoView({block: 'center'}); })()
            """)
    }

    /// The system-wide search text (NSFindPboard), shared with other apps (a
    /// private one in background self-tests).
    static var findPasteboardString: String? {
        get { findPasteboard.string(forType: .string) }
        set {
            let board = findPasteboard
            board.clearContents()
            if let newValue { board.setString(newValue, forType: .string) }
        }
    }

    /// ⌘G / ⇧⌘G: the next match of the find bar's text, or of the last search
    /// (find pasteboard) when the bar is closed, opening it like Safari.
    func findAgain(backwards: Bool) {
        let visible = webContainer.isFindBarVisible
        var text = visible ? webContainer.findBar.field.stringValue : ""
        if text.isEmpty, !model.isPrivate { text = Self.findPasteboardString ?? "" }
        if !visible {
            showFindBar(nil)
            webContainer.findBar.field.stringValue = text
        }
        guard !text.isEmpty else { return }
        if !model.isPrivate { Self.findPasteboardString = text }
        find(text, backwards: backwards)
    }

    private static var findPasteboard: NSPasteboard {
        usesTestPasteboards ? NSPasteboard(name: NSPasteboard.Name("com.kite.selftest.find")) : NSPasteboard(name: .find)
    }

    // MARK: Bookmarks

    /// Brave's ⇧⌘D.
    @objc func bookmarkAllTabs(_ sender: Any?) { TabContextMenu.bookmarkAllTabs(self) }

    /// View ▸ Show Bookmarks: the bookmarks side panel (Arc) or page.
    @objc func showBookmarksPanel(_ sender: Any?) { BraveSidebar.show(.bookmarks, controller: self) }

    // MARK: Validation

    /// Menu validation for the commands above (nil: not one of them).
    func validateShortcutItem(_ item: NSMenuItem) -> Bool? {
        let tab = targetTab
        switch item.action {
        case #selector(openFile(_:)): return true
        case #selector(closeOtherTabs(_:)):
            return model.selectedTab.map { !otherClosableTabs(than: $0).isEmpty } ?? false
        case #selector(copyURLAsMarkdown(_:)): return tab?.url != nil || tab?.webView?.url != nil
        case #selector(useSelectionForFind(_:)), #selector(jumpToSelection(_:)): return tab?.webView != nil
        case #selector(bookmarkAllTabs(_:)):
            return Preferences.shared.interface.hasTabStrip && model.stripTabs.contains { $0.url != nil }
        case #selector(showBookmarksPanel(_:)): return true
        case #selector(reopenClosedTab(_:)):
            return !model.recentlyClosed.isEmpty || ClosedWindows.canReopen
        default: return nil
        }
    }

    // MARK: Keys and mouse buttons (BrowserWindow)

    /// Reserved shortcuts (`MenuKeys.reservedActions`) run before the page sees
    /// them: a focused editor or a page that swallows ⌘W can't block closing a tab.
    func performReservedKeyEquivalent(_ event: NSEvent) -> Bool {
        // Every reserved shortcut has ⌘ or ⌃; plain typing never walks the menu.
        guard event.type == .keyDown, !event.modifierFlags.intersection([.command, .control]).isEmpty, let item = MenuKeys.item(for: event), let action = item.action,
              MenuKeys.reservedActions.contains(action)
                || (MenuKeys.reservedWhileLoading.contains(action) && targetTab?.isLoading == true) else { return false }
        return MenuKeys.perform(item, for: event)
    }

    /// A keystroke `KeyLayoutFallback` rewrote, that no view took (the page
    /// handed it back): runs its menu command directly. NSMenu can't be relied on
    /// to match it: with a text field focused it matches by key code on the
    /// user's layout, where that key is still ő.
    func performRewrittenKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, KeyLayoutFallback.isRewritten(event), let item = MenuKeys.item(for: event) else { return false }
        return MenuKeys.perform(item, for: event)
    }

    /// Keys nothing else used (the page, a text field) by the time they reach
    /// the window: Esc stops loading (Chrome), ⌘← / ⌘→ go back / forward when
    /// the focus isn't in a text field (the page handles them itself).
    func handleUnhandledKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(KeyStroke.relevant)
        #if DEBUG
        if KiteApplication.logsKeys { print("      unhandled key \(event.keyCode), loading \(targetTab?.isLoading ?? false)") }
        #endif
        // ⌘← / ⌘→: Back's and Forward's second keys (`Shortcuts`), which the menu doesn't show.
        if flags.isEmpty == false, Shortcuts.matches("back", event) {
            guard targetTab?.canGoBack == true else { return false }
            goBack(nil)
            return true
        }
        if flags.isEmpty == false, Shortcuts.matches("forward", event) {
            guard targetTab?.canGoForward == true else { return false }
            goForward(nil)
            return true
        }
        switch (event.keyCode, flags) {
        case (53, []):
            if let tab = targetTab, tab.isLoading { tab.stop() }
            // Taken either way: AppKit matches a ⇧⎋ menu item on a plain ⎋, so an Esc the
            // page ignored opened the Task Manager (~90 ms the first time, and a window).
            return true
        case (123, []), (124, []):
            return handlePlainArrowNavigation(back: event.keyCode == 123)
        default:
            return false
        }
    }

    /// Plain ← / → (no modifiers) go back / forward when no text input, interactive widget,
    /// horizontal scroller, or video/audio player is using them.
    private func handlePlainArrowNavigation(back: Bool) -> Bool {
        if window?.firstResponder is NSTextView || PageFullscreen.shared.isActive { return false }
        guard let tab = targetTab, back ? tab.canGoBack : tab.canGoForward,
              !tab.isAudible, let webView = tab.webView else { return false }
        let committed = tab.committedURL
        let check = """
        (() => {
          if (document.fullscreenElement || document.pictureInPictureElement) return false;
          let el = document.activeElement;
          while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
          if (el) {
            const tag = (el.tagName || '').toUpperCase();
            if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'VIDEO' || tag === 'AUDIO' || el.isContentEditable) return false;
            const role = (el.getAttribute && el.getAttribute('role') || '').toLowerCase();
            if (['textbox','combobox','slider','spinbutton','listbox','menu','menubar','tablist','tree','grid'].includes(role)) return false;
          }
          for (const m of document.querySelectorAll('video, audio')) {
            if (!m.paused && !m.ended) return false;
            if (m.tagName === 'VIDEO') {
              const r = m.getBoundingClientRect();
              if (r.width >= 160 && r.height >= 90 && r.bottom > 0 && r.right > 0 && r.top < innerHeight && r.left < innerWidth) return false;
            }
          }
          return true;
        })()
        """
        webView.evaluateJavaScript(check, in: nil, in: FeatureWorld.world) { [weak self, weak tab, weak webView] result in
            MainActor.assumeIsolated {
                guard let self, let tab, let webView, tab.webView === webView,
                      self.targetTab === tab, tab.committedURL == committed,
                      case .success(let value) = result, (value as? Bool) == true else { return }
                if back { tab.goBack() } else { tab.goForward() }
            }
        }
        return true
    }

    /// Mouse buttons 4 and 5 (back / forward), anywhere in the window, like
    /// Chrome; acts on the page under the pointer (a split pane, the Peek).
    func handleNavigationMouseButton(_ event: NSEvent) -> Bool {
        guard event.type == .otherMouseDown || event.type == .otherMouseUp,
              event.buttonNumber == 3 || event.buttonNumber == 4 else { return false }
        if event.type == .otherMouseUp {
            let point = event.window === window ? event.locationInWindow
                : window?.convertPoint(fromScreen: event.locationInWindow) ?? event.locationInWindow
            let tab = tab(atWindowPoint: point) ?? targetTab
            if event.buttonNumber == 3 { tab?.goBack() } else { tab?.goForward() }
        }
        return true
    }

    /// The tab whose page is under `point` (window coordinates), if any.
    func tab(atWindowPoint point: NSPoint) -> Tab? {
        guard let content = window?.contentView, let hit = content.hitTest(content.convert(point, from: nil)) else { return nil }
        var view: NSView? = hit
        while let current = view, !(current is WKWebView) { view = current.superview }
        guard let webView = view as? WKWebView else { return nil }
        if let peek = peekView?.tab, peek.webView === webView { return peek }
        return model.allTabs.first { $0.webView === webView }
    }
}

// MARK: - App-level commands

extension AppDelegate {
    /// The browser window app-level commands act on: the frontmost one (agents'
    /// hidden windows excluded).
    var frontmostBrowser: BrowserWindowController? {
        let ordered = NSApp.orderedWindows.compactMap { $0.windowController as? BrowserWindowController }
        return ordered.first { $0.window?.isVisible == true && !AgentHeadless.isHiddenWindow($0.window) }
            ?? windows.last { $0.window?.isVisible == true && !AgentHeadless.isHiddenWindow($0.window) }
    }

    /// A browser window to run `command` in: the frontmost (brought forward), or a new one.
    private func browser(_ command: (BrowserWindowController) -> Void) {
        if let controller = frontmostBrowser {
            if !Self.isBackground { controller.window?.makeKeyAndOrderFront(nil) }
            command(controller)
        } else {
            let controller = openWindow(model: BrowserModel(isPrivate: false))
            command(controller)
        }
    }

    /// ⌘T with no browser window in front: a new tab in the frontmost window, or a new window.
    @objc func newTab(_ sender: Any?) {
        if let controller = frontmostBrowser {
            if !Self.isBackground { controller.window?.makeKeyAndOrderFront(nil) }
            controller.newTab(sender)
        } else {
            newWindow(sender)
        }
    }

    @objc func openLocation(_ sender: Any?) {
        if frontmostBrowser == nil { newWindow(sender) } else { browser { $0.openLocation(sender) } }
    }
    @objc func openCommandBar(_ sender: Any?) { browser { $0.openCommandBar(sender) } }
    @objc func openFile(_ sender: Any?) { browser { $0.openFile(sender) } }
    @objc func showHistoryPage(_ sender: Any?) { browser { $0.showHistoryPage(sender) } }
    @objc func showDownloadsPage(_ sender: Any?) { browser { $0.showDownloadsPage(sender) } }
    @objc func showBookmarkManager(_ sender: Any?) { browser { $0.showBookmarkManager(sender) } }

    /// ⇧⌘T outside a browser window: the frontmost window's last closed tab, else
    /// the last closed window (Chrome, Safari's Reopen Last Closed Window).
    @objc func reopenClosedTab(_ sender: Any?) {
        if let controller = frontmostBrowser, !controller.model.recentlyClosed.isEmpty {
            controller.reopenClosedTab(sender)
        } else {
            ClosedWindows.reopen(self)
        }
    }

    /// ⌘W when the key window isn't a browser window (Settings, Task Manager,
    /// Web Inspector…): closes that window.
    @objc func closeTab(_ sender: Any?) {
        guard let window = NSApp.keyWindow, window.styleMask.contains(.closable) else { return }
        window.performClose(sender)
    }

    /// Kite ▸ Quit (⌘Q): hold to quit when Warn Before Quitting is on (Brave, Arc).
    @objc func quitKite(_ sender: Any?) { QuitConfirmation.shared.quitRequested(event: NSApp.currentEvent) }

    @objc func toggleWarnBeforeQuitting(_ sender: Any?) { QuitConfirmation.isEnabled.toggle() }

    /// Validation for the commands above (nil: not one of them).
    func validateShortcutItem(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(reopenClosedTab(_:)):
            return frontmostBrowser.map { !$0.model.recentlyClosed.isEmpty } == true || ClosedWindows.canReopen
        case #selector(closeTab(_:)):
            return NSApp.keyWindow.map { $0.styleMask.contains(.closable) && !($0.windowController is BrowserWindowController) } ?? false
        case #selector(toggleWarnBeforeQuitting(_:)):
            // Chromium's option: Brave and Arc both offer it.
            item.state = QuitConfirmation.isEnabled ? .on : .off
            let quit = Shortcuts.display("quit")
            item.title = quit.isEmpty ? "Warn Before Quitting" : "Warn Before Quitting (\(quit))"
            return true
        default:
            return nil
        }
    }
}

// MARK: - Closed windows

/// Recently closed normal windows (⇧⌘T reopens the last one once its tabs are
/// all reopened, or when no browser window is open). In memory only, like
/// Chrome's per-session list; private windows are never kept.
@MainActor
enum ClosedWindows {
    private enum Entry {
        case window(WindowRecord)
        /// A tab-strip window closed with its last tab: that tab comes back in a new window.
        case tab(TabRecord)
    }

    /// Each with an id: Edit ▸ Undo Close Window reopens that very window (UndoCenter).
    private static var entries: [(id: UUID, entry: Entry, frame: NSRect?)] = []

    static var canReopen: Bool { !entries.isEmpty }
    static var lastID: UUID? { entries.last?.id }
    static func contains(_ id: UUID) -> Bool { entries.contains { $0.id == id } }
    static func remove(_ id: UUID) { entries.removeAll { $0.id == id } }

    /// Returns the new entry's id (nil: nothing worth reopening).
    @discardableResult
    static func windowDidClose(_ controller: BrowserWindowController) -> UUID? {
        let model = controller.model
        guard !model.isPrivate, !AgentHeadless.isAgentModel(model) else { return nil }
        let frame = controller.window?.frame
        let id = UUID()
        // Like Chrome, a window of New Tab Pages only isn't worth reopening.
        if model.allTabs.contains(where: { $0.url != nil }) {
            entries.append((id, .window(model.record), frame))
        } else if let last = model.recentlyClosed.first {
            entries.append((id, .tab(last), frame))
        } else {
            return nil
        }
        if entries.count > 10 { entries.removeFirst() }
        return id
    }

    static func reopen(_ app: AppDelegate) {
        guard let last = entries.last else { return }
        reopen(id: last.id, app)
    }

    @discardableResult
    static func reopen(id: UUID, _ app: AppDelegate) -> BrowserWindowController? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let (_, entry, frame) = entries.remove(at: index)
        switch entry {
        case .window(let record):
            return app.openWindow(model: BrowserModel(record: record), frame: frame)
        case .tab(let record):
            let model = BrowserModel(isPrivate: false)
            let tab = Tab(record: record)
            model.insert(tab, select: true)
            if record.kind != .normal { model.move(tab, to: record.kind == .pinned ? .pinned : .favorites, index: 0) }
            return app.openWindow(model: model, frame: frame)
        }
    }
}

// MARK: - Hold ⌘Q to quit

/// Chromium's "Warn Before Quitting": ⌘Q shows "Hold ⌘Q to Quit"; keeping it
/// held for 1.5 s, or pressing it again while the notice shows, quits. A
/// menu click on Quit, the Dock, or logging out quits at once. No timers but
/// the one hold deadline; nothing runs unless the option is on.
@MainActor
final class QuitConfirmation {
    static let shared = QuitConfirmation()
    /// Chromium's kTimeToConfirmQuit.
    static let holdDuration: TimeInterval = 1.5
    /// How long the notice stays after letting go early (a second ⌘Q in it quits).
    static let lingerDuration: TimeInterval = 1.0

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "warnBeforeQuitting") }
        set { UserDefaults.standard.set(newValue, forKey: "warnBeforeQuitting") }
    }

    /// Replaced by self-tests.
    var terminate: () -> Void = { NSApp.terminate(nil) }
    private(set) var isArmed = false
    private var isHolding = false
    private var heldKeyCode: UInt16 = 0
    private var heldModifiers: NSEvent.ModifierFlags = [.command]
    private var deadline: DispatchWorkItem?
    private var panel: NSPanel?

    func quitRequested(event: NSEvent?) {
        guard Self.isEnabled, let event, event.type == .keyDown, Shortcuts.matches("quit", event),
              !Shortcuts.holdModifiers("quit").isEmpty else {
            terminate()
            return
        }
        if event.isARepeat { return }        // still holding: the deadline decides
        if isArmed { finish(quit: true); return }   // pressed again while the notice shows
        isArmed = true
        isHolding = true
        heldKeyCode = event.keyCode
        heldModifiers = Shortcuts.holdModifiers("quit")
        showNotice()
        schedule(after: Self.holdDuration) { [weak self] in self?.finish(quit: self?.isHolding == true) }
    }

    /// Every key-up / modifier change while the notice is up (KiteApplication.sendEvent):
    /// letting go of Q or ⌘ before the deadline doesn't quit.
    func observe(_ event: NSEvent) {
        guard isHolding else { return }
        let releasedQ = event.type == .keyUp && event.keyCode == heldKeyCode
        let releasedCommand = event.type == .flagsChanged && !event.modifierFlags.isSuperset(of: heldModifiers)
        if releasedQ || releasedCommand { released() }
    }

    private func released() {
        guard isHolding else { return }
        isHolding = false
        schedule(after: Self.lingerDuration) { [weak self] in self?.finish(quit: false) }
    }

    private func schedule(after delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        deadline?.cancel()
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        deadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func finish(quit: Bool) {
        deadline?.cancel()
        deadline = nil
        isArmed = false
        isHolding = false
        panel?.orderOut(nil)
        if quit { terminate() }
    }

    private func showNotice() {
        guard !AppDelegate.isBackground else { return }
        #if DEBUG
        if RealLaunchProbe.isRunning { RealLaunchProbe.quitNoticeRequests += 1; return }   // never over the user's screen
        #endif
        let panel = self.panel ?? makePanel()
        self.panel = panel
        (panel.contentView?.subviews.first as? NSTextField)?.stringValue = "Hold \(Shortcuts.display("quit")) to Quit"
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let size = NSSize(width: 300, height: 64)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .hudWindow
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        let label = NSTextField(labelWithString: "Hold \(Shortcuts.display("quit")) to Quit")
        label.font = .systemFont(ofSize: 22, weight: .medium)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: (size.height - 28) / 2, width: size.width, height: 28)
        effect.addSubview(label)
        panel.contentView = effect
        return panel
    }
}
