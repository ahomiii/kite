#if DEBUG
import AppKit
import Punycode

/// Debug-only checks of the Brave chrome's model/view rules: tabs keep their
/// private group across windows, downloads stay in their kind of window,
/// private-window Shields choices are session-only, the omnibox can't be
/// spoofed with credentials or look-alike hosts, inline autocomplete applies
/// once per edit, grouping a pinned tab works, the horizontal strip is the
/// only one (vertical tabs were removed), and actions on closed tabs do nothing. Tab groups
/// behave like Chromium's (model rules, chip, editor, menus, moves between
/// windows, session, interface switches) and no Brave branding is left.
///
/// Run invisibly (never writes the session file):
///   Kite -KiteBackground YES -KiteDataDir <dir> -restoreSession NO -interface brave -KiteBraveSelfTest YES
/// Prints "BRAVE SELFTEST: n passed, m failed" and quits.
@MainActor
enum BraveSelfTest {
    private static var started = false

    static func runIfRequested(_ chrome: BraveChrome) {
        guard AppDelegate.isBackground, LaunchArguments.bool("KiteBraveSelfTest"), !started else { return }
        started = true
        SessionStore.shared.windowsProvider = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let runner = Runner(chrome)
            runner.run {
                print(runner.log.joined(separator: "\n"))
                print("BRAVE SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
                fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(runner.failed == 0 ? 0 : 1) }
            }
        }
    }

    @MainActor final class Runner {
        let chrome: BraveChrome
        var log: [String] = []
        var passed = 0
        var failed = 0
        var controller: BrowserWindowController { chrome.controller }
        var model: BrowserModel { chrome.controller.model }
        var omnibox: BraveOmnibox { chrome.toolbar.omnibox }
        let app = NSApp.delegate as! AppDelegate
        /// Windows opened by the tests (closed at the end).
        var opened: [BrowserWindowController] = []

        init(_ chrome: BraveChrome) { self.chrome = chrome }

        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1; log.append("  ok   \(name)") } else { failed += 1; log.append("  FAIL \(name)") }
        }

        /// Runs `steps` one per main-queue turn (some checks need a run loop pass).
        func run(_ done: @escaping () -> Void) {
            log.append("Brave self-test")
            // (name, seconds to wait after the step, step)
            let steps: [(String, TimeInterval, () -> Void)] = [
                ("1 private group", 0.05, privateGroup),
                ("2 downloads", 0.05, downloads),
                ("3 shields", 0.05, shields),
                ("4 omnibox display", 0.05, omniboxDisplay),
                ("4b bookmark bubble", 0.05, bookmarkBubble),
                ("5a address click selects all", 0.3, omniboxClickSelectsAll),
                ("5 inline autocomplete", 0.05, autocompleteStart),
                ("5 inline autocomplete (after ⌫)", 0.05, autocompleteAfterDelete),
                ("7 groups", 0.05, groups),
                ("10 horizontal strip only", 0.05, horizontalOnly),
                ("13 closed tabs", 0.05, closedTabs),
                ("close rule", 0.05, closeRule),
                ("14 address bar: load a page", 0, addressBarLoad),
                ("14 address bar: same-document navigation", 0, addressBarPageNavigation),
                ("14 address bar: page-initiated load", 0, addressBarUserNavigation),
                ("14 address bar: checks", 0.05, addressBarChecks),
                ("tab keyboard and split menu", 0.05, tabKeyboardAndSplit),
                ("counted find page", 0, countedPage),
                ("counted find first", 0, { self.findMatch("1/3") }),
                ("counted find next", 0, { self.findMatch("2/3") }),
                ("counted find previous", 0, { self.findMatch("1/3", backwards: true) }),
                ("counted find wraps", 0, { self.findMatch("3/3", backwards: true) }),
                ("counted find empty result", 0, { self.findMatch("No results", text: "missing") }),
                ("counted find cleanup", 0.05, { self.controller.webContainer.findBar.onClose?() }),
                ("15 group rules (model)", 0.05, groupRules),
                ("16 group chip, editor and menus", 0.05, groupStrip),
                ("17 groups across windows", 0.1, groupWindows),
                ("18 no Brave branding", 0.05, branding),
                ("18b design (Brave's measured metrics)", 0.05, design),
                ("18b new tab page", 0.05, newTabPage),
                ("18c new window built with its tab", 0.3, movedWindow),
                ("18c new window checks", 0.05, movedWindowChecks),
                ("19 interface switch keeps tabs and groups", 0.1, interfaceSwitch),
                ("19 interface switch (back)", 0.1, interfaceSwitchBack),
            ]
            var remaining = steps[...]
            func next() {
                guard let (name, delay, step) = remaining.popFirst() else {
                    for window in opened where app.windows.contains(where: { $0 === window }) { window.window?.close() }
                    done()
                    return
                }
                log.append("- \(name)")
                step()
                // A step may wait for a condition (`waitUntil`) before the next one runs.
                let proceed = { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { next() } }
                if let condition = pendingWait {
                    pendingWait = nil
                    poll(condition.check, deadline: Date().addingTimeInterval(condition.timeout)) { ok in
                        if !ok { self.check(false, condition.name) }
                        proceed()
                    }
                } else {
                    proceed()
                }
            }
            next()
        }

        private var pendingWait: (name: String, timeout: TimeInterval, check: () -> Bool)?

        /// The next step starts once `check` holds (a failed check after `timeout`).
        func waitUntil(_ name: String, timeout: TimeInterval = 5, _ check: @escaping () -> Bool) {
            pendingWait = (name, timeout, check)
        }

        private func poll(_ check: @escaping () -> Bool, deadline: Date, _ done: @escaping (Bool) -> Void) {
            if check() { done(true); return }
            guard Date() < deadline else { done(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { self.poll(check, deadline: deadline, done) }
        }

        func open(_ model: BrowserModel) -> BrowserWindowController {
            let window = app.openWindow(model: model)
            opened.append(window)
            return window
        }

        func menuItem(_ menu: NSMenu, _ title: String) -> NSMenuItem? {
            for item in menu.items {
                if item.title == title { return item }
                if let sub = item.submenu, let found = menuItem(sub, title) { return found }
            }
            return nil
        }

        func invoke(_ menu: NSMenu, _ title: String) {
            guard let item = menuItem(menu, title), let owner = item.menu, let index = owner.items.firstIndex(of: item) else {
                check(false, "menu has \"\(title)\"")
                return
            }
            owner.performActionForItem(at: index)
        }

        // MARK: 1. Tabs keep their private group in new windows

        func privateGroup() {
            let agent = BrowserModel(isPrivate: true, privateGroup: .agent)
            let a = agent.newTab(url: nil), b = agent.newTab(url: nil, select: false)
            let c = agent.newTab(url: nil, select: false), d = agent.newTab(url: nil, select: false)
            let source = open(agent)
            let tear = BraveTearOff.begin(a, from: source, grab: .zero, mouse: .zero)
            if let tear { opened.append(tear.window) }
            check(tear?.window.model.isPrivate == true && tear?.window.model.privateGroup == .agent,
                  "tear-off keeps the agent private group")
            check(tear?.window.model.allTabs == [a], "torn-off tab is in the new window")

            let group = agent.createGroup(with: [b, c])
            let before = Set(app.windows.map(ObjectIdentifier.init))
            TabGroupActions.moveGroupToNewWindow(group, from: source)
            let groupWindow = app.windows.first { !before.contains(ObjectIdentifier($0)) }
            if let groupWindow { opened.append(groupWindow) }
            check(groupWindow?.model.privateGroup == .agent && groupWindow?.model.isPrivate == true,
                  "Move group to new window keeps the private group")
            check(groupWindow?.model.liveGroups.first?.id == group.id && groupWindow?.model.allTabs.count == 2,
                  "moved group keeps its tabs")

            let before2 = Set(app.windows.map(ObjectIdentifier.init))
            _ = agent.newTab(url: nil, select: false)   // so the source keeps a tab
            let menu = TabContextMenu.build(for: d, controller: source)
            invoke(menu, menuItem(menu, "Move tab to new window") != nil ? "Move tab to new window" : "New window")
            let moved = app.windows.first { !before2.contains(ObjectIdentifier($0)) }
            if let moved { opened.append(moved) }
            check(moved?.model.privateGroup == .agent && moved?.model.allTabs == [d], "Move Tab to New Window keeps the private group")

            let user = BrowserModel(isPrivate: true, privateGroup: .user)
            let normal = BrowserModel(isPrivate: false)
            check(!BraveTearOff.canMove(from: agent, to: user), "no drop from an agent private window into a user one")
            check(!BraveTearOff.canMove(from: user, to: normal) && !BraveTearOff.canMove(from: normal, to: user),
                  "no drop between private and normal windows")
            check(BraveTearOff.canMove(from: agent, to: BrowserModel(isPrivate: true, privateGroup: .agent))
                  && BraveTearOff.canMove(from: normal, to: BrowserModel(isPrivate: false)), "same-store drops allowed")
        }

        // MARK: 2. Downloads stay in their kind of window

        func downloads() {
            let normal = BrowserModel(isPrivate: false)
            let user = BrowserModel(isPrivate: true, privateGroup: .user)
            let agent = BrowserModel(isPrivate: true, privateGroup: .agent)
            typealias Item = DownloadManager.Item
            check(Item.isVisible(isPrivate: false, group: nil, in: normal), "normal download in a normal window")
            check(!Item.isVisible(isPrivate: false, group: nil, in: user), "normal download hidden in private windows")
            check(!Item.isVisible(isPrivate: true, group: .user, in: normal), "private download hidden in normal windows")
            check(Item.isVisible(isPrivate: true, group: .user, in: user), "private download in its private window")
            check(!Item.isVisible(isPrivate: true, group: .agent, in: user), "agent private download hidden from the user's private windows")
            check(Item.isVisible(isPrivate: true, group: .agent, in: agent), "agent private download in agent windows")
            check(DownloadProgressMonitor.dockItems([]).isEmpty, "Dock counts no downloads when there are none")
            let visible = DownloadManager.shared.items(visibleIn: user)
            check(visible.allSatisfy { $0.isPrivate && $0.privateGroup == .user }, "bubble list only has the window's downloads")
        }

        // MARK: 3. Shields in private windows are session-only

        func shields() {
            let blocker = WebEngine.shared.blocker
            let host = "www.kite-selftest-shields.example"
            let site = BlockerBridge.site(for: host)
            check(blocker.isEnabled(for: host), "shields up by default")
            // Never `privateWindow: false` here: that writes the user's real allowlist.
            blocker.setEnabled(false, for: host, persistent: false)
            check(!blocker.isEnabled(for: host, isPrivate: true), "private-window toggle takes effect")
            check(blocker.isEnabled(for: host), "private-window toggle leaves normal windows alone")
            check(!blocker.disabledSites.contains(site), "private-window toggle is not persisted")
            blocker.clearSessionOverrides()
            check(blocker.isEnabled(for: host, isPrivate: true), "session choices end with the private windows")

            check(SiteBlocking.menuTitle(for: nil) == nil, "no per-site switch without a web page")

            // No Shields button or popover in Brave's UI (the blocker works silently).
            check(!omnibox.subviews.contains { String(describing: Swift.type(of: $0)).contains("Shields") },
                  "omnibox has no Shields button")
        }

        // MARK: 4b. Bookmark bubble

        func bookmarkBubble() {
            let store = BookmarkStore.shared
            // Two folders with the same name: the folder menu keeps both.
            store.addFolder(title: "Twin", to: store.bar)
            store.addFolder(title: "Twin", to: store.bar)
            let twins = (store.bar.children ?? []).filter { $0.isFolder && $0.title == "Twin" }
            let signedIn = URL(string: "https://user:secret@bubble.example/page")!
            BookmarkBubble.shared.show(for: Tab(url: signedIn), controller: controller, anchor: nil)
            let saved = store.node(for: signedIn)
            check(saved != nil && saved?.url?.password == nil && saved?.url?.user == nil,
                  "the bookmark bubble saves a page without its sign-in (\(saved?.url?.absoluteString ?? "none"))")
            let counts = BookmarkBubble.shared.testFolderCounts
            check(counts.items == counts.folders, "the bubble's folder menu has an item per folder, same names too (\(counts.items)/\(counts.folders))")
            BookmarkBubble.shared.testClose()
            if let saved = store.node(for: signedIn) { store.remove(saved) }
            for twin in twins { store.remove(twin) }
        }

        // MARK: 4. Omnibox display

        func omniboxDisplay() {
            check(SuggestionEngine.display(URL(string: "https://accounts.google.com@evil.example/")!) == "evil.example",
                  "credentials are not displayed")
            let parts = URLDisplay.parts(URL(string: "https://user:pw@www.example.com:8080/p?q")!)
            check(parts.text == "example.com:8080/p?q" && parts.hostLength == 16, "host emphasis covers the real host (\(parts.text))")
            check(URLDisplay.editString(URL(string: "https://a.com@evil.example/x")!) == "https://evil.example/x",
                  "edit text drops credentials")
            check(URLDisplay.displayHost("xn--pple-43d.com") == "xn--pple-43d.com", "mixed Latin/Cyrillic label stays punycode")
            check(URLDisplay.displayHost("xn--bcher-kva.de") == "bücher.de", "ordinary IDN is shown in Unicode")
            if let lookalike = "аррӏе".punycodeEncoded {
                check(URLDisplay.displayHost("xn--\(lookalike).com") == "xn--\(lookalike).com",
                      "all-Cyrillic look-alike of a Latin name stays punycode")
            }
            check(URLDisplay.displayHost("xn--d1acufc.xn--p1ai") == "домен.рф", "Cyrillic name under a Cyrillic TLD is shown")

            // The New Tab Page focused the omnibox at launch; the unfocused text is what's checked.
            controller.window?.makeFirstResponder(nil)
            check(!omnibox.isFocused, "omnibox unfocused")
            let spoof = Tab(url: URL(string: "https://accounts.google.com@evil.example/login"))
            omnibox.show(spoof)
            check(omnibox.displayedText == "evil.example/login", "omnibox shows the real host (\(omnibox.displayedText))")
            let long = (1...12).map { "segment\($0)" }.joined(separator: ".") + ".kite-selftest.co.uk"
            omnibox.show(Tab(url: URL(string: "https://\(long)/path")))
            let shown = omnibox.displayedText
            check(shown.hasPrefix("\u{2026}") && shown.hasSuffix(SiteOrigin.registrable(long)),
                  "long host elided from the left, site kept (\(shown))")
            omnibox.show(model.selectedTab)
        }

        // MARK: 5. Inline autocomplete

        func history(_ url: String, _ title: String = "") -> Suggestion {
            Suggestion(kind: .history, title: title, subtitle: "", url: URL(string: url))
        }
        func search(_ text: String) -> Suggestion {
            Suggestion(kind: .search, title: text, subtitle: "", url: URL(string: "https://search.example/?q=\(text)"))
        }

        var editor: NSTextView? { omnibox.field.currentEditor() as? NSTextView }

        func type(_ text: String) -> Int {
            editor?.string = text
            editor?.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            return omnibox.beginEdit(text)
        }

        /// Clicking the address selects the whole URL (Brave), also when the field
        /// editor survived focus leaving, and for the click that brings the window back.
        func omniboxClickSelectsAll() {
            guard let window = controller.window else { return }
            // Through the window (hit testing picks the view, as for a real click), down and up.
            func click(x: CGFloat = 40) {
                let point = omnibox.field.convert(NSPoint(x: x, y: omnibox.field.bounds.midY), to: nil)
                func event(_ type: NSEvent.EventType) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                // The up is queued first: a text view's mouse-down tracking loop takes it from the queue.
                if let up = event(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
                if let down = event(.leftMouseDown) { NSApp.sendEvent(down) }
                // Not taken by a tracking loop: drop it.
                _ = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true)
            }
            func all() -> Bool {
                guard let editor else { return false }
                return editor.string.count > 0 && editor.selectedRange() == NSRange(location: 0, length: (editor.string as NSString).length)
            }
            let tab = model.newTab(url: URL(string: "kite://about"), select: true)
            omnibox.show(tab)
            if let webView = tab.webView { window.makeFirstResponder(webView) }
            click()
            check(omnibox.isFocused && all(), "a click on the address (page focused) selects the whole URL (\(omnibox.isFocused) \(editor?.string ?? "nil") \(String(describing: editor?.selectedRange())) url=\(model.selectedTab?.url?.absoluteString ?? "-"))")
            editor?.setSelectedRange(NSRange(location: 3, length: 0))
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)   // back from another app
            click()
            check(all(), "the click that brings the window back selects the whole URL")
            editor?.setSelectedRange(NSRange(location: 3, length: 0))
            click(x: 30)
            check(omnibox.isFocused && editor?.selectedRange().length == 0, "a second click while editing doesn't select everything again (\(String(describing: editor?.selectedRange())))")
            if let webView = tab.webView { window.makeFirstResponder(webView) }
            click()
            check(omnibox.isFocused && all(), "after the page had focus again, one click selects the whole URL again")
            if let webView = tab.webView { window.makeFirstResponder(webView) }
            model.close(tab)
        }

        func autocompleteStart() {
            omnibox.focus()
            guard omnibox.isFocused, let editor else { check(false, "omnibox takes focus"); return }
            // Edits are per tab: another New Tab Page doesn't inherit typed text.
            let ntp1 = Tab(url: nil), ntp2 = Tab(url: nil)
            omnibox.show(ntp1)
            _ = type("typed on the first tab")
            omnibox.show(ntp2)
            check(editor.string.isEmpty && omnibox.userText.isEmpty && !omnibox.isPopupVisible, "a second New Tab Page starts empty")
            omnibox.show(model.selectedTab)
            var g = type("exa")
            omnibox.apply([search("exa")], typed: "exa", generation: g, complete: true)
            check(editor.string == "exa", "no completion without history")
            let stage2 = [search("exa"), history("https://example.com/deep/page?x=1", "Deep"), history("https://example.com/", "Example")]
            omnibox.apply(stage2, typed: "exa", generation: g, complete: true)
            check(editor.string == "example.com" && editor.selectedRange() == NSRange(location: 3, length: 8),
                  "completes the host (\(editor.string))")
            check(omnibox.inlineTarget?.absoluteString == "https://example.com/", "Return goes to the host root shown")
            omnibox.apply(stage2 + [search("example"), search("exams")], typed: "exa", generation: g, complete: true)
            check(editor.string == "example.com", "a later stage doesn't re-apply the completion (\(editor.string))")
            check(omnibox.suggestions.first?.url?.absoluteString == "https://example.com/", "completion stays the default row")

            _ = omnibox.control(omnibox.field, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))
            let picked = editor.string
            omnibox.apply(stage2 + [search("late")], typed: "exa", generation: g, complete: true)
            check(editor.string == picked && !omnibox.suggestions.contains(where: { $0.title == "late" }),
                  "a late response cannot replace the row chosen with the keyboard")

            // Only a deep URL in history: the host completion still navigates to the host root (what is shown).
            g = type("exa")
            omnibox.apply([search("exa"), history("https://example.com/deep/page?x=1")], typed: "exa", generation: g, complete: true)
            check(editor.string == "example.com" && omnibox.inlineTarget?.absoluteString == "https://example.com/",
                  "host completion never targets a deeper URL")
            // Typed into the path: completes to that full URL and goes exactly there.
            g = type("example.com/de")
            omnibox.apply([history("https://example.com/deep/page?x=1")], typed: "example.com/de", generation: g, complete: true)
            check(editor.string == "example.com/deep/page?x=1"
                  && omnibox.inlineTarget?.absoluteString == "https://example.com/deep/page?x=1", "path completion targets that URL")

            // ⌫ removes only the completion and updates the typed state.
            g = type("exa")
            omnibox.apply(stage2, typed: "exa", generation: g, complete: true)
            let handled = omnibox.control(omnibox.field, textView: editor, doCommandBy: #selector(NSResponder.deleteBackward(_:)))
            check(handled && editor.string == "exa" && omnibox.inlineTarget == nil && omnibox.userText == "exa",
                  "⌫ removes the completion (\(editor.string))")
            omnibox.apply(stage2, typed: "exa", generation: g, complete: true)
            check(editor.string == "exa", "a late stage of the old edit doesn't complete again")
            check(omnibox.isAutocompleteSuppressed, "deleting suppresses completion for this edit")
        }

        func autocompleteAfterDelete() {
            guard let editor else { check(false, "field editor still there"); return }
            check(!omnibox.isAutocompleteSuppressed, "suppression ends with the event")
            let stage = [search("exam"), history("https://example.com/")]
            var g = type("exam")
            omnibox.apply(stage, typed: "exam", generation: g, complete: true)
            check(editor.string == "example.com", "the next typed key completes again")

            // Hovering another popup row must never hijack Return away from row 0.
            omnibox.testHoverPopupRow(1)
            check(omnibox.testSelectedIndex == 0 && omnibox.inlineTarget?.absoluteString == "https://example.com/",
                  "hovering a popup row leaves row 0 selected for Return")

            // Paste and non-typing edits must never trigger inline completion; single-key typing (including after ⌘L) does.
            let pasteKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                            windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                                            isARepeat: false, keyCode: 9)
            let menuPaste = NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            let normalKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: 0, context: nil, characters: "g", charactersIgnoringModifiers: "g",
                                             isARepeat: false, keyCode: 5)
            check(!BraveOmnibox.shouldInlineComplete(text: "example.com/a", previous: "", suppressed: false, event: pasteKey),
                  "⌘V paste never triggers inline completion")
            check(!BraveOmnibox.shouldInlineComplete(text: "example.com/a", previous: "", suppressed: false, event: menuPaste),
                  "menu paste never triggers inline completion")
            check(BraveOmnibox.shouldInlineComplete(text: "g", previous: "https://apple.com/", suppressed: false, event: normalKey),
                  "first typed key after ⌘L triggers inline completion")
            check(BraveOmnibox.shouldInlineComplete(text: "gi", previous: "g", suppressed: false, event: normalKey),
                  "forward single-character typing triggers inline completion")

            // IME composition: no completion and no row preview over marked text.
            g = type("exa")
            editor.setMarkedText("m", selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: NSRange(location: 3, length: 0))
            g = omnibox.beginEdit(editor.string)
            omnibox.apply(stage, typed: editor.string, generation: g, complete: true)
            check(editor.hasMarkedText() && editor.string == "exam" && omnibox.inlineTarget == nil,
                  "no inline completion while composing (\(editor.string))")
            editor.unmarkText()

            // The dropdown closes when the window resigns key (it floats above other windows).
            if omnibox.isPopupVisible, let window = omnibox.window {
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                check(!omnibox.isPopupVisible, "dropdown hides when the window resigns key")
            }
            omnibox.hidePopup()
            controller.window?.makeFirstResponder(nil)
            check(!omnibox.isFocused, "omnibox gives focus back")
        }

        // MARK: 7. Groups

        func groups() {
            let pinned = model.newTab(url: nil, select: false)
            model.togglePin(pinned)
            check(pinned.kind == .pinned, "tab pinned")
            let group = model.createGroup(with: [pinned])
            check(model.groups.contains { $0 === group } && pinned.kind == .normal && model.group(for: pinned) === group,
                  "\"Add tab to new group\" on a pinned tab keeps the group")

            let other = model.newTab(url: nil, select: false)
            model.togglePin(other)
            let menu = TabContextMenu.build(for: other, controller: controller)
            invoke(menu, menuItem(menu, "Add tab to new group") != nil ? "Add tab to new group" : "New group")
            check(model.group(for: other) != nil && other.kind == .normal, "context menu groups a pinned tab")
            // A name typed in the chip: one model event, when it is done.
            var events = 0
            let token = model.observe { if case .structure = $0 { events += 1 } }
            if let target = model.group(for: other) {
                chrome.renameGroup(target)
                chrome.strip.nameField?.stringValue = "Wo"
                check(events == 0 && chrome.strip.nameField != nil, "typing a group name emits no structure events")
                chrome.strip.nameField?.end(commit: true)
                check(events == 1 && target.title == "Wo" && chrome.strip.nameField == nil, "a new name emits one event (\(events))")
            }
            model.removeObserver(token)
            for tab in [pinned, other] { model.close(tab) }
        }

        // MARK: 10. Horizontal strip only (Brave's default; vertical tabs were removed)

        func horizontalOnly() {
            func titles(_ menu: NSMenu?) -> [String] {
                (menu?.items ?? []).flatMap { [$0.title] + titles($0.submenu) }
            }
            let tab = model.newTab(url: nil, select: false)
            tab.setLoadingForTesting(true)
            check(chrome.strip.layers[tab.id]?.isSpinning == true, "spinner runs in the strip")
            tab.setLoadingForTesting(false)
            check(chrome.strip.layers[tab.id]?.isSpinning == false, "spinner stops in the strip")
            // A value stored by an older Kite (or set by hand) changes nothing.
            UserDefaults.standard.set(true, forKey: "braveVerticalTabs")
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            check(!chrome.strip.isHidden && chrome.strip.frame.minY == 0 && chrome.strip.frame.height == BraveTabStrip.height,
                  "stored braveVerticalTabs ignored: strip in the title bar (\(chrome.strip.frame))")
            check(chrome.toolbar.searchTabs.accessibilityPerformPress() && TabSearchPanel.shared.isShown, "horizontal search opens the tab picker")
            TabSearchPanel.shared.testDismiss()
            check(chrome.toolbar.frame.minY == BraveTabStrip.height && chrome.toolbar.searchTabs.frame.maxX < chrome.toolbar.back.frame.minX,
                  "toolbar under the strip, search before the arrows (\(chrome.toolbar.back.frame.minX))")
            let bar = chrome.toolbar!
            let row = [bar.videoDownload, bar.searchTabs, bar.back, bar.forward, bar.reload, bar.star].filter { !$0.isHidden }.map(\.frame.minX)
            let steps = zip(row.dropFirst(), row).map { $0 - $1 }
            check((steps.max() ?? 0) - (steps.min() ?? 99) <= 1 && (steps.min() ?? 0) >= 30 && (row.last ?? 0) + 28 < bar.omnibox.frame.minX,
                  "the buttons before the address bar are evenly spaced (\(steps))")
            check(controller.webContainer.frame.minX == 0 && controller.webContainer.frame.width == chrome.view.bounds.width,
                  "page spans the window width")
            UserDefaults.standard.removeObject(forKey: "braveVerticalTabs")
            let menus = titles(TabContextMenu.build(for: tab, controller: controller)) + titles(AppMenu.build(controller: controller))
                + titles(NSApp.mainMenu)
            // (The layout switch's "Vertical" is the other layout, not a vertical tabs option.)
            let layouts = Set(Interface.allCases.map(\.title))
            let hits = menus.filter { !layouts.contains($0) && ($0.localizedCaseInsensitiveContains("vertical") || $0.localizedCaseInsensitiveContains("horizontal tabs")) }
            check(hits.isEmpty, "no vertical tabs menu items (\(hits))")
            let commands = controller.commandSuggestions(matching: "vertical").filter { !$0.title.hasPrefix("Interface: ") }
                + controller.commandSuggestions(matching: "toggle sidebar")
            check(commands.isEmpty, "command bar: no vertical tabs / sidebar toggle (\(commands.map(\.title)))")
            let sidebar = NSMenuItem(title: "Toggle Sidebar", action: #selector(BrowserWindowController.toggleSidebar(_:)), keyEquivalent: "")
            check(!controller.validateMenuItem(sidebar), "Toggle Sidebar disabled (Brave has no sidebar)")
            check(!SettingsStore.keys.contains("braveVerticalTabs"), "no vertical tabs setting")
            model.close(tab)
        }

        // MARK: 13. Actions on tabs closed meanwhile

        func closedTabs() {
            let tab = model.newTab(url: nil, select: false)
            let menu = TabContextMenu.build(for: tab, controller: controller)
            let count = model.allTabs.count
            model.close(tab)
            invoke(menu, "Pin")
            check(!model.allTabs.contains(tab), "Pin on a closed tab doesn't bring it back")
            invoke(menu, "Duplicate")
            check(model.allTabs.count == count - 1, "Duplicate on a closed tab does nothing")
            let groupsBefore = model.groups.count
            if menuItem(menu, "Add tab to new group") != nil { invoke(menu, "Add tab to new group") } else { invoke(menu, "New group") }
            check(model.groups.count == groupsBefore && !model.allTabs.contains(tab), "grouping a closed tab does nothing")
            check(BraveTearOff.begin(tab, from: controller, grab: .zero, mouse: .zero) == nil, "no tear-off of a closed tab")
            chrome.strip.commitDrop(of: tab, order: model.stripTabs + [tab])
            check(!model.allTabs.contains(tab), "a drop of a closed tab is ignored")
        }

        // MARK: 14. The address bar never shows a page-initiated provisional URL

        var pageTab: Tab?
        var urlToken: BrowserModel.Token?
        var shownDuringProvisional: URL??

        func countedPage() {
            let url = URL(string: "data:text/html,One%20one%20ONE")!
            let tab = model.newTab(url: url)
            waitUntil("local page for find loads") { tab.committedURL == url && !tab.isLoading }
        }

        func findMatch(_ expected: String, text: String = "one", backwards: Bool = false) {
            if !controller.webContainer.isFindBarVisible { controller.showFindBar(nil) }
            let bar = controller.webContainer.findBar
            bar.field.stringValue = text
            controller.find(text, backwards: backwards)
            waitUntil("WebKit find returns " + expected) { bar.matchDescription == expected }
        }

        func tabKeyboardAndSplit() {
            let a = model.newTab(url: nil)
            let b = model.newTab(url: nil, select: false, after: a)
            guard let strip = chrome.strip, let window = controller.window, window.makeFirstResponder(strip) else {
                check(false, "tab strip can receive keyboard focus"); return
            }
            func key(_ code: UInt16) {
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, characters: "",
                                                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code) {
                    strip.keyDown(with: event)
                }
            }
            check(strip.keyboardTab === a, "keyboard enters the selected tab")
            let agent = Tab(url: nil, isPrivate: model.isPrivate)
            agent.agentClient = "Test Agent"
            model.insert(agent, after: a, select: false)
            key(124)
            check(strip.keyboardTab === b && model.selectedTab === a && !strip.focusRingMaskBounds.isEmpty,
                  "arrow moves the focus ring without changing the displayed tab")
            key(36)
            check(model.selectedTab === b && window.firstResponder === strip, "Return activates the focused tab")
            let menu = TabContextMenu.build(for: a, controller: controller)
            let index = menu.indexOfItem(withTitle: "New Split View with Current Tab")
            check(index >= 0 && menu.items.indices.contains(index + 1) && menu.items[index + 1].isSeparatorItem,
                  "split command ends the first tab-menu section")
            if index >= 0 { menu.performActionForItem(at: index) }
            check(controller.splitsIfLoaded?.visible?.tabs == [b, a], "background tab splits with the displayed tab")
            if let submenu = TabContextMenu.build(for: a, controller: controller).item(withTitle: "Arrange Split View")?.submenu {
                submenu.performActionForItem(at: 0)
                check(controller.splitsIfLoaded?.visible?.tabs == [a, b], "Swap Tab Positions reverses the panes")
                submenu.performActionForItem(at: 1)
                check(controller.splitsIfLoaded?.visible == nil, "Unsplit Tabs ends the split")
            } else { check(false, "existing split has arrangement commands") }
            model.close(agent)
            model.close(b)
            model.close(a)
        }

        func addressBarLoad() {
            let tab = model.newTab(url: URL(string: "about:blank"), select: true)
            pageTab = tab
            waitUntil("about:blank loads") { tab.webView != nil && !tab.isLoading && tab.committedURL?.absoluteString == "about:blank" }
        }

        func addressBarPageNavigation() {
            guard let tab = pageTab, let webView = tab.webView else { check(false, "page tab is live"); return }
            check(tab.displayURL?.absoluteString == "about:blank", "committed page shown (\(tab.displayURL?.absoluteString ?? "nil"))")
            // Same-document navigation of the page on screen: shown at once.
            webView.evaluateJavaScript("location.hash = 'kite'")
            waitUntil("fragment navigation shown") { tab.displayURL?.absoluteString == "about:blank#kite" }
        }

        func addressBarUserNavigation() {
            guard let tab = pageTab, let webView = tab.webView else { check(false, "page tab is live"); return }
            check(tab.displayURL?.absoluteString == "about:blank#kite", "same-document URL is the committed one")
            // A page-initiated load to a closed local port: while it is provisional the
            // tab's url changes, but the address bar keeps the committed page.
            let target = "http://127.0.0.1:9/kite-selftest"
            urlToken = model.observe { [weak self] event in
                guard let self, case .tab(let changed, .url) = event, changed === tab,
                      tab.url?.absoluteString == target, self.shownDuringProvisional == nil else { return }
                self.shownDuringProvisional = .some(tab.displayURL)
            }
            webView.evaluateJavaScript("location.href = '\(target)'")
            waitUntil("page-initiated navigation starts") { self.shownDuringProvisional != nil }
        }

        func addressBarChecks() {
            if let urlToken { model.removeObserver(urlToken) }
            guard let tab = pageTab else { return }
            let shown = shownDuringProvisional ?? nil
            check(shown?.absoluteString == "about:blank#kite",
                  "page-initiated provisional URL isn't shown (\(shown?.absoluteString ?? "nil"))")
            // User-initiated: shown at once, while it loads.
            let typed = URL(string: "http://127.0.0.1:9/typed")!
            tab.load(typed)
            check(tab.displayURL == typed, "a typed URL shows while it loads")
            tab.stop()
            model.close(tab)
        }

        // MARK: 15. Group rules (model, no window)

        func groupRules() {
            let m = BrowserModel(isPrivate: false)
            let t = (0..<6).map { _ in m.newTab(url: nil, select: false) }
            let g = m.createGroup(with: [t[1], t[2], t[3], t[4]], title: "G", color: .blue)
            m.removeFromGroup(t[1])
            check(m.currentSpace.tabs.firstIndex(of: t[1]) == 1 && t[1].groupID == nil && m.tabs(in: g).count == 3,
                  "Remove from group: a tab in the left half goes before the group")
            m.removeFromGroup(t[3])
            check(m.currentSpace.tabs.firstIndex(of: t[3]) == 4 && m.tabs(in: g) == [t[2], t[4]],
                  "Remove from group: a tab in the right half goes after the group")
            let link = m.newTab(url: nil, select: false, after: t[4])
            check(link.groupID == g.id && m.tabs(in: g).last === link, "a tab opened from a group's last tab joins the group")
            let plain = m.newTab(url: nil, select: false)
            check(plain.groupID == nil, "a new tab at the end (⌘T) is not grouped")
            m.duplicate(t[2])
            check(m.selectedTab?.groupID == g.id && m.selectedTab !== t[2], "Duplicate keeps the copy in the group")

            // Collapsing skips to a visible tab; ⌃Tab and closing skip collapsed tabs.
            m.select(t[2])
            m.setCollapsed(g, true)
            check(g.isCollapsed && m.selectedTab.map { !m.isHiddenInCollapsedGroup($0) } == true,
                  "collapsing the selected tab's group selects a visible tab")
            m.select(t[1])
            m.selectTab(offset: 1)
            check(m.selectedTab === t[3], "⌃Tab skips tabs in a collapsed group (\(m.stripTabs.firstIndex { $0 === m.selectedTab } ?? -1))")
            m.select(t[1])
            m.close(t[1])
            check(m.selectedTab.map { !m.isHiddenInCollapsedGroup($0) } == true, "closing a tab never selects a hidden tab")
            m.setCollapsed(g, false)

            // A group that is the whole window: collapsing opens a new tab (Chromium).
            let solo = BrowserModel(isPrivate: false)
            let s1 = solo.newTab(url: nil), s2 = solo.newTab(url: nil, select: false)
            let sg = solo.createGroup(with: [s1, s2])
            solo.select(s1)
            solo.setCollapsed(sg, true)
            check(sg.isCollapsed && solo.stripTabs.count == 3 && solo.selectedTab?.groupID == nil,
                  "collapsing the only group opens a new tab")

            // Moving a whole group; a target inside another group snaps to its end.
            let mg = BrowserModel(isPrivate: false)
            let u = (0..<6).map { _ in mg.newTab(url: nil, select: false) }
            let a = mg.createGroup(with: [u[0], u[1]], title: "A")
            let b = mg.createGroup(with: [u[3], u[4]], title: "B")
            mg.moveGroup(a, toIndex: 2)   // others: u2 u3 u4 u5 → into B's middle → after B
            check(mg.currentSpace.tabs == [u[2], u[3], u[4], u[0], u[1], u[5]], "a group dropped inside another lands after it")
            mg.moveGroup(b, toIndex: 0)
            check(mg.currentSpace.tabs.prefix(2).allSatisfy { $0.groupID == b.id }, "a group moves to the front")
            check(mg.groupBoundary(atOrAfter: 1) == 2 && mg.groupBoundary(atOrAfter: 0) == 0, "insert points skip group middles")

            // Chromium's drag rule at a group edge: the dragged tab's leading edge.
            let list = [u[2], u[5], u[0]]   // u5 dragged between u2 (no group) and u0 (A)
            let end = [u[1], u[5], u[2]]
            let snap = BraveTabStrip.dragGroup(for: u[5], at: 1, in: end, draggedMinX: 172, leftEdge: 150, buffer: 40, model: mg)
            let outside = BraveTabStrip.dragGroup(for: u[5], at: 1, in: end, draggedMinX: 190, leftEdge: 150, buffer: 40, model: mg)
            check(snap == a.id && outside == nil, "the end of a group has a bounded snap target")
            let join = BraveTabStrip.dragGroup(for: u[5], at: 1, in: list, draggedMinX: 200, leftEdge: 150, buffer: 40, model: mg)
            let stay = BraveTabStrip.dragGroup(for: u[5], at: 1, in: list, draggedMinX: 120, leftEdge: 150, buffer: 40, model: mg)
            check(join == a.id && stay == nil, "a tab dragged to a group's edge joins by position")
            u[5].groupID = a.id
            let sticky = BraveTabStrip.dragGroup(for: u[5], at: 1, in: list, draggedMinX: 140, leftEdge: 150, buffer: 40, model: mg)
            check(sticky == a.id, "the current group is sticky by a quarter tab")
            u[5].groupID = nil
            mg.setCollapsed(a, true)
            let collapsed = BraveTabStrip.dragGroup(for: u[5], at: 1, in: list, draggedMinX: 200, leftEdge: 150, buffer: 40, model: mg)
            check(collapsed == nil, "a collapsed group is never joined by dragging")

            // Menus name an unnamed group by its tabs (Chromium's content string).
            let unnamed = m.createGroup(with: [plain])
            check(TabGroupActions.displayName(unnamed, in: m) == "New Tab", "unnamed group named by its tab")

            // Session round trip keeps groups (title, color, collapsed, members).
            mg.updateGroup(b, title: "Bee", color: .orange)
            let restored = BrowserModel(record: mg.record)
            let rb = restored.group(id: b.id), ra = restored.group(id: a.id)
            check(rb?.title == "Bee" && rb?.color == .orange && rb.map { restored.tabs(in: $0).count } == 2
                  && ra?.isCollapsed == true, "groups survive a session round trip")
        }

        // MARK: 16. Group chip, editor and menus (this window)

        var stripGroup: TabGroup?

        func groupStrip() {
            let a = model.newTab(url: nil, select: false), b = model.newTab(url: nil, select: false)
            let c = model.newTab(url: nil, select: false)
            let group = model.createGroup(with: [a, b], title: "Work", color: .blue)
            stripGroup = group
            check(chrome.strip.headers[group.id]?.displayedLabel == "Work", "chip shows the name")
            if let header = chrome.strip.frame(ofHeader: group.id), let first = chrome.strip.frame(of: a) {
                check(header.maxX <= first.minX + 4, "chip sits before the group's first tab")
            }
            model.select(a)
            model.setCollapsed(group, true)
            check(chrome.strip.headers[group.id]?.displayedCount == 2, "collapsed chip shows both tabs in its count")
            check(model.selectedTab !== a && model.selectedTab !== b, "collapsing moves selection out of the group")
            check((chrome.strip.frame(of: a)?.width ?? 1) == 0, "collapsed tabs have no width")
            let children = chrome.strip.accessibilityChildren() ?? []
            let chip = children.compactMap { $0 as? NSAccessibilityElement }.first { ($0.accessibilityLabel() ?? "").hasPrefix("Tab group Work") }
            check(chip?.accessibilityLabel() == "Tab group Work, 2 tabs, collapsed", "VoiceOver reads the chip (\(chip?.accessibilityLabel() ?? "nil"))")
            check(chip?.accessibilityCustomActions()?.map(\.name) == ["Rename Group", "Group Options"], "chip has its rename and menu actions")
            _ = chip?.accessibilityPerformPress()
            check(!group.isCollapsed, "pressing the chip expands the group")
            let tabLabel = (chrome.strip.accessibilityChildren() ?? []).compactMap { $0 as? BraveTabAccessibility }
                .first { $0.tab === a }?.accessibilityLabel() ?? ""
            check(tabLabel.hasSuffix("Part of group Work"), "VoiceOver says a tab's group (\(tabLabel))")

            // The chip's menu: the sidebar's own, without what only the sidebar has.
            let groupMenu = TabGroupMenu.make(for: group, in: controller)
            let titles = groupMenu.items.map { $0.isSeparatorItem ? "-" : $0.title }
            check(titles == ["New Tab in Group", "Rename…", "Copy All Links", "Copy All Links as Markdown", "Duplicate Group", "-", "Color", "-",
                             "Move to Window", "Sort Tabs", "-", "Sleep Tabs", "Ungroup", "Close Group"], "group menu (\(titles))")
            _ = groupMenu.items.compactMap { $0.view as? TabGroupColorRow }.first?.swatches.first { $0.color == .red }?.accessibilityPerformPress()
            check(group.color == .red, "picking a color recolors the group")
            invoke(groupMenu, "New Tab in Group")
            check(model.selectedTab?.groupID == group.id && model.tabs(in: group).count == 3, "New tab in group")

            // Context menus.
            let menu = TabContextMenu.build(for: c, controller: controller)
            check(menuItem(menu, "Add tab to group")?.submenu.map { sub in
                sub.items.contains { $0.title == "New group" } && sub.items.contains { $0.title == "Work" }
            } == true, "Add tab to group ▸ New group / Work")
            invoke(menu, "Work")
            check(c.groupID == group.id, "adding a tab to an existing group")
            let grouped = TabContextMenu.build(for: c, controller: controller)
            invoke(grouped, "Remove from group")
            check(c.groupID == nil, "Remove from group")
            for tab in [c] + model.tabs(in: group) where tab !== a && tab !== b { model.close(tab) }
        }

        // MARK: 17. Groups and tabs across windows

        func groupWindows() {
            guard let group = stripGroup, let a = model.tabs(in: group).first else { check(false, "group from step 16"); return }
            let other = open(BrowserModel(isPrivate: false))
            let x = other.model.newTab(url: nil, select: false), y = other.model.newTab(url: nil, select: false)
            let otherGroup = other.model.createGroup(with: [x, y], title: "There")

            // "Move tab to another window ▸ <window>".
            let spare = model.newTab(url: nil, select: false)
            let menu = TabContextMenu.build(for: spare, controller: controller)
            let sub = menuItem(menu, "Move tab to another window")?.submenu
            check(sub?.items.first?.title == "New window" && (sub?.items.count ?? 0) >= 3, "Move tab to another window ▸ New window / windows")
            TabGroupActions.moveTab(spare, from: controller, to: other)
            check(other.model.contains(spare) && !model.contains(spare), "tab moved to the other window")

            // A tab dropped between two tabs of a group joins it.
            let incoming = model.newTab(url: nil, select: false)
            let index = other.model.currentSpace.tabs.firstIndex(of: y) ?? 0
            BraveTearOff.attach(incoming, from: controller, to: other, at: index)
            check(incoming.groupID == otherGroup.id && other.model.tabs(in: otherGroup).count == 3,
                  "a tab dropped inside another window's group joins it")

            // A whole group torn off by its chip and dropped on another window keeps its identity.
            let before = Set(app.windows.map(ObjectIdentifier.init))
            let tear = BraveTearOff.begin(group: group, from: controller, grab: .zero, mouse: .zero)
            let torn = app.windows.first { !before.contains(ObjectIdentifier($0)) }
            if let torn { opened.append(torn) }
            check(tear != nil && torn?.model.group(id: group.id)?.title == "Work" && torn?.model.tabs(in: group).count == 2
                  && model.group(id: group.id) == nil, "dragging the chip out moves the group to a new window")
            if let torn, let moved = torn.model.group(id: group.id) {
                TabGroupActions.moveGroup(moved, from: torn, to: other, at: 0)
                check(other.model.group(id: group.id)?.color == .red && other.model.tabs(in: moved).contains(a)
                      && other.model.currentSpace.tabs.first?.groupID == group.id, "the group attaches to another window's strip")
                check(!app.windows.contains { $0 === torn }, "the emptied window closes")
            }
            // And back by "Move group to new window" rules: disabled for a whole-window group.
            let lone = open(BrowserModel(isPrivate: false))
            let l1 = lone.model.newTab(url: nil)
            let loneGroup = lone.model.createGroup(with: [l1])
            check(menuItem(TabGroupMenu.make(for: loneGroup, in: lone), "New Window")?.isEnabled == false,
                  "Move to Window ▸ New Window is off for a whole-window group")
        }

        // MARK: 18. No Brave branding

        func branding() {
            func titles(_ menu: NSMenu) -> [String] {
                menu.items.flatMap { [$0.title] + ($0.submenu.map(titles) ?? []) }
            }
            let tab = model.newTab(url: URL(string: "kite://settings"), select: false)
            let all = titles(AppMenu.build(controller: controller)) + titles(TabContextMenu.build(for: tab, controller: controller))
            let banned = ["Brave", "Rewards", "Wallet", "VPN", "Leo", "Brave News", "Talk"]
            let presets = Set(Interface.allCases.map(\.title))   // the Interface ▸ submenu names every preset
            let hits = all.filter { title in !presets.contains(title) && banned.contains { title.contains($0) } }
            check(hits.isEmpty, "menus have no Brave wording (\(hits))")
            check(chrome.toolbar.appMenu.accessibilityLabel() == "Customize and control \(AppInfo.name)", "app menu label")
            controller.window?.makeFirstResponder(nil)
            omnibox.show(tab)
            check(omnibox.displayedText == "kite://settings", "internal pages read kite:// (\(omnibox.displayedText))")
            omnibox.show(model.selectedTab)
            check(!BraveIcons.path(.kiteMark, size: 16).boundingBox.isEmpty, "Kite mark icon")
            model.close(tab)
        }

        // MARK: 18b. Design: Brave 1.100's measured metrics (build/design/brave)

        func design() {
            let barShown = !chrome.bookmarksBar.isHidden
            let top = controller.webContainer.frame.minY
            check(top == 81 + (barShown ? BraveBookmarksBar.height : 0), "page starts under the toolbar's 1 pt separator (\(top))")
            // Group chips and underlines.
            let a = model.newTab(url: nil, select: false), b = model.newTab(url: nil, select: false)
            let named = model.createGroup(with: [a], title: "Work", color: .blue)
            let unnamed = model.createGroup(with: [b], color: .green)
            if let header = chrome.strip.headers[unnamed.id] {
                check(header.chipWidth == 32 && header.displayedCount == 1, "unnamed group shows its count")
            } else { check(false, "unnamed group has a chip") }
            if let header = chrome.strip.headers[named.id] {
                check((65...71).contains(header.chipWidth), "named chip reserves space for the count (\(header.chipWidth))")
            } else { check(false, "named group has a chip") }
            if let line = chrome.strip.underlineFrame(named.id), let tab = chrome.strip.frame(of: a), let chip = chrome.strip.frame(ofHeader: named.id) {
                check(line.minY == 38 && line.height == 2, "underline at the strip's bottom, 2 pt (\(line))")
                check(abs(line.minX - (chip.minX + 5)) < 0.5 && abs(line.maxX - (tab.maxX - 5)) < 0.5, "underline from the chip to the last pill, 2 pt in")
            }
            model.setCollapsed(named, true)
            if let line = chrome.strip.underlineFrame(named.id), let chip = chrome.strip.frame(ofHeader: named.id) {
                check(line.width > 0 && line.minX >= chip.minX && line.maxX <= chip.maxX, "a collapsed group keeps its underline under the chip")
            }
            check(chrome.strip.headers[named.id]?.displayedCount == 1, "collapsed chip keeps its count")
            model.ungroup(named); model.ungroup(unnamed)
            model.close(a); model.close(b)

            // Inactive window: Chromium's inactive-frame alphas.
            func alpha(_ color: NSColor) -> CGFloat {
                var value: CGFloat = -1
                NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance { value = color.usingColorSpace(.displayP3)?.alphaComponent ?? -1 }
                return value
            }
            var inactive = BravePalette(isPrivate: false)
            inactive.isWindowActive = false
            check(abs(alpha(inactive.toolbarIcon) - 0.4) < 0.01, "inactive window: toolbar icons at 40 %")
            check(abs(alpha(inactive.tabForeground) - 0.75) < 0.01, "inactive window: tab titles at 75 %")
            check(abs(alpha(inactive.stripIcon) - 0.32) < 0.01, "inactive window: strip buttons at 32 %")
            check(alpha(BravePalette(isPrivate: false).toolbarIcon) == 1, "active window: full icons")

            // Toolbar: no sidebar button, no Shields, Wallet, Leo or VPN. No side panel at all.
            check(!chrome.toolbar.subviews.contains { $0.accessibilityLabel()?.lowercased().contains("sidebar") == true },
                  "no sidebar button in the toolbar")
            BraveSidebar.toggle(controller: controller)
            BraveSidebar.show(.history, controller: controller)
            check(controller.webContainer.sidePanel == nil && !BraveSidebar.isVisible(controller: controller),
                  "no side panel in Brave (History opens its page)")
            check(model.selectedTab?.url?.host == "settings" && model.selectedTab?.url?.fragment == "history",
                  "Show History panel → Settings ▸ History")
            BraveSidebar.show(.readingList, controller: controller)
            check(model.selectedTab?.url?.host == "bookmarks" && model.selectedTab?.url?.query == "id=reading-list",
                  "Show Reading List → the Bookmarks page's Reading list")
            check(!controller.validateMenuItem(NSMenuItem(title: "", action: #selector(BrowserWindowController.toggleSidebar(_:)), keyEquivalent: "")),
                  "View ▸ Toggle Sidebar unavailable")

            // Bookmarks bar: no empty-state nag; hidden while empty, on the NTP and with "Show bookmarks bar" on.
            if chrome.bookmarksBar.isEmpty {
                let ntp = model.newTab(url: nil, select: true)
                check(chrome.bookmarksBar.isHidden, "empty bookmarks bar stays hidden on the New Tab Page")
                let always = Preferences.shared.showBookmarksBar
                Preferences.shared.showBookmarksBar = true
                check(chrome.bookmarksBar.isHidden, "empty bookmarks bar stays hidden with Show bookmarks bar on")
                Preferences.shared.showBookmarksBar = always
                model.close(ntp)
                // On by default: with bookmarks, the bar shows on every page, not only the NTP.
                check(Preferences.shared.showBookmarksBar, "Show bookmarks bar is on by default")
                let marked = URL(string: "https://bookmarked.example/")!
                BookmarkStore.shared.add(url: marked, title: "Bookmarked")
                let page = model.newTab(url: URL(string: "https://page.example/"), select: true)
                check(!chrome.bookmarksBar.isHidden, "bookmarks bar shown on a web page once there are bookmarks")
                model.close(page)
                BookmarkStore.shared.remove(url: marked)
                check(chrome.bookmarksBar.isHidden, "and hidden again when the last bookmark goes")
            }
            check(!chrome.bookmarksBar.subviews.contains { ($0 as? NSTextField)?.stringValue.contains("bookmarks bar") == true },
                  "no \"place your bookmarks here\" text")
        }

        func newTabPage() {
            let tab = model.newTab(url: nil, select: true)
            defer { model.close(tab) }
            guard let page = controller.webContainer.pageView as? BraveNewTabPage else {
                check(false, "new tab page shown")
                return
            }
            controller.browserWindow.layoutIfNeeded()
            func fields(_ view: NSView) -> [NSTextField] { view.subviews.flatMap { [$0 as? NSTextField].compactMap { $0 } + fields($0) } }
            check(!fields(page).contains { $0.isEditable }, "no search box on the new tab page: the address bar is the one")
            let file = Bundle.main.resourceURL?.appendingPathComponent("Pages/valley.heic")
            let picture = file.flatMap { Wallpaper.decode($0, maxPixels: 5120) }
            check(picture?.width == 5120, "the valley is there in 5120 px (\(picture?.width ?? 0))")
        }

        // MARK: 18c. A window created with its tab (Move tab to new window)

        var moved: BrowserWindowController?

        func movedWindow() {
            let tab = model.newTab(url: URL(string: "about:blank"), select: false)
            let before = Set(app.windows.map(ObjectIdentifier.init))
            TabGroupActions.moveTabToNewWindow(tab, from: controller)
            moved = app.windows.first { !before.contains(ObjectIdentifier($0)) }
            if let moved { opened.append(moved) }
        }

        func movedWindowChecks() {
            guard let moved, let window = moved.window else { check(false, "moved tab got a window"); return }
            let close = window.standardWindowButton(.closeButton)?.frame ?? .zero
            check(abs(close.minX - 13) < 0.5, "traffic lights at Brave's spot in a new window (x \(close.minX))")
            let editor = (moved.chrome as? BraveChrome)?.toolbar.omnibox.field.currentEditor()
            check(editor == nil || window.firstResponder !== editor, "omnibox not focused in a window opened on a page")
            window.close()
            self.moved = nil
        }

        // MARK: 19. Interface switch keeps tabs and groups (runs last: it replaces this chrome)

        var savedInterface: Any?
        var snapshot: (tabs: [UUID], groups: [UUID: [UUID]])?

        func groupSnapshot(_ m: BrowserModel) -> (tabs: [UUID], groups: [UUID: [UUID]]) {
            var groups: [UUID: [UUID]] = [:]
            for group in m.liveGroups { groups[group.id] = m.tabs(in: group).map(\.id) }
            return (m.allTabs.map(\.id), groups)
        }

        func interfaceSwitch() {
            let m = model
            let g1 = m.newTab(url: nil, select: false), g2 = m.newTab(url: nil, select: false)
            m.createGroup(with: [g1, g2], title: "Keep", color: .green)
            let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
            savedInterface = domain?["interface"]
            snapshot = groupSnapshot(m)
            Preferences.shared.interface = .arc
            check(controller.chrome is ArcChrome && groupSnapshot(m).tabs.count == snapshot?.tabs.count, "live switch to Arc keeps tabs")
            if let arc = controller.chrome as? ArcChrome, let keep = m.liveGroups.first(where: { $0.title == "Keep" }) {
                arc.root.layoutSubtreeIfNeeded()
                let header = arc.sidebar.currentSpace?.groupHeader(for: keep)
                let rows = m.tabs(in: keep).compactMap { arc.sidebar.currentSpace?.row(for: $0) }
                check(groupSnapshot(m).groups == snapshot?.groups && header?.chip.displayedName == "Keep" && rows.count == 2
                      && rows.allSatisfy { !$0.isHidden }, "Arc shows the group: chip and its tabs")
            } else {
                check(false, "Arc keeps the group")
            }
        }

        func interfaceSwitchBack() {
            let m = model
            Preferences.shared.interface = .brave
            check(ObjectIdentifier(Swift.type(of: controller.chrome!)) == ObjectIdentifier(BraveChrome.self), "back to Brave")
            let now = groupSnapshot(m)
            check(Set(now.tabs) == Set(snapshot?.tabs ?? []) && now.groups == snapshot?.groups,
                  "Brave → Arc → Brave keeps every tab and group")
            // Don't leave the test's choice in the user's defaults.
            if let saved = savedInterface { UserDefaults.standard.set(saved, forKey: "interface") }
            else { UserDefaults.standard.removeObject(forKey: "interface") }
        }

        // MARK: Window close rule

        func closeRule() {
            let agent = BrowserModel(isPrivate: true, privateGroup: .agent)
            let a = agent.newTab(url: nil)
            let window = open(agent)
            agent.addSpace(name: "Hidden", icon: "circle.fill")
            let b = agent.newTab(url: nil)          // in the hidden space
            agent.selectSpace(at: 0)
            agent.close(a)
            window.closeIfOutOfTabs()
            check(app.windows.contains { $0 === window }, "window stays while a hidden space has tabs")
            check(agent.selectedTab === b, "the space with tabs is shown")
            agent.close(b)
            window.closeIfOutOfTabs()
            check(!app.windows.contains { $0 === window }, "window closes with its last tab")
        }
    }
}
#endif
