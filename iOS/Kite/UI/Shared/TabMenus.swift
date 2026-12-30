import UIKit

/// The tab menus every place that shows tabs uses (tab overview cards, the iPad tab bar,
/// the tabs button's long-press menu), so a tab offers the same actions everywhere:
/// Safari's pin, mute, tab group and window entries, then closing. And the menus for all
/// tabs (the overview's "…"): bookmarks, links, recently closed, groups.
@MainActor
enum TabMenus {
    // MARK: One tab

    /// `includeReload`: the iPad tab bar's menu starts with Reload. `closeToRight`: its
    /// "Close Tabs to the Right".
    static func menu(for tab: Tab, in browser: BrowserViewController, includeReload: Bool = false,
                     closeToRight: Bool = false) -> UIMenu {
        let store = browser.store
        let list = store.isVisible(tab) ? store.visibleTabs : [tab]
        var page: [UIMenuElement] = []
        if includeReload, !tab.isBlank {
            page.append(UIAction(title: "Reload", image: UIImage(systemName: "arrow.clockwise")) { _ in tab.reload() })
        }
        if let url = tab.url, !tab.isBlank {
            page.append(UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.url = url })
        }
        let duplicate = UIAction(title: "Duplicate Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in
            browser.duplicate(tab)
        }
        duplicate.accessibilityIdentifier = "duplicateTab"
        page.append(duplicate)

        var state: [UIMenuElement] = [pinAction(tab, store: store)]
        state += audioActions(tab, store: store)
        if let move = moveToGroupMenu(tab, browser: browser) { state.append(move) }
        if UIApplication.shared.supportsMultipleScenes {
            let move = UIAction(title: "Move to New Window", image: UIImage(systemName: "macwindow.badge.plus")) { _ in
                browser.moveToNewWindow(tab)
            }
            if store.allTabs.count < 2 { move.attributes = .disabled }
            state.append(move)
        }

