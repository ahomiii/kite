import AppKit

/// `ask_user`: an agent got to something only a person can do (a captcha, a code from their phone, a passkey, a
/// choice) and asks. A small panel says what; Show Page puts the agent's page in front of the user, in their own
/// window, and Done gives it back.
///
/// The panel floats over the app in use, full screen too, and never takes the keyboard by itself. One question at a
/// time; the agent's call waits for the answer, at most `timeout`, and ends with the session (Stop).
@MainActor
enum AgentHelp {
    enum Answer: Equatable { case done(reply: String), declined, unanswered }
    static let defaultTimeout: TimeInterval = 300, maxTimeout: TimeInterval = 590, maxMessage = 600

    private static var panel: AgentHelpPanel?

    /// nil: another question is still open.
    static func ask(_ message: String, client: String, tab: Tab?, wantsReply: Bool, timeout: TimeInterval) async -> Answer? {
        guard panel == nil else { return nil }
        let page = tab.map(AgentPageLoan.init)
        let panel = AgentHelpPanel(client: client, message: message, wantsReply: wantsReply, showPage: page.map { page in { page.show() } })
        self.panel = panel
        defer {
            page?.giveBack()
            panel.close()
            self.panel = nil
        }
        // A test run asks nobody: it takes the page, gives it back and answers.
        if AppDelegate.testSkipsPrompts {
            page?.show()
            try? await Task.sleep(nanoseconds: 100_000_000)
            #if DEBUG
            return testAnswer
            #else
            return .done(reply: "")
            #endif
        }
        guard !AppDelegate.isTestBackground else { return .unanswered }
        panel.appear()
        if !AgentHeadless.isHidden { NSApp.requestUserAttention(.informationalRequest) }
        let session = AgentHub.current, end = Date().addingTimeInterval(timeout)
        while panel.answer == nil, Date() < end, session?.revoked != true { try? await Task.sleep(nanoseconds: 100_000_000) }
        return panel.answer ?? .unanswered
    }

    #if DEBUG
    static var testAnswer: Answer = .done(reply: "")
    #endif
}

/// The agent's page while the user has it: a tab of their front window, selected; without such a window (headless,
/// or a private page, which must not land among normal tabs) the agent's own window, on screen.
@MainActor
final class AgentPageLoan {
    private weak var tab: Tab?
    private weak var borrower: BrowserModel?
    /// What the user was looking at there before.
    private weak var before: Tab?
    private weak var window: BrowserWindowController?

    init(_ tab: Tab) { self.tab = tab }

    func show() {
        guard let tab, let model = tab.owner, let app = NSApp.delegate as? AppDelegate,
              let home = app.windows.first(where: { $0.model === model }) else { return }
        let workspace = AgentWorkspace.shared
        if !AgentHeadless.isHiddenWindow(home.window) {
            // In a window of the user's already: their own tab, the agent's group, or lent a moment ago.
            if borrower == nil, model.selectedTab !== tab { before = model.selectedTab; borrower = model }
            model.select(tab)
            home.showSelectedTab()
            return front(home)
        }
        if !model.isPrivate, !AgentHeadless.isHidden, let user = workspace.userController {
            before = user.model.selectedTab
            borrower = user.model
            model.releaseAgentTab(tab)
            user.model.insert(tab, select: true)
            WebFeatureFlags.setOffscreen(false, for: tab.webView)
            user.showSelectedTab()
            if model.allTabs.isEmpty { home.close() }
            return front(user)
        }
        model.select(tab)
        window = home
        AgentHeadless.lend(home)
        front(home)
    }

    private func front(_ controller: BrowserWindowController) {
        guard !AppDelegate.isTestBackground, let window = controller.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.kiteBringForward(window)   // the user pressed Show Page
        window.orderFrontRegardless()
    }

    func giveBack() {
        if let window { AgentHeadless.takeBack(window); self.window = nil; return }
        guard let tab, let model = borrower, tab.owner === model else { return }
        borrower = nil
        let shown = model.selectedTab === tab
        // Lent by the agent: back to where its tabs live. One that was in this window all along stays.
        if tab.agentClient != nil, !model.isAgentTab(tab) {
            let client = tab.agentClient ?? ""
            model.releaseAgentTab(tab)
            _ = AgentWorkspace.shared.open(tab, client: client)
        }
        if shown, let before, model.allTabs.contains(before) { model.select(before) }
    }
}

final class AgentHelpPanel: NSPanel {
    private(set) var answer: AgentHelp.Answer?
    private let showPage: (() -> Void)?
    private let reply = NSTextField()
    private static let width: CGFloat = 380, margin: CGFloat = 20

    init(client: String, message: String, wantsReply: Bool, showPage: (() -> Void)?) {
        self.showPage = showPage
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100),
                   styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: true)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .utilityWindow
        // Over edge-to-edge full screen too, on every Space.
        level = NSWindow.Level(rawValue: EdgeFullScreen.coverLevel.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let title = NSTextField(wrappingLabelWithString: "\(client) needs your help")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.maximumNumberOfLines = 2
        let body = NSTextField(wrappingLabelWithString: message)
        body.font = .systemFont(ofSize: 13)
        for label in [title, body] {
            label.isSelectable = false
            label.preferredMaxLayoutWidth = Self.width - 2 * Self.margin
        }
        reply.placeholderString = "Your answer"
        reply.font = .systemFont(ofSize: 13)
        reply.bezelStyle = .roundedBezel
        reply.controlSize = .large
        reply.isHidden = !wantsReply

        func button(_ title: String, _ action: Selector) -> NSButton {
            let button = NSButton(title: title, target: self, action: action)
            button.controlSize = .large
            button.setContentHuggingPriority(.required, for: .horizontal)
            return button
        }
        let done = button(wantsReply ? "Send" : "Done", #selector(finish))
        done.keyEquivalent = "\r"
        let decline = button("Can’t Do It", #selector(refuse))
        let spacer = NSView()
        var buttons: [NSView] = [spacer, decline, done]
        if showPage != nil { buttons.insert(button("Show Page", #selector(show)), at: 0) }
        let row = NSStackView(views: buttons)
        row.spacing = 8
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let stack = NSStackView(views: [title, body, reply, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(12, after: body)
        stack.setCustomSpacing(16, after: wantsReply ? reply : body)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        contentView = content
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: Self.width),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.margin),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.margin),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.margin),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.margin),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor),
            reply.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        content.layoutSubtreeIfNeeded()
        setContentSize(content.fittingSize)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(kind)?.isHidden = true }
    }

    override var canBecomeKey: Bool { true }

    /// Under the menu bar, in the middle of the screen with the pointer: clear of notifications.
    func appear() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            setFrameOrigin(NSPoint(x: area.midX - frame.width / 2, y: area.maxY - frame.height - 16))
        }
        orderFrontRegardless()
    }

    @objc private func finish() {
        answer = .done(reply: reply.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    @objc private func refuse() { answer = .declined }
    @objc private func show() { showPage?() }
}
