import AppKit
import WebKit

// MARK: - Infobar

/// Chrome's "controlled by automated software" infobar, shown across the top of
/// the page area of every window an agent can reach while a session is active.
@MainActor
enum AgentIndicator {
    static let text = "Kite is being controlled by automated software"

    static func update(active: Bool, clients: [String]) {
        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
            // Off-screen headless windows have nobody to inform; the bar would only shrink the page.
            if active && Preferences.shared.agentNotice && AgentTools.isAccessible(controller.model)
                && !AgentHeadless.isHiddenWindow(controller.window) {
                show(controller, clients: clients)
            } else {
                hide(controller)
            }
        }
    }

    static func show(_ controller: BrowserWindowController, clients: [String] = []) {
        let bar = controller.webContainer.infobar as? AgentInfobar ?? AgentInfobar()
        bar.setClients(clients)
        if controller.webContainer.infobar !== bar { controller.webContainer.infobar = bar }
    }

    static func hide(_ controller: BrowserWindowController) {
        if controller.webContainer.infobar is AgentInfobar { controller.webContainer.infobar = nil }
    }
}

final class AgentInfobar: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: AgentIndicator.text)
    private let detail = NSTextField(labelWithString: "")
    private let stop = NSButton(title: "Stop", target: nil, action: nil)
    private let activity = NSButton(title: "See Activity", target: nil, action: nil)
    private let hideForever = NSButton(title: "Don’t Show Again", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 12.5)
        label.textColor = .labelColor
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        stop.bezelStyle = .accessoryBarAction
        stop.controlSize = .small
        stop.font = .systemFont(ofSize: 11.5)
        stop.target = self
        stop.action = #selector(stopAgents)
        stop.toolTip = "Disconnect all agents. They must be approved again to reconnect."
        for (button, action) in [(activity, #selector(showActivity)), (hideForever, #selector(dontShowAgain))] {
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11.5)
            button.target = self
            button.action = action
        }
        activity.toolTip = "Agents’ tabs and what they did"
        hideForever.toolTip = "Hide this bar. Turn it back on in the ☰ menu ▸ AI agents, or in Settings ▸ AI agents."
        for view in [icon, label, detail, activity, hideForever, stop] as [NSView] { addSubview(view) }
        setAccessibilityRole(.group)
        setAccessibilityLabel(AgentIndicator.text)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var fittingSize: NSSize { NSSize(width: 400, height: 30) }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(red: 0.945, green: 0.953, blue: 0.957, alpha: 1)).cgColor
    }

    override func draw(_ dirtyRect: NSRect) {}

    override func layout() {
        super.layout()
        let h = bounds.height
        icon.frame = NSRect(x: 12, y: (h - 16) / 2, width: 16, height: 16)
        let labelSize = label.fittingSize
        label.frame = NSRect(x: 34, y: (h - labelSize.height) / 2, width: labelSize.width, height: labelSize.height)
        var right = bounds.width - 10
        for button in [stop, hideForever, activity] {
            let size = button.fittingSize
            button.frame = NSRect(x: right - size.width, y: (h - size.height) / 2, width: size.width, height: size.height)
            right = button.frame.minX - 6
        }
        let detailX = label.frame.maxX + 8
        detail.frame = NSRect(x: detailX, y: (h - 16) / 2, width: max(0, right - detailX - 2), height: 16)
        needsDisplay = true
    }

    func setClients(_ clients: [String]) {
        detail.stringValue = clients.isEmpty ? "" : "· " + clients.joined(separator: ", ")
        needsLayout = true
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // Hairline under the bar, like Chrome's.
        if layer?.sublayers?.contains(where: { $0.name == "separator" }) != true {
            let line = CALayer()
            line.name = "separator"
            line.backgroundColor = NSColor.separatorColor.cgColor
            layer?.addSublayer(line)
        }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layer?.sublayers?.first { $0.name == "separator" }?.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
    }

    @objc private func stopAgents() { AgentHub.shared.stopAll() }
    @objc private func dontShowAgain() { Preferences.shared.agentNotice = false }
    @objc private func showActivity() {
        let controller = window?.windowController as? BrowserWindowController
        AgentActivity.showPage(from: controller)
    }
}

// MARK: - Approval

