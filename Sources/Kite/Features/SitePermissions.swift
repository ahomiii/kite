import AppKit
import WebKit

/// Per-site decisions for camera, microphone, location and what Chromium pages
/// can also ask for (Engine/ChromiumPermissions), with Brave's permission prompt ("<site> wants to … Allow while visiting the site /
/// Allow this time / Never allow"). Stored per profile in SitePermissions.plist,
/// loaded on the first request; listed in kite://settings ▸ Site settings.
@MainActor
final class SitePermissions {
    static let shared = SitePermissions()

    /// The first three exist in both engines; pages in WebKit tabs can't ask for the others.
    enum Kind: String, CaseIterable, Codable {
        case camera, microphone, location
        case notifications, clipboard, automaticDownloads, midi, cameraPanTiltZoom, localFonts, idleDetection
        case storageAccess, windowManagement, fileSystem, keyboardLock, pointerLock, sensors
        /// Something Chromium asks for that Kite has no name for: asked each time, never remembered.
        case other

        static let everywhere: [Kind] = [.camera, .microphone, .location]

        /// In Settings' list.
        var title: String {
            switch self {
            case .camera: "Camera"
            case .microphone: "Microphone"
            case .location: "Location"
            case .notifications: "Notifications"
            case .clipboard: "Clipboard"
            case .automaticDownloads: "Multiple downloads"
            case .midi: "MIDI devices"
            case .cameraPanTiltZoom: "Camera movement"
            case .localFonts: "Fonts on this Mac"
            case .idleDetection: "When you’re away"
            case .storageAccess: "Cookies on other sites"
            case .windowManagement: "Windows on all displays"
            case .fileSystem: "Editing files"
            case .keyboardLock: "Keyboard shortcuts"
            case .pointerLock: "Pointer lock"
            case .sensors: "Motion sensors"
            case .other: "Other"
            }
        }
        var prompt: String {
            switch self {
            case .camera: "Use your camera"
            case .microphone: "Use your microphone"
            case .location: "Know your location"
            case .notifications: "Show notifications"
            case .clipboard: "See what you copied"
            case .automaticDownloads: "Download multiple files"
            case .midi: "Use your MIDI devices"
            case .cameraPanTiltZoom: "Move and zoom your camera"
            case .localFonts: "See the fonts on this Mac"
            case .idleDetection: "Know when you’re away"
            case .storageAccess: "Use its cookies on this site"
            case .windowManagement: "Place windows on your displays"
            case .fileSystem: "Edit files you choose"
            case .keyboardLock: "Use every keyboard shortcut"
            case .pointerLock: "Hide and hold your pointer"
            case .sensors: "Use motion sensors"
            case .other: "Use an extra feature of this Mac"
            }
        }
        var symbol: String {
            switch self {
            case .camera, .cameraPanTiltZoom: "video"
            case .microphone: "mic"
            case .location: "location"
            case .notifications: "bell"
            case .clipboard: "doc.on.clipboard"
            case .automaticDownloads: "arrow.down.circle"
            case .midi: "pianokeys"
            case .localFonts: "textformat"
            case .idleDetection: "moon"
            case .storageAccess: "externaldrive"
            case .windowManagement: "macwindow.on.rectangle"
            case .fileSystem: "doc"
            case .keyboardLock: "keyboard"
            case .pointerLock: "cursorarrow"
            case .sensors: "gyroscope"
            case .other: "questionmark.circle"
            }
        }

        /// The engine's name in `ac_site_settings_*`.
        var engineSetting: String? { self == .other ? nil : rawValue }

        /// A name of the engine's permission request.
        init(engineRequest name: String) {
            self = name == "multipleDownloads" ? .automaticDownloads : Kind(rawValue: name) ?? .other
        }
    }

    enum Decision: String, Codable { case allow, block }

    /// origin ("https://host[:port]") → kind → decision
    private(set) var decisions: [String: [String: Decision]]
    private static var fileURL: URL { AppPaths.support.appendingPathComponent("SitePermissions.plist") }
    private let saveQueue = DispatchQueue(label: "kite.site-permissions", qos: .utility)

