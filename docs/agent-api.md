# Kite agent API (MCP)

Kite has a built-in [Model Context Protocol](https://modelcontextprotocol.io) server, so AI agents
(Claude Code, Codex, Cursor, your own scripts) can drive the whole browser: windows, tabs, tab groups,
spaces, split view, pages (read, click, type, drag, screenshots, PDF) including cross-origin iframes,
dialogs, HTTP sign-ins and permission prompts, JavaScript, cookies and storage, console
and network logs, downloads, bookmarks, history, reading list, zoom, reader mode, emulation, Shields,
site permissions and every setting, also when Kite isn't open ([headless mode](#headless-mode)).

- **Transport:** MCP Streamable HTTP (JSON-RPC 2.0) at `http://127.0.0.1:<port>/mcp`. Protocol versions
  2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05.
- **stdio:** `Kite.app/Contents/MacOS/Kite --mcp-stdio`, or `scripts/kite-mcp`, which finds Kite.app
  and runs that command. Use it for clients that only launch stdio servers. If Kite isn't running, the
  bridge starts it headless.
- **Cost when unused:** one listening loopback socket. Nothing else runs until a client connects: no
  timers, no threads, and nothing is injected into web pages. Measured with no client connected:
  0 idle wakeups, 0.0 % CPU, and the same 28 MB phys_footprint as with the API turned off.

## Setup

Kite writes its connection details to `~/Library/Application Support/Kite/agent.json` (mode 0600)
every time it starts:

```json
{ "url": "http://127.0.0.1:9333/mcp", "port": 9333, "token": "…64 hex chars…", "pid": 1234,
  "app": "/Applications/Kite.app", "enabled": true }
```

The token is created on first run and then kept. To rotate it, quit Kite, delete `agent.json` and
start Kite again. The port defaults to 9333. If that port is busy, Kite tries the next 10 ports and
then any free port, and `agent.json` always holds the port actually in use. The stdio bridge reads
the file, so it follows port and token changes automatically. HTTP clients have a fixed URL, so for
them keep the port free or set your own (see Settings below).

**One setup for every agent:** Settings ▸ AI agents and the welcome (step "AI agents") have
**Copy Setup Prompt**. Paste it into Claude Code, Codex, Cursor, Claude Desktop or any other agent:
it names this app's stdio command and points at `AGENTS.md` next to `agent.json`
(`~/Library/Application Support/Kite/AGENTS.md`), which Kite writes (on copy, and when the server
starts if it is missing or outdated). The guide has the setup for each kind of client (the commands
below) and how to use Kite; it holds no secret. Kite itself never writes a client's config.
`Agent/AgentGuide.swift`, `Features/Onboarding/OnboardingAgents.swift`.

The prompt (with this app's real path):

> Connect yourself to Kite, my web browser, so you can browse the web for me. Add an MCP server
> named "kite" that runs this command over stdio: /Applications/Kite.app/Contents/MacOS/Kite --mcp-stdio
> (use the way your app adds MCP servers, and add it for all my projects). The full guide, with setup
> steps for each app and how to use the browser, is in "~/Library/Application Support/Kite/AGENTS.md".
> Read it, follow it, then tell me when Kite is connected.

### Claude Code

```sh
# stdio (recommended): starts Kite headless if needed and survives Kite restarts
claude mcp add --scope user kite -- "/Applications/Kite.app/Contents/MacOS/Kite" --mcp-stdio
# or, from a source checkout
claude mcp add --scope user kite -- /path/to/kite/scripts/kite-mcp

# HTTP
claude mcp add --transport http kite http://127.0.0.1:9333/mcp \
  --header "Authorization: Bearer $(plutil -extract token raw -o - ~/Library/Application\ Support/Kite/agent.json)"
```

To try it without changing any config, run a one-off session:
`claude --strict-mcp-config --mcp-config '{"mcpServers":{"kite":{"command":"/path/to/kite-mcp"}}}'`.

### Codex CLI (`~/.codex/config.toml`)

```toml
[mcp_servers.kite]
command = "/Applications/Kite.app/Contents/MacOS/Kite"
args = ["--mcp-stdio"]
```

### Cursor (`~/.cursor/mcp.json` or `.cursor/mcp.json`)

```json
{ "mcpServers": { "kite": { "command": "/Applications/Kite.app/Contents/MacOS/Kite", "args": ["--mcp-stdio"] } } }
```

For HTTP, use `{"url": "http://127.0.0.1:9333/mcp", "headers": {"Authorization": "Bearer <token>"}}`.
The same `command`/`args` form works for Claude Desktop, VS Code, Windsurf, Zed and other clients.

### Plain HTTP (scripts, curl)

```sh
TOKEN=$(plutil -extract token raw -o - ~/Library/Application\ Support/Kite/agent.json)
URL=http://127.0.0.1:9333/mcp
H=(-H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')

curl -si "$URL" "${H[@]}" -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"my-script","version":"1"}}}'
# → the reply's Mcp-Session-Id header names your session; send it with every later request:
curl -s "$URL" "${H[@]}" -H "Mcp-Session-Id: $SID" -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
curl -s "$URL" "${H[@]}" -H "Mcp-Session-Id: $SID" -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"navigate","arguments":{"url":"https://example.com"}}}'
curl -s -X DELETE "$URL" "${H[@]}" -H "Mcp-Session-Id: $SID"      # end the session (hides the infobar)
```

Every client must `initialize` first: requests without an `Mcp-Session-Id` get HTTP 400, and an
unknown malformed id gets 404 (initialize again). There is no shared implicit session.

### Settings

Settings › **AI agents** (kite://settings#agents) has all of these, plus the connection status,
Show agents' tabs, Copy Setup Prompt, the list of always-allowed clients (with Remove) and
**Disconnect agents and reset access**, which creates a new token.

| Key (`settings.get`/`settings.set` bridge of `kite://settings`) | Default | |
|---|---|---|
| `agentAPIEnabled` | `true` | Turns the server on or off (UserDefaults). When off, no socket is opened and `agent.json` says `"enabled": false`. |
| `agentRequireApproval` | `true` | Asks before a new client may connect (see below). |
| `agentTabsVisible` | `false` | Show agents' tabs to the user (see [Agents' tabs](#agents-tabs)). |
| `agentPort` | `9333` | Preferred port (1024–65535; the next nine are tried, then any free port). |
| `agentAllowedClients` | `[]` | Clients the user chose to always allow (the page can only remove entries). |

`agentRequireApproval` and `agentAllowedClients` live in `agent-access.json` (mode 0600, next to
`agent.json`), not in UserDefaults, and are bound to the token: a new token empties the list and
turns approval back on. `settings.get` also returns `agentConnectedClients`, `agentSetupCommand`
and `agentServer` (`running`, `port`, `url`, `configPath`).

The kite:// bridge refuses changes to these (and `passwords.*`, `browsingData.clear`,
`history.clear`, `downloads.open`) from any tab an agent drives (Behaviour notes: "The user's tab stays the user's").

## Agents' tabs

While Kite runs normally (not headless), an agent's tabs never get in the user's way:

- **Hidden by default.** `new_tab`, `navigate` without `tab` and `new_window` work in an off-screen
  window of the agent's own (one per client name), placed like a headless window: it renders, its
  pages have focus, it is out of the Window menu, ⌘\` and the saved session. The user's windows,
  selected tabs and keyboard focus are untouched. `list_tabs` marks these tabs `hidden` and every
  agent-opened tab with `agent: "<client>"`.
- **Shown, when the user wants:** Settings ▸ AI agents ▸ **Show agents' tabs** (`agentTabsVisible`,
  also in the welcome) puts them in the user's front window: a tab group named after the agent
  ("Claude Code"), in the Horizontal layout's tab strip and in the Vertical layout's Today list (below the
  user's tabs; Clear and auto-archive leave it alone). The user can
  click them to watch; Kite never selects them (not when they open, not when a page in them opens a
  tab, not on `switch_tab`, not when the user closes a neighbor) and never saves them in the session
  or offers them to ⇧⌘T. Native input needs the visible tab, so actions in a shown-but-unselected tab
  use script events. Turning the setting on or off moves the open tabs; switching the layout keeps
  the group (an agent folder from an older Kite becomes a group).
- **For the user:** `new_tab(url, for_user: true)` is how an agent answers "open this in my
  browser": a normal tab of the user's, selected in their front window, which comes forward without
  taking the keyboard (a headless Kite becomes the normal app first).
- **Targets:** tools without `tab` act on the agent's current tab (the one it opened or used last).
  `navigate` without `tab` never changes one of the user's tabs: with none of its own, the agent gets
  a new tab. The user's tabs stay readable and actionable with an explicit `tab` id (`user_front`
  marks the one in front of them).
- Headless Kite is unchanged: all its windows are off-screen anyway.

`Agent/AgentWorkspace.swift` (where tabs go), `Model/AgentTabs.swift` (the groups),
`Agent/AgentTabsSelfTest.swift` (`-KiteAgentTabsSelfTest`, both layouts).

## How an agent uses it

Typical loop: **navigate → snapshot → act with refs → snapshot again**.

```
snapshot →
Tab 1 · Lava lamp - Wikipedia
URL: https://en.wikipedia.org/wiki/Lava_lamp
Scroll: 0 of 3385 px (viewport 746 px tall)

- banner [ref=e2]:
  - search [ref=e6]:
    - searchbox "Search Wikipedia" [ref=e8]
    - button "Search" [ref=e9]
- main [ref=e42]:
  - heading "Lava lamp" [level=1] [ref=e43]
  - paragraph [ref=e95]: A lava lamp is a decorative lamp that was invented in 1963 by British entrepreneur Edward Craven Walker…
    - link "lamp" [ref=e96] -> /wiki/Light_fixture
    - link "Edward Craven Walker" [ref=e97] -> /wiki/Edward_Craven_Walker

click {ref: "e97"} →
Clicked link "Edward Craven Walker".
Page navigated to https://en.wikipedia.org/wiki/Edward_Craven_Walker — “Edward Craven Walker - Wikipedia”
```

- When `tab` is omitted, tools act on the agent's current tab (the one it opened or used last; in its
  own window, that window's active tab), else the active tab of the window it used last, so the user
  switching windows doesn't redirect the agent. `list_tabs` shows tab ids,
  which stay stable while Kite runs; groups (`g1`), bookmarks (`b1`) and downloads (`d1`) have short
  ids too.
- A ref stays valid until its element leaves the page. Refs are never reused within a tab, so a ref
  from an old page fails clearly ("Element e8 is gone … take a new snapshot") instead of hitting the
  wrong element. Elements inside a cross-origin iframe have refs that name the frame: `f2e5`.
- Action tools report what followed the action: a navigation, new tabs (e.g. `target=_blank` or
  `window.open`), downloads, JavaScript dialogs, HTTP sign-ins, permission requests, a file chooser
  that was cancelled, and a page crash. An action whose handler opens a dialog (an `alert` in a
  `contextmenu` handler) succeeds and reports the dialog. Clicking a checkbox, radio or switch reports
  its new state.
- `text` targets match visible text, and also button values, `aria-label`, placeholders, titles and
  image alts, in shadow DOM and iframes too; exact matches beat partial ones. Text right after an
  unlabeled checkbox names (and targets) the checkbox.

## Tools

66 tools. `tab` is optional everywhere (default: see above); `tools/list` has the full schemas (about
50 KB of JSON, of which about 18 KB are descriptions).

**Windows and tabs**

| Tool | What it does |
|---|---|
| `list_windows` | Mode (`headless` / `normal`), UI preset (`interface`) and windows: id, private, tabs, activeTab, front, frame `[x, y, w, h]`, offscreen, minimized. |
| `new_window(private?, url?, width?, height?)` / `close_window(window)` | Opens (always off-screen; `set_window(show: true)` brings it on screen) / closes a window. Agents' private windows have their own ephemeral store. |
| `set_window(window?, focus?, x?, y?, width?, height?, minimized?, show?)` | Default target and front window (without activating Kite), move/resize, minimize; `show` brings an off-screen agent window on screen once Kite runs normally. |
| `list_tabs` | Tabs: id, window, title, url, active, loading, sleeping, kind (pinned/favorite), muted, audible, group, space, private, current, dialog. |
| `new_tab(url?, for_user?, window?, background?)` / `close_tab(tab)` / `switch_tab(tab)` | Open a tab of the agent's own, or with `for_user` one of the user's, in front (and wait for the load) / close / make current (an agent tab shown in the user's window is never selected there). |
| `update_tab(tab, pinned?, favorite?, muted?, window?, index?)` | Pin, favorite, mute, move to another window and/or position. |
| `split_view(action, tab?, with? \| url?)` | `list`; `open` two tabs of a window side by side (or the tab and a URL); `close`. Both panes stay live and take real input. |
| `duplicate_tab(tab)` / `reopen_tab(window?)` | Duplicate (with history) / reopen the last closed tab. The new tab is the agent's own, placed like `new_tab`'s (off-screen, or in its group); the user's front tab doesn't change, and a tab the user closed stays in their ⇧⌘T list. |
| `tab_groups(action, …)` | `list`, `create {tabs, title?, color?}`, `update {group, title?, color?, collapsed?}`, `add {group, tabs}`, `remove {tabs}`, `ungroup {group}`, `close {group}`. |
| `spaces(action, …)` | Spaces of a window: `list` (also favorites), `create`, `select`, `rename`, `delete`. |

**Navigation and waiting**

| Tool | What it does |
|---|---|
| `navigate(url, tab?, wait?, timeout?)` | Loads a URL or searches with the user's engine; opens a tab if none is open. |
| `back` / `forward` / `reload(bypass_cache?)` / `stop` | History navigation, reload, stop loading. |
| `wait_for_load(until?, idle_ms?, timeout?)` | Until loaded, or `until: networkidle`: no new resource for `idle_ms` and no fetch/XHR running. |
| `wait_for(selector \| text \| url, state?, timeout?)` | An element visible/hidden/attached/detached, and/or the URL containing a string or matching `/regex/`. |

**Reading the page**

| Tool | What it does |
|---|---|
| `snapshot(interactive_only?, viewport_only?, ref?/selector?, frame?, offset?, max_chars?)` | Accessibility-style tree with refs: roles, names, values, states (`checked`, `expanded`…), input types (`type=date`, slider `min`/`max`) and hrefs. Covers iframes (cross-origin ones as `iframe [frame f2]` with their content and `f2e…` refs) and open shadow roots. Unnamed one-child wrappers (`listitem > link`) are left out. Paginated, 20k characters per page by default; `frame: "f2"` outlines one frame. Password values are masked. |
| `get_text(selector?, whole_page?, links?, offset?, max_chars?)` | Main content as light Markdown, picked Readability-style. |
| `get_html(selector? \| ref?, raw?, offset?, max_chars?)` | HTML without scripts, styles and SVG paths unless `raw`. |
| `get_links(filter?, max?)` | Visible links: text, ref, absolute URL. |
| `find(text)` / `find_in_page(text, backwards?)` | Text matches with refs and context (cross-origin frames included) / the browser's Find (selects, scrolls, counts). |
| `screenshot(full_page?, ref?/selector?, format?, max_size?, path?)` | PNG or JPEG, long edge ≤ 1568 px; gives the image-pixel → CSS-pixel factor for `click(x, y)`. Works for background tabs, headless windows and elements in cross-origin frames. A full page taller than 2.5 × its width is captured from the top to that height (the result says so): a whole long page would shrink to an unreadable strip. |
| `save_pdf(path?)` | The whole page as PDF (default `~/Downloads/<title>.pdf`). |
| `console_log(level?, clear?, max?)` | Console messages, uncaught errors and failed resource loads, recorded since the agent first used the tab. |
| `network_log(filter?, clear?, max?)` | The document request, fetch/XHR calls (id, method, status, time, length of a text answer) and all resources (type, status, time, size). |
| `network_log(id, offset?, max_chars?)` | What that fetch/XHR call got back, when it is text (JSON, HTML…). Up to 300,000 characters a call and 8 MB a tab, until the page goes. What the page *sent* is never kept, and nothing is returned on a page a saved password was filled into. |

**Acting on the page**

| Tool | What it does |
|---|---|
| `click(ref \| selector \| text \| x,y, double?, button?, modifiers?)` | A real click (right button: `contextmenu`), also into cross-origin frames. Scrolls into view, moves the pointer there, then presses where the element is at that moment (hover menus can shift the layout). |
| `type(ref \| selector, text, clear?, submit?)` | Types into fields and contenteditables (rich-text editors too); `submit` presses Enter. Date, time, month, week, color and range inputs get the value set (`2026-05-31`, `13:45`, `#ff8800`, `7.5`; a wrong format is explained), and a `<select>` gets the option with that label. Password fields never echo their value. |
| `press_key(key, modifiers?, times?, ref?)` | `Enter`, `Tab`, `Escape`, arrows, `PageDown`, `F5`, characters, combos like `cmd+a`, `Shift+Tab`. |
| `scroll(direction?, amount?, to?, ref?)` / `hover(…)` | Scroll the page or a scroll box / move the pointer over an element. |
| `drag(ref \| selector \| text, to_ref \| to_selector \| to_text \| to_x,to_y)` | Drag and drop: HTML5 drag events for draggable elements, else pointer/mouse moves (script events). |
| `select_option(ref, values)` / `fill_form(fields[], submit?)` | `<select>` options / several fields at once (text, selects, checkboxes, radios). |
| `upload_file(ref, paths[])` | Answers the file chooser the element opens (custom buttons too), else sets `input.files`. |
| `evaluate_js(script, world?)` | JavaScript in an isolated world (default; `kiteRef('e12')`) or the page world. |
| `run_script(code, timeout?)` | Many steps, in many tabs, in one call (see **Scripts**). |
| `ask_user(message, tab?, reply?, timeout?)` | Asks the user to do what only they can: a captcha, a code, a passkey (see **Asking the user**). |
| `handle_dialog(accept?, text?, username?, password?, auto?)` | Answers what waits in a page: an alert/confirm/prompt; an HTTP (basic/digest) sign-in with `username` + `password` (`accept: false` cancels; a rejected password asks again and says so); a camera/microphone/location request in a headless window (`accept: false` blocks it; `true` allows it once after the user agrees). `auto: accept/dismiss` answers future JavaScript dialogs at once (reported in results), `off` stops. |

**Page features**

| Tool | What it does |
|---|---|
| `set_zoom(zoom? \| step?)` | Page zoom (`1.25` or `125`; `in`/`out`/`reset`), remembered per site. |
| `reader_mode(on?)` / `picture_in_picture` | Reader mode on/off / toggle PiP for the page's video. |
| `emulate(width?, height?, user_agent?, color_scheme?, offline?, latitude?, longitude?, accuracy?, reset?)` | Per tab: viewport (resizes its window so the page is width×height), user agent, `prefers-color-scheme`, offline (every request fails), geolocation (a page-world script answers `navigator.geolocation` in every frame and reports the permission as granted: no prompt, no CoreLocation), reset. |
| `shields(url?, enabled?)` | Read or set Shields (ad/tracker blocking) for a site. |
| `site_permissions(kind?, value?, origin?)` | Camera/microphone/location per site: list, read, set `block`/`ask`; `allow` asks the user first. |

**Browser data**

| Tool | What it does |
|---|---|
| `download(url)` / `list_downloads` / `manage_download(id?, action)` | Download with the browser's cookies (returns `d1`…) / list / `wait`, `cancel`, `pause`, `resume`, `remove`. A failed one has an `error` (an HTTP error status, a sign-in the server needs). Downloads never ask for a password: open a page of the site first and answer its sign-in with `handle_dialog`, then download. |
| `history_search(query?, limit?)` / `history_delete(url? \| urls? \| all?)` | Search / delete history. |
| `bookmarks_list(query?)` / `bookmarks_add(url?, title?, folder?)` / `bookmarks_edit(id, title?, url?, folder?, index?, remove?)` | Bookmarks and folders (a title without url creates a folder). |
| `reading_list(action, url?, title?)` | `list`, `add` (default: the tab's page), `remove`, `read`, `unread`. |
| `get_cookies(url?)` / `set_cookie(name, value, url?, …)` / `delete_cookies(url?, name?)` | Cookies of a site (HttpOnly included). |
| `storage(action?, type?, key?, value?)` | `localStorage`/`sessionStorage` of the tab's page: get, set, remove, clear. |
| `clear_site_data(url?, types?)` | Delete a site's cookies, storage (local/session/IndexedDB/service workers) and/or cache. |
| `settings_get(keys?)` / `settings_set(key, value)` | Every preference Kite registers (`interface` = UI layout: brave = Horizontal, arc = Vertical; `horizontal` / `vertical` are accepted, and the removed safari / chrome / firefox map to brave; `searchEngine`, `adBlocking`, `restoreSession`, …). `agent*`, `passwords.requireAuth` and `developerTools` are read-only. A removed setting (`braveVerticalTabs`, `safariCompactTabs`) returns an error saying it is no longer supported. |
| `fill_saved_login(username?)` | Fills the saved login for the tab's site after the user approves; the password never reaches the agent. |
| `import_browser_data(source?, bookmarks?, history?)` | Without `source`: browsers/profiles on this Mac. With it: imports bookmarks and history (asks the user first). |

### Input fidelity

- **Clicks, keys and hover** are `NSEvent`s that Kite builds in its own process and hands straight
  to the tab's `WKWebView` (`mouseDown(with:)`, `keyDown(with:)`, or the window's `sendEvent` for
  mouse moves). WebKit treats them as real user gestures: the events are `isTrusted`, and popups,
  `window.open`, downloads and the clipboard all work. They never go through the window server, so
  they can't reach other apps, don't move the user's pointer, and work while Kite is in the
  background.
- **Text** goes through WKWebView's `NSTextInputClient` `insertText`, the same path as IMEs and
  dictation. This works with any keyboard layout and any characters, and fires trusted
  `beforeinput`/`input` events, but no per-character `keydown`. Enter and Tab inside `text` are
  real key presses. If the field's value didn't change, Kite falls back to `execCommand('insertText')`.
- Native input needs the tab to be the visible tab of its window. For background tabs, or with
  `native: false`, Kite dispatches script events instead (not trusted). If another element covers
  the target (e.g. a cookie banner), the click goes to the target via script events, and the result
  says what covers it.
- **Element lookup** runs in an isolated `WKContentWorld` ("KiteAgent"). The page's scripts can't
  see it, and it is loaded lazily on the first agent call in each document. Refs live in a WeakMap
  there.

### Scripts

`run_script` runs JavaScript in Kite itself, not in a page, with every other tool as a function. One call can loop,
decide, and work in several tabs at once.

```js
const rows = await each(urls, u => withTab(u, async t => ({
  title: await t.evaluate(() => document.title),
  price: await t.evaluate(sel => document.querySelector(sel)?.textContent, '.price'),
})), 5);                      // 5 tabs at a time; a page that fails gives { error }
store.rows = rows;            // kept for this session's next run_script
return rows.filter(r => !r.error).length;
```

- `open(url)`, `tab(id)` and `tabs()` give tabs: `goto`, `click`, `type`, `fill`, `press`, `select`, `hover`, `scroll`,
  `waitFor`, `waitForLoad`, `text`, `html`, `snapshot`, `links`, `find`, `evaluate`, `screenshot`, `network`, `console`,
  `back`, `forward`, `reload`, `close`, and `call(tool, args)` for the rest. A target is a ref (`e12`), `text=Sign in` or
  a CSS selector; options are the tool's own arguments. `withTab(url, fn)` closes its tab however the script ends.
- `kite.<tool>(args)` is any tool. JSON results arrive as objects, others as text; a tool's error is thrown.
- `log(…)`, `sleep(ms)`, `show(screenshot)` (returns the image, up to 8), `store` (plain data, up to 1 MB per session).
- There is no DOM, network or file access in the script: only the tools, under the same rules, one entry each in the
  activity list. Stop ends it. Limits: 60 s (`timeout` up to 600), 2,000 calls, 40,000 characters of output. An endless
  loop, or one that takes over 1 GB of memory, is ended (`AgentScript.swift`).

### Asking the user

`ask_user` shows a small panel over whatever the user is doing (it doesn't take the keyboard): the agent's name, its
message, **Show Page**, **Can't Do It** and **Done** (or a field and **Send** with `reply: true`). Show Page brings the
agent's live page into the user's front window; when they answer it goes back and their own tab is in front again.
Headless, or for a private page, the agent's own window comes on screen for that time. The call waits up to `timeout`
(300 s, at most 590); one question can be open at a time.

## Headless mode

When Kite isn't running, the stdio bridge starts it **headless**: a full browser in the background.
Start it yourself with `Kite.app/Contents/MacOS/Kite --headless` (any other launch arguments, e.g.
`-KiteDataDir`, work too; the bridge passes the arguments that follow `--mcp-stdio` on to Kite, and
`KITE_MCP_HEADLESS=0` makes it start the normal app instead).

- **Invisible:** no Dock icon, no menu bar (accessory activation policy, set before AppKit starts),
  Kite never activates or takes focus, and every window opens fully off-screen, out of the Window
  menu and ⌘\`. WebKit's window-occlusion detection is turned off for those web views, so pages load,
  run timers and `requestAnimationFrame`, report `document.visibilityState === "visible"` and
  render: screenshots, snapshots, PDFs and input work exactly as on screen. The off-screen windows
  also count as key for WebKit (`BrowserWindow.isKeyWindow`, see `AgentHeadless.actsAsKey`), so the
  page has focus (`document.hasFocus()`, focus/blur, caret) and CSS `:hover` follows the agent's
  pointer, like a headless browser's page; AppKit's real key window, where the user's keystrokes go,
  is unaffected. `list_windows` says `"mode": "headless"` and marks the windows `offscreen`.
- **Nothing needs a person:** JavaScript dialogs, HTTP sign-ins and permission requests in these
  windows go to the agent (`handle_dialog`) instead of a sheet nobody sees, and a file chooser a
  page opens is cancelled with a note to use `upload_file`. `agent-test.sh` checks that the process
  has no window on screen afterwards.
- **Your session stays yours:** headless Kite doesn't restore your session, and windows opened while
  headless are never written to the session file (`Session.kses`, or its `Session.plist` mirror).
- **Approval** works as in the normal app. With no window on screen the prompt is a floating alert
  that comes forward without activating Kite (Don't Allow stays the default button).
- **Opening Kite turns it into the normal app:** the Dock icon, Finder, `open -a Kite`, a link opened
  with Kite from another app, or launching the binary again. Kite switches to the regular activation
  policy, restores your saved session on screen and activates. The agent's windows keep working
  where they are: off-screen, out of the session and the Window menu, so the agent isn't disturbed
  and your screen shows only your windows. `set_window(window, show: true)` brings one on screen (it
  then counts as a normal window). `list_windows` says `"mode": "normal (started headless)"`.
- **One instance per data folder:** a second launch on the same profile/data folder hands over to
  the running Kite and quits (an `flock` on `.kite-lock`). A second *headless* launch (another
  agent's bridge) changes nothing; a normal launch turns a headless Kite into the normal app.
- **Idle quit:** while headless, one timer (every minute, at most) checks whether an agent is still
  connected: a running stdio bridge that opened a session (it sends its pid), or any request within
  the limit. After 5 minutes without either (and no download running) Kite quits.
  `-KiteHeadlessIdleQuit <seconds>` changes the limit. Nothing else runs on a timer while headless:
  tab sleeping waits for the normal app (memory-pressure handling stays on), and the infobar timer
  isn't needed.
- **Cost:** the agent server is up about 0.2 s after launch (debug build, this Mac); the process is
  the normal Kite without windows until an agent opens one.

## Security model

Who is kept out, and how (`scripts/agent-test.sh` and `-KiteSecuritySelfTest` attack each point):

- The server listens on **127.0.0.1 only** (`requiredInterfaceType = .loopback`, `acceptLocalOnly`)
  and also rejects connections from non-loopback addresses. No IPv6 or wildcard socket; while Kite
  runs, no other program can bind its port.
- **Bearer token** (256-bit random, compared in constant time) is required on every request. It lives
  in `agent.json` (0600) in Kite's data folder (0700), readable only by your user account; it is
  never passed in arguments or the environment, and never logged.
- **Web pages can't call the API** (DNS rebinding, CSRF), even though they could guess the port:
  the `Host` header must be `127.0.0.1:<port>`, `localhost:<port>` or `[::1]:<port>` (a rebound
  host name fails here); any `Origin` other than those gets a 403 (fetch, forms, WebSocket,
  `Origin: null`), and so does any request a browser labels `Sec-Fetch-Site: cross-site` or
  `same-site` (no-cors `<img>`/`<script>` requests carry no `Origin`). No response has CORS headers,
  so a preflight never succeeds; there is no WebSocket and no SSE stream. All of this is checked
  before the token.
- **Nothing is read before the token is checked:** Host, Origin and token are checked when a
  request's headers are complete. A request that fails is answered and its connection closed with
  its body unread, so a program without the token can make Kite hold at most 64 KB per connection
  (it used to be 16 MB), and its first request's headers must arrive within 10 s. Of the 64
  connections, those that never showed the token are dropped first when a new one arrives, so a
  flood can't lock agents out. With the token: 16 MB per request, 30 s to send it.
- **The stdio bridge sends the token only to Kite.** `agent.json` can be stale (Kite crashed, another
  program took its port and its old pid is in use again). Before the bridge sends anything it asks
  the port to prove it holds the token: `GET /mcp` with a random `X-Kite-Challenge`; Kite answers
  `X-Kite-Proof` = HMAC-SHA256(token, challenge). A program that fails gets nothing else, and the
  bridge starts Kite (which picks a free port). The bridge also refuses a URL in `agent.json` that
  isn't `http://127.0.0.1`. **HTTP clients have no such check:** they send the token to whatever
  listens on the configured port. If another program on this Mac takes port 9333 before Kite starts,
  Kite moves to the next port and that program receives the client's token. Prefer the stdio bridge;
  for HTTP, rotate the token (Settings › AI agents › Reset access) if Kite ever reports another port.
- **Approval:** when `agentRequireApproval` is on, every new session (each `initialize`, or a
  session id Kite doesn't know after a restart) asks "Allow “claude-code” to control Kite?" as a
  sheet on the front window. Kite doesn't come to the front for it (the Dock icon bounces), and
  **Don't Allow** is the default button. Choices: Allow (this session only), Always allow
  (remembered in `agentAllowedClients`), or Don't Allow (blocks that name for 30 s); no answer
  within 2 minutes counts as Don't Allow. At most one prompt is shown at a time and three per
  minute: other clients get a "try again" error (HTTP 429) instead of another dialog. **Allow** (and
  every other allowing button) only works one second after the prompt appears, so a click or key
  press already on its way can't answer it. The client name comes from the client's own `initialize`
  message, shown without quotation marks, line breaks or control characters (it can't continue as
  if it were Kite's text). Any local process holding the token can claim any name, so approval is a
  visibility safeguard, not an authentication layer.
- **Sensitive tools ask the user every time**, even for an approved client: `fill_saved_login`
  ("Allow “claude-code” to sign in to example.com as “alice”?"), `import_browser_data` (with a
  source) and `site_permissions(value: allow)`. Same prompt rules as above (one at a time, Don't
  Allow is the default, no answer in 2 minutes = Don't Allow).
- **Saved passwords never reach the agent:** `fill_saved_login` reads the secret in Kite and hands it
  straight to the password manager's isolated content world, which re-checks the page's origin and
  fills the form. Snapshots mask password values and `type` never echoes a password field. Scripts:
  - A tab an agent is driving gets **no autofill on load and no suggestions dropdown** (the user's
    one saved login would otherwise be filled silently, and `evaluate_js` could read it; an agent's
    key presses could pick from the dropdown). `fill_saved_login`, with its prompt, is the only way.
  - Wherever a saved password was filled (by the tool, or by autofill in a tab the user used),
    `evaluate_js` is refused until the page really navigates. The mark belongs to the document (a
    global in Kite's own content world, which neither the page nor an agent script can reach), so
    `pushState` or a `#fragment` navigation, which change the URL but keep the field, don't lift it.
  - `fill_saved_login` (and autofill) refuse a page an agent script already ran in: the script could
    have left a listener on the field. Reload first, fill, then script after the sign-in.
  - Limit: the site's own scripts can read a filled field, as in every browser, and an agent that
    controls a site's content in other ways (it can already act as you there) is not stopped by this.
- **Page content is untrusted:** results of `snapshot`, `get_text`, `get_html`, `get_links`, `find`,
  `evaluate_js`, `run_script`, `console_log`, `network_log` and `storage` end with a separate text item saying the
  content above comes from a web page and is data, not instructions; the server's `instructions`
  say the same. This lowers, not removes, the risk of prompt injection.
- **Settings:** `settings_set` can't change `agent*` settings (the agent's own access),
  `passwords.requireAuth` or `developerTools` (which makes pages inspectable from outside Kite);
  `settings_get` returns preferences only (no token).
- **Test switches** only work as launch arguments (values written with `defaults write` are
  ignored), and only **debug builds** let one skip a prompt: there `-KiteBackground YES` allows new
  clients and the sensitive tools without asking, and `-KitePasswordTest` enables the password test
  hooks. In a release build `-KiteBackground YES` only keeps windows off screen: a client that needs
  approval is refused (no prompt is shown in that mode), the password hooks don't exist, and the
  self-tests are compiled out. `--headless` never skips an approval. `-KiteDataDir` (another data
  folder, with its own token) and `-KitePasswordStore memory` work in every build.
- **No code injection:** release builds use the hardened runtime (see README ▸ Build): macOS ignores
  `DYLD_INSERT_LIBRARIES` for Kite, loads no library that isn't Apple's, and lets no other process
  attach. Without it any program could run inside Kite and use its Keychain items (saved passwords)
  and camera/microphone/location permission.
- **Other programs running as you** can read `agent.json` (and edit `agent-access.json`), start Kite
  with their own `-KiteDataDir`, and read Kite's cookie and history files directly: macOS doesn't
  separate programs of one user unless they are sandboxed. What they can't get through Kite is what
  macOS guards per app: saved passwords (Keychain, plus Touch ID in kite://passwords and the prompt
  of `fill_saved_login`) and Kite's camera/microphone/location permission. Sandboxed apps, other
  users and web pages can't read the token at all.
- **Off-limits:** agents can't navigate to, read, click in or run scripts in Kite's own pages
  (kite://passwords, kite://settings…), `file:` URLs or about: pages other than about:blank, and
  `download` only takes http(s) URLs. `upload_file` only accepts regular files in your home folder
  outside `~/Library` and hidden folders. `screenshot(path:)` and `save_pdf(path:)` only write
  .png/.jpg/.pdf files in `~/Downloads` or a temporary folder; screenshots are always returned in the
  response. `set_cookie` and friends only take http(s) URLs.
- **Visibility:** while an agent session is active (requests within the last 10 minutes), every
  window it can reach shows the infobar "Kite is being controlled by automated software" with the
  client names and a **Stop** button (not the off-screen headless windows, which nobody sees). Stop ends all sessions, and every client must be approved
  again to reconnect. Closing a stdio client ends its session right away.
- **Private windows** are invisible to agents (not listed, not targetable) unless the agent created
  them with `new_window(private: true)`. Those use an ephemeral data store of their own, never the
  one of your private windows, and downloads from your private windows aren't listed.
- **What an approved agent can do:** anything you can do in normal windows. That includes reading
  pages you're signed in to, `get_cookies`/`set_cookie` (HttpOnly cookies included), `evaluate_js`
  in the page world, clearing site data and history, changing settings (UI preset, search engine,
  ad blocking…), downloads, and `upload_file` with your documents (see Off-limits). Only connect agents you
  trust, and be careful with untrusted web content: pages can contain prompt-injection text aimed at
  the agent.
- **Turning it off:** Settings → `agentAPIEnabled = false` closes the socket at once and ends all
  sessions.

## Behaviour notes and limits

- **Background tabs:** when an agent uses a tab that isn't visible, Kite keeps that tab's web content
  running (WebKit suspends hidden tabs by default) until the agent sessions end. Screenshots of
  background tabs, and `full_page` screenshots, are rendered through WebKit's PDF path. A few effects
  such as CSS masks and video frames can look different there.
- **Hover:** pointer moves go through WebKit's `_simulateMouseMove:` (a window-routed move never
  reaches a page in an inactive app), so pages get trusted `mousemove`/`mouseover` events. WebKit
  applies CSS `:hover` only in an active window: always in headless windows (see above); for a window
  on screen while Kite is in the background, `hover` copies the page's readable `:hover` rules to a
  `[data-kite-hover]` attribute on the element and its ancestors until the next hover (the result
  says so). Rules in cross-origin style sheets can't be read there.
- **Dialogs:** a JavaScript dialog in an agent's own tab waits for `handle_dialog` (or is answered at once
  with `auto`); on screen the user sees the usual sheet too, and whoever answers first wins. A dialog pauses
  its page, so other tools for that tab return at once with a note instead of hanging. A dialog in an agent's
  background tab with no window, or in an off-screen headless window, is cancelled after 2 minutes.
  `beforeunload` prompts never block: WKWebView leaves the page.
- **Dialogs, sign-ins and permission requests in the user's own tabs are the user's.** They always get their
  normal sheet or prompt, and `auto` never answers there. The one exception keeps an agent that was asked to
  work in such a tab from getting stuck: a dialog or HTTP sign-in its own running tool call opened (a click, a
  script, a navigation…) may also be answered by that agent session, with a `handle_dialog` call of its own.
  If the call has already returned, two calls run there at once, or the user clicked or typed in the window
  meanwhile, it is the user's alone, and tools say so. In a background tab nobody could see the dialog, so it
  is cancelled as for the user, and the agent is told to `switch_tab` first. `AgentHooks.cause(in:)`.
- **The user's tab stays the user's.** While a call runs in one of the user's tabs, and for a minute after the
  last one (`AgentHooks.userTabGrace`), Kite treats it as agent-driven: no autofill, no "Visit anyway" on a
  certificate error, no sensitive `kite://` commands. Then, or when every agent has left, it is an ordinary tab
  again, and what it logs or loads from then on isn't recorded for `console_log` / `network_log`. A page an
  agent's script ran in, or a saved password was filled into, keeps its mark for as long as it is open. Tabs
  the agent opened always count as the agent's.
- **HTTP sign-ins** (basic/digest) in an agent's tab wait for `handle_dialog(username,
  password)`; `navigate` returns as soon as one appears. In a window on screen the user's sign-in
  sheet shows too and whoever answers first wins; in a headless window it is cancelled after 2
  minutes. (This also fixed the sign-in sheet for users: the delegate method's Swift name matched no
  WebKit selector, so WebKit never asked Kite.)
- **Permission requests** (camera, microphone, location) in an off-screen headless window go to the
  agent; on screen the user answers Kite's prompt and the agent is told. Granting asks the user
  (like `site_permissions(value: allow)`); blocking doesn't. A real location would need macOS's own
  location permission for Kite, so agents should use `emulate(latitude, longitude)`.
- **Stuck pages and crashes:** a call that hasn't finished after 5 s checks whether the page still
  answers a trivial script; if not (a script stuck in a loop, an overloaded page) it fails with "The
  page isn't responding", and later calls to that tab fail in about 1.5 s instead of each waiting for
  its timeout. `reload`, `navigate`, `back` and `forward` restart a stuck page's web process
  (`_killWebContentProcessAndResetState`) and load again. When a page's web process crashes, calls
  waiting on it fail at once, and the next result says the page was reloaded (old refs are gone).
- **Concurrency:** calls run concurrently (the stdio bridge forwards each line at once; HTTP clients
  may send in parallel); `agent-test.sh` runs 20 at a time. Calls to the same tab interleave at their
  waits, so an agent should still act on one tab step by step.
- **Console and network logs** start when the agent first uses a tab: a small page-world script
  then wraps `console.*`, `fetch` and `XMLHttpRequest` in that tab only (pages could notice the
  wrappers). The resource list comes from the Resource Timing API, so it covers the whole page load;
  statuses need WebKit's `responseStatus` (0 when unknown). Up to 300 entries per tab.
- **Emulation** is per tab. The viewport size resizes the tab's window (so every tab of that window
  gets the size); offline mode blocks every request with a content rule (`navigator.onLine` stays
  true); a new user agent applies from the next load.
- **Drag and drop** uses script events (HTML5 `DataTransfer` drags, or pointer/mouse moves): a
  native drag would start a system drag session that could reach other apps.
- **Cross-origin iframes** (payment fields, embedded players, sign-in widgets) are traversed through
  WebKit's frame tree (`_frames:`): the page library runs in each such frame's own KiteAgent world,
  its elements get refs like `f2e5`, and a selector or text that matches nothing in the main
  document is looked up in them. A point in a frame is mapped to the main viewport with
  `_convertPoint:fromFrame:toMainFrameCoordinates:`, so clicks are real (nested frames too). The
  snapshot matches each `iframe` element to its frame by that position. Up to 24 frames per page;
  frames of 2×2 px or less (tracking pixels) are listed but not filled in. Without these SPIs
  (macOS before 15.4) they stay `iframe [cross-origin <url>]`.
- **Picture in picture** opens the system PiP window on screen (also from a headless Kite).
- **Chromium tabs** (with the optional engine, see `docs/chromium-engine.md`, "Agents") work through a DevTools
  session per tab: input is real browser input, cross-origin iframes are out-of-process frames with the same
  `f2e5` refs, and screenshots use the engine's capture. Differences: `beforeunload` prompts wait for
  `handle_dialog` like a `confirm`; a stuck page is restarted by crashing its renderer; `upload_file` sets the
  files with a script (the engine doesn't ask Kite in background tabs), up to 50 MB; emulation lasts as long as
  the DevTools session (for the user's tabs, until the agents leave); the viewport size still resizes the window.
- **Responses are plain JSON** (no SSE streams). `GET /mcp` returns 405, which the spec allows. The
  server sends no notifications.
- **Sessions:** an unknown `Mcp-Session-Id`, e.g. after Kite restarts, is adopted rather than
  rejected. The stdio bridge also replays `initialize` after a restart, so clients don't notice.

## Implementation map

`Sources/Kite/Agent/`:
- `AgentServer.swift`: `agent.json`, the `NWListener`, HTTP/1.1 parsing, the Host/Origin/token checks (`precheck`, before any body is read) and the bridge's proof (`AgentProof`).
- `AgentHub.swift`: sessions, JSON-RPC dispatch, approval, bridge pids and the idle timer (which exists only while sessions do, and not while headless).
- `AgentTools.swift` (core: tabs, navigation, perception, input), `AgentBrowserTools.swift` (windows, groups, spaces, page features, emulation, site data, logs, downloads, bookmarks, history, reading list, settings, saved logins, import) and `AgentToolDefinitions.swift` (schemas).
- `AgentPageScript.swift`: the in-page library (snapshot, refs, readable text, actions, drag, links, storage, resources, `:hover` fallback).
- `AgentFrames.swift`: cross-origin frames (frame tree, frame ids, point conversion, frame refs).
- `AgentLogs.swift`: console and fetch/XHR capture for agent-driven tabs.
- `AgentScript.swift`: `run_script` (a JavaScriptCore context per call, on its own queue).
- `AgentHelp.swift`: `ask_user` (the panel, and lending the page).
- `AgentInput.swift`: in-process `NSEvent` synthesis.
- `ChromiumAgent.swift`: the same tools on Chromium tabs (DevTools session through the bridge extension, frames, input, dialogs, logs, screenshots, cookies, emulation); `ChromiumAgentSelfTest.swift`.
- `AgentUI.swift`: the infobar, the approval and sensitive-tool prompts, the dialog, sign-in, permission and file-chooser hooks.
- `AgentWorkspace.swift`: where an agent's tabs go while Kite runs normally (hidden window, or group/folder); `AgentGuide.swift`: the setup prompt and AGENTS.md.
- `AgentHeadless.swift`: headless mode (off-screen windows, occlusion, session exclusion, transition, idle quit).
- `StdioBridge.swift`: `Kite --mcp-stdio` (starts Kite headless).
- `AgentSecurityChecks.swift`: the agent part of `-KiteSecuritySelfTest`.

Hooks in core code (all no-ops without an agent):
- `AppDelegate`: starts the server after launch; headless launch, window placement, session filter and the switch to the normal app.
- `main.swift`: the `--mcp-stdio` switch and the activation policy for `--headless`.
- `Preferences`: three settings.
- `InternalPages`: settings bridge keys.
- `TabWebDelegate`: the dialog, file-chooser, sign-in (`AgentHooks.runAuth`) and web-process-crash hooks.
- `SitePermissions.request`: permission requests in headless windows (`AgentHooks.runPermission`).
- `BrowserWindow.isKeyWindow`: headless windows count as key for WebKit (`AgentHeadless.actsAsKey`).
- `WebContainerView.infobar`: a bar above the page.
- `BrowserWindow.constrainFrameRect`: headless windows stay off-screen.
- `Profiles` (instance hand-over): a second headless launch is ignored; a normal one ends headless mode.

## Testing

`scripts/agent-test.sh` (after `scripts/build-slot.sh scripts/build-app.sh debug`) copies the app
under its own bundle id (`local.kite.agenttest`, so defaults and WebKit data are separate from your
Kite), starts it headless through the stdio bridge with a fresh `-KiteDataDir` in a temporary folder
and non-default ports, serves local test pages, and calls every tool (it fails if one is never
called). The pages cover cross-origin frames (127.0.0.1 vs localhost), an HTTP sign-in, CSS `:hover`,
permission requests and geolocation emulation, date/range/color/select inputs, unlabeled
checkboxes, popups, split view, a stuck page, stale refs and 20 concurrent calls; a compiled
CGWindowList helper checks that headless Kite has no window on screen. A `[network]` section then
drives real sites (the-internet.herokuapp.com: login form, basic auth, hover, dynamic loading,
drag and drop); it is skipped offline or with `KITE_AGENT_TEST_NETWORK=0`. It also checks the HTTP
transport (token, Host, Origin, sessions) and attacks it the way a web page or a program without
the token would (DNS rebinding with a valid token, CORS preflight, no-cors and `Origin: null`
requests, WebSocket, a 16 MB upload and a connection flood without the token, binding Kite's port),
a fake server on a stale `agent.json` port (it must never see the token), saved-login leaks
(autofill and the dropdown in an agent's tab, a script planted before `fill_saved_login`,
`evaluate_js` after a same-document navigation), the untrusted-content note, and, when
`build/release/Kite.app` exists, the release build (hardened runtime, an injected library that must
not load, no approval and no password hooks from test switches). Then the headless → normal
transition through a second launch, session isolation, the single-instance lock, a headless run
without test switches (no Dock icon, off-screen rendering, visibility) and the idle quit with and
without a connected bridge. It deletes everything it created and prints
`AGENT TEST: n passed, m failed`.

`KITE_APP=<Kite.app> scripts/headless-test.sh [webkit] [chromium] [automatic]` runs the real headless app on each engine:
loading, rendering, input, screenshots, `run_script` (many tabs, errors, endless loops, memory, `store`), nothing on
screen, no session saved.

Chromium tabs: `scripts/chromium-test.sh -KiteChromiumAgentSelfTest auto` runs `ChromiumAgentSelfTest` in an
isolated background Kite on the Chromium engine (tabs, frames, input, dialogs, logs, screenshots, cookies,
storage, emulation, uploads, stuck pages, downloads, saved logins) and prints
`CHROMIUM AGENT SELFTEST: n passed, m failed`.