@MainActor
enum AgentApproval {
    /// Unanswered prompts count as "Don't Allow" after this long.
    static let timeout: TimeInterval = 120
    /// How long a prompt is on screen before its allowing buttons work.
    static let armDelay: TimeInterval = 1

    /// "Allow <client> to control Kite?" — completion(allowed, always).
    /// "Don't Allow" is the default button (Return), and the prompt never pulls Kite
    /// to the front: it waits as a sheet on the front window (the Dock icon bounces
    /// once) so a keystroke meant for another app can't approve it.
    static func ask(client: String, completion: @escaping (Bool, Bool) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Allow “\(client)” to control Kite?"
        alert.informativeText = """
        An AI agent or automation tool is connecting through Kite’s local agent API. If you allow it, it can open \
        and read pages, click and type in your normal windows (not private ones), take screenshots, and read your \
        history and bookmarks. The name is reported by the program itself. Only allow it if you just started an agent.
        """
        alert.addButton(withTitle: "Don’t Allow")            // first button: Return
        let allow = alert.addButton(withTitle: "Allow")
        allow.keyEquivalent = ""
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Always allow “\(client)”"
        present(alert) { response in
            let allowed = response == .alertSecondButtonReturn
            completion(allowed, allowed && alert.suppressionButton?.state == .on)
        }
    }

    private static var confirming = false

    /// Asks the user before a sensitive tool runs (filling a saved password, importing
    /// another browser's data, granting a site camera/mic/location). Background test
    /// runs (a launch argument) allow without asking. nil: another prompt is open.
    static func confirm(_ question: String, detail: String, allowTitle: String = "Allow") async -> Bool? {
        if AppDelegate.testSkipsPrompts { return true }
        guard !confirming else { return nil }
        confirming = true
        defer { confirming = false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = question
        alert.informativeText = detail
        alert.addButton(withTitle: "Don’t Allow")            // Return: the safe answer
        let allow = alert.addButton(withTitle: allowTitle)
        allow.keyEquivalent = ""
        return await withCheckedContinuation { continuation in
            present(alert) { continuation.resume(returning: $0 == .alertSecondButtonReturn) }
        }
    }

    /// A sheet on the user's front window when one is on screen; otherwise (headless,
    /// or no window) a floating alert. Neither activates Kite (KiteApplication.kiteActivate).
    /// Unanswered after `timeout`: the first button (Don't Allow).
    private static func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let state = WeakBox(alert)   // nil once answered and released
        let answered = Answered()
        KiteApplication.agentPresentations += 1
        let finish = { (response: NSApplication.ModalResponse) in
            guard !answered.value else { return }
            answered.value = true
            KiteApplication.agentPresentations -= 1
            completion(response)
            // The user clicked a headless Kite's alert: give the focus back.
            if AgentHeadless.isHidden && NSApp.isActive { NSApp.deactivate() }
        }
        // A background test run has nobody to ask and must never put a prompt on the
        // user's screen: the answer is Don't Allow. (Debug builds answer most prompts
        // before they get here: AppDelegate.testSkipsPrompts.)
        if AppDelegate.isTestBackground { finish(.alertFirstButtonReturn); return }
        // A prompt can appear under the pointer or while the user types, also over
        // another app (headless), and whoever asks controls when: the buttons that
        // allow something only start working after a moment, so a click or key
        // already on its way can't answer it.
        let allowing = Array(alert.buttons.dropFirst())
        allowing.forEach { $0.isEnabled = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + armDelay) {
            MainActor.assumeIsolated { allowing.forEach { $0.isEnabled = true } }
        }
        let window = ((NSApp.delegate as? AppDelegate)?.frontController?.window).flatMap {
            $0.isVisible && $0.attachedSheet == nil && !AgentHeadless.isHiddenWindow($0) ? $0 : nil
        }
        if !AppDelegate.isBackground { NSApp.requestUserAttention(.informationalRequest) }
        if let window {
            alert.beginSheetModal(for: window, completionHandler: finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated {
                    if !answered.value, let alert = state.value, alert.window.sheetParent != nil {
                        window.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
                    }
                }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                MainActor.assumeIsolated { if !answered.value { NSApp.abortModal() } }
            }
            if AgentHeadless.isHidden {
                // No Dock icon to bounce: float the alert over other apps, without taking focus.
                alert.window.level = .floating
                DispatchQueue.main.async { MainActor.assumeIsolated { state.value?.window.orderFrontRegardless() } }
            }
            finish(alert.runModal())
        }
    }

