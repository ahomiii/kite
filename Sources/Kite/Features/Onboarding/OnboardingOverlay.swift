import AppKit
import WebKit

/// Setup draws a sample browser while the real window stays hidden behind it.
/// Only the final reveal shows the user's tabs (OnboardingReveal.swift).
@MainActor
final class OnboardingOverlay: OnboardingHost {
    private(set) weak var browser: BrowserWindowController?
    let container = OnboardingOverlayView()
    private var closeObserver: NSObjectProtocol?
    private(set) var isRevealing = false
    private var isClosed = false
    override var window: NSWindow? { browser?.window }

    init(browser: BrowserWindowController, firstLaunch: Bool) {
        self.browser = browser
        let size = browser.window?.contentView?.bounds.size ?? NSSize(width: 1280, height: 820)
        super.init(mode: .full, firstLaunch: firstLaunch, browser: nil, size: size)
        container.frame = NSRect(origin: .zero, size: size)
        container.autoresizingMask = [.width, .height]
        webView.frame = container.bounds
        container.addSubview(webView)
        container.addSubview(container.dragStrip)
        if AppDelegate.isTestBackground {
            Self.ignoreOcclusion(webView)
            AgentHeadless.ignoreOcclusion(webView)
        }
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                               object: browser.window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tearDown(animated: false) }
        }
    }

    // MARK: Showing

    override func present() {
        guard let browser, let window = browser.window, let content = window.contentView, !isClosed else { return }
        if container.superview == nil {
            container.frame = content.bounds
            content.addSubview(container)
            let animated = window.isVisible && !firstLaunch && !Motion.reduceMotion
            // The browser stays behind until the end; the setup comes in over it.
            hideChrome(animated: animated)
            if animated {
                container.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Motion.scaled(0.24)
                    context.timingFunction = Motion.easeOut
                    container.animator().alphaValue = 1
                }
            }
            // A new window's first tab (Arc's command bar, Brave's New Tab Page) waits for the end.
            DispatchQueue.main.async { [weak self] in
                guard let self, let browser = self.browser, !self.isClosed else { return }
                browser.dismissCommandBar(restoreFocus: false, animated: false)
                // Whatever the window put in front meanwhile (a command bar kept for reuse) goes behind.
                if let content = browser.window?.contentView, content.subviews.last !== self.container {
                    content.addSubview(self.container, positioned: .above, relativeTo: nil)
                }
                browser.window?.makeFirstResponder(self.webView)
            }
            #if DEBUG
            OnboardingProbe.startIfRequested(self)
            #endif
        }
        // A first launch's window shows itself (AppDelegate); otherwise it comes to the front.
        if !AppDelegate.isBackground, !firstLaunch {
            window.makeKeyAndOrderFront(nil)
            NSApp.activateKite()
        }
        window.makeFirstResponder(webView)
    }

    override func pageReady() {
        super.pageReady()
        container.pagePainted()
        // Where the window's own buttons are: the page keeps its controls clear of them.
        sendWindowControls()
    }

    /// BrowserWindowController.installChrome: a new chrome (the layout page) went in on top.
    func chromeInstalled() {
        guard let content = window?.contentView, container.superview === content, !isClosed else { return }
        content.addSubview(container, positioned: .above, relativeTo: nil)
        hideChrome(animated: false)
        sendWindowControls()
        send("interface", ["id": Preferences.shared.interface.rawValue])
        window?.makeFirstResponder(webView)
    }

    /// The traffic lights' frame in page points (the page keeps a clear band for them).
    private func sendWindowControls() {
        guard let window, let content = window.contentView,
              let close = window.standardWindowButton(.closeButton), let zoom = window.standardWindowButton(.zoomButton),
              let superview = close.superview else { return }
        let first = content.convert(superview.convert(close.frame, to: nil), from: nil)
        let last = content.convert(superview.convert(zoom.frame, to: nil), from: nil)
        let height = content.bounds.height
        // Vertical dims its buttons until hovered (ArcWindowControls draws the dim dots in its
        // sidebar, which waits behind the page): the page draws them in their place.
        let dimmed = close.layer?.opacity == 0
        send("windowControls", ["left": first.minX, "right": last.maxX, "top": height - max(first.maxY, last.maxY),
                                "bottom": height - min(first.minY, last.minY), "hidden": close.isHidden, "dimmed": dimmed,
                                "size": first.width, "pitch": last.minX - first.minX])
    }

    private func hideChrome(animated: Bool) {
        guard let chromeView = browser?.chrome.view else { return }
        guard animated else {
            chromeView.alphaValue = 0
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.scaled(0.2)
            context.timingFunction = Motion.easeOut
            chromeView.animator().alphaValue = 0
        }
    }

    // MARK: Ending

    override func finish() {
        guard !isRevealing, !isClosed, let browser else { closeNow(); return }
        isRevealing = true
        browser.chrome.view.layoutSubtreeIfNeeded()
        browser.window?.contentView?.layoutSubtreeIfNeeded()
        OnboardingReveal.run(chrome: browser.chrome, overlay: container) { [weak self] in
            self?.tearDown(animated: false)
        }
    }

    /// Esc on the first page, ⌘W, Skip: the setup goes, the browser comes back as it was.
    override func closeNow() {
        tearDown(animated: window?.isVisible == true && !AppDelegate.isBackground)
    }

    private func tearDown(animated: Bool) {
        guard !isClosed else { return }
        isClosed = true
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        let chromeView = browser?.chrome.view
        let container = self.container, webView = self.webView
        let finishUp = { [weak self] in
            container.removeFromSuperview()
            // Frees the page's web content process.
            webView.removeFromSuperview()
            guard let self else { return }
            self.afterClose()
        }
        didClose()
        if animated, !isRevealing {
            chromeView?.alphaValue = 1
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = Motion.scaled(0.18)
                context.timingFunction = Motion.easeIn
                container.animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated { finishUp() } })
        } else {
            chromeView?.alphaValue = 1
            finishUp()
        }
    }

    /// The browser is in front again: the keyboard goes to it, ready to type.
    private func afterClose() {
        guard let browser, !browser.isClosing, let window = browser.window else { return }
        // Horizontal's New Tab Page: the address bar takes the keyboard, ready to type.
        if isRevealing, browser.chrome is BraveChrome {
            if browser.model.selectedTab == nil { browser.chrome.newTabRequested() }
            else if browser.model.selectedTab?.isNewTabPage == true { browser.chrome.focusAddressBar() }
            return
        }
        if window.firstResponder == nil || window.firstResponder === window || window.firstResponder === webView {
            if let page = browser.model.selectedTab?.webView { window.makeFirstResponder(page) }
        }
    }

    /// ⌘W closes the setup (not the tab behind it); other browser shortcuts wait for the end.
    func handleKeyEquivalent(_ event: NSEvent) -> Bool? {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == .command, event.charactersIgnoringModifiers == "w" {
            if !isRevealing { closeNow() }
            return true
        }
        return nil
    }
}

/// The setup's view in the browser window: the page, a dark ground until it paints, and a
/// band along the top that moves the window (the page covers the titlebar).
final class OnboardingOverlayView: NSView {
    let dragStrip = OnboardingDragStrip()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        dragStrip.autoresizingMask = [.width, .minYMargin]
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        dragStrip.frame = NSRect(x: 0, y: bounds.height - OnboardingDragStrip.height, width: bounds.width, height: OnboardingDragStrip.height)
    }

    /// The page draws its own ground now.
    func pagePainted() {
        layer?.backgroundColor = nil
    }
}

/// Moves the window like a titlebar (double-click: the system's titlebar action).
final class OnboardingDragStrip: NSView {
    static let height: CGFloat = 40
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { TitlebarDragRegion.dragWindow(with: event, in: window) }
}
