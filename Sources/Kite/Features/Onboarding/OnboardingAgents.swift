import AppKit

/// The welcome's "AI agents" step and Settings ▸ AI agents: the switches, and one setup
/// for every client. Copy Setup Prompt puts AgentGuide.setupPrompt on the pasteboard;
/// the user pastes it into Claude Code, Codex, Cursor, Claude Desktop or any other
/// agent, which then adds this app's stdio bridge (`Kite --mcp-stdio`, which starts Kite
/// headless when it isn't running) itself, guided by AGENTS.md. Kite never writes any
/// client's config.
///
/// Test runs (`-KiteBackground YES`) never reach the user's pasteboard: they copy to
/// `testPasteboard`, or nowhere.
@MainActor
enum AgentSetup {
    #if DEBUG
    nonisolated(unsafe) static var testPasteboard: NSPasteboard?
    #endif

    /// The installed app's own executable: what clients launch with `--mcp-stdio`.
    static var executable: String { Bundle.main.executablePath ?? "/Applications/Kite.app/Contents/MacOS/Kite" }

    /// Running from a disk image or a translocated copy: the path won't last.
    static var pathIsTemporary: Bool {
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/")
    }

    static func shellQuoted(_ text: String) -> String {
        guard text.contains(where: { " '\"\\$`!&;()<>|*?[]{}~#".contains($0) }) else { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `text` as a JSON string literal (quotes included).
    static func jsonString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes])) ?? Data()
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// `onboarding.agentState`.
    static func state() -> [String: Any] {
        var out: [String: Any] = [
            "enabled": Preferences.shared.agentAPIEnabled,
            "requireApproval": Preferences.shared.agentRequireApproval,
            "tabsVisible": Preferences.shared.agentTabsVisible,
            "prompt": AgentGuide.setupPrompt,
        ]
        if pathIsTemporary { out["temporaryPath"] = true }
        return out
    }

    /// `onboarding.copyAgentPrompt`, `agent.copySetupPrompt`: the setup prompt on the
    /// pasteboard, and the guide it names written (never the real pasteboard in tests).
    @discardableResult
    static func copyPrompt() -> String {
        AgentGuide.writeNow()
        let text = AgentGuide.setupPrompt
        var board: NSPasteboard? = AppDelegate.isTestBackground ? nil : .general
        #if DEBUG
        if let testPasteboard { board = testPasteboard }
        #endif
        board?.clearContents()
        board?.setString(text, forType: .string)
        return text
    }
}