    private final class Answered { var value = false }
}

// MARK: - JavaScript dialogs and file choosers

/// A JavaScript alert/confirm/prompt raised while an agent controls the tab. The
/// user sees the usual sheet; either the user or the agent (`handle_dialog`) answers.
@MainActor
final class AgentDialog {
    enum Kind: String { case alert, confirm, prompt }
    let kind: Kind
    let message: String
    let defaultText: String?
    let host: String
    weak var tab: Tab?
    /// In one of the user's tabs: the tool call that caused it (only that agent may answer).
    let cause: AgentHooks.Call?
    private var alert: NSAlert?
    private var field: NSTextField?
    private weak var window: NSWindow?
    private var completion: ((Bool, String?) -> Void)?

    init(kind: Kind, message: String, defaultText: String?, host: String, tab: Tab, cause: AgentHooks.Call? = nil,
         completion: @escaping (Bool, String?) -> Void) {
        self.kind = kind
        self.message = message
        self.defaultText = defaultText
        self.host = host
        self.tab = tab
        self.cause = cause
        self.completion = completion
    }

    var summary: String {
        var text = "JavaScript \(kind.rawValue) from \(host.isEmpty ? "the page" : host): “\(message)”"
        if kind == .prompt { text += " (default text: “\(defaultText ?? "")”)" }
        return text
    }

    func present(in window: NSWindow?) {
        guard let window else {
            // No window (background tab): only the agent can answer; don't block the page forever.
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.answer(accept: false, text: nil) }
            return
        }
        let alert = NSAlert()
        alert.messageText = host.isEmpty ? "This page says" : "\(host) says"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        if kind != .alert { alert.addButton(withTitle: "Cancel") }
        if kind == .prompt {
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
            field.stringValue = defaultText ?? ""
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            self.field = field
        }
        self.alert = alert
        self.window = window
        alert.window.identifier = BrowserWindow.agentDialogIdentifier
        KiteApplication.agentPresentations += 1
        alert.beginSheetModal(for: window) { [weak self] response in
            KiteApplication.agentPresentations -= 1
            guard let self else { return }
            self.finish(response == .alertFirstButtonReturn, self.field?.stringValue)
        }
    }

    /// Agent's answer: closes the sheet if one is up.
    func answer(accept: Bool, text: String?) {
        guard completion != nil else { return }
        if let text, let field { field.stringValue = text }
        if let alert, let window, alert.window.sheetParent != nil || window.attachedSheet === alert.window {   // (self-tests hold sheets unshown)
            window.endSheet(alert.window, returnCode: accept || kind == .alert ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        } else {
            finish(accept || kind == .alert, text ?? defaultText)
        }
    }

    private func finish(_ accepted: Bool, _ text: String?) {
        guard let completion else { return }
        self.completion = nil
        AgentHooks.dialogs.removeAll { $0 === self }
        completion(accepted, kind == .prompt ? (accepted ? (text ?? "") : nil) : nil)
    }
}

/// An HTTP sign-in or a permission request waiting for an answer (see AgentHooks).
@MainActor
final class AgentPrompt {
    enum Kind { case auth, permission }
    let kind: Kind
    weak var tab: Tab?
    let host: String
    let detail: String
    /// In one of the user's tabs: the tool call that caused it (only that agent may answer).
    let cause: AgentHooks.Call?
    private var answer: ((Bool, String?, String?) -> Void)?

    init(kind: Kind, tab: Tab, host: String, detail: String, cause: AgentHooks.Call? = nil,
         answer: @escaping (Bool, String?, String?) -> Void) {
        self.kind = kind
        self.tab = tab
        self.cause = cause
        self.host = host
        self.detail = detail
        self.answer = answer
    }

    var summary: String {
        switch kind {
        case .auth: return "HTTP sign-in for \(host)" + (detail.isEmpty ? "" : " (\(detail))")
        case .permission: return "Permission request: \(host) wants to \(detail)"
        }
    }

    /// What tool results say while it waits.
    var note: String {
        switch kind {
        case .auth:
            return "\(summary) is waiting: the page loads once it is answered. Answer with handle_dialog(username, password), or handle_dialog(accept: false) to cancel."
        case .permission:
            return "\(summary) is waiting. handle_dialog(accept: false) blocks it; accept: true allows it once (asks the user first)."
                + (detail.contains("location") ? " To give pages a location without asking, use emulate(latitude, longitude)." : "")
        }
    }