        var close: [UIMenuElement] = []
        if list.contains(where: { $0 !== tab && !$0.isPinned }) {
            let others = UIAction(title: "Close Other Tabs", image: UIImage(systemName: "xmark.square")) { _ in
                KiteHaptics.medium()
                store.closeOthers(than: tab)
            }
            others.accessibilityIdentifier = "closeOtherTabs"
            close.append(others)
        }
        if closeToRight, let index = list.firstIndex(where: { $0 === tab }),
           list.suffix(from: index + 1).contains(where: { !$0.isPinned }) {
            close.append(UIAction(title: "Close Tabs to the Right", image: UIImage(systemName: "arrow.right.to.line")) { _ in
                store.closeTabs(after: tab)
            })
        }
        let closeTab = UIAction(title: "Close Tab", image: UIImage(systemName: "xmark"), attributes: .destructive) { _ in
            store.close(tab)
        }
        closeTab.accessibilityIdentifier = "closeTab"
        close.append(closeTab)
        return UIMenu(children: [page, state, close].filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0) })
    }

    static func pinAction(_ tab: Tab, store: TabStore) -> UIAction {
        let action = UIAction(title: tab.isPinned ? "Unpin Tab" : "Pin Tab",
                              image: UIImage(systemName: tab.isPinned ? "pin.slash" : "pin")) { _ in
            KiteHaptics.selection()
            store.setPinned(tab, !tab.isPinned)
        }
        action.accessibilityIdentifier = tab.isPinned ? "unpinTab" : "pinTab"
        return action
    }

    /// Mute / Unmute Tab (when it plays or is muted), Mute Other Tabs (when others play).
    static func audioActions(_ tab: Tab, store: TabStore) -> [UIMenuElement] {
        var actions: [UIMenuElement] = []
        if tab.isMuted || tab.isAudible {
            let mute = UIAction(title: tab.isMuted ? "Unmute Tab" : "Mute Tab",
                                image: UIImage(systemName: tab.isMuted ? "speaker.wave.2" : "speaker.slash")) { _ in
                tab.setMuted(!tab.isMuted)
            }
            mute.accessibilityIdentifier = tab.isMuted ? "unmuteTab" : "muteTab"
            actions.append(mute)
        }
        let others = store.allTabs.filter { $0 !== tab && $0.isAudible && !$0.isMuted }
        if !others.isEmpty {
            actions.append(UIAction(title: "Mute Other Tabs", image: UIImage(systemName: "speaker.slash.circle")) { _ in
                for other in others { other.setMuted(true) }
            })
        }
        return actions
    }

    /// "Move to Tab Group" ▸ the other groups, the ungrouped tabs and a new group (normal
    /// tabs only: a private session has no groups).
    static func moveToGroupMenu(_ tab: Tab, browser: BrowserViewController) -> UIMenu? {
        let store = browser.store
        guard !tab.isPrivate else { return nil }
        var items: [UIMenuElement] = []
        if tab.groupID != nil {
            items.append(UIAction(title: TabGroupNames.ungroupedTitle(store), image: UIImage(systemName: "square.on.square")) { _ in
                store.moveTab(tab, toGroup: nil)
            })
        }
        for group in store.groups where group.id != tab.groupID {
            items.append(UIAction(title: group.title, image: UIImage(systemName: "square.stack")) { _ in
                store.moveTab(tab, toGroup: group.id)
            })
        }
        items.append(UIMenu(options: .displayInline, children: [
            UIAction(title: "New Tab Group", image: UIImage(systemName: "plus.square.on.square")) { _ in
                TabGroupNames.ask(title: "New Tab Group", initial: "", in: browser) { name in
                    let group = store.newGroup(title: name, show: false)
                    store.moveTab(tab, toGroup: group.id)
                }
            },
        ]))
        return UIMenu(title: "Move to Tab Group", image: UIImage(systemName: "square.stack"), children: items)
    }

    // MARK: All tabs

    /// Bookmark All Tabs, Copy Links of All Tabs (the list on screen).
    static func allTabsActions(in browser: BrowserViewController) -> [UIMenuElement] {
        let store = browser.store
        let pages = store.visibleTabs.filter { !$0.isBlank && $0.url != nil }
        guard !pages.isEmpty else { return [] }
        let bookmark = UIAction(title: "Add Bookmarks for \(pages.count == 1 ? "1 Tab" : "\(pages.count) Tabs")…",
                                image: UIImage(systemName: "book")) { _ in
            bookmarkAll(pages, in: browser)
        }
        bookmark.accessibilityIdentifier = "bookmarkAllTabs"
        let copy = UIAction(title: pages.count == 1 ? "Copy Link" : "Copy Links of \(pages.count) Tabs",
                            image: UIImage(systemName: "doc.on.doc")) { _ in
            copyLinks(of: pages)
        }
        copy.accessibilityIdentifier = "copyAllLinks"
        return [bookmark, copy]
    }

    /// Every link on its own line (Safari's Copy Links).
    static func copyLinks(of tabs: [Tab]) {
        UIPasteboard.general.string = tabs.compactMap { $0.isBlank ? nil : $0.url?.absoluteString }.joined(separator: "\n")
    }

    /// A new bookmarks folder (named like the group, or as typed) with every tab's page.
    static func bookmarkAll(_ tabs: [Tab], in browser: BrowserViewController) {
        let store = browser.store
        let initial = store.isPrivate ? "" : (store.currentGroup?.title ?? "")
        TabGroupNames.ask(title: "Add Bookmarks for \(tabs.count) Tabs", initial: initial, placeholder: "Folder Name",
                          confirm: "Save", in: browser) { name in
            addBookmarks(for: tabs, folder: name)
            KiteHaptics.light()
        }
    }

    /// The folder (at the top level of Bookmarks) holding the tabs' pages. Returns the
    /// number of bookmarks added.
    @discardableResult
    static func addBookmarks(for tabs: [Tab], folder name: String) -> Int {
        let bookmarks = BookmarkStore.shared
        let folder = bookmarks.addFolder(title: name.isEmpty ? "Saved Tabs" : name)
        var added = 0
        for tab in tabs {
            guard let url = tab.url, !tab.isBlank else { continue }
            let title = tab.title.isEmpty ? (url.host ?? url.absoluteString) : tab.title
            if bookmarks.add(url: url, title: title, to: folder) != nil { added += 1 }
        }
        return added
    }

    /// Recently Closed Tabs ▸ (most recent first), for the overview's "…" and the chromes.
    static func recentlyClosedMenu(in browser: BrowserViewController) -> UIMenu? {
        let store = browser.store
        let entries = RecentlyClosed.shared.entries(for: store)
        guard !entries.isEmpty else { return nil }
        let items: [UIMenuElement] = entries.prefix(15).map { entry in
            let title = entry.title.isEmpty ? (entry.url?.host ?? entry.url?.absoluteString ?? "Untitled") : entry.title
            return UIAction(title: title, image: TabIcons.icon(url: entry.url, title: entry.title, size: 18)) { _ in
                store.reopen(entry)
            }
        }
        let menu = UIMenu(title: "Recently Closed Tabs", image: UIImage(systemName: "clock.arrow.circlepath"), children: items)
        return menu
    }
}

/// Group names: the ungrouped list's title, and the alert that asks for a name.
@MainActor
enum TabGroupNames {
    /// "12 Tabs" (Safari's name for the ungrouped tabs); an empty list is "Start Page", which
    /// is what choosing it shows (never "0 Tabs").
    static func ungroupedTitle(_ store: TabStore) -> String {
        let count = store.tabs(inGroup: nil).count
        if count == 0 { return "Start Page" }
        return count == 1 ? "1 Tab" : "\(count) Tabs"
    }

    /// The title a list shows (the switcher, the sidebar).
    static func title(of id: UUID?, in store: TabStore) -> String {
        store.group(id: id)?.title ?? ungroupedTitle(store)
    }

