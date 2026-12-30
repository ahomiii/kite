import Foundation

/// One setup for every AI agent: the user copies a short prompt (welcome ▸ AI agents,
/// Settings ▸ AI agents) and pastes it into Claude Code, Codex, Cursor, Claude Desktop
/// or any other agent. The prompt names this app's MCP command and points at
/// `AGENTS.md` next to agent.json (`~/Library/Application Support/Kite/AGENTS.md`),
/// which Kite writes: how to connect from each kind of client, and how to use the
/// browser (hidden tabs by default, `new_tab(for_user: true)` to show the user a page).
///
/// The guide holds no secret (the token stays in agent.json, mode 0600). It is
/// written when the prompt is copied and, off the main thread, when the agent server
/// starts and the file is missing or out of date: one small read per launch.
@MainActor
enum AgentGuide {
    static var fileURL: URL { AppPaths.support.appendingPathComponent("AGENTS.md") }

    /// What the user pastes into their agent: one sentence that sends it to AGENTS.md,
    /// which holds the real setup (connect, then show the user around).
    static var setupPrompt: String {
        let folder = (fileURL.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        return """
        Set up Kite, my web browser, for yourself. First read AGENTS.md in "\(folder)", then follow it.
        """
    }

    /// AGENTS.md: setup for each client, then how to use Kite.
    static var text: String {
        let exe = AgentSetup.executable
        let quoted = AgentSetup.shellQuoted(exe)
        let json = AgentSetup.jsonString(exe)
        let config = AgentConfig.fileURL.path
        return """
        # Kite browser: guide for AI agents

        Kite is the user's web browser on this Mac. It has a built-in MCP server, so you can open pages, \
        read them, click, type, take screenshots and more. Version \(version).

        ## If the user asked you to set up Kite

        The user pasted a short prompt that sent you here. Do this, in order:

        1. Connect yourself to Kite as described under **Connect** below. Ask before changing \
        anything other than your own MCP settings.
        2. Check that it works: call `list_windows`. If Kite asks the user to allow you, tell them to \
        click Allow in Kite, then try again.
        3. Tell the user, in a few friendly sentences of your own (not a copy of this list), what Kite \
        can do for them:
           - **Ad blocking:** ads and trackers are blocked everywhere, built in, with no extension to \
        install. One site can be allowed from the menu next to the address.
           - **Video downloads (Beta)** are off by default. Settings ▸ Downloads enables the ☰ menu ▸ \
        Download video command and an optional toolbar button. You can save video with sound or audio alone.
           - **You, their agent:** you can now browse for them in your own background tabs, without \
        touching theirs. Mention two or three things you could do, such as research, filling forms or \
        checking a page.
           - **Preloading:** in Settings ▸ Performance mode, *Performance* learns how they browse, on \
        this Mac only, and gets pages ready before they click; *Balanced* loads pages only when they open \
        them; *Efficiency* saves battery and memory.
           - **Lightweight:** Kite is a native Mac app on Safari's engine; tabs you haven't used for a \
        while sleep to free memory.
        4. Ask what they would like you to do first.

        ## Connect

        Kite's MCP server runs over stdio with this command (it starts Kite in the background if it isn't running):

            \(quoted) --mcp-stdio

        Add it once, for all projects, under the name `kite`. Use the first section that matches your app.

        - **Claude Code:** `claude mcp add --scope user kite -- \(quoted) --mcp-stdio`
        - **Codex CLI:** `codex mcp add kite -- \(quoted) --mcp-stdio`, or add to `~/.codex/config.toml`:

              [mcp_servers.kite]
              command = \(json)
              args = ["--mcp-stdio"]

        - **VS Code (Copilot):** `code --add-mcp '{"name":"kite","command":\(json),"args":["--mcp-stdio"]}'`
        - **Cursor** (`~/.cursor/mcp.json`), **Claude Desktop** (`~/Library/Application Support/Claude/claude_desktop_config.json`), \
        **Windsurf** (`~/.codeium/windsurf/mcp_config.json`), **Gemini CLI** (`~/.gemini/settings.json`) and other apps with an `mcpServers` JSON file: \
        add this entry to `mcpServers`, keeping the other entries, then restart the app:

              "kite": { "command": \(json), "args": ["--mcp-stdio"] }

        - **Plain HTTP** (scripts, apps without stdio): MCP Streamable HTTP at the `url` in `\(config)`, \
        with the header `Authorization: Bearer <token>` (the `token` in that file). Send `initialize` first \
        and pass the `Mcp-Session-Id` it returns with every later request.

        The first time you connect, Kite asks the user to allow you. If a call says you were not allowed, \
        ask the user to click Allow in Kite, then try again. If Kite's AI agents switch is off \
        (Settings ▸ AI agents), ask the user to turn it on.

        ## Use

        - Your tabs are your own: `new_tab` and `navigate` (without `tab`) work in tabs the user doesn't see, \
        in the background, so you never disturb what they are doing. If the user turned on "Show agents' tabs", \
        your tabs appear in a tab group named after you, but they still never come to the front.
        - When the user asks you to open or show something in their browser, call \
        `new_tab(url, for_user: true)`: it opens as a normal tab in their window, in front.
        - The user's own tabs: `list_tabs` lists them (`user_front: true` marks the one they are looking at). \
        Read them when asked; change them only when the user asks you to, and pass their `tab` id explicitly.
        - The loop: `navigate` → `snapshot` → act with refs (`click`, `type`, `fill_form`, `press_key`) → \
        `snapshot` again. `get_text` reads an article, `screenshot` shows the layout, `find` locates text.
        - JavaScript dialogs, sign-in and permission prompts in your tabs are reported in tool results: \
        answer them with `handle_dialog`.
        - Several pages at once, or many steps you already know: `run_script` does them in one call.
        - A captcha, a code from the user's phone, a passkey: `ask_user` shows them the page and waits.
        - Off-limits: Kite's own pages (kite://), local files and the user's private windows. Saved passwords \
        are never shown to you: `fill_saved_login` fills them after the user agrees.
        - Everything else: `tools/list` describes all tools.
        """
    }

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1" }

    /// Writes AGENTS.md if it is missing or differs (atomic, readable by the user's agents).
    nonisolated static func write(_ text: String, to url: URL) {
        let data = Data(text.utf8)
        if (try? Data(contentsOf: url)) == data { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The prompt was copied: the file it names must exist now.
    static func writeNow() { write(text, to: fileURL) }

    /// AgentServer.start: off the main thread, only when something changed.
    static func refreshInBackground() {
        let text = self.text, url = fileURL
        DispatchQueue.global(qos: .utility).async { write(text, to: url) }
    }
}