    func respond(accept: Bool, username: String? = nil, password: String? = nil) {
        guard let answer else { return }
        self.answer = nil
        AgentHooks.prompts.removeAll { $0 === self }
        answer(accept, username, password)
    }

    /// The user answered it themselves.
    func withdraw() {
        answer = nil
        AgentHooks.prompts.removeAll { $0 === self }
    }
}

/// The few places core code asks the agent layer (all no-ops without an agent).
@MainActor
enum AgentHooks {
    static var dialogs: [AgentDialog] = []
    /// Called when a dialog opens, so waiting agent calls return instead of hanging.
    static var dialogOpened: ((Tab) -> Void)?
    private static var uploads: [ObjectIdentifier: (tab: WeakBox<Tab>, urls: [URL], expires: Date)] = [:]
    /// Web views an agent has worked with. While one counts as controlled (`isControlled`) the
    /// kite:// bridge refuses its sensitive commands (passwords, agent settings, deleting data).
    private static let controlled = NSHashTable<WKWebView>.weakObjects()

    static func markControlled(_ webView: WKWebView) {
        controlled.add(webView)
        noteUse(webView)
        // A Chromium tab's agent session (dialogs, input, the agent's world) starts now, before the page asks anything.
        if let chromium = webView as? ChromiumWebView { ChromiumAgent.attach(chromium) }
    }

    // MARK: In use

    /// When an agent last worked with each page (`Tab.awakeNow`). Per page, not per agent: agents share
    /// client names, and one busy agent must not keep the pages all the others left behind running.
    private static let lastUse = NSMapTable<WKWebView, NSNumber>.weakToStrongObjects()
    /// The tool calls running now (a wait can take longer than `AgentHub.idleTimeout`).
    private static var calls: [Call] = []

    /// One running tool call.
    @MainActor final class Call {
        let client: String
        /// The agent's MCP session (nil: self-tests). Agents can share a client name, never a session.
        let session: AgentHub.Session?
        /// The call does something to a page (a click, a script, a navigation), so it can be what opened a dialog.
        let acts: Bool
        let started = ProcessInfo.processInfo.systemUptime
        /// The tab it is about, and the tabs it has really worked in.
        let target: UUID
        var worked: Set<UUID> = []

        init(_ tool: String, client: String, target: Tab) {
            self.client = client
            session = AgentHub.current
            acts = Self.actingTools.contains(tool)
            self.target = target.id
        }

        private static let actingTools: Set<String> = [
            "click", "type", "press_key", "hover", "drag", "scroll", "select_option", "fill_form", "fill_saved_login",
            "upload_file", "evaluate_js", "navigate", "back", "forward", "reload", "handle_dialog",
        ]
    }

    /// The call this code runs for.
    @TaskLocal static var call: Call?

    /// The running call works in `tab` now (a click, a script… from here on can open a dialog there).
    static func work(in tab: Tab) { call?.worked.insert(tab.id) }

    static func noteUse(_ webView: WKWebView) { lastUse.setObject(NSNumber(value: Tab.awakeNow()), forKey: webView) }

    static func callStarted(_ call: Call) { calls.append(call) }
    static func callEnded(_ call: Call, on tab: Tab) {
        calls.removeAll { $0 === call }
        if let webView = tab.webView, controlled.contains(webView) { noteUse(webView) }
    }

    private static func isRunning(on tab: Tab) -> Bool {
        calls.contains { $0.target == tab.id || $0.worked.contains(tab.id) }
    }

    /// An agent worked with this page in the last `AgentHub.idleTimeout`.
    static func usedLately(_ webView: WKWebView) -> Bool {
        guard let used = lastUse.object(forKey: webView) else { return false }
        return Tab.awakeNow() - used.doubleValue < AgentHub.idleTimeout
    }

    /// A tool call works with this tab right now: what its page asks for, the agent caused.
    static func isCallRunning(on tab: Tab) -> Bool { isRunning(on: tab) }

    static func isInUse(_ tab: Tab) -> Bool { isRunning(on: tab) || tab.webView.map(usedLately) ?? false }

