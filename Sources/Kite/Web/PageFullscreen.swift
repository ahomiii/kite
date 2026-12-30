import AppKit
import FullscreenClient
import WebKit

/// WebCore owns the fullscreen element, the top layer, user activation, iframe
/// policy and media. Kite presents the destination surface immediately via a
/// live GPU video mirror (`PageFullscreenMirrorView`) and hands off atomically
/// to WebKit's own layer tree once the page's layout matches pixel-for-pixel.
@MainActor
final class PageFullscreen: NSObject, WKScriptMessageHandler, PageMessageReceiver {
    static let shared = PageFullscreen()
    static var world: WKContentWorld { FeatureWorld.world }
    static let fKeyDefault = "videoFullscreenKey"

    @MainActor private final class Session {
        weak var controller: BrowserWindowController?
        let webView: WKWebView
        let parent: NSView
        weak var nextSibling: NSView?
        let pageFrame: NSRect
        let mask: NSView.AutoresizingMask
        let host: FullscreenOverlay
        let window: FullscreenWindow
        let automaticInsets: Bool?
        let detectsOcclusion: Bool?
        let insets: NSEdgeInsets
        var wantsExit = false
        var exiting = false
        var beganEnter = false
        let started = CACurrentMediaTime()
        /// What fills the screen is a canvas without a video: a game may use F itself.
        var playsInCanvas = false
        var visualExitDone = false
        var revision = 0
        // Captured inline state for instant exit presentation.
        var inlineSnapshot: CGImage?
        var inlinePageSize: CGSize = .zero
        var inlineVideoPicture: CGRect = .zero
        var inlineVideoScreenRect: CGRect = .null
        var inlineCornerRadius: CGFloat = 0
        var enterHandoff: StageHandoff?

        init(_ controller: BrowserWindowController, _ page: WKWebView, _ parent: NSView, frame: NSRect) {
            self.controller = controller
            webView = page
            self.parent = parent
            nextSibling = parent.subviews.drop(while: { $0 !== page }).dropFirst().first
            pageFrame = page.frame
            mask = page.autoresizingMask
            window = FullscreenWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.owner = controller
            window.isReleasedWhenClosed = false
            window.backgroundColor = .black
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.hasShadow = false
            window.isMovable = false
            window.isExcludedFromWindowsMenu = true
            window.animationBehavior = .none
            window.collectionBehavior = [.fullScreenAuxiliary, .managed, .ignoresCycle]
            host = FullscreenOverlay(frame: CGRect(origin: .zero, size: frame.size))
            host.wantsLayer = true
            window.contentView = host
            detectsOcclusion = page.responds(to: NSSelectorFromString("_windowOcclusionDetectionEnabled"))
                && page.responds(to: NSSelectorFromString("_setWindowOcclusionDetectionEnabled:"))
                ? page.value(forKey: "windowOcclusionDetectionEnabled") as? Bool : nil
            let automatic = NSSelectorFromString("_automaticallyAdjustsContentInsets")
            automaticInsets = page.responds(to: automatic) && page.responds(to: NSSelectorFromString("_setAutomaticallyAdjustsContentInsets:"))
                ? page.value(forKey: "automaticallyAdjustsContentInsets") as? Bool : nil
            if #available(macOS 26, *) { insets = page.obscuredContentInsets } else { insets = NSEdgeInsets() }
        }

        func preparePainting(_ preparing: Bool) {
            if detectsOcclusion == true { webView.setValue(!preparing, forKey: "windowOcclusionDetectionEnabled") }
        }
    }

    /// Coordinates lifting a `PageFullscreenMirrorView` only once WebKit's own
    /// rendered layer tree matches the visible destination geometry pixel-for-pixel.
    @MainActor private final class StageHandoff {
        weak var owner: PageFullscreen?
        weak var page: WKWebView?
        let stage: PageFullscreenMirrorView
        let entering: Bool
        let startedAt = CACurrentMediaTime()
        var layoutArrived: Bool
        var pagePainted = false
        var paintedAt: CFTimeInterval?
        var mismatchNoted = false
        var lastObservedRect: CGRect?
        var stableSince: CFTimeInterval?
        var done = false
        private let onFinish: () -> Void

        init(owner: PageFullscreen, page: WKWebView, stage: PageFullscreenMirrorView, entering: Bool,
             layoutArrived: Bool, onFinish: @escaping () -> Void) {
            self.owner = owner
            self.page = page
            self.stage = stage
            self.entering = entering
            self.layoutArrived = layoutArrived
            self.onFinish = onFinish
            DispatchQueue.main.asyncAfter(deadline: .now() + (entering ? 0.9 : 1.0)) { [weak self] in
                guard let self, !self.done else { return }
                guard entering, !self.layoutArrived else { self.finish(); return }
                // A busy page has not laid out for the screen yet: the live picture stays up a little longer.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.1) { [weak self] in self?.finish() }
            }
            poll()
        }

        func markPainted() {
            guard !done, let page else { return }
            WebKitPrivate.doAfterNextPresentationUpdate(page) { [weak self] in
                guard let self, !self.done else { return }
                if !self.pagePainted {
                    self.pagePainted = true
                    self.paintedAt = CACurrentMediaTime()
                }
                self.checkReady()
            }
        }

        private func poll() {
            guard !done, let page else { return }
            WebKitPrivate.doAfterNextPresentationUpdate(page) { [weak self] in
                guard let self, !self.done, let page = self.page else { return }
                self.stage.refresh(from: page)
                self.checkReady()
                if !self.done {
                    DispatchQueue.main.async { [weak self] in self?.poll() }
                }
            }
        }

        func checkReady() {
            guard !done, let page else { return }
            if page.window == nil { finish(); return }
            let now = CACurrentMediaTime()
            if !stage.hasVideo {
                if layoutArrived && (pagePainted || now - startedAt >= 0.45) {
                    finish()
                }
                return
            }
            if mismatchNoted && layoutArrived && (pagePainted || now - startedAt >= 0.15) {
                finish()
                return
            }
            guard layoutArrived else { return }
            let pastPaintFallback = now - startedAt >= 0.5
            guard pagePainted || pastPaintFallback else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            page.layer?.layoutIfNeeded()
            CATransaction.commit()

            let actual = PageFullscreenStage.findVideo(matching: stage.trackedContextId, in: page, presented: false)
            guard let actual else {
                // Video removed or replaced with non-hosted content.
                finish()
                return
            }
            let target = stage.targetRect
            func close(_ a: CGRect, _ b: CGRect, tol: CGFloat) -> Bool {
                max(abs(a.minX - b.minX), abs(a.maxX - b.maxX),
                    abs(a.minY - b.minY), abs(a.maxY - b.maxY)) <= tol
            }
            if close(actual.picture, target, tol: 1.5) {
                let presented = PageFullscreenStage.findVideo(matching: stage.trackedContextId, in: page, presented: true)
                if presented == nil || close(presented!.picture, target, tol: 1.5) {
                    finish()
                    return
                }
            }
            // Site may intentionally place the video at a different rect (e.g.
            // fullscreen with side chat, or inline layout changed while fullscreen).
            if let prev = lastObservedRect, close(actual.picture, prev, tol: 1.0) {
                if stableSince == nil { stableSince = now }
                if let since = stableSince, now - since >= 0.25 {
                    finish()
                }
            } else {
                lastObservedRect = actual.picture
                stableSince = nil
            }
        }

        func finish() {
            guard !done else { return }
            done = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            page?.layer?.layoutIfNeeded()
            stage.teardown()
            CATransaction.commit()
            CATransaction.flush()
            onFinish()
        }
    }

    /// Avoid a transient out-of-window activity update as AppKit reparents the
    /// existing WKWebView. A player can legitimately pause on visibilitychange.
    private func move(_ page: WKWebView, into parent: NSView, below sibling: NSView? = nil) {
        let begin = NSSelectorFromString("_beginDeferringViewInWindowChanges")
        let end = NSSelectorFromString("_endDeferringViewInWindowChanges")
        let canDefer = page.responds(to: begin) && page.responds(to: end)
        if canDefer { page.perform(begin) }
        parent.addSubview(page, positioned: .below, relativeTo: sibling)
        if canDefer { page.perform(end) }
    }

    private var sessions: [ObjectIdentifier: Session] = [:]

    /// True while any tab is presenting an element in fullscreen (used to suppress
    /// background snapshots, preloading, and compaction that could drop video frames).
    var isActive: Bool { !sessions.isEmpty }
    func isActive(in webView: WKWebView?) -> Bool {
        guard let webView else { return false }
        return sessions[ObjectIdentifier(webView)] != nil
    }
    private var exitHandoffs: [ObjectIdentifier: StageHandoff] = [:]

