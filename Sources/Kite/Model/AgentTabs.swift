import Foundation

/// AI agents' tabs inside one of the user's windows (Settings ▸ AI agents ▸ Show
/// agents' tabs): a tab group named after the agent ("Claude Code"), in Brave's
/// strip and in Arc's Today list alike. The user can click them
/// to watch the agent; they never become the selected tab by themselves (not when
/// they open, not when a neighbor closes), and they are never saved in the session
/// or offered by ⇧⌘T. Agent/AgentWorkspace.swift decides where an agent's tab goes.
@MainActor
extension BrowserModel {
    /// A tab shown in an agent's group or folder of this window.
    func isAgentTab(_ tab: Tab) -> Bool {
        guard tab.agentClient != nil else { return false }
        if let id = tab.groupID, groups.contains(where: { $0.id == id && $0.agentClient != nil }) { return true }
        if let id = tab.folderID, let space = space(of: tab), space.folders.contains(where: { $0.id == id && $0.agentClient != nil }) {
            return true
        }
        return false
    }

    /// `anchor` sits in an agent's group or folder here: tabs it opens go there too.
    func isShowingAgentTabs(_ anchor: Tab?) -> Bool { anchor.map(isAgentTab) ?? false }

    /// Only a user moving a visible tab out of its agent group takes ownership.
    /// Automatic relayout and transfers to a hidden agent window keep the owner.
    func takeOverAgentTab(_ tab: Tab) {
        guard !AgentContext.isActive, isAgentTab(tab) else { return }
        tab.agentClient = nil
        tab.groupID = nil
        tab.folderID = nil
    }

    /// The agent's tabs in this window, in display order.
    func agentTabs(of client: String? = nil) -> [Tab] {
        allTabs.filter { isAgentTab($0) && (client == nil || $0.agentClient == client) }
    }

    /// Adds `tab` (not selected) at the end of `client`'s group in the current space's
    /// tabs (Brave's strip, Arc's Today list), creating the group after the user's tabs
    /// if needed. Both layouts use the same group (Arc shows it as a chip with the
    /// agent's tabs under it).
    func insertAgentTab(_ tab: Tab, client: String) {
        tab.owner = self
        tab.agentClient = client
        // Out of the agent's off-screen window: the page renders at the display's rate again.
        WebFeatureFlags.setOffscreen(false, for: tab.webView)
        let space = currentSpace
        let group = groups.first { $0.agentClient == client } ?? {
            let group = TabGroup(title: client, color: .grey)
            group.agentClient = client
            groups.append(group)
            return group
        }()
        tab.kind = .normal
        tab.folderID = nil
        tab.groupID = group.id
        let last = space.tabs.lastIndex { $0.groupID == group.id }
        space.tabs.insert(tab, at: last.map { $0 + 1 } ?? space.tabs.count)
        structureDidChange()
    }

    /// Takes an agent's tab out of its group or folder (and this window); an emptied
    /// group or folder goes away. No event.
    func removeAgentTab(_ tab: Tab) {
        detach(tab)
        tab.groupID = nil
        tab.folderID = nil
        tab.kind = .normal
        for space in spaces {
            space.folders.removeAll { folder in folder.agentClient != nil && !space.pinned.contains { $0.folderID == folder.id } }
        }
        let live = Set(allTabs.compactMap(\.groupID))
        groups.removeAll { $0.agentClient != nil && !live.contains($0.id) }
    }

    /// Hands an agent's tab over to another window (or to the agent's hidden one):
    /// out of this window, keeping its page.
    func releaseAgentTab(_ tab: Tab) {
        let wasSelected = tab === selectedTab
        if isAgentTab(tab) {
            removeAgentTab(tab)
            tab.owner = nil
            structureDidChange()
            if wasSelected, let next = currentSpace.tabs.last(where: { !isAgentTab($0) }) ?? stripTabs.first(where: { !isAgentTab($0) }) {
                select(next)
            }
        } else {
            release(tab)
            tab.groupID = nil
            tab.folderID = nil
            tab.kind = .normal
        }
    }

    /// The layout changed (Arc ⇄ Brave): agents' groups are rebuilt in the current
    /// space. Agents' tabs still in a folder (Arc's old place for them) move into a
    /// group named after the agent, and the folder goes away.
    func relayoutAgentTabs() {
        let tabs = agentTabs()
        guard !tabs.isEmpty else { return }
        let selected = selectedTab
        for tab in tabs { removeAgentTab(tab) }
        for tab in tabs { insertAgentTab(tab, client: tab.agentClient ?? "AI agent") }
        if let selected, selected.owner === self, currentSpace.selectedTabID != selected.id { select(selected) }
    }
}