    /// Every agent is gone: no page is in use any more.
    static func forgetUse() { lastUse.removeAllObjects() }

    /// A dialog, sign-in or permission request of this tab waits for an answer.
    static func isAsking(_ tab: Tab) -> Bool {
        dialogs.contains { $0.tab === tab } || prompts.contains { $0.tab === tab }
    }

    /// How long after an agent's last call one of the user's own tabs still counts as controlled: long
    /// enough to cover what that call started (a page loading, a pause between two calls), short enough
    /// that the tab is the user's again soon.
    static let userTabGrace: TimeInterval = 60

    /// An agent works in this page. Its own tabs always count; one of the user's counts while a call runs
    /// in it and for `userTabGrace` after (until then no autofill, no certificate bypass, no sensitive
    /// kite:// commands), then it behaves like any tab again. Nothing is lost by that: agents can't open,
    /// read or script kite:// pages in any tab, the next call on the tab marks it again before it does
    /// anything, and a page an agent's script ran in, or a password was filled into, stays marked for as
    /// long as that document lives (`DocumentMark`).
    static func isControlled(_ webView: WKWebView) -> Bool {
        guard controlled.contains(webView) else { return false }   // every page agents never touched
        guard let tab = Features.tab(for: webView), !AgentWorkspace.isAgentOwned(tab) else { return true }
        if isRunning(on: tab) { return true }
        guard let used = lastUse.object(forKey: webView) else { return false }
        return Tab.awakeNow() - used.doubleValue < userTabGrace
    }

    #if DEBUG || KITE_BENCH
    static func setUsedForTesting(_ webView: WKWebView, secondsAgo: TimeInterval) {
        lastUse.setObject(NSNumber(value: Tab.awakeNow() - secondsAgo), forKey: webView)
    }
    #endif

    // MARK: Saved passwords and agent scripts

    /// Two marks on a page's document, kept as globals of Kite's own content world
    /// (FeatureWorld: neither the page nor an agent's script can read or change them).
    /// They live exactly as long as the document: a pushState or #fragment navigation
    /// keeps them (the password field is still there), a real navigation drops them.
    enum DocumentMark: String {
        /// A saved password was filled into this document (fill_saved_login, autofill on
        /// load, the suggestions dropdown): evaluate_js is refused until the page
        /// navigates (a script could read the field).
        case secret = "__kiteAgentSecret"
        /// An agent ran its own script in this document: fill_saved_login is refused
        /// until the page is reloaded (the script may have left a listener that reads
        /// what gets filled).
        case scripted = "__kiteAgentScripted"
    }

    /// Web views that ever got a mark (so the page is only asked when it can matter).
    private static let marked: [DocumentMark: NSHashTable<WKWebView>] = [.secret: .weakObjects(), .scripted: .weakObjects()]

    /// Marks the document; false if the page didn't confirm it (stuck or gone).
    static func mark(_ webView: WKWebView, _ mark: DocumentMark) async -> Bool {
        marked[mark]?.add(webView)
        return await run(webView, "window[name] = true; return true", mark)
    }

    /// Whether the web view's current document carries the mark. A page that doesn't
    /// answer counts as marked: refusing is the safe side.
    static func isMarked(_ webView: WKWebView, _ mark: DocumentMark) async -> Bool {
        guard marked[mark]?.contains(webView) == true else { return false }
        return await run(webView, "return window[name] === true", mark, unanswered: true)
    }

    /// Whether `webView` or any other live web view in the same data store and origin carries
    /// `mark` (same-origin tabs opened via window.open / window.opener can read each other's DOM).
    /// O(0) during normal browsing: `marked[mark]` is empty unless an agent ran a script or filled a secret.
    static func isMarkedSameOrigin(_ webView: WKWebView, _ mark: DocumentMark) async -> Bool {
        if await isMarked(webView, mark) { return true }
        guard let origin = SiteOrigin(url: webView.url),
              let candidates = marked[mark]?.allObjects, !candidates.isEmpty else { return false }
        let store = webView.configuration.websiteDataStore
        for other in candidates where other !== webView
            && other.configuration.websiteDataStore === store
            && SiteOrigin(url: other.url) == origin {
            if await isMarked(other, mark) { return true }
        }
        return false
    }