    #if DEBUG
    /// Self-tests: a second store reading the same file, as the next launch would.
    static func reloadedForTesting() -> SitePermissions { SitePermissions() }
    func flushForTesting() { saveQueue.sync {} }
    #endif

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let stored = try? PropertyListDecoder().decode([String: [String: Decision]].self, from: data) {
            decisions = stored
        } else {
            // A damaged file is moved aside, as BookmarkStore does: the next save would replace it.
            AppPaths.setAsideUnreadable(Self.fileURL)
            decisions = [:]
        }
    }

    static func key(_ origin: WKSecurityOrigin) -> String {
        let defaultPort = (origin.protocol == "https" && origin.port == 443) || (origin.protocol == "http" && origin.port == 80)
        return origin.port == 0 || defaultPort ? "\(origin.protocol)://\(origin.host)" : "\(origin.protocol)://\(origin.host):\(origin.port)"
    }

    /// Decisions made in private windows (the site popover): kept in memory only, used
    /// only by private windows, and forgotten when the last private window closes.
    /// Nothing a private window decides reaches SitePermissions.plist.
    private static var privateDecisions: [String: [String: Decision]] = [:]

    /// The last private window closed.
    static func forgetPrivateDecisions() { privateDecisions = [:] }

    func decision(_ kind: Kind, for origin: String, isPrivate: Bool = false) -> Decision? {
        if isPrivate {
            if let decision = Self.privateDecisions[origin]?[kind.rawValue] { return decision }
            // Private windows inherit explicit blocks, never saved allows from normal windows.
            return decisions[origin]?[kind.rawValue] == .block ? .block : nil
        }
        return decisions[origin]?[kind.rawValue]
    }

    func set(_ decision: Decision?, _ kind: Kind, for origin: String, isPrivate: Bool = false) {
        if isPrivate {
            // For this private session only (nil: back to the saved decision, if any).
            var site = Self.privateDecisions[origin] ?? [:]
            site[kind.rawValue] = decision
            Self.privateDecisions[origin] = site.isEmpty ? nil : site
            return
        }
        var site = decisions[origin] ?? [:]
        site[kind.rawValue] = decision
        decisions[origin] = site.isEmpty ? nil : site
        save()
        ChromiumPermissions.changed(decision, kind, for: origin)
    }

    func clear(_ origin: String) {
        let kinds = (decisions[origin] ?? [:]).keys.compactMap(Kind.init(rawValue:))
        decisions[origin] = nil
        save()
        for kind in kinds { ChromiumPermissions.changed(nil, kind, for: origin) }
    }

    func clearAll() {
        decisions = [:]
        save()
        ChromiumPermissions.clearedAll()
    }

    private func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(decisions) else { return }
        let url = Self.fileURL
        saveQueue.async { try? data.write(to: url, options: .atomic) }
    }

    // MARK: Requests

    /// What the user (or an earlier choice of theirs) said. `remembered`: for this site from now on.
    struct Answer { var decision: Decision; var remembered: Bool }

    /// A WebKit page's request.
    func request(_ kinds: [Kind], origin: WKSecurityOrigin, webView: WKWebView,
                 decide: @escaping @MainActor (WKPermissionDecision) -> Void) {
        request(kinds, origin: Self.key(origin), webView: webView) { decide($0.decision == .allow ? .grant : .deny) }
    }

    /// Decides a request: remembered decisions apply directly, else the prompt. `id`: to take the prompt back.
    func request(_ kinds: [Kind], origin key: String, webView: WKWebView, id: String? = nil,
                 decide: @escaping @MainActor (Answer) -> Void) {
        let refused = Answer(decision: .block, remembered: false)
        if let tab = Features.tab(for: webView), Preloader.cancelsWoken(tab) { decide(refused); return }
        // Private windows never remember; they still ask.
        // From the web view itself: a Peek or popup tab may not be in any model yet.
        let isPrivate = (webView as? ChromiumWebView)?.isPrivatePage ?? !webView.configuration.websiteDataStore.isPersistent
        let remembered = kinds.map { decision($0, for: key, isPrivate: isPrivate) }
        if remembered.contains(.block) { decide(Answer(decision: .block, remembered: true)); return }
        if remembered.allSatisfy({ $0 == .allow }),
           webView.window != nil || AgentHeadless.isHidden {
            decide(Answer(decision: .allow, remembered: true)); return
        }
        // An agent's off-screen (headless) window: the agent answers instead (handle_dialog).
        if AgentHooks.runPermission(kinds.map(\.prompt).joined(separator: " and "), origin: key, webView: webView,
                                    decide: { decide(Answer(decision: $0 ? .allow : .block, remembered: false)) }) { return }
        PermissionPrompt.enqueue(PermissionPrompt.Request(id: id, kinds: kinds, origin: key, webView: webView) { choice in
            let keeps = !isPrivate && !kinds.contains(.other)
            switch choice {
            case .allowAlways:
                if keeps { kinds.forEach { self.set(.allow, $0, for: key) } }
                decide(Answer(decision: .allow, remembered: keeps))
            case .allowOnce:
                decide(Answer(decision: .allow, remembered: false))
            case .never:
                if keeps { kinds.forEach { self.set(.block, $0, for: key) } }
                decide(Answer(decision: .block, remembered: keeps))
            case .dismissed:
                decide(refused)
            }
        })
    }

    static func kinds(for type: WKMediaCaptureType) -> [Kind] {
        switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        case .cameraAndMicrophone: [.camera, .microphone]
        @unknown default: [.camera, .microphone]
        }
    }

    // MARK: Settings bridge

    func settingsJSON() -> [[String: Any]] {
        decisions.keys.sorted().map { origin in
            var row: [String: Any] = ["origin": origin]
            for kind in Kind.everywhere { row[kind.rawValue] = decisions[origin]?[kind.rawValue]?.rawValue ?? "ask" }
            // Only what the site was allowed or refused in Chromium tabs.
            let others = Kind.allCases.filter { !Kind.everywhere.contains($0) }.compactMap { kind in
                decisions[origin]?[kind.rawValue].map { ["kind": kind.rawValue, "title": kind.title, "value": $0.rawValue] }
            }
            if !others.isEmpty { row["others"] = others }
            return row
        }
    }
}

