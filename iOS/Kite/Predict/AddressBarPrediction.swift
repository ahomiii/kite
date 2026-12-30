import UIKit

/// Feeds the shared typing predictor (`SearchPredictor`, the Mac's file) from the iOS address
/// field, in both chromes, without hooks in the bars themselves:
///
/// - candidates changed: ranked answers of `DataSources.suggestions` (which both chromes ask, and
///   which may answer several times per keystroke: history with local rows, the engine's
///   suggestions), mapped to the Mac's rows (`rows(for:typed:)`);
/// - the text deleted, the field done (Return, a pick, Cancel, a tap outside): the field's own
///   `UITextField` notifications. The close is handled a run loop turn later, so a commit made
///   in the same turn (Return: the field ends editing, then the chrome opens the text) comes first;
/// - commit: `BrowserViewController.navigate` (Return and every row that opens a page) calls
///   `willOpen`; a "Switch to Tab" pick is seen at the close (the window's tab changed to that
///   row's tab);
/// - composing (an input method's marked text): `SearchPredictor.isComposing`.
///
/// In Efficiency each keystroke costs one defaults read here and nothing else.
@MainActor
enum AddressBarPrediction {
    /// The text field the user types in, while a typing session runs.
    private static weak var field: UITextField?
    private static weak var store: TabStore?
    /// The window's tab when typing started (a "Switch to Tab" pick changes it).
    private static weak var startTab: Tab?
    /// The newest rows given to the predictor (a commit names one of them).
    private static var rows: [PredictRow] = []
    private static var observers: [NSObjectProtocol] = []

    static func install() {
        SearchPredictor.isComposing = { field?.markedTextRange != nil }
    }

    static func query(_ text: String, store: TabStore, completion: @escaping ([Suggestion]) -> Void) {
        guard Predict.mode.preloads, !store.isPrivate else {
            SuggestionEngine.shared.query(text, store: store, completion: completion)
            return
        }
        track(in: store)
        SuggestionEngine.shared.query(text, store: store, ranked: { results in
            changed(results, typed: text, in: store)
        }, completion: completion)
    }

    // MARK: Session

    private static func changed(_ results: [Suggestion], typed: String, in store: TabStore) {
        guard self.store === store, field != nil else { return }
        let mapped = Self.rows(for: results, typed: typed)
        rows = mapped
        SearchPredictor.barChanged(mapped, typed: typed, in: store)
    }

    /// Finds the field being typed in (the first responder in `store`'s window) and watches it.
    private static func track(in store: TabStore) {
        let window = BrowserViewController.forStore(store)?.viewIfLoaded?.window
        if let field, field.isFirstResponder, field.window === window, self.store === store { return }
        guard let window, let found = firstResponderField(in: window) else { return }
        if self.store !== store || field !== found { startTab = store.selected }
        field = found
        self.store = store
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UITextField.textDidChangeNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { textChanged(note.object as? UITextField) }
            },
            center.addObserver(forName: UITextField.textDidEndEditingNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { endedEditing(note.object as? UITextField) }
            },
        ]
    }

    private static func firstResponderField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField, field.isFirstResponder { return field }
        for subview in view.subviews {
            if let found = firstResponderField(in: subview) { return found }
        }
        return nil
    }

    /// The text was deleted: what was typed before is no part of what the user picks next.
    private static func textChanged(_ changed: UITextField?) {
        guard let changed, changed === field, let store, (changed.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        rows = []
        SearchPredictor.barChanged([], typed: "", in: store)
    }

    private static func endedEditing(_ ended: UITextField?) {
        guard let ended, ended === field, let store else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                // A "Switch to Tab" pick: the window shows that row's tab now.
                if let start = startTab, let selected = store.selected, selected !== start, let url = selected.url,
                   let row = rows.first(where: { $0.kind == .openTab && $0.url?.absoluteString == url.absoluteString }) {
                    SearchPredictor.barCommitted(row, in: store)
                } else {
                    SearchPredictor.barClosed(in: store)
                }
                reset()
            }
        }
    }

    private static func reset() {
        field = nil
        store = nil
        startTab = nil
        rows = []
    }

    /// BrowserViewController.navigate: the window is about to open `input` (Return, or a row of
    /// the list). Before the tab loads it, so a page loaded for it is adopted and the others
    /// get their short grace.
    static func willOpen(_ input: String, in store: TabStore) {
        guard Predict.mode.preloads, self.store === store, let url = AddressInput.url(for: input) else { return }
        let text = url.absoluteString
        let row = rows.first { $0.kind != .openTab && $0.url?.absoluteString == text }
            ?? rows.first { $0.kind != .openTab && $0.url.map { SearchFeatures.urlKey($0) == SearchFeatures.urlKey(url) } ?? false }
            ?? PredictRow(kind: .url, title: input, url: url)
        SearchPredictor.barCommitted(row, in: store)
        if self.store === store { reset() }
    }

    // MARK: Rows

    /// The iOS list as the Mac's bar would show it: the typed URL (a row the Mac has and Safari
    /// doesn't: Return opens it) or the typed search first, then open tabs (3), the local hits
    /// as history (the Top Hit, history, bookmarks, reading list: 5) and the engine's
    /// suggestions (4), the Mac's caps. Search rows get their results page as URL.
    static func rows(for results: [Suggestion], typed: String, engine: SearchEngine? = nil) -> [PredictRow] {
        let engine = engine ?? Preferences.shared.searchEngine
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let typedURL = AddressInput.directURL(text)
        var head: [PredictRow] = []
        if let typedURL {
            head.append(PredictRow(kind: .url, title: text, url: typedURL))
        } else {
            head.append(PredictRow(kind: .search, title: text, url: engine.searchURL(for: text)))
        }
        var tabs: [PredictRow] = [], local: [PredictRow] = [], searches: [PredictRow] = []
        let lower = text.lowercased()
        for result in results {
            switch result.kind {
            case .search:
                let query = result.query ?? result.title
                guard typedURL == nil, query.lowercased() != lower, searches.count < 4 else { continue }
                searches.append(PredictRow(kind: .search, title: query, url: engine.searchURL(for: query)))
            case .openTab:
                guard let url = result.url, tabs.count < 3 else { continue }
                tabs.append(PredictRow(kind: .openTab, title: result.title, url: url))
            case .topHit, .history, .bookmark, .readingList:
                guard let url = result.url, local.count < 5 else { continue }
                local.append(PredictRow(kind: .history, title: result.title, url: url, visits: result.visits, lastVisit: result.lastVisit))
            }
        }
        return head + tabs + local + searches
    }
}