    /// Propagates the scripted mark from an opener to a window.open child view.
    static func propagateScripted(from opener: WKWebView, to child: WKWebView) {
        guard marked[.scripted]?.contains(opener) == true else { return }
        marked[.scripted]?.add(child)
        child.callAsyncJavaScript("window[name] = true", arguments: ["name": DocumentMark.scripted.rawValue],
                                  in: nil, in: FeatureWorld.world) { _ in }
    }

    /// The password manager is about to put a saved password into this page (autofill
    /// on load, the suggestions dropdown): marked at once, without waiting, so a
    /// later evaluate_js finds the mark (script calls reach a page in order).
    static func markSecret(_ webView: WKWebView) {
        marked[.secret]?.add(webView)
        webView.callAsyncJavaScript("window[name] = true", arguments: ["name": DocumentMark.secret.rawValue],
                                    in: nil, in: FeatureWorld.world) { _ in }
    }

    /// An agent drives this tab right now: saved logins get into it only through
    /// fill_saved_login, which asks the user (no autofill on load, no suggestions).
    static func isDriving(_ webView: WKWebView) -> Bool { isControlled(webView) && AgentHub.shared.isActive }

    /// Runs `fill` unless an agent script ran in the web view's document or a same-origin tab
    /// (then `refused`). Tabs when no agent scripted anything run `fill` at once.
    static func unlessScripted(_ webView: WKWebView, refused: @escaping @MainActor () -> Void = {}, fill: @escaping @MainActor () -> Void) {
        guard (marked[.scripted]?.count ?? 0) > 0 else { fill(); return }
        Task { @MainActor in
            if await isMarkedSameOrigin(webView, .scripted) { refused() } else { fill() }
        }
    }