// MARK: - Geolocation (private WKUIDelegate callbacks; without them WebKit denies)

extension TabWebDelegate {
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func _webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                  initiatedBy frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        MainActor.assumeIsolated {
            SitePermissions.shared.request([.location], origin: origin, webView: webView) { decisionHandler($0) }
        }
    }

    @objc(_webView:requestGeolocationPermissionForFrame:decisionHandler:)
    func _webView(_ webView: WKWebView, requestGeolocationPermissionFor frame: WKFrameInfo,
                  decisionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            SitePermissions.shared.request([.location], origin: frame.securityOrigin, webView: webView) {
                decisionHandler($0 == .grant)
            }
        }
    }
}

// MARK: - Prompt

/// Brave/Chromium permission bubble, anchored to the omnibox (Brave) or the
/// top-left of the page (Arc). One request at a time per app; others queue.
@MainActor
enum PermissionPrompt {
    enum Choice { case allowAlways, allowOnce, never, dismissed }

    struct Request {
        /// The engine's name for it (Chromium), to take it back.
        var id: String?
        let kinds: [SitePermissions.Kind]
        let origin: String
        weak var webView: WKWebView?
        let completion: @MainActor (Choice) -> Void
    }

    private static var queue: [Request] = []
    private static var current: Request?
    private static let bubble = BubbleWindow()

    static func enqueue(_ request: Request) {
        queue.append(request)
        showNext()
    }

    /// The page that asked is gone: its prompt goes, unanswered.
    static func withdraw(_ id: String) {
        if current?.id == id { finish(.dismissed); return }
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).completion(.dismissed)
    }

    #if DEBUG
    /// Self-tests: the prompt on screen, and the user's choice in it.
    static var kindsShown: [SitePermissions.Kind]? { current?.kinds }
    static func chooseForTesting(_ choice: Choice) { finish(choice) }
    #endif

    private static func showNext() {
        guard current == nil, !queue.isEmpty else { return }
        let request = queue.removeFirst()
        guard let webView = request.webView, let window = webView.window,
              let controller = Features.controller(for: webView) else {
            request.completion(.dismissed)
            showNext()
            return
        }
        current = request
        let content = makeContent(for: request)
        if let chrome = controller.chrome as? BraveChrome {
            bubble.show(content, below: chrome.toolbar.omnibox, alignment: .leading, offset: 4)
        } else if let anchor = controller.chrome.addressBarAnchor, anchor.window != nil {
            bubble.show(content, below: anchor, alignment: .leading, offset: 4)
        } else {
            let container = controller.webContainer
            let local = NSRect(x: 12, y: 8, width: 1, height: 0)
            let rect = window.convertToScreen(container.convert(local, to: nil))
            bubble.show(content, at: NSRect(x: rect.minX, y: rect.maxY, width: 1, height: 0), in: window, alignment: .leading)
        }
        bubble.onClose = { finish(.dismissed) }
    }

    private static func finish(_ choice: Choice) {
        guard let request = current else { return }
        current = nil
        bubble.onClose = nil
        if bubble.isShown { bubble.dismiss() }
        request.completion(choice)
        DispatchQueue.main.async { MainActor.assumeIsolated { showNext() } }
    }

    private static func makeContent(for request: Request) -> NSView {
        let width: CGFloat = 320
        let view = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        let host = URL(string: request.origin)?.host ?? request.origin
        let title = makeLabel("\(host) wants to", size: 14, weight: .semibold, lines: 2)
        title.frame = NSRect(x: 20, y: 18, width: width - 40, height: 20)
        view.addSubview(title)
        var y: CGFloat = 48
        for kind in request.kinds {
            let icon = makeIcon(kind.symbol, size: 15, tint: BraveTheme.icon)
            icon.frame = NSRect(x: 20, y: y, width: 20, height: 20)
            let label = makeLabel(kind.prompt, size: 13)
            label.frame = NSRect(x: 48, y: y + 1, width: width - 68, height: 18)
            view.addSubview(icon)
            view.addSubview(label)
            y += 28
        }
        y += 8
        // Nothing is remembered for something Kite has no name for.
        let choices: [(String, Choice, PillButton.Style)] = request.kinds.contains(.other)
            ? [("Allow", .allowOnce, .outlined), ("Don’t allow", .dismissed, .outlined)]
            : [("Allow while visiting the site", .allowAlways, .outlined), ("Allow this time", .allowOnce, .outlined),
               ("Never allow", .never, .outlined)]
        for (title, choice, style) in choices {
            let button = PillButton(title, style: style)
            button.frame = NSRect(x: 20, y: y, width: width - 40, height: 32)
            button.onClick = { finish(choice) }
            view.addSubview(button)
            y += 40
        }
        view.frame.size.height = y + 12
        return view
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