    /// An alert with one text field; `done` gets the trimmed name (never empty).
    static func ask(title: String, initial: String, placeholder: String = "Name", confirm: String = "Save",
                    in browser: BrowserViewController, done: @escaping (String) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        var observer: NSObjectProtocol?
        let save = UIAlertAction(title: confirm, style: .default) { [weak alert] _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return }
            done(name)
        }
        alert.addTextField { field in
            field.text = initial
            field.placeholder = placeholder
            field.autocapitalizationType = .words
            field.clearButtonMode = .whileEditing
            field.returnKeyType = .done
            field.accessibilityIdentifier = "groupNameField"
            observer = NotificationCenter.default.addObserver(forName: UITextField.textDidChangeNotification, object: field, queue: .main) { _ in
                MainActor.assumeIsolated {
                    save.isEnabled = !(field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
            }
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
        })
        save.isEnabled = !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        alert.addAction(save)
        alert.preferredAction = save
        browser.presentOnTop(alert)
    }

    /// Asks before deleting a group (its tabs close).
    static func confirmDelete(_ group: TabGroup, in browser: BrowserViewController, sourceView: UIView?) {
        let store = browser.store
        let count = store.tabs(inGroup: group.id).count
        let message = count == 0 ? nil : (count == 1 ? "Its tab will close." : "Its \(count) tabs will close.")
        let alert = UIAlertController(title: "Delete “\(group.title)”?", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { _ in
            KiteHaptics.medium()
            store.deleteGroup(group.id)
        })
        browser.presentOnTop(alert)
    }

    /// The groups menu: Private, the ungrouped tabs, each group (a checkmark on the one on
    /// screen), then New Empty Tab Group and New Tab Group with N Tabs.
    static func switcherElements(in browser: BrowserViewController, openIfEmpty: Bool) -> [UIMenuElement] {
        let store = browser.store
        func item(_ title: String, symbol: String, current: Bool, id: String, run: @escaping () -> Void) -> UIAction {
            let action = UIAction(title: title, image: UIImage(systemName: symbol), state: current ? .on : .off) { _ in
                KiteHaptics.selection()
                run()
            }
            action.accessibilityIdentifier = id
            return action
        }
        var lists: [UIMenuElement] = [
            item(store.privateTabs.isEmpty ? "Private" : "\(store.privateTabs.count) Private", symbol: "hand.raised",
                 current: store.isPrivate, id: "group-private") {
                if store.privateTabs.isEmpty, openIfEmpty { store.open(nil, isPrivate: true) } else { store.setPrivate(true) }
            },
            item(ungroupedTitle(store), symbol: "square.on.square", current: !store.isPrivate && store.currentGroupID == nil,
                 id: "group-tabs") {
                store.showGroup(nil, openIfEmpty: openIfEmpty)
            },
        ]
        for group in store.groups {
            lists.append(item(group.title, symbol: "square.stack", current: !store.isPrivate && store.currentGroupID == group.id,
                              id: "group-\(group.title)") {
                store.showGroup(group.id, openIfEmpty: openIfEmpty)
            })
        }
        var create: [UIMenuElement] = [
            item("New Empty Tab Group", symbol: "plus.square.on.square", current: false, id: "newEmptyGroup") {
                ask(title: "New Tab Group", initial: "", in: browser) { name in
                    store.newGroup(title: name)
                    if openIfEmpty, store.visibleTabs.isEmpty { store.open(nil, isPrivate: false) }
                }
            },
        ]
        let movable = store.isPrivate ? [] : store.visibleTabs
        if !movable.isEmpty, store.currentGroupID == nil {
            create.append(item("New Tab Group with \(movable.count == 1 ? "1 Tab" : "\(movable.count) Tabs")",
                               symbol: "square.stack.3d.up", current: false, id: "newGroupFromTabs") {
                ask(title: "New Tab Group", initial: "", in: browser) { name in
                    store.newGroupFromVisibleTabs(title: name)
                }
            })
        }
        return [UIMenu(options: .displayInline, children: lists), UIMenu(options: .displayInline, children: create)]
    }

    /// Rename and Delete for the group on screen.
    static func currentGroupElements(in browser: BrowserViewController, sourceView: UIView?) -> [UIMenuElement] {
        let store = browser.store
        guard !store.isPrivate, let group = store.currentGroup else { return [] }
        let rename = UIAction(title: "Rename “\(group.title)”…", image: UIImage(systemName: "pencil")) { _ in
            ask(title: "Rename Tab Group", initial: group.title, in: browser) { name in store.renameGroup(group.id, to: name) }
        }
        rename.accessibilityIdentifier = "renameGroup"
        let delete = UIAction(title: "Delete “\(group.title)”", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
            confirmDelete(group, in: browser, sourceView: sourceView)
        }
        delete.accessibilityIdentifier = "deleteGroup"
        return [rename, delete]
    }
}