    private static func run(_ webView: WKWebView, _ body: String, _ mark: DocumentMark, unanswered: Bool = false) async -> Bool {
        await withCheckedContinuation { continuation in
            var done = false
            let finish = { (value: Bool) in
                guard !done else { return }
                done = true
                continuation.resume(returning: value)
            }
            webView.callAsyncJavaScript(body, arguments: ["name": mark.rawValue], in: nil, in: FeatureWorld.world) { result in
                // A failed call means the document is gone (navigation, crash): no mark.
                finish(((try? result.get()) as? Bool) ?? false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { finish(unanswered) } }
        }
    }

    static func dialog(for tab: Tab) -> AgentDialog? { dialogs.first { $0.tab === tab } }

    // MARK: Whose dialog is it

    /// What a page in one of the user's own tabs asks is the user's to answer. The exception: the one
    /// tool call running there opened it itself (the agent was told to work in that tab). Then the user
    /// sees the same sheet, and that agent may answer it too, with a handle_dialog call that says what to
    /// answer (never `auto`). With two such calls running, or when the user clicked or typed in this
    /// window meanwhile, nobody can tell, so it is the user's.
    private static func cause(in tab: Tab, _ webView: WKWebView) -> Call? {
        let acting = calls.filter { $0.acts && $0.worked.contains(tab.id) }
        guard acting.count == 1, let window = webView.window, !userActed(in: window, since: acting[0].started) else { return nil }
        return acting[0]
    }

    /// The user pressed a mouse button or key while `window` had the keyboard. Asked only when a dialog
    /// opens during an agent's call; agents' own input never reaches the window server (AgentInput).
    private static func userActed(in window: NSWindow, since start: TimeInterval) -> Bool {
        #if DEBUG
        if let test = userActedForTesting { return test }
        #endif
        guard NSApp.isActive, window.isKeyWindow else { return false }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        return [CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown].contains {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < elapsed
        }
    }
    #if DEBUG
    static var userActedForTesting: Bool?
    #endif

    /// Whether the agent making the current call may answer what `tab` asks (`cause`: the call that caused it).
    static func mayAnswer(_ tab: Tab?, cause: Call?, client: String) -> Bool {
        guard let tab, tab.owner.map(AgentTools.isAccessible) ?? false else { return false }
        if AgentWorkspace.isAgentOwned(tab) { return true }
        guard let cause else { return false }
        return cause.client == client && cause.session === AgentHub.current
    }

    /// Tabs showing a dialog only the user can answer: agents' calls there say so instead of hanging.
    private static var usersDialogs: [UUID: Int] = [:]
    static func showsUsersDialog(_ tab: Tab) -> Bool { usersDialogs[tab.id] != nil }

    /// TabWebDelegate shows the user `tab`'s dialog; the closure is for when it closed.
    static func usersDialogOpened(in tab: Tab) -> () -> Void {
        let id = tab.id
        usersDialogs[id, default: 0] += 1
        if isRunning(on: tab) {
            // Not right away: a dialog nobody can see is cancelled at once (Dialogs.run).
            DispatchQueue.main.async { [weak tab] in
                MainActor.assumeIsolated { if let tab, showsUsersDialog(tab) { dialogOpened?(tab) } }
            }
        }
        return { usersDialogs[id] = usersDialogs[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
    }

    /// From TabWebDelegate's runJavaScript…Panel. Returns false (core shows its own
    /// sheet) unless it is an agent's to answer: in an agent's own tab, or opened by its
    /// running call in a tab of the user's.
    static func runDialog(_ kind: AgentDialog.Kind, message: String, defaultText: String? = nil, host: String,
                          tab: Tab, webView: WKWebView, completion: @escaping (Bool, String?) -> Void) -> Bool {
        guard AgentHub.shared.isActive, isControlled(webView), let model = tab.owner, AgentTools.isAccessible(model) else { return false }
        let owned = AgentWorkspace.isAgentOwned(tab)
        let cause = owned ? nil : cause(in: tab, webView)
        if !owned, webView.window == nil, isRunning(on: tab) {
            note(tab, "The page's \(kind.rawValue) (“\(message)”) was cancelled: in the user's own tabs the user has to be able to see a dialog. switch_tab to this tab first (if they asked for that), or do this in a tab of your own.")
        }
        guard owned || (cause != nil && !Dialogs.isSuppressed(host, in: webView)) else { return false }
        let dialog = AgentDialog(kind: kind, message: message, defaultText: defaultText, host: host, tab: tab, cause: cause,
                                 completion: completion)
        if owned, let accept = autoAnswer {
            // handle_dialog(auto:): answered at once, reported with the next tool result.
            note(tab, "\(dialog.summary) was \(accept || kind == .alert ? "accepted" : "dismissed") automatically.")
            completion(accept || kind == .alert, kind == .prompt && accept ? (autoText ?? defaultText ?? "") : nil)
            return true
        }
        dialogs.append(dialog)
        // A headless window is off-screen: only the agent can answer (auto-cancelled after 2 min).
        dialog.present(in: AgentHeadless.isHiddenWindow(webView.window) ? nil : webView.window)
        dialogOpened?(tab)
        return true
    }

    /// handle_dialog(auto: accept/dismiss): future dialogs in agents' own tabs are answered at once
    /// (until the agent sessions end). nil: they wait for handle_dialog (or the user).
    static var autoAnswer: Bool?
    static var autoText: String?
    private static var notes: [(tab: WeakBox<Tab>, note: String)] = []

    /// Something that happened in `tab` without a tool asking (a dialog answered
    /// automatically, a file chooser cancelled…): reported with the next tool result.
    static func note(_ tab: Tab, _ text: String) {
        notes.append((WeakBox(tab), text))
        if notes.count > 20 { notes.removeFirst() }
    }

    /// Notes for `tab` since the last call.
    static func takeNotes(for tab: Tab) -> [String] {
        let mine = notes.filter { $0.tab.value === tab }.map(\.note)
        notes.removeAll { $0.tab.value === tab || $0.tab.value == nil }
        return mine
    }

    /// Set by AgentTools: a tab's web content process ended (crash, jetsam, killed).
    static var contentProcessEnded: ((Tab) -> Void)?

    // MARK: Sign-in and permission prompts

    /// HTTP sign-ins and permission requests waiting in tabs agents drive.
    static var prompts: [AgentPrompt] = []

    /// From TabWebDelegate: an HTTP (basic/digest) sign-in. Returns false (the core shows
    /// its sheet) unless it is an agent's to answer, by the same rule as `runDialog`. Then
    /// handle_dialog(username, password) answers it; in a window on screen the user's sheet
    /// shows too, and whoever answers first wins. In an off-screen headless window only the
    /// agent can (cancelled after 2 min).
    static func runAuth(_ challenge: URLAuthenticationChallenge, tab: Tab, webView: WKWebView, pageHosts: [String],
                        completion: @escaping (URLCredential?) -> Void) -> Bool {
        guard AgentHub.shared.isActive, isControlled(webView), tab.owner.map(AgentTools.isAccessible) ?? false else { return false }
        let cause = AgentWorkspace.isAgentOwned(tab) ? nil : cause(in: tab, webView)
        guard cause != nil || AgentWorkspace.isAgentOwned(tab) else { return false }
        let space = challenge.protectionSpace
        var done = false
        weak var sheet: NSWindow?
        let finish = { (credential: URLCredential?) in
            guard !done else { return }
            done = true
            completion(credential)
        }
        var detail = space.realm.map { "realm “\($0)”" } ?? ""
        if challenge.previousFailureCount > 0 { detail += (detail.isEmpty ? "" : "; ") + "the previous username or password was rejected" }
        let prompt = AgentPrompt(kind: .auth, tab: tab, host: space.host, detail: detail, cause: cause) { [weak webView] accept, user, password in
            finish(accept ? URLCredential(user: user ?? "", password: password ?? "", persistence: .forSession) : nil)
            if let sheet, let parent = sheet.sheetParent ?? webView?.window, parent.attachedSheet === sheet {
                parent.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            }
        }
        prompts.append(prompt)
        if let window = webView.window, !AgentHeadless.isHiddenWindow(window) {
            let before = window.attachedSheet
            Dialogs.credentials(for: space, pageHosts: pageHosts, in: window) { credential in
                prompt.withdraw()
                finish(credential)
            }
            if window.attachedSheet !== before { sheet = window.attachedSheet }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { prompt.respond(accept: false) }
        }
        return true
    }

    /// From SitePermissions: a camera/microphone/location request from an agent's own page in
    /// an off-screen window, where nobody would see Kite's prompt. The agent answers it with
    /// handle_dialog (allowing asks the user). False: the normal prompt, as always in the user's tabs.
    static func runPermission(_ what: String, origin: String, webView: WKWebView, decide: @escaping (Bool) -> Void) -> Bool {
        guard AgentHub.shared.isActive, isControlled(webView), let tab = Features.tab(for: webView),
              tab.owner.map(AgentTools.isAccessible) ?? false else { return false }
        let host = URL(string: origin)?.host ?? origin
        guard AgentWorkspace.isAgentOwned(tab), webView.window == nil || AgentHeadless.isHiddenWindow(webView.window) else {
            // On screen: the user answers Kite's permission prompt.
            note(tab, "\(host) asked to \(what.lowercased()); Kite shows the user its permission prompt. site_permissions sets a decision for next time"
                 + (what.lowercased().contains("location") ? "; emulate(latitude, longitude) gives pages a location without asking." : "."))
            return false
        }
        let prompt = AgentPrompt(kind: .permission, tab: tab, host: host, detail: what.lowercased()) { accept, _, _ in decide(accept) }
        prompts.append(prompt)
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { prompt.respond(accept: false) }
        return true
    }

    /// From TabWebDelegate.runOpenPanel with no upload queued: in an off-screen headless
    /// window nobody can pick files, so the chooser is cancelled (and the agent told).
    static func fileChooserOffscreen(_ tab: Tab, webView: WKWebView) -> Bool {
        guard AgentHeadless.isHiddenWindow(webView.window) else { return false }
        note(tab, "The page opened a file chooser, which was cancelled (nobody can see it in this off-screen window). Use upload_file(ref or selector, paths) on the same element to choose files.")
        return true
    }

    /// From TabWebDelegate's runOpenPanel: files an agent queued with upload_file.
    static func takeUpload(for tab: Tab) -> [URL]? {
        guard let entry = uploads.removeValue(forKey: ObjectIdentifier(tab)), entry.tab.value === tab, entry.expires > Date() else { return nil }
        return entry.urls
    }

    static func queueUpload(_ urls: [URL], for tab: Tab) {
        uploads = uploads.filter { $0.value.tab.value != nil && $0.value.expires > Date() }
        uploads[ObjectIdentifier(tab)] = (WeakBox(tab), urls, Date().addingTimeInterval(10))
    }

    /// True once the queued files were handed to a file chooser.
    static func uploadConsumed(for tab: Tab) -> Bool { uploads[ObjectIdentifier(tab)] == nil }

    static func cancelUpload(for tab: Tab) { uploads[ObjectIdentifier(tab)] = nil }
}