    /// Fallback pending update when no live mirror stage can be shown (e.g.,
    /// poster-only `<video>` or non-video element entering fullscreen, or an exit
    /// where the browser window was resized while fullscreen).
    @MainActor private final class Update {
        let session: Session
        var page: WKWebView { session.webView }
        let entering: Bool
        let reveal: () -> Void
        #if DEBUG
        let beganHolding = CACurrentMediaTime()
        #endif
        init(_ session: Session, entering: Bool, reveal: @escaping () -> Void) {
            self.session = session
            self.entering = entering
            self.reveal = reveal
        }
    }
    private var pending: Update?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let page = message.webView else { return }
        if let action = message.body as? String, action == "exit" {
            if let s = session(for: page), shortcutEnabled {
                s.wantsExit = true
                beginImmediateExitVisual(s)
                restoreIfUnanswered(s, after: 0.08)
            }
            return
        }
        if let dict = message.body as? [String: Any], let canvas = dict["canvas"] as? Bool {
            session(for: page)?.playsInCanvas = canvas
            return
        }
        if let dict = message.body as? [String: Any], let token = dict["fallback"] as? Int {
            // WebKit IPC is FIFO: if the site's own keydown handler called requestFullscreen()
            // (even without e.preventDefault()), willEnter -> enter(page) has already populated
            // sessions before this message arrives, so never race or override the site's element.
            // Still allow fallback F when reversing a pending exit (pending.entering == false).
            let entering = pending?.page === page && pending?.entering == true
            if shortcutEnabled, session(for: page) == nil, !entering {
                page.evaluateJavaScript("window.__kiteRunFallbackF?.(\(token))", in: message.frameInfo, in: Self.world)
            } else {
                page.evaluateJavaScript("window.__kiteClearFallbackF?.(\(token))", in: message.frameInfo, in: Self.world)
                // An embedded player whose frame fills the screen: its document doesn't know that.
                if shortcutEnabled, !message.frameInfo.isMainFrame, let s = session(for: page), s.beganEnter, !s.wantsExit,
                   !s.playsInCanvas, CACurrentMediaTime() - s.started > 0.5 { exit(in: s.window, waitForPage: true) }
            }
            return
        }
        guard message.frameInfo.isMainFrame, let entering = message.body as? Bool else { return }
        present(page, entering: entering)
    }

    /// Chromium handles an unclaimed F in the frame that received the trusted key.
    func receive(_ message: PageMessage) async throws -> Any? {
        guard let page = message.webView as? ChromiumWebView else { return nil }
        if let canvas = (message.body as? [String: Any])?["canvas"] as? Bool { session(for: page)?.playsInCanvas = canvas }
        guard let action = message.body as? String else { return nil }
        if action == "exit", session(for: page) != nil, shortcutEnabled { exit(in: page.window) }
        return nil
    }

    private func beginUpdate(_ session: Session, entering: Bool, reveal: @escaping () -> Void) {
        let reversesPendingSwap = pending?.session === session && pending?.entering != entering
        if !reversesPendingSwap {
            finishPending()
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            NSAnimationContext.current.allowsImplicitAnimation = false
            CATransaction.setDisableActions(true)
        }
        settling.removeObject(forKey: session.webView)
        session.revision += 1
        let update = Update(session, entering: entering, reveal: reveal)
        pending = update
        // A navigated/crashed or stopped renderer may never send the commit.
        DispatchQueue.main.asyncAfter(deadline: .now() + (entering ? 0.45 : 1.0)) { [weak self, weak update] in
            guard let self, let update, pending === update else { return }
            finishPending()
            guard entering, !session.beganEnter else { return }
            // The page is still busy (a loaded Mac, a heavy site): the screen is its own already, and it
            // gets the time to lay out for it. Only one that never answers is brought back.
            let revision = session.revision
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak session] in
                guard let self, let session, session.revision == revision, !session.beganEnter,
                      self.session(for: session.webView) === session else { return }
                exit(in: session.window)
            }
        }
    }

    /// Balance the group before a new resize or any browser window tears down
    /// its layer-backed views. AppKit can draw other windows in the same commit.
    func finishPending() {
        guard let update = pending else { return }
        pending = nil
        NSDisableScreenUpdates()
        update.reveal()
        update.page.layer?.layoutIfNeeded()
        NSAnimationContext.endGrouping()
        CATransaction.flush()
        NSEnableScreenUpdates()
        settleVideoLayout(update.page)
        #if DEBUG
        didSwap?(update.page, update.entering, CACurrentMediaTime() - update.beganHolding)
        #endif
    }

    private let settling = NSMapTable<WKWebView, NSObject>.weakToStrongObjects()

    /// WebKit can deliver another video size after the first commit. Lay the
    /// AV player out within a disabled-actions transaction at each presentation.
    private func settleVideoLayout(_ page: WKWebView) {
        let token = NSObject(), end = CACurrentMediaTime() + 0.5
        settling.setObject(token, forKey: page)
        guard page.responds(to: NSSelectorFromString("_doAfterNextPresentationUpdate:")) else { return }
        func next(_ page: WKWebView) {
            WebKitPrivate.doAfterNextPresentationUpdate(page) { [weak page] in
                guard let page, self.settling.object(forKey: page) === token,
                      CACurrentMediaTime() <= end, page.window != nil else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                page.layer?.layoutIfNeeded()
                CATransaction.commit()
                DispatchQueue.main.async { [weak page] in
                    if let page { next(page) }
                }
            }
        }
        next(page)
    }

    private func present(_ page: WKWebView, entering: Bool) {
        if entering, let s = session(for: page), let handoff = s.enterHandoff {
            handoff.markPainted()
            return
        }
        if !entering, let handoff = exitHandoffs[ObjectIdentifier(page)] {
            handoff.markPainted()
            return
        }
        guard let update = pending, update.page === page, update.entering == entering else { return }
        #if DEBUG
        if !entering && deferExitPaintForTesting { return }
        #endif
        WebKitPrivate.doAfterNextPresentationUpdate(page) { [weak self, weak update] in
            guard let self, let update, pending === update else { return }
            finishPending()
        }
    }

    private func cancelExitHandoff(for page: WKWebView) {
        if let h = exitHandoffs.removeValue(forKey: ObjectIdentifier(page)) {
            h.finish()
        }
    }

    private func cancelExitHandoffs(in controller: BrowserWindowController) {
        for (key, h) in exitHandoffs {
            if h.page == nil || h.page?.window === controller.window || h.stage.window === controller.window {
                exitHandoffs.removeValue(forKey: key)
                h.finish()
            }
        }
    }

    /// Keyboard events still target the outgoing key window until the swap.
    /// The page already belongs to the destination window while it draws.
    func forwardPlayerKey(_ event: NSEvent, from source: NSWindow?) -> Bool {
        guard event.type == .keyDown || event.type == .keyUp, let source,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let key = event.charactersIgnoringModifiers?.lowercased(), key == "f" || key == " " else { return false }
        if let update = pending, source !== update.page.window,
           source === (update.entering ? update.session.controller?.window : update.session.window) {
            if event.type == .keyDown { update.page.keyDown(with: event) } else { update.page.keyUp(with: event) }
            return true
        }
        // During the brief 2–4 ms window after an instant Esc exit (before beganExit
        // reparents the web view), forward keys from the now-visible BrowserWindow.
        if let s = sessions.values.first(where: { $0.visualExitDone && $0.controller?.window === source && $0.webView.window === $0.window }) {
            if event.type == .keyDown { s.webView.keyDown(with: event) } else { s.webView.keyUp(with: event) }
            return true
        }
        return false
    }

    func nativeOwner(of window: NSWindow) -> BrowserWindowController? {
        if let host = window as? FullscreenWindow { return host.owner }
        guard !(window is BrowserWindow), NSStringFromClass(type(of: window)).contains("FullScreen") else { return nil }
        return (NSApp.delegate as? AppDelegate)?.windows.first { controller in
            controller.model.allTabs.contains { tab in
                guard let page = tab.webView, page.window === window else { return false }
                return !KiteHasFullscreenClient(page) && page.fullscreenState != .notInFullscreen
            }
        }
    }

    private var observers: [NSObjectProtocol] = []

    #if DEBUG
    private(set) var lastEnterTime: CFTimeInterval = 0
    var deferExitPaintForTesting = false
    var didSwap: ((WKWebView, Bool, CFTimeInterval) -> Void)?
    var frameWindowCreated: ((WKWebView, NSWindow) -> Void)?
    #endif

    func attach(_ webView: WKWebView) {
        let installed = KiteInstallFullscreenClient(webView) { view, phase, before, after in
            MainActor.assumeIsolated { PageFullscreen.shared.transition(view, phase, before, after) }
        }
        let delegate = NSSelectorFromString("_setFullscreenDelegate:")
        if installed && webView.responds(to: delegate) { webView.perform(delegate, with: self) }
        // On systems without the client, the system's fullscreen controller owns
        // the complete presentation. A background process must never open its Space.
        if !installed && AppDelegate.isBackground { webView.configuration.preferences.isElementFullscreenEnabled = false }
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { PageFullscreen.shared.updatePresentation() }
            })
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    guard let owner = note.object as? BrowserWindow else { return }
                    if let controller = owner.windowController as? BrowserWindowController {
                        self.cancelExitHandoffs(in: controller)
                    }
                    guard let s = self.sessions.values.first(where: { $0.controller?.window === owner }),
                          let screen = owner.screen ?? NSScreen.main else { return }
                    let safeInsets = screen.safeAreaInsets
                    let ownerFrame = owner.edgeFullScreen?.covering == true
                        ? (owner.edgeFullScreen?.spaceFrame ?? owner.frame) : owner.frame
                    let target = Self.presentationFrame(owner: ownerFrame, screen: screen.frame,
                                                        inFullscreenSpace: owner.inFullScreenSpace,
                                                        safeAreaInsets: safeInsets)
                    let contentRect = Self.contentFrame(for: target, screen: screen.frame, safeAreaInsets: safeInsets)
                    let hidden = AppDelegate.isBackground || AgentHeadless.isHiddenWindow(owner)
                    var windowFrame = target
                    if hidden { windowFrame.origin = AgentHeadless.offscreenOrigin }
                    if s.window.frame != windowFrame { s.window.setFrame(windowFrame, display: true) }
                    s.host.setContentRect(contentRect)
                    if s.webView.superview === s.host, s.webView.frame != contentRect {
                        s.webView.frame = contentRect
                    }
                }
            })
        }
        observers.append(center.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PageFullscreen.shared.updateShortcutSetting() }
        })
    }

    private func transition(_ page: WKWebView, _ phase: KiteFullscreenPhase, _ before: CGRect, _ after: CGRect) {
        #if DEBUG
        if LaunchArguments.bool("KiteFullscreenTrace") {
            print("FULLSCREEN \(CACurrentMediaTime()) phase=\(phase.rawValue) window=\(String(describing: page.window?.frame)) page=\(page.frame) element=\(before) -> \(after)")
            fflush(stdout)
        }
        #endif
        switch phase {
        case .prepareEnter: enter(page)
        case .didLayoutEnter:
            if let s = session(for: page) {
                s.beganEnter = true
                if let handoff = s.enterHandoff {
                    handoff.layoutArrived = true
                    // If a different non-video element went fullscreen on a page that
                    // happened to have a video elsewhere, drop the video mirror at once.
                    if !s.inlineVideoScreenRect.isNull, before.width >= 1, before.height >= 1,
                       !before.insetBy(dx: -12, dy: -12).intersects(s.inlineVideoScreenRect) {
                        handoff.mismatchNoted = true
                    }
                    handoff.checkReady()
                }
                if s.wantsExit {
                    KiteRequestFullscreenExit(page)
                }
            } else {
                KiteRequestFullscreenExit(page)
            }
        case .prepareExit:
            guard let s = session(for: page) else { return }
            s.exiting = true
            restoreIfUnanswered(s, after: 0.1)
        case .didLayoutExit: restore(page)
        @unknown default: break
        }
    }

    @objc(_webViewDidExitFullscreen:) func webViewDidExitFullscreen(_ page: WKWebView) {
        // WebKit can notify the delegate before beganExit, or on its own when
        // it closes the manager without an element.
        if let s = session(for: page), !s.exiting { documentEnded(page) }
    }

    private func restoreIfUnanswered(_ s: Session, after seconds: Double) {
        let revision = s.revision
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak s] in
            guard let self, let s, s.revision == revision, session(for: s.webView) === s else { return }
            restore(s.webView)
            if !s.exiting { KiteRequestFullscreenExit(s.webView) }
        }
    }

    private func session(for page: WKWebView) -> Session? { sessions[ObjectIdentifier(page)] }

    func isFullscreen(_ page: WKWebView) -> Bool {
        if session(for: page) != nil { return true }
        return !KiteHasFullscreenClient(page) && (page.fullscreenState == .inFullscreen || page.fullscreenState == .enteringFullscreen)
    }

    func isPresenting(in window: NSWindow) -> Bool { sessions.values.contains { $0.controller?.window === window } }
    func isVisuallyPresenting(in window: NSWindow) -> Bool { sessions.values.contains { !$0.visualExitDone && $0.controller?.window === window } }

    /// Also handles a rapid second F before WebKit finishes entering. An embedded
    /// player focused by Chromium cannot see its fullscreen parent document.
    func handleFullscreenFKey(in window: FullscreenWindow) -> Bool {
        guard shortcutEnabled, let s = sessions.values.first(where: { $0.window === window }) else { return false }
        if s.beganEnter {
            let responder = window.firstResponder as? NSView
            if s.webView is ChromiumWebView {
                guard let responder, ArdiaCore.pageViewStatics?.isPageView?(responder) == true,
                      ArdiaCore.pageViewStatics?.isEditingText?(responder) == false, !s.playsInCanvas else { return false }
            } else if responder?.isDescendant(of: s.webView) == true {
                // Where the page's own script has to decide: text being typed (WebKit has an input context
                // only then), and anything but a video, which may be a game that uses F itself.
                guard s.webView.inputContext == nil, !s.playsInCanvas, PageFullscreenStage.findMainVideo(in: s.webView) != nil else { return false }
            }
        }
        guard exit(in: window, waitForPage: true) else { return false }
        swallowsF = true
        return true
    }

    /// F left fullscreen without the page seeing it: neither may it see the key repeat or come up,
    /// or a site that acts on those goes straight back in.
    private var swallowsF = false

    func swallows(_ event: NSEvent) -> Bool {
        guard swallowsF, event.type == .keyDown || event.type == .keyUp, event.keyCode == 3 || event.charactersIgnoringModifiers?.lowercased() == "f"
        else { return false }
        if event.type == .keyDown, event.isARepeat { return true }
        swallowsF = false
        return event.type == .keyUp
    }

    /// Browser actions need their chrome and first responder synchronously.
    @discardableResult
    func exit(in window: NSWindow?, waitForPage: Bool = false) -> Bool {
        guard let window else { return false }
        if !waitForPage, let controller = (window.windowController as? BrowserWindowController) ?? nativeOwner(of: window) {
            cancelExitHandoffs(in: controller)
        }
        if let s = sessions.values.first(where: { $0.controller?.window === window || $0.window === window }) {
            s.wantsExit = true
            if let chromium = s.webView as? ChromiumWebView {
                // Chromium: the page leaves its fullscreen (the engine reports it, nothing is left to restore then).
                restoreChromium(chromium)
                chromium.page.exitFullscreen?()
                return true
            }
            if waitForPage {
                beginImmediateExitVisual(s)
                restoreIfUnanswered(s, after: 0.08)
            } else {
                restore(s.webView, allowExitStage: false)
                finishPending()
            }
            KiteRequestFullscreenExit(s.webView)
            return true
        }
        if let controller = (window.windowController as? BrowserWindowController) ?? nativeOwner(of: window),
           let page = controller.model.allTabs.compactMap(\.webView).first(where: isFullscreen) {
            KiteRequestFullscreenExit(page)
            return true
        }
        return false
    }

    func selectionChanged(in controller: BrowserWindowController) {
        cancelExitHandoffs(in: controller)
        guard let s = sessions.values.first(where: { $0.controller === controller }),
              controller.targetTab?.webView !== s.webView else { return }
        exit(in: controller.window)
    }

    func documentEnded(_ page: WKWebView) {
        cancelExitHandoff(for: page)
        restore(page, allowExitStage: false)
        if pending?.page === page { finishPending() }
        settling.removeObject(forKey: page)
    }

    func pageDidCommit(_ page: WKWebView) {
        PageFullscreenStage.prewarm(window: page.window)
        documentEnded(page)
        if shortcutSettingChanged { applySetting(page) }
    }

    /// Unobstructed portion of `rect` inside `screen`, excluding any camera housing or notch bar.
    static func safeRect(_ rect: CGRect, on screen: CGRect, safeAreaInsets: NSEdgeInsets) -> CGRect {
        let safe = CGRect(
            x: screen.minX + safeAreaInsets.left,
            y: screen.minY + safeAreaInsets.bottom,
            width: max(1, screen.width - safeAreaInsets.left - safeAreaInsets.right),
            height: max(1, screen.height - safeAreaInsets.top - safeAreaInsets.bottom)
        )
        let clipped = rect.intersection(safe)
        return clipped.isNull || clipped.width < 1 || clipped.height < 1 ? safe : clipped
    }

    /// A Space's presentation window stays strictly inside the unobstructed Space frame below
    /// any camera housing or notch bar (including when EdgeFullScreen is active). In windowed mode,
    /// the black window spans the full display while `contentFrame` keeps the page below the notch.
    static func presentationFrame(
        owner: CGRect,
        screen: CGRect,
        inFullscreenSpace: Bool,
        safeAreaInsets: NSEdgeInsets = NSEdgeInsets()
    ) -> CGRect {
        inFullscreenSpace ? safeRect(owner, on: screen, safeAreaInsets: safeAreaInsets) : screen
    }

    /// Viewport rect inside `FullscreenWindow` (window-local coordinates) guaranteed never to
    /// overlap a display notch or camera cutout.
    static func contentFrame(
        for windowFrame: CGRect,
        screen: CGRect,
        safeAreaInsets: NSEdgeInsets = NSEdgeInsets()
    ) -> CGRect {
        let safe = safeRect(windowFrame, on: screen, safeAreaInsets: safeAreaInsets)
        return CGRect(
            x: safe.minX - windowFrame.minX,
            y: safe.minY - windowFrame.minY,
            width: safe.width,
            height: safe.height
        )
    }

    private func canUseExitStage(for s: Session, in window: BrowserWindow) -> Bool {
        #if DEBUG
        if deferExitPaintForTesting { return false }
        #endif
        guard s.controller?.isClosing == false,
              s.inlineSnapshot != nil,
              s.parent.window === window,
              abs(s.parent.bounds.width - s.inlinePageSize.width) <= 1,
              abs(s.parent.bounds.height - s.inlinePageSize.height) <= 1 else { return false }
        let page = s.webView
        let stillOwnsPage = (s.parent as? WebContainerView).map { $0.pageView === page }
            ?? (s.parent as? SplitPane).map { $0.tab?.webView === page } ?? true
        return stillOwnsPage
    }

    private func discardPending(for session: Session) {
        guard pending?.session === session else { return }
        pending = nil
        NSAnimationContext.endGrouping()
    }

    /// On Esc (or rapid F during enter), immediately show the inline page + live
    /// video mirror in `BrowserWindow` at t = 0 ms while WebKit finishes the 2–4 ms
    /// `beganExit` handshake in the background.
    private func beginImmediateExitVisual(_ s: Session) {
        guard !s.visualExitDone, let window = s.controller?.browserWindow,
              canUseExitStage(for: s, in: window) else { return }
        discardPending(for: s)
        let page = s.webView
        let liveVideo = PageFullscreenStage.findMainVideo(in: page)
        let targetRect: CGRect = {
            guard let liveVideo, s.inlineVideoPicture.width >= 1, s.inlineVideoPicture.height >= 1 else {
                return s.inlineVideoPicture
            }
            return PageFullscreenStage.fit(liveVideo.aspect, in: s.inlineVideoPicture)
        }()
        let stage = PageFullscreenMirrorView(
            frame: s.pageFrame, entering: false, snapshot: s.inlineSnapshot,
            video: liveVideo, targetRect: targetRect, cornerRadius: s.inlineCornerRadius,
            savedPageSize: s.inlinePageSize, savedInlineRect: s.inlineVideoPicture,
            savedCornerRadius: s.inlineCornerRadius)
        stage.autoresizingMask = s.mask

        s.enterHandoff?.finish()
        s.enterHandoff = nil
        s.visualExitDone = true

        let sibling = s.nextSibling.flatMap { $0.superview === s.parent ? $0 : nil }
        let returnKeys = NSApp.keyWindow === s.window && (AppDelegate.isTestBackground || (NSApp.isActive && window.isOnActiveSpace))
        let hidden = AppDelegate.isBackground || AgentHeadless.isHiddenWindow(window)

        NSDisableScreenUpdates()
        s.parent.addSubview(stage, positioned: .below, relativeTo: sibling)
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        s.window.level = .normal
        s.window.alphaValue = 0
        s.window.ignoresMouseEvents = true
        if s.window.parent === window { window.removeChildWindow(s.window) }
        s.window.order(.below, relativeTo: window.windowNumber)
        if returnKeys && s.controller?.isClosing == false {
            if AppDelegate.isTestBackground { window.orderFront(nil) }
            else if !hidden { window.makeKeyAndOrderFront(nil) }
        }
        updatePresentation()
        (s.controller?.chrome as? PageInkHost)?.pageInk.follow()
        CATransaction.flush()
        NSEnableScreenUpdates()

        let handoff = StageHandoff(owner: self, page: page, stage: stage, entering: false, layoutArrived: false) { [weak self, weak s, weak page] in
            guard let self, let page else { return }
            self.exitHandoffs.removeValue(forKey: ObjectIdentifier(page))
            s?.preparePainting(false)
            self.settleVideoLayout(page)
        }
        exitHandoffs[ObjectIdentifier(page)] = handoff
        #if DEBUG
        didSwap?(page, false, 0)
        #endif
    }

    private func enter(_ page: WKWebView) {
        guard session(for: page) == nil, let window = page.window as? BrowserWindow,
              let controller = window.windowController as? BrowserWindowController,
              let content = window.contentView, let parent = page.superview,
              !controller.isClosing, page.isDescendant(of: content), !page.isHiddenOrHasHiddenAncestor else { return }
        if isPresenting(in: window) { exit(in: window) }

        // If reversing during an active exit stage, reuse its clean inline capture
        // instead of screenshotting the half-settled DOM behind it.
        var reusedSnapshot: CGImage?
        var reusedPageSize: CGSize = .zero
        var reusedInlineRect: CGRect = .zero
        var reusedCornerRadius: CGFloat = 0
        if let exiting = exitHandoffs.removeValue(forKey: ObjectIdentifier(page)) {
            reusedSnapshot = exiting.stage.savedSnapshot
            reusedPageSize = exiting.stage.savedPageSize
            reusedInlineRect = exiting.stage.savedInlineRect
            reusedCornerRadius = exiting.stage.savedCornerRadius
            exiting.finish()
        }

        let screen = window.screen ?? NSScreen.main
        let screenFrame = screen?.frame ?? window.frame
        let safeInsets = screen?.safeAreaInsets ?? NSEdgeInsets()
        let ownerFrame = window.edgeFullScreen?.covering == true
            ? (window.edgeFullScreen?.spaceFrame ?? window.frame) : window.frame
        var target = Self.presentationFrame(owner: ownerFrame, screen: screenFrame,
                                            inFullscreenSpace: window.inFullScreenSpace,
                                            safeAreaInsets: safeInsets)
        let contentRect = Self.contentFrame(for: target, screen: screenFrame, safeAreaInsets: safeInsets)
        let hidden = AppDelegate.isBackground || AgentHeadless.isHiddenWindow(window)
        if hidden { target.origin = AgentHeadless.offscreenOrigin }

        // During a rapid reversal of a pending (non-staged) exit, keep the
        // already-visible fullscreen surface and its current transaction.
        let returning = pending.flatMap { update in
            !update.entering && update.page === page && update.session.parent === parent ? update.session : nil
        }
        let s = returning ?? Session(controller, page, parent, frame: target)
        s.host.setContentRect(contentRect)
        s.wantsExit = false
        s.exiting = false
        s.beganEnter = false
        s.visualExitDone = false
        sessions[ObjectIdentifier(page)] = s
        #if DEBUG
        lastEnterTime = CACurrentMediaTime()
        frameWindowCreated?(page, s.window)
        #endif

        let liveVideo = PageFullscreenStage.findMainVideo(in: page)

        // FAST PATH: Live hosted video exists -> present centered fullscreen live
        // video IMMEDIATELY (frame 1, ~0 ms inside willEnter) before WebKit lays out!
        if returning == nil, let liveVideo {
            #if DEBUG
            let t0 = CACurrentMediaTime()
            #endif
            let fullVideoRect = PageFullscreenStage.fit(liveVideo.aspect, in: CGRect(origin: .zero, size: contentRect.size))
            let enterStage = PageFullscreenMirrorView(
                frame: contentRect, entering: true, snapshot: nil,
                video: liveVideo, targetRect: fullVideoRect, cornerRadius: 0)
            enterStage.autoresizingMask = []
            s.host.addSubview(enterStage)
            s.host.showHint(site: page.url?.host, in: contentRect)

            // Record video's inline screen rect so beganEnter can verify the same element went fullscreen.
            let inViewRect = page.isFlipped
                ? liveVideo.picture
                : CGRect(x: liveVideo.picture.minX, y: page.bounds.height - liveVideo.picture.maxY,
                         width: liveVideo.picture.width, height: liveVideo.picture.height)
            s.inlineVideoScreenRect = window.convertToScreen(page.convert(inViewRect, to: nil))

            // 1. Flush FullscreenWindow to screen FIRST (0 ms wait for snapshot or layout!).
            let receivesKeys = NSApp.isActive && window.isOnActiveSpace && NSApp.keyWindow === window
            let elevate = !hidden && receivesKeys && !window.inFullScreenSpace
            let menuAbove = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
            NSDisableScreenUpdates()
            if !hidden && window.edgeFullScreen?.covering == true && window.level != .normal {
                window.level = .normal
            }
            s.window.alphaValue = 1
            s.window.ignoresMouseEvents = false
            if hidden {
                s.window.order(.above, relativeTo: window.windowNumber)
            } else {
                if s.window.parent !== window { window.addChildWindow(s.window, ordered: .above) }
                if elevate { s.window.level = menuAbove }
                if receivesKeys { s.window.makeKeyAndOrderFront(nil) }
            }
            s.window.displayIfNeeded()
            CATransaction.flush()
            NSEnableScreenUpdates()
            #if DEBUG
            let tFlush = CACurrentMediaTime()
            #endif

            // 2. Capture BrowserWindow's undisturbed inline page AFTER fullscreen is already on screen!
            if let reusedSnapshot, reusedPageSize == page.bounds.size {
                s.inlineSnapshot = reusedSnapshot
                s.inlinePageSize = reusedPageSize
                s.inlineVideoPicture = reusedInlineRect
                s.inlineCornerRadius = reusedCornerRadius
            } else {
                s.inlineSnapshot = PageFullscreenStage.capturePage(page)
                s.inlinePageSize = page.bounds.size
                s.inlineVideoPicture = liveVideo.picture
                s.inlineCornerRadius = liveVideo.cornerRadius
            }
            #if DEBUG
            let tCap = CACurrentMediaTime()
            #endif

            // 3. Move WKWebView behind enterStage and resize it so WebKit lays out once.
            if s.automaticInsets != nil { page.setValue(false, forKey: "automaticallyAdjustsContentInsets") }
            if #available(macOS 26, *) { page.obscuredContentInsets = NSEdgeInsets() }
            s.preparePainting(true)
            move(page, into: s.host, below: enterStage)
            page.autoresizingMask = []
            page.frame = contentRect
            s.window.makeFirstResponder(page)
            updatePresentation()
            #if DEBUG
            let tMove = CACurrentMediaTime()
            if LaunchArguments.bool("KiteFullscreenTrace") {
                print(String(format: "ENTER_PROFILE flush=%.1fms cap=%.1fms move=%.1fms total=%.1fms",
                             (tFlush - t0) * 1000, (tCap - tFlush) * 1000, (tMove - tCap) * 1000, (tMove - t0) * 1000))
                fflush(stdout)
            }
            #endif

            s.enterHandoff = StageHandoff(owner: self, page: page, stage: enterStage, entering: true, layoutArrived: false) { [weak self, weak s, weak page] in
                guard let self, let s, let page else { return }
                s.enterHandoff = nil
                s.preparePainting(false)
                self.settleVideoLayout(page)
            }
            #if DEBUG
            didSwap?(page, true, 0)
            #endif
            return
        }

        // FALLBACK PATH (no CALayerHost — poster-only <video>, <canvas>, non-video, or pending-exit reversal):
        // Keep browser visible until WebKit paints the first destination frame, then swap atomically.
        if returning == nil {
            if let reusedSnapshot, reusedPageSize == page.bounds.size {
                s.inlineSnapshot = reusedSnapshot
                s.inlinePageSize = reusedPageSize
                s.inlineVideoPicture = reusedInlineRect
                s.inlineCornerRadius = reusedCornerRadius
            } else {
                s.inlineSnapshot = PageFullscreenStage.capturePage(page)
                s.inlinePageSize = page.bounds.size
            }
        }
        beginUpdate(s, entering: true) {
            if !hidden && window.edgeFullScreen?.covering == true && window.level != .normal {
                window.level = .normal
            }
            s.window.displayIfNeeded()
            // AppKit selects the first page input if it orders in a window
            // without a first responder. Set it before assigning window order.
            s.window.makeFirstResponder(page)
            s.window.alphaValue = 1
            s.window.ignoresMouseEvents = false
            if hidden { s.window.order(.above, relativeTo: window.windowNumber) }
            else {
                let receivesKeys = NSApp.isActive && window.isOnActiveSpace && NSApp.keyWindow === window
                let elevate = receivesKeys && !window.inFullScreenSpace
                if s.window.parent !== window { window.addChildWindow(s.window, ordered: .above) }
                if elevate { s.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1) }
                if receivesKeys { s.window.makeKeyAndOrderFront(nil) }
            }
            s.preparePainting(false)
            self.updatePresentation()
        }
        if s.automaticInsets != nil { page.setValue(false, forKey: "automaticallyAdjustsContentInsets") }
        if #available(macOS 26, *) { page.obscuredContentInsets = NSEdgeInsets() }
        s.preparePainting(true)
        move(page, into: s.host)
        page.autoresizingMask = []
        page.frame = contentRect
        s.window.makeFirstResponder(page)
        // WebKit requires an ordered window to paint. Stage it transparent and
        // below the browser until its content process has drawn the new layout.
        if !s.window.isVisible { s.window.order(.below, relativeTo: window.windowNumber) }
        if returning == nil { s.host.showHint(site: page.url?.host, in: contentRect) }
    }

    private func restore(_ page: WKWebView, allowExitStage: Bool = true) {
        if let chromium = page as? ChromiumWebView { restoreChromium(chromium); return }
        guard let s = sessions.removeValue(forKey: ObjectIdentifier(page)),
              let window = s.controller?.browserWindow else { return }
        s.enterHandoff?.finish()
        s.enterHandoff = nil

        // If beginImmediateExitVisual (Esc) already switched windows and installed
        // the exit stage, simply reparent WKWebView behind it and close the old window.
        if s.visualExitDone {
            discardPending(for: s)
            let handoff = exitHandoffs[ObjectIdentifier(page)]
            if !allowExitStage {
                cancelExitHandoff(for: page)
            }
            s.preparePainting(true)
            if page.superview === s.host {
                let stillOwnsPage = (s.parent as? WebContainerView).map { $0.pageView === page }
                    ?? (s.parent as? SplitPane).map { $0.tab?.webView === page } ?? true
                if s.parent.window === window && stillOwnsPage {
                    let belowView: NSView? = (allowExitStage && handoff?.stage.superview === s.parent)
                        ? handoff?.stage
                        : s.nextSibling.flatMap { $0.superview === s.parent ? $0 : nil }
                    move(page, into: s.parent, below: belowView)
                    page.frame = s.pageFrame
                    page.autoresizingMask = s.mask
                    s.parent.needsLayout = true
                    s.parent.layoutSubtreeIfNeeded()
                    window.makeFirstResponder(page)
                } else {
                    page.removeFromSuperview()
                }
            }
            if #available(macOS 26, *) { page.obscuredContentInsets = s.insets }
            if let automatic = s.automaticInsets { page.setValue(automatic, forKey: "automaticallyAdjustsContentInsets") }
            s.window.orderOut(nil)
            s.window.close()
            if allowExitStage, let handoff {
                handoff.layoutArrived = true
                handoff.checkReady()
            } else {
                s.preparePainting(false)
            }
            return
        }

        // FAST PATH EXIT: inline snapshot matches current browser viewport -> show
        // inline page + live video mirror IMMEDIATELY (0 ms wait for site JS exit layout!).
        if allowExitStage && canUseExitStage(for: s, in: window) {
            let liveVideo = PageFullscreenStage.findMainVideo(in: page)
            let targetRect: CGRect = {
                guard let liveVideo, s.inlineVideoPicture.width >= 1, s.inlineVideoPicture.height >= 1 else {
                    return s.inlineVideoPicture
                }
                return PageFullscreenStage.fit(liveVideo.aspect, in: s.inlineVideoPicture)
            }()
            let exitStage = PageFullscreenMirrorView(
                frame: s.pageFrame, entering: false, snapshot: s.inlineSnapshot,
                video: liveVideo, targetRect: targetRect, cornerRadius: s.inlineCornerRadius,
                savedPageSize: s.inlinePageSize, savedInlineRect: s.inlineVideoPicture,
                savedCornerRadius: s.inlineCornerRadius)
            exitStage.autoresizingMask = s.mask

            let sibling = s.nextSibling.flatMap { $0.superview === s.parent ? $0 : nil }
            let returnKeys = NSApp.keyWindow === s.window && (AppDelegate.isTestBackground || (NSApp.isActive && window.isOnActiveSpace))

            s.preparePainting(true)
            NSDisableScreenUpdates()
            s.parent.addSubview(exitStage, positioned: .below, relativeTo: sibling)
            if page.superview === s.host {
                move(page, into: s.parent, below: exitStage)
                page.frame = s.pageFrame
                page.autoresizingMask = s.mask
                s.parent.needsLayout = true
                s.parent.layoutSubtreeIfNeeded()
            }
            if #available(macOS 26, *) { page.obscuredContentInsets = s.insets }
            if let automatic = s.automaticInsets { page.setValue(automatic, forKey: "automaticallyAdjustsContentInsets") }
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if page.window === window { window.makeFirstResponder(page) }
            s.window.level = .normal
            if s.window.parent === window { window.removeChildWindow(s.window) }
            s.window.orderOut(nil)
            if returnKeys && s.controller?.isClosing == false {
                if AppDelegate.isTestBackground { window.orderFront(nil) }
                else if !AppDelegate.isBackground { window.makeKeyAndOrderFront(nil) }
            }
            updatePresentation()
            (s.controller?.chrome as? PageInkHost)?.pageInk.follow()
            s.window.close()
            CATransaction.flush()
            NSEnableScreenUpdates()

            let handoff = StageHandoff(owner: self, page: page, stage: exitStage, entering: false, layoutArrived: true) { [weak self, weak s, weak page] in
                guard let self, let page else { return }
                self.exitHandoffs.removeValue(forKey: ObjectIdentifier(page))
                s?.preparePainting(false)
                self.settleVideoLayout(page)
            }
            exitHandoffs[ObjectIdentifier(page)] = handoff
            #if DEBUG
            didSwap?(page, false, 0)
            #endif
            return
        }

        // FALLBACK PATH (window resized while fullscreen, tab switch, close, or test defer):
        beginUpdate(s, entering: false) {
            let returnKeys = NSApp.keyWindow === s.window && (AppDelegate.isTestBackground || (NSApp.isActive && window.isOnActiveSpace))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if page.window === window { window.makeFirstResponder(page) }
            s.window.level = .normal
            if s.window.parent === window { window.removeChildWindow(s.window) }
            s.window.orderOut(nil)
            if returnKeys && s.controller?.isClosing == false {
                if AppDelegate.isTestBackground { window.orderFront(nil) }
                else if !AppDelegate.isBackground { window.makeKeyAndOrderFront(nil) }
            }
            s.preparePainting(false)
            self.updatePresentation()
            (s.controller?.chrome as? PageInkHost)?.pageInk.follow()
            s.window.close()
        }
        s.preparePainting(true)
        if page.superview === s.host {
            let stillOwnsPage = (s.parent as? WebContainerView).map { $0.pageView === page }
                ?? (s.parent as? SplitPane).map { $0.tab?.webView === page } ?? true
            if s.parent.window === window && stillOwnsPage {
                let sibling = s.nextSibling.flatMap { $0.superview === s.parent ? $0 : nil }
                move(page, into: s.parent, below: sibling)
                page.frame = s.pageFrame
                page.autoresizingMask = s.mask
                s.parent.needsLayout = true
                s.parent.layoutSubtreeIfNeeded()
                window.makeFirstResponder(page)
            } else {
                page.removeFromSuperview()
            }
        }
        if #available(macOS 26, *) { page.obscuredContentInsets = s.insets }
        if let automatic = s.automaticInsets { page.setValue(automatic, forKey: "automaticallyAdjustsContentInsets") }
    }

    // MARK: Chromium tabs

    /// A Chromium page entered or left element fullscreen (`window:tab:didChangeFullscreen:`, after the engine granted
    /// the page's request): the page alone fills the screen in Kite's fullscreen window, as a WebKit page does, and
    /// goes back where it was when it leaves. The Kite window itself never goes full screen for it.
    func chromiumFullscreenChanged(_ page: ChromiumWebView, entering: Bool) {
        if entering { enterChromium(page) } else { restoreChromium(page) }
    }

    private func enterChromium(_ page: ChromiumWebView) {
        guard session(for: page) == nil else { return }
        guard let window = page.window as? BrowserWindow,
              let controller = window.windowController as? BrowserWindowController,
              let content = window.contentView, let parent = page.superview,
              !controller.isClosing, page.isDescendant(of: content), !page.isHiddenOrHasHiddenAncestor else {
            // Not shown in a browser window (a background tab, a preload): the page may not keep fullscreen.
            page.page.exitFullscreen?()
            return
        }
        if isPresenting(in: window) { exit(in: window) }
        let screen = window.screen ?? NSScreen.main
        let screenFrame = screen?.frame ?? window.frame
        let safeInsets = screen?.safeAreaInsets ?? NSEdgeInsets()
        let ownerFrame = window.edgeFullScreen?.covering == true
            ? (window.edgeFullScreen?.spaceFrame ?? window.frame) : window.frame
        var target = Self.presentationFrame(owner: ownerFrame, screen: screenFrame,
                                            inFullscreenSpace: window.inFullScreenSpace, safeAreaInsets: safeInsets)
        let contentRect = Self.contentFrame(for: target, screen: screenFrame, safeAreaInsets: safeInsets)
        let hidden = AppDelegate.isBackground || AgentHeadless.isHiddenWindow(window)
        if hidden { target.origin = AgentHeadless.offscreenOrigin }
        let s = Session(controller, page, parent, frame: target)
        s.host.setContentRect(contentRect)
        s.beganEnter = true
        sessions[ObjectIdentifier(page)] = s

        NSDisableScreenUpdates()
        if !hidden && window.edgeFullScreen?.covering == true && window.level != .normal { window.level = .normal }
        move(page, into: s.host)
        page.autoresizingMask = []
        page.frame = contentRect
        s.window.alphaValue = 1
        s.window.ignoresMouseEvents = false
        if hidden {
            s.window.order(.above, relativeTo: window.windowNumber)
        } else {
            let receivesKeys = NSApp.isActive && window.isOnActiveSpace && NSApp.keyWindow === window
            if s.window.parent !== window { window.addChildWindow(s.window, ordered: .above) }
            if receivesKeys && !window.inFullScreenSpace {
                s.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
            }
            if receivesKeys { s.window.makeKeyAndOrderFront(nil) }
        }
        s.window.makeFirstResponder(page)
        s.window.displayIfNeeded()
        updatePresentation()
        CATransaction.flush()
        NSEnableScreenUpdates()
        s.host.showHint(site: page.url?.host, in: contentRect)
        page.activateInEngine()
        KeyboardFocus.repairSoon("page full screen")
    }

    private func restoreChromium(_ page: ChromiumWebView) {
        guard let s = sessions.removeValue(forKey: ObjectIdentifier(page)) else { return }
        guard let window = s.controller?.browserWindow else {
            s.window.orderOut(nil)
            s.window.close()
            return
        }
        let returnKeys = NSApp.keyWindow === s.window && (AppDelegate.isTestBackground || (NSApp.isActive && window.isOnActiveSpace))
        NSDisableScreenUpdates()
        if page.superview === s.host {
            let stillOwnsPage = (s.parent as? WebContainerView).map { $0.pageView === page }
                ?? (s.parent as? SplitPane).map { $0.tab?.webView === page } ?? true
            if s.parent.window === window && stillOwnsPage {
                let sibling = s.nextSibling.flatMap { $0.superview === s.parent ? $0 : nil }
                move(page, into: s.parent, below: sibling)
                page.frame = s.pageFrame
                page.autoresizingMask = s.mask
                s.parent.needsLayout = true
                s.parent.layoutSubtreeIfNeeded()
            } else {
                page.removeFromSuperview()
            }
        }
        s.window.level = .normal
        if s.window.parent === window { window.removeChildWindow(s.window) }
        s.window.orderOut(nil)
        if page.window === window { window.makeFirstResponder(page) }
        if returnKeys && s.controller?.isClosing == false {
            if AppDelegate.isTestBackground { window.orderFront(nil) }
            else if !AppDelegate.isBackground { window.makeKeyAndOrderFront(nil) }
        }
        updatePresentation()
        (s.controller?.chrome as? PageInkHost)?.pageInk.follow()
        s.window.close()
        CATransaction.flush()
        NSEnableScreenUpdates()
    }

    /// True while a non-Space fullscreen video window is active and owns the display.
    var hidesSystemChrome: Bool {
        guard !AppDelegate.isBackground, NSApp.isActive else { return false }
        return sessions.values.contains {
            !$0.visualExitDone && $0.window === NSApp.keyWindow && $0.controller?.window?.inFullScreenSpace == false
        }
    }

    private func updatePresentation() {
        guard !AppDelegate.isBackground else { return }
        let activeSession = NSApp.isActive ? sessions.values.first {
            !$0.visualExitDone && $0.window === NSApp.keyWindow && $0.controller?.window?.inFullScreenSpace == false
        } : nil
        let menuAbove = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        for s in sessions.values {
            let covers = s === activeSession
            if covers {
                ScreenshotThumbnail.shared.follow(s.window) { [weak self] in self?.updatePresentation() }
            } else {
                ScreenshotThumbnail.shared.unfollow(s.window)
            }
            let desired: NSWindow.Level = covers && !ScreenshotThumbnail.shared.isShowing(over: s.window) ? menuAbove : .normal
            if s.window.level != desired { s.window.level = desired }
        }
        EdgeFullScreen.syncPresentation()
    }

    // The F shortcut is the only fullscreen script. A page's own shortcut gets
    // first use of the activation. WebKit consumes it when the site requests
    // fullscreen; an unhandled key can use it once from the isolated world.
    var shortcutEnabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: Self.fKeyDefault) == nil || defaults.bool(forKey: Self.fKeyDefault)
    }
    private var lastSetting: Bool?
    private var shortcutSettingChanged = false

    private static func makeShortcut(enabled: Bool) -> WKUserScript {
        WKUserScript(source: "window.__kiteVideoFEnabled = \(enabled);\n" + shortcut,
                     injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
    private static let shortcutOn = makeShortcut(enabled: true)
    private static let shortcutOff = makeShortcut(enabled: false)
    // Keep Chromium's content script stable. Reloading its extension disconnects
    // the listeners in every open document. Changes go to the frames in place.
    private static let chromiumShortcut = shared.shortcutEnabled ? shortcutOn : shortcutOff

    func install(on controller: WKUserContentController) {
        let on = shortcutEnabled
        if lastSetting == nil { lastSetting = on }
        KiteInstallFullscreenVideoStyle(controller)
        controller.add(self, contentWorld: Self.world, name: "kiteFullscreenPaint")
        controller.addUserScript(ChromiumScripts.building ? Self.chromiumShortcut : on ? Self.shortcutOn : Self.shortcutOff)
    }

    private func updateShortcutSetting() {
        guard lastSetting != shortcutEnabled else { return }
        lastSetting = shortcutEnabled
        shortcutSettingChanged = true
        let windows = (NSApp.delegate as? AppDelegate)?.windows ?? []
        for page in windows.flatMap({ $0.model.allTabs.compactMap(\.webView) }) { applySetting(page) }
    }

    private func applySetting(_ page: WKWebView) {
        guard !page.isChromium else { return }   // ChromiumWebView.refreshFrameSettings updates all frames
        page.evaluateJavaScript("window.__kiteVideoFEnabled = \(shortcutEnabled)", in: nil, in: Self.world)
    }

    private static let shortcut = """
    if (window === top) {
        const rect = v => {
            const r = v.getBoundingClientRect();
            return [r.x, r.y, r.width, r.height];
        };
        const close = (a,b) => a && b && a.every((n,i) => Math.abs(n-b[i]) <= 1);
        const fillsViewport = r => {
            if (!r || r[2] < 1 || r[3] < 1) return false;
            const cx = Math.abs(r[0] + r[2] / 2 - innerWidth / 2) <= 2;
            const cy = Math.abs(r[1] + r[3] / 2 - innerHeight / 2) <= 2;
            const fit = (Math.abs(r[2] - innerWidth) <= 2 && r[3] <= innerHeight + 2) ||
                        (Math.abs(r[3] - innerHeight) <= 2 && r[2] <= innerWidth + 2);
            return cx && cy && fit;
        };
        let inline, generation = 0;
        function largest(root) {
            if (root.localName === 'video') return root;
            let best, area = 0;
            for (const v of root.querySelectorAll('video')) {
                const r = v.getBoundingClientRect(), size = r.width*r.height;
                if (size > area) { best = v; area = size; }
            }
            return best;
        }
        // Capture the original geometry before the site's own input handler.
        // On exit a player may spend several frames at an intermediate width.
        function remember(v) {
            inline = v ? { v, rect: rect(v), width: innerWidth, height: innerHeight } : null;
        }
        addEventListener('keydown', e => {
            if (e.isTrusted && !e.repeat && !document.fullscreenElement && e.key.toLowerCase() === 'f') remember(largest(document));
        }, true);
        addEventListener('pointerdown', e => {
            if (!e.isTrusted || document.fullscreenElement) return;
            let v;
            const path = e.composedPath();
            // No video in the document and no component around the click: don't search each ancestor for one.
            // (Here `e.target` is the component itself, also for a click on a video inside it.)
            if (!document.getElementsByTagName('video').length && !path.some(n => n.nodeType === 11)) { inline = null; return; }
            for (const n of path) {
                if (n === document.body || !n.querySelector) break;
                v = n.localName === 'video' ? n : n.querySelector('video');
                if (v) break;
            }
            remember(v);
        }, true);
        document.addEventListener('fullscreenchange', e => {
            if (!e.isTrusted) return;
            const element = document.fullscreenElement, entering = !!element, id = ++generation;
            const video = entering ? largest(element) : inline?.v?.isConnected ? inline.v : largest(document);
            const start = performance.now();
            let previous;
            const painted = () => {
                if (id !== generation || entering !== !!document.fullscreenElement) return;
                if (video?.isConnected) {
                    const current = rect(video);
                    const sameViewport = !entering && inline?.v === video &&
                        Math.abs(inline.width-innerWidth) <= 1 && Math.abs(inline.height-innerHeight) <= 1;
                    // Fast path: already at exact destination on the very first frame.
                    const immediateMatch = entering ? fillsViewport(current) : (sameViewport && close(current, inline.rect));
                    if (!immediateMatch) {
                        const atTarget = !sameViewport || close(current, inline.rect) || performance.now()-start > 350;
                        const stable = close(current, previous);
                        previous = current;
                        if ((!stable || !atTarget) && performance.now()-start < 950) {
                            requestAnimationFrame(painted); return;
                        }
                    }
                }
                webkit.messageHandlers.kiteFullscreenPaint.postMessage(entering);
            };
            requestAnimationFrame(painted);
        }, true);
    }
    const parentOf = el => el.parentElement || el.getRootNode()?.host;
    const rectOf = el => el.getBoundingClientRect();
    const centered = (r, q, tol = 4) =>
        Math.abs(r.x + r.width / 2 - q.x - q.width / 2) <= tol &&
        Math.abs(r.y + r.height / 2 - q.y - q.height / 2) <= tol &&
        (Math.abs(r.width - q.width) <= tol + 2 || Math.abs(r.height - q.height) <= tol + 2) &&
        r.width <= q.width + tol + 2 && r.height <= q.height + tol + 2;
    const customControls = 'button,[role=button],[role=slider],input[type=range]';
    function playerOf(video) {
        const r = rectOf(video);
        const isCustom = !video.controls;
        let box = video, controlsBox = null, controlsCount = 0, boxFillsViewport = false;
        for (let n = parentOf(video); n && n !== document.body && n !== document.documentElement; n = parentOf(n)) {
            const q = rectOf(n);
            const viewport = Math.abs(q.x) <= 2 && Math.abs(q.y) <= 2 &&
                Math.abs(q.width - innerWidth) <= 2 && Math.abs(q.height - innerHeight) <= 2;
            // Skip collapsed/positioning wrappers (e.g. height:0 or display:contents
            // around an absolute-positioned <video>, as in YouTube's .html5-video-container)
            // so we still find the enclosing player container with its custom controls.
            if (q.width < 1 || q.height < 1) continue;
            const covers = q.left <= r.left + 4 && q.right >= r.right - 4 &&
                           q.top <= r.top + 4 && q.bottom >= r.bottom - 4;
            if (!covers) {
                if (q.width > r.width * 2.5 || q.height > r.height * 2.5) break;
                continue;
            }
            const same = Math.abs(q.width - r.width) <= 4 && q.height >= r.height - 4 && q.height <= r.height * 1.25 + 4;
            // Letterboxed/pillarboxed or docked-bar player container around the video
            // (e.g. 21:9 movie in a 16:9 player, or video above a custom control bar).
            const letterboxed =
                (Math.abs(q.width - r.width) <= 8 && q.height <= r.height * 2.2) ||
                (Math.abs(q.height - r.height) <= 8 && q.width <= r.width * 2.2);
            if (!same && !letterboxed && !(viewport && centered(r, q, 8))) break;
            box = n;
            if (viewport) boxFillsViewport = true;
            if (isCustom) {
                const count = n.querySelectorAll(customControls).length;
                if (count > controlsCount) {
                    controlsCount = count;
                    controlsBox = n;
                }
            }
        }
        // Custom web players (!video.controls with their own UI) often size <video>
        // via JS on resize/fullscreenchange rather than pure CSS percentages. Never
        // fall back to raw <video> here: that hides the site's controls and forces
        // WebKit's built-in media controls HUD.
        if (controlsBox) return controlsBox;
        if (box === video) return video;
        // Test the player's responsive layout synchronously. Keep captions and
        // controls together when its video will follow the enlarged player.
        const original = box.getAttribute('style');
        try {
            box.style.setProperty('width', innerWidth + 'px', 'important');
            box.style.setProperty('height', innerHeight + 'px', 'important');
            if (centered(rectOf(video), rectOf(box))) return box;
        } finally {
            if (original === null) box.removeAttribute('style');
            else box.setAttribute('style', original);
        }
        // Custom players whose React/JS controls auto-unmount when the mouse is idle
        // still wrap the video in a viewport-filling player shell with sibling overlays.
        if (isCustom && (boxFillsViewport || box.childElementCount > 1)) return box;
        return video;
    }
    let swallowUp = false, queuedKey = null, pendingFallback = null, fallbackSeq = 0, requesting = null;
    // A game or a drawing board: a canvas over most of the screen and no video. F is its own key there.
    const videoIn = root => {
        if (root.localName === 'video') return true;
        for (const v of root.querySelectorAll('video')) { const r = rectOf(v); if (r.width * r.height >= 400) return true; }
        for (const el of [root, ...root.querySelectorAll('*')]) if (el.shadowRoot && videoIn(el.shadowRoot)) return true;
        return false;
    };
    const playsInCanvas = fs => {
        const canvases = fs.localName === 'canvas' ? [fs] : [...fs.querySelectorAll('canvas')];
        return canvases.some(c => { const r = rectOf(c); return r.width * r.height > innerWidth * innerHeight / 2; }) && !videoIn(fs);
    };
    document.addEventListener('fullscreenchange', () => {
        pendingFallback = null;
        const fs = document.fullscreenElement;
        // (A frame tells about itself, once Kite has its window up.)
        if (fs && !/^(video|iframe)$/.test(fs.localName)) setTimeout(() => {
            if (document.fullscreenElement === fs) webkit.messageHandlers.kiteFullscreenPaint.postMessage({ canvas: playsInCanvas(fs) });
        }, 150);
    }, true);
    window.__kiteClearFallbackF = token => {
        if (pendingFallback?.token === token) pendingFallback = null;
    };
    window.__kiteRunFallbackF = token => {
        const entry = pendingFallback;
        if (!entry || entry.token !== token) return;
        pendingFallback = null;
        if (entry.key.defaultPrevented || !navigator.userActivation.isActive || document.fullscreenElement) return;
        let best, score = 0;
        const scanVideos = root => {
            for (const v of root.querySelectorAll('video')) {
                const r = v.getBoundingClientRect();
                const area = Math.max(0, Math.min(innerWidth, r.right) - Math.max(0, r.left)) *
                             Math.max(0, Math.min(innerHeight, r.bottom) - Math.max(0, r.top));
                if (area < 400) continue;
                const rank = area + (!v.paused && !v.ended ? 1e9 : 0);
                if (rank > score) { best = v; score = rank; }
            }
        };
        const walkShadows = root => {
            for (const el of root.querySelectorAll('*')) {
                if (el.shadowRoot) { scanVideos(el.shadowRoot); walkShadows(el.shadowRoot); }
            }
        };
        scanVideos(document);
        // Only scan shadow DOMs when no playing or primary-sized video exists in light DOM.
        if (!best || score < 40000) walkShadows(document);
        if (best) {
            swallowUp = true;
            const attempt = requesting = { reverse: false };
            playerOf(best).requestFullscreen().then(() => {
                if (attempt.reverse && document.fullscreenElement) return document.exitFullscreen();
            }).catch(() => {}).finally(() => { if (requesting === attempt) requesting = null; });
            return;
        }
        // An unfocused embedded player receives no keydown. Fullscreen its
        // iframe and focus it so the next Space reaches the player.
        let frame, largest = 0;
        for (const f of document.querySelectorAll('iframe[allowfullscreen],iframe[allow]')) {
            const directive = f.allow.split(';').map(s => s.trim()).find(s => /^fullscreen(\\s|$)/i.test(s));
            if (directive?.includes("'none'") || (!f.allowFullscreen && !directive)) continue;
            const r = f.getBoundingClientRect();
            const area = Math.max(0, Math.min(innerWidth, r.right) - Math.max(0, r.left)) *
                         Math.max(0, Math.min(innerHeight, r.bottom) - Math.max(0, r.top));
            if (area > largest && area >= 400) { largest = area; frame = f; }
        }
        if (frame) { frame.requestFullscreen().then(() => frame.focus()).catch(() => {}); }
    };
    // Text being typed. In fullscreen only what is on the screen counts: a reply box under the video keeps
    // the focus when a click on the site's button brought the video up.
    function typesIn(e) {
        const path = e.composedPath(), t = path[0], fs = document.fullscreenElement;
        if (fs && !path.includes(fs) && !fs.contains(t)) return false;
        return !!(t?.isContentEditable || t?.closest?.('textarea,select,[role=textbox],[role=combobox],[role=searchbox]')
            || (t?.localName === 'input' && !/^(button|checkbox|radio|range|submit|reset|color|file|image)$/.test(t.type)));
    }
    addEventListener('keyup', e => {
        if (swallowUp && e.isTrusted && e.key.toLowerCase() === 'f') {
            swallowUp = false; e.preventDefault(); e.stopImmediatePropagation();
        }
    }, true);
    addEventListener('keydown', e => {
        if (!e.repeat) swallowUp = false;
        else if (e.isTrusted && e.key.toLowerCase() === 'f' && (swallowUp ||
                 (window.__kiteVideoFEnabled && document.fullscreenElement && !typesIn(e) && !playsInCanvas(document.fullscreenElement)))) {
            // Held down: once in or out is enough.
            e.preventDefault(); e.stopImmediatePropagation(); return;
        }
        if (!window.__kiteVideoFEnabled || !e.isTrusted || e.repeat || e.isComposing ||
            e.key.toLowerCase() !== 'f' || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
        if (typesIn(e)) return;
        const fs = document.fullscreenElement;
        if (fs) {
            if (playsInCanvas(fs)) return;
            swallowUp = true;
            e.preventDefault();
            e.stopImmediatePropagation();
            webkit.messageHandlers.kiteFullscreenPaint.postMessage('exit');
            document.exitFullscreen().catch(() => {});
            return;
        }
        if (requesting) {
            requesting.reverse = !requesting.reverse;
            swallowUp = true; e.preventDefault(); e.stopImmediatePropagation();
            return;
        }
        if (queuedKey && !queuedKey.defaultPrevented) {
            queuedKey = null;
            swallowUp = true; e.preventDefault(); e.stopImmediatePropagation();
            return;
        }
        if (pendingFallback && !pendingFallback.key.defaultPrevented && performance.now() - pendingFallback.at < 300) {
            pendingFallback = null;
            swallowUp = true; e.preventDefault(); e.stopImmediatePropagation();
            return;
        }
        pendingFallback = null;
        queuedKey = e;
        // Brief 12 ms yield (not rAF, so occluded/offscreen transitions never stall)
        // gives WebKit's FullscreenManager time to deliver willEnter if the site called
        // requestFullscreen() without e.preventDefault(), then confirms with Swift.
        setTimeout(() => {
            if (queuedKey !== e) return;
            queuedKey = null;
            if (!window.__kiteVideoFEnabled || e.defaultPrevented || !navigator.userActivation.isActive || document.fullscreenElement) return;
            const token = ++fallbackSeq;
            pendingFallback = { token, key: e, at: performance.now() };
            // Chromium consumes the activation on request. The site has had its turn,
            // so no round trip through the background extension is needed.
            if (window.webkit?.__kite) { window.__kiteRunFallbackF(token); return; }
            webkit.messageHandlers.kiteFullscreenPaint.postMessage({ fallback: token });
        }, 12);
    }, true);
    """
}

/// A fixed-size presentation surface on the browser's display and Space.
final class FullscreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    weak var owner: BrowserWindowController? { didSet { nextResponder = owner } }
    override var canBecomeKey: Bool {
        guard alphaValue > 0, !ignoresMouseEvents, let owner else { return false }
        return !AgentHeadless.isHiddenWindow(owner.window)
    }
    override var canBecomeMain: Bool { canBecomeKey }
    override var keyViewSelectionDirection: NSWindow.SelectionDirection { KeyboardFocus.selectionDirection(super.keyViewSelectionDirection) }
    override func toggleFullScreen(_ sender: Any?) { PageFullscreen.shared.exit(in: self, waitForPage: true) }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, PageFullscreen.shared.exit(in: self, waitForPage: true) { return }
        if event.type == .keyDown, !event.isARepeat,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           event.charactersIgnoringModifiers?.lowercased() == "f",
           PageFullscreen.shared.handleFullscreenFKey(in: self) { return }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if owner?.handleSharedKeyEquivalent(event) == true || owner?.performReservedKeyEquivalent(event) == true { return true }
        return super.performKeyEquivalent(with: event) || owner?.performRewrittenKeyEquivalent(event) == true
    }
}

/// Only this view and the player fill the window. The page viewport stays inside
/// `contentRect` so a display notch or camera bar never clips titles or controls.
final class FullscreenOverlay: NSView {
    private(set) var contentRect: NSRect = .zero

    func setContentRect(_ rect: NSRect) {
        contentRect = rect
    }

    func showHint(site: String?, in contentRect: NSRect) {
        let label = NSTextField(labelWithString: (site ?? "This page") + " is now full screen  ·  Press Esc to exit")
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .white
        let size = label.fittingSize
        let pill = NSView(frame: NSRect(x: contentRect.minX + (contentRect.width - size.width - 32) / 2,
                                        y: contentRect.maxY - size.height - 44,
                                        width: size.width + 32, height: size.height + 16))
        pill.wantsLayer = true
        pill.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.9).cgColor
        pill.layer?.cornerRadius = 9
        pill.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
        label.frame = NSRect(origin: NSPoint(x: 16, y: 8), size: size)
        pill.addSubview(label)
        addSubview(pill)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak pill] in pill?.removeFromSuperview() }
    }
}
