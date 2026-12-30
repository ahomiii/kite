import XCTest
import WebKit
@testable import Kite

/// Round two's tab features in the model: pinned tabs, tab groups, mute, Recently Closed,
/// the session record, the private lock's rules, the iPad tab bar's pinned geometry.
@MainActor
final class TabGroupsTests: XCTestCase {
    private func makeStore() -> TabStore { TabStore(sceneIdentifier: "groups-\(UUID().uuidString)") }
    private func url(_ name: String) -> URL { URL(string: "https://\(name).kite.test/")! }
    private func hosts(_ tabs: [Tab]) -> [String] { tabs.map { $0.url?.host?.replacingOccurrences(of: ".kite.test", with: "") ?? "-" } }

    // MARK: Pinned tabs

    func testPinnedTabsComeFirstAndStayAmongThemselves() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.setPinned(c, true)
        XCTAssertEqual(hosts(store.visibleTabs), ["c", "a", "b"])
        store.setPinned(b, true)
        XCTAssertEqual(hosts(store.visibleTabs), ["c", "b", "a"], "pinned after the other pinned tabs")
        store.move(a, to: 0)
        XCTAssertEqual(hosts(store.visibleTabs), ["c", "b", "a"], "an unpinned tab can't go before pinned ones")
        store.move(b, to: 5)
        XCTAssertEqual(hosts(store.visibleTabs), ["c", "b", "a"], "a pinned tab stays among pinned ones")
        store.move(b, to: 0)
        XCTAssertEqual(hosts(store.visibleTabs), ["b", "c", "a"])
        store.setPinned(b, false)
        XCTAssertEqual(hosts(store.visibleTabs), ["c", "b", "a"], "unpinned: first after the pinned tabs")
        let new = store.open(url("d"), afterCurrent: true, opener: c)
        XCTAssertFalse(new.isPinned)
        XCTAssertEqual(store.visibleTabs.firstIndex { $0 === new }, 1, "a link from a pinned tab opens after the pinned tabs")
        XCTAssertEqual(store.pinnedTabs.map(\.id), [c.id])
    }

    func testCloseAllAndCloseOthersKeepPinnedTabs() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c")), d = store.open(url("d"))
        store.setPinned(a, true)
        store.closeOthers(than: c)
        XCTAssertEqual(hosts(store.visibleTabs), ["a", "c"])
        _ = (b, d)
        store.closeAll(isPrivate: false)
        XCTAssertEqual(hosts(store.visibleTabs), ["a"], "Close All keeps the pinned tab")
        store.closeAll(isPrivate: false, includingPinned: true)
        XCTAssertTrue(store.visibleTabs.isEmpty)

        let tabs = (0..<4).map { store.open(url("t\($0)")) }
        store.setPinned(tabs[3], true)
        store.closeTabs(after: tabs[0])
        XCTAssertEqual(hosts(store.visibleTabs), ["t3", "t0"], "Close Tabs to the Right keeps pinned tabs")
    }

    func testPrivateTabsCanBePinnedButNeverJoinGroups() {
        let store = makeStore()
        let group = store.newGroup(title: "Work")
        let secret = store.open(url("secret"), isPrivate: true)
        XCTAssertNil(secret.groupID, "a private tab never has a group")
        store.setPinned(secret, true)
        XCTAssertTrue(secret.isPinned)
        store.moveTab(secret, toGroup: group.id)
        XCTAssertNil(secret.groupID)
        XCTAssertNil(store.newGroupFromVisibleTabs(title: "Nope"), "no group from private tabs")
        XCTAssertEqual(store.groups.count, 1)
        store.closeAll(isPrivate: true, includingPinned: true)
    }

    // MARK: Tab groups

    func testGroupsShowTheirOwnTabs() {
        let store = makeStore()
        let home = store.open(url("home"))
        let work = store.newGroup(title: "Work")
        XCTAssertEqual(store.currentGroupID, work.id)
        XCTAssertTrue(store.visibleTabs.isEmpty, "a new empty group shows no tabs")
        let mail = store.open(url("mail"))
        XCTAssertEqual(mail.groupID, work.id, "new tabs open in the group on screen")
        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(hosts(store.visibleTabs), ["mail"])

        store.showGroup(nil)
        XCTAssertEqual(hosts(store.visibleTabs), ["home"])
        XCTAssertTrue(store.selected === home)

        // Selecting a tab of another group (search) brings its group on screen.
        store.select(mail)
        XCTAssertEqual(store.currentGroupID, work.id)
        XCTAssertTrue(store.selected === mail)

        // Each group remembers its selected tab.
        let docs = store.open(url("docs"))
        store.select(mail)
        store.showGroup(nil)
        store.showGroup(work.id)
        XCTAssertTrue(store.selected === mail)
        _ = docs

        // Private mode and back.
        store.open(url("secret"), isPrivate: true)
        XCTAssertTrue(store.isPrivate)
        store.showGroup(work.id)
        XCTAssertFalse(store.isPrivate)
        XCTAssertEqual(store.currentGroupID, work.id)
        store.closeAll(isPrivate: true)
    }

    func testNewGroupFromTabsRenameDeleteAndUniqueNames() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b"))
        store.select(a)
        let group = store.newGroupFromVisibleTabs(title: "Trip")!
        XCTAssertEqual(store.currentGroupID, group.id)
        XCTAssertEqual(hosts(store.visibleTabs), ["a", "b"])
        XCTAssertTrue(store.selected === a, "the selected tab stays selected in its new group")
        XCTAssertTrue(store.tabs(inGroup: nil).isEmpty)
        _ = b

        XCTAssertEqual(store.newGroup(title: "trip", show: false).title, "trip 2", "names stay unique")
        XCTAssertEqual(TabStore.uniqueTitle("Trip", among: ["Trip", "Trip 2"]), "Trip 3")
        XCTAssertEqual(TabStore.uniqueTitle("  ", among: []), "Tab Group")

        store.renameGroup(group.id, to: "  Holiday ")
        XCTAssertEqual(store.group(id: group.id)?.title, "Holiday")
        store.renameGroup(group.id, to: "   ")
        XCTAssertEqual(store.group(id: group.id)?.title, "Holiday", "an empty name is ignored")

        store.deleteGroup(group.id)
        XCTAssertNil(store.group(id: group.id))
        XCTAssertNil(store.currentGroupID, "the ungrouped tabs come back")
        XCTAssertFalse(store.allTabs.contains { $0 === a || $0 === b }, "a deleted group's tabs close")
        XCTAssertEqual(store.visibleTabs.count, 1, "an empty list gets a new tab")
        XCTAssertEqual(store.groups.map(\.title), ["trip 2"])
    }

    func testMoveTabToGroup() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b"))
        let work = store.newGroup(title: "Work", show: false)
        store.select(b)
        store.setPinned(b, true)
        store.moveTab(b, toGroup: work.id)
        XCTAssertEqual(b.groupID, work.id)
        XCTAssertFalse(b.isPinned, "a moved tab arrives unpinned")
        XCTAssertEqual(hosts(store.visibleTabs), ["a"])
        XCTAssertTrue(store.selected === a, "the neighbour is selected")
        XCTAssertNil(store.currentGroupID, "moving doesn't switch groups")
        store.moveTab(b, toGroup: nil)
        XCTAssertEqual(hosts(store.visibleTabs), ["a", "b"])
        store.moveTab(a, toGroup: UUID())
        XCTAssertNil(a.groupID, "an unknown group is ignored")
    }

    /// Tabs of groups not on screen are records: no web view.
    func testGroupsOffScreenHoldNoWebViews() {
        let store = makeStore()
        let a = store.open(url("a"))
        a.ensureWebView()
        let other = store.open(url("b"))
        other.ensureWebView()
        let work = store.newGroup(title: "Work")
        let w = store.open(url("w"))
        w.ensureWebView()
        XCTAssertTrue(a.hasWebView && other.hasWebView)
        store.sleepOffScreenGroupsNow()
        XCTAssertFalse(a.hasWebView, "the ungrouped tabs are off screen")
        XCTAssertFalse(other.hasWebView)
        XCTAssertTrue(w.hasWebView, "the group on screen keeps its web views")
        XCTAssertNotNil(a.url, "a record keeps its page")
        store.showGroup(nil)
        store.sleepOffScreenGroupsNow()
        XCTAssertFalse(w.hasWebView)
        _ = work
    }

    // MARK: Recently Closed

    func testReopenRestoresPinnedAndPlace() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b")), c = store.open(url("c"))
        store.setPinned(b, true)
        store.close(b)
        store.close(c)
        let entries = RecentlyClosed.shared.entries(for: store)
        XCTAssertEqual(entries.map { $0.url?.host }, ["c.kite.test", "b.kite.test"], "most recent first")
        let reopened = store.reopen(entries[1])
        XCTAssertTrue(reopened.isPinned)
        XCTAssertEqual(hosts(store.visibleTabs), ["b", "a"])
        XCTAssertEqual(RecentlyClosed.shared.entries(for: store).count, 1, "the entry left the list")
        XCTAssertNotNil(store.reopenClosedTab())
        XCTAssertEqual(hosts(store.visibleTabs), ["b", "c", "a"], "back at its old place")
        _ = a
    }

    // MARK: Session

    func testSessionRecordKeepsGroupsPinnedMuteAndSelection() throws {
        let store = makeStore()
        let home = store.open(url("home"))
        let pinned = store.open(url("pinned"))
        store.setPinned(pinned, true)
        home.setMuted(true)
        let work = store.newGroup(title: "Work")
        let w1 = store.open(url("w1")), w2 = store.open(url("w2"))
        store.select(w1)
        _ = w2
        store.showGroup(nil)
        store.select(home)
        store.showGroup(work.id)
        store.open(url("secret"), isPrivate: true)
        store.setPrivate(false)

        let record = SessionStore.record(of: store)
        XCTAssertFalse(record.tabs.contains { $0.url?.host == "secret.kite.test" }, "private tabs are never saved")
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        let decoded = try PropertyListDecoder().decode(SessionStore.WindowRecord.self, from: data)

        let restored = makeStore()
        SessionStore.shared.apply(decoded, to: restored)
        XCTAssertEqual(restored.groups.map(\.title), ["Work"])
        XCTAssertEqual(restored.currentGroupID, work.id)
        XCTAssertEqual(hosts(restored.visibleTabs), ["w1", "w2"])
        XCTAssertEqual(restored.selected?.id, w1.id)
        XCTAssertEqual(hosts(restored.tabs(inGroup: nil)), ["pinned", "home"])
        XCTAssertTrue(restored.tabs(inGroup: nil)[0].isPinned)
        XCTAssertTrue(restored.tabs(inGroup: nil)[1].isMuted)
        XCTAssertEqual(restored.selectedTab(inGroup: nil)?.id, home.id)
        XCTAssertTrue(restored.allTabs.allSatisfy { !$0.hasWebView }, "restored tabs are records")
        XCTAssertTrue(restored.privateTabs.isEmpty)
        store.closeAll(isPrivate: true)
    }

    /// A session saved before groups existed still opens.
    func testOldSessionRecordDecodes() throws {
        struct OldTab: Codable { var id: UUID; var url: URL?; var title: String; var state: Data?; var lastActive: Date }
        struct OldWindow: Codable { var tabs: [OldTab]; var selected: UUID? }
        let tabs = [OldTab(id: UUID(), url: url("a"), title: "A", state: nil, lastActive: Date()),
                    OldTab(id: UUID(), url: url("b"), title: "B", state: nil, lastActive: Date())]
        let data = try PropertyListEncoder().encode(OldWindow(tabs: tabs, selected: tabs[1].id))
        let record = try PropertyListDecoder().decode(SessionStore.WindowRecord.self, from: data)
        let store = makeStore()
        SessionStore.shared.apply(record, to: store)
        XCTAssertEqual(hosts(store.visibleTabs), ["a", "b"])
        XCTAssertEqual(store.selected?.id, tabs[1].id)
        XCTAssertTrue(store.groups.isEmpty)
    }

    /// A record naming a group that is gone puts its tabs with the ungrouped ones.
    func testRecordWithUnknownGroupFallsBack() {
        let store = makeStore()
        let id = UUID()
        let record = SessionStore.WindowRecord(
            tabs: [SessionStore.TabRecord(id: UUID(), url: url("lost"), title: "", state: nil, lastActive: Date(), group: id)],
            selected: nil, groups: nil, currentGroup: id)
        SessionStore.shared.apply(record, to: store)
        XCTAssertNil(store.currentGroupID)
        XCTAssertEqual(hosts(store.visibleTabs), ["lost"])
    }

    /// 5 groups of 20 tabs restore as records: no web view anywhere.
    func testLargeGroupedSessionRestoresWithoutWebViews() {
        let store = makeStore()
        var groups: [TabGroup] = []
        var records: [SessionStore.TabRecord] = []
        for g in 0..<5 {
            let group = TabGroup(id: UUID(), title: "G\(g)")
            groups.append(group)
            for t in 0..<20 {
                records.append(SessionStore.TabRecord(id: UUID(), url: url("g\(g)t\(t)"), title: "", state: nil,
                                                      lastActive: Date(), group: group.id))
            }
        }
        let record = SessionStore.WindowRecord(tabs: records, selected: nil, groups: groups, currentGroup: groups[2].id)
        let start = Date()
        SessionStore.shared.apply(record, to: store)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        XCTAssertEqual(store.allTabs.count, 100)
        XCTAssertEqual(store.visibleTabs.count, 20)
        XCTAssertEqual(store.visibleTabs.first?.groupID, groups[2].id)
        XCTAssertFalse(store.allTabs.contains { $0.hasWebView })
    }

    // MARK: Mute

    func testMuteBelongsToTheTab() {
        let store = makeStore()
        let tab = store.open(url("music"))
        var changes = 0
        let token = tab.observe { _, change in if change == .audio { changes += 1 } }
        tab.setMuted(true)
        tab.setMuted(true)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(tab.audioSymbol, "speaker.slash.fill")
        let webView = tab.ensureWebView()
        if webView.responds(to: NSSelectorFromString("_mediaMutedState")) {
            XCTAssertNotEqual(webView.value(forKey: "_mediaMutedState") as? UInt ?? 0, 0, "a web view made later starts muted")
        }
        tab.setMuted(false)
        if webView.responds(to: NSSelectorFromString("_mediaMutedState")) {
            XCTAssertEqual(webView.value(forKey: "_mediaMutedState") as? UInt ?? 1, 0)
        }
        XCTAssertNil(tab.audioSymbol, "nothing playing, not muted: no speaker")
        tab.removeObserver(token)
        XCTAssertTrue(webView.responds(to: NSSelectorFromString("_isPlayingAudio")), "WebKit reports audio on iOS")
    }

    // MARK: Menus

    func testCopyLinksAndBookmarkAll() {
        let store = makeStore()
        let a = store.open(url("a")), b = store.open(url("b"))
        store.open(nil)
        TabMenus.copyLinks(of: store.visibleTabs)
        XCTAssertEqual(UIPasteboard.general.string, "https://a.kite.test/\nhttps://b.kite.test/")
        let before = BookmarkStore.shared.all().count
        let added = TabMenus.addBookmarks(for: [a, b], folder: "Saved \(UUID().uuidString.prefix(4))")
        XCTAssertEqual(added, 2)
        XCTAssertGreaterThanOrEqual(BookmarkStore.shared.all().count, before + 2)
        for tab in [a, b] { if let node = BookmarkStore.shared.node(for: tab.url!) { BookmarkStore.shared.remove(node) } }
    }

    // MARK: Private lock

    func testPrivateLockCoversOnlyPrivateWindows() {
        UserDefaults.standard.set("succeed", forKey: "KitePrivateLockAuth")
        defer {
            UserDefaults.standard.removeObject(forKey: "KitePrivateLockAuth")
            UserDefaults.standard.removeObject(forKey: PrivateLock.enabledKey)
        }
        let lock = PrivateLock.shared
        let store = makeStore()
        TabLifecycle.shared.register(store)
        store.open(url("normal"))
        XCTAssertFalse(lock.covers(store, sceneActive: false), "no private tabs: nothing to hide")
        store.open(url("secret"), isPrivate: true)
        XCTAssertTrue(lock.covers(store, sceneActive: false), "the app switcher's picture hides private pages")
        XCTAssertFalse(lock.covers(store, sceneActive: true), "not locked yet")
        lock.lockIfNeeded()
        XCTAssertTrue(lock.isLocked)
        XCTAssertTrue(lock.covers(store, sceneActive: true))
        store.setPrivate(false)
        XCTAssertFalse(lock.covers(store, sceneActive: true), "normal tabs stay usable")
        store.setPrivate(true)
        let unlocked = expectation(description: "unlocked")
        lock.unlock { ok in XCTAssertTrue(ok); unlocked.fulfill() }
        wait(for: [unlocked], timeout: 3)
        XCTAssertFalse(lock.isLocked)

        lock.isEnabled = false
        lock.lockIfNeeded()
        XCTAssertFalse(lock.isLocked, "off in Settings: never locks")
        XCTAssertFalse(lock.covers(store, sceneActive: false))
        lock.isEnabled = true
        lock.lockIfNeeded()
        XCTAssertTrue(lock.isLocked)
        store.closeAll(isPrivate: true)
        lock.refreshAll(animated: false)
        XCTAssertFalse(lock.isLocked, "no private tabs left: nothing stays locked")
    }

    // MARK: iPad tab bar

    func testPadTabGeometryWithPinnedTabs() {
        let metrics = TabBarMetrics(minWidth: 112, selectedMinWidth: 196)
        let pinned = PadTabGeometry.pinnedWidth
        let geometry = PadTabGeometry(metrics: metrics, count: 5, pinned: 2, selected: 3, available: 800)
        XCTAssertEqual(geometry.frame(at: 0).x, 0)
        XCTAssertEqual(geometry.frame(at: 1).width, pinned)
        XCTAssertEqual(geometry.frame(at: 2).x, pinned * 2)
        XCTAssertEqual(geometry.content, 800, accuracy: 0.01, "the rest share the bar")
        XCTAssertEqual(geometry.frame(at: 2).width * 3, 800 - pinned * 2, accuracy: 0.01)
        XCTAssertEqual(geometry.index(at: 10), 0)
        XCTAssertEqual(geometry.index(at: pinned * 2 + 1), 2)
        XCTAssertEqual(geometry.index(at: 799), 4)

        // A pinned tab selected: the others share equally, none widened.
        let pinnedSelected = PadTabGeometry(metrics: metrics, count: 12, pinned: 2, selected: 0, available: 600)
        XCTAssertEqual(pinnedSelected.frame(at: 0).width, pinned)
        XCTAssertEqual(pinnedSelected.frame(at: 2).width, 112, "they scroll at their minimum width")
        XCTAssertNotNil(pinnedSelected.offsetToReveal(11, available: 600, currentOffset: 0))
        XCTAssertNil(pinnedSelected.offsetToReveal(0, available: 600, currentOffset: 0))

        let onlyPinned = PadTabGeometry(metrics: metrics, count: 3, pinned: 3, selected: 1, available: 600)
        XCTAssertEqual(onlyPinned.content, pinned * 3)
        XCTAssertEqual(onlyPinned.index(at: 500), 2)
    }

    /// Closing a window with the sidebar open: the browser (and its store) go before the
    /// sidebar, which must not reach back for them.
    func testWindowClosesWithTheSidebarOpen() {
        weak var gone: BrowserViewController?
        autoreleasepool {
            let store = TabStore(sceneIdentifier: "sidebar-\(UUID().uuidString)")
            store.open(URL(string: "https://a.example/")!, select: true)
            store.open(URL(string: "https://b.example/")!, select: false)
            _ = store.newGroupFromVisibleTabs(title: "Work")
            let browser = BrowserViewController(store: store)
            browser.traitOverrides.horizontalSizeClass = .regular
            var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 1210, height: 834))
            window?.rootViewController = browser
            window?.isHidden = false
            browser.view.layoutIfNeeded()
            let chrome = browser.chrome as? PadChrome
            XCTAssertNotNil(chrome, "regular width: the iPad chrome")
            chrome?.setSidebar(open: true, animated: false)
            browser.view.layoutIfNeeded()
            gone = browser
            window?.isHidden = true
            window?.rootViewController = nil
            window = nil
        }
        // Pending layout and animation blocks let go on the next turns of the run loop.
        let deadline = Date().addingTimeInterval(3)
        while gone != nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertNil(gone, "the browser went, and the sidebar with it, without a crash")
    }
}
