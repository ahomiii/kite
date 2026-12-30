import AppKit
import WebKit

// Edit ▸ Undo / Redo (⌘Z, ⇧⌘Z) for browser actions (Model/BrowserUndo.swift).
//
// Text editing keeps ⌘Z: with a text field or text view focused (address bar,
// find bar, rename fields) or an editable element focused in the page (input,
// textarea, contenteditable), Undo goes to that editor exactly as before. Only
// otherwise does it undo the window's last browser action. The page check runs in
// Kite's isolated script world (pages can't see or answer it), only when ⌘Z is
// pressed with the page focused and a browser action to undo.

extension BrowserWindowController {
    /// Records the window's user actions from now on (BrowserWindowController.init).
    func startUndo() {
        model.undo.splitsProvider = { [weak self] in
            self?.splitsIfLoaded?.groups.map { $0.tabs.map(\.id) } ?? []
        }
        model.undo.splitsApplier = { [weak self] pairs in self?.applySplits(pairs) }
        model.undo.start()
    }

    /// Ends splits the undone state doesn't have and makes the ones it has.
    private func applySplits(_ lists: [[UUID]]) {
        let wanted = Set(lists)
        if let manager = splitsIfLoaded {
            for group in manager.groups where !wanted.contains(group.tabs.map(\.id)) { manager.endSplit(group) }
        }
        for list in lists where (2...SplitManager.maxPanes).contains(list.count) {
            let current = Set(splitsIfLoaded?.groups.map { $0.tabs.map(\.id) } ?? [])
            let tabs = list.compactMap { model.tab(id: $0) }
            guard !current.contains(list), tabs.count == list.count else { continue }
            splits.split(tabs, focus: tabs.first { $0 === model.selectedTab } ?? tabs[0])
        }
    }
}

extension BrowserWindow {
    private enum UndoTarget {
        case text
        case page(WKWebView)
        case browser
    }

    /// Who ⌘Z is for, by the focused view.
    private var undoTarget: UndoTarget {
        guard let responder = firstResponder else { return .browser }
        if responder is NSText { return .text }   // field editors, text views
        if let field = responder as? NSTextField, field.isEditable { return .text }
        var view = responder as? NSView
        while let current = view {
            if let webView = current as? WKWebView { return .page(webView) }
            view = current.superview
        }
        return .browser
    }

    private var undoModel: BrowserModel? {
        // Agents' off-screen windows have no user actions; a ⌘Z an agent synthesized
        // (press_key: WebKit re-sends what the page didn't use) is never the user's.
        if AgentInput.isAgentKeystroke {
            #if DEBUG
            UndoCenter.shared.blockedAgentUndos += 1
            #endif
            return nil
        }
        guard !AgentHeadless.isHiddenWindow(self) else { return nil }
        return (windowController as? BrowserWindowController)?.model
    }

    @objc func undo(_ sender: Any?) { performUndo(true, sender) }
    @objc func redo(_ sender: Any?) { performUndo(false, sender) }

    private func performUndo(_ undo: Bool, _ sender: Any?) {
        let center = UndoCenter.shared
        guard let model = undoModel else { return editorUndo(undo, sender) }
        let hasAction = (undo ? center.undoCandidate(in: model) : center.redoCandidate(in: model)) != nil
        switch undoTarget {
        case .text:
            editorUndo(undo, sender)
        case .browser:
            if hasAction { undo ? center.undo(in: model) : center.redo(in: model) } else { editorUndo(undo, sender) }
        case .page(let webView):
            guard hasAction else { return editorUndo(undo, sender) }
            Self.pageHasEditableFocus(webView) { [weak self, weak model] editable in
                guard let self, let model else { return }
                if editable { self.editorUndo(undo, nil) }
                else if undo { center.undo(in: model) } else { center.redo(in: model) }
            }
        }
    }

    /// AppKit's own Undo/Redo (NSWindow's undo manager: typing in fields and pages).
    private func editorUndo(_ undo: Bool, _ sender: Any?) {
        let selector = undo ? #selector(BrowserWindow.undo(_:)) : #selector(BrowserWindow.redo(_:))
        guard let imp = class_getMethodImplementation(NSWindow.self, selector) else { return }
        typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        unsafeBitCast(imp, to: Action.self)(self, selector, sender as AnyObject?)
    }

    private func editorValidate(_ item: NSMenuItem) -> Bool { super.validateMenuItem(item) }

    /// Edit ▸ Undo/Redo titles: "Undo Close Tab" when ⌘Z would undo a browser action.
    func validateUndoItem(_ item: NSMenuItem) -> Bool {
        let undo = item.action == #selector(undo(_:))
        guard let model = undoModel else { return editorValidate(item) }
        switch undoTarget {
        case .text:
            return editorValidate(item)
        case .page:
            // The page has typing to undo: most likely its field is still focused.
            if undo ? undoManager?.canUndo == true : undoManager?.canRedo == true { return editorValidate(item) }
        case .browser:
            break
        }
        let center = UndoCenter.shared
        guard let title = undo ? center.undoTitle(in: model) : center.redoTitle(in: model) else { return editorValidate(item) }
        item.title = title
        return true
    }

    /// Whether the page's focus is in something editable (or in a frame, which is the
    /// page's to handle). Answers "editable" if the page doesn't answer in time.
    private static func pageHasEditableFocus(_ webView: WKWebView, _ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        let once = Once()
        let finish: @MainActor @Sendable (Bool) -> Void = { editable in
            guard !once.done else { return }
            once.done = true
            completion(editable)
        }
        FeatureWorld.run(editableFocusScript, in: webView) { value in finish((value as? Bool) ?? false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { finish(true) }
    }

    @MainActor private final class Once { var done = false }

    static let editableFocusScript = """
    (() => {
      if (document.designMode === 'on') return true;
      let e = document.activeElement;
      while (e && e.shadowRoot && e.shadowRoot.activeElement) e = e.shadowRoot.activeElement;
      if (!e || e === document.body || e === document.documentElement) return false;
      if (e.isContentEditable) return true;
      const n = e.localName || '';
      if (n === 'textarea') return !e.readOnly && !e.disabled;
      if (n === 'input') return !e.readOnly && !e.disabled &&
        !/^(button|checkbox|color|file|hidden|image|radio|range|reset|submit)$/i.test(e.type || '');
      if (/^(iframe|frame|object|embed)$/.test(n)) return true;
      return n.includes('-') && !e.shadowRoot;
    })()
    """
}

extension AppDelegate {
    // No browser window in front (all closed): ⌘Z reopens the last closed window.
    @objc func undo(_ sender: Any?) {
        guard !AgentInput.isAgentKeystroke else { return }
        UndoCenter.shared.undo(in: nil)
    }

    @objc func redo(_ sender: Any?) {
        guard !AgentInput.isAgentKeystroke else { return }
        UndoCenter.shared.redo(in: nil)
    }

    func validateAppUndoItem(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(undo(_:)):
            let title = UndoCenter.shared.undoTitle(in: nil)
            item.title = title ?? "Undo"
            return title != nil
        case #selector(redo(_:)):
            let title = UndoCenter.shared.redoTitle(in: nil)
            item.title = title ?? "Redo"
            return title != nil
        default:
            return nil
        }
    }
}
