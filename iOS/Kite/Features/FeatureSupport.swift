import UIKit
import WebKit

/// Shared plumbing of the web features (reader, find, zoom, share, menus, downloads,
/// permissions, error pages): Kite's isolated script world, per-tab feature state,
/// per-site settings, the toast, HTML escaping.

// MARK: Script world

/// Kite's own JavaScript world: scripts here see the page's DOM but not its globals, and
/// the page can't see or call them (no `window.webkit` in the page world).
@MainActor
enum FeatureWorld {
    static let world = WKContentWorld.world(name: "Kite")

    /// A bundled script (Resources/Pages/…, copied as folders), cached after first use.
    private static var cache: [String: String] = [:]
    static func script(_ path: String) -> String? {
        if let cached = cache[path] { return cached }
        let url = Bundle.main.bundleURL.appendingPathComponent(path)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        cache[path] = text
        return text
    }

    static func run(_ source: String, in webView: WKWebView, completion: (@MainActor (Any?) -> Void)? = nil) {
        webView.evaluateJavaScript(source, in: nil, in: world) { result in
            switch result {
            case .success(let value): completion?(value)
            case .failure: completion?(nil)
            }
        }
    }

    /// Adds a Kite-world message handler to the web view's controller once.
    private static var handlers: [String: NSHashTable<WKUserContentController>] = [:]
    static func addHandler(_ handler: WKScriptMessageHandler, name: String, to webView: WKWebView) {
        let controller = webView.configuration.userContentController
        let table = handlers[name] ?? NSHashTable<WKUserContentController>.weakObjects()
        handlers[name] = table
        guard !table.contains(controller) else { return }
        controller.add(handler, contentWorld: world, name: name)
        table.add(controller)
    }
}

/// HTML escaping for pages Kite generates.
func htmlEscape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
}

// MARK: Per-tab state

/// What the web features know about one tab (kept on the tab object; dies with it).
@MainActor
final class TabFeatures {
    // Reader
    var isReaderable = false
    var readerActive = false
    var readerSourceURL: URL?
    var readerPendingURL: URL?
    // Error page
    var errorPage: ErrorPageState?
    var lastErrorForTesting: NSError?
    // Fullscreen
    var fullscreenObservation: NSKeyValueObservation?
    weak var observedWebView: WKWebView?

    private static var key: UInt8 = 0

    static func of(_ tab: Tab) -> TabFeatures {
        if let state = objc_getAssociatedObject(tab, &key) as? TabFeatures { return state }
        let state = TabFeatures()
        objc_setAssociatedObject(tab, &key, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    static func existing(_ tab: Tab) -> TabFeatures? { objc_getAssociatedObject(tab, &key) as? TabFeatures }
}

extension Tab {
    var features: TabFeatures { TabFeatures.of(self) }
    /// The browser window showing this tab.
    var browser: BrowserViewController? { store.flatMap { BrowserViewController.forStore($0) } }
}

extension WKWebView {
    /// The tab of a Kite web view.
    var kiteTab: Tab? { (self as? KiteWebView)?.tab }
}

// MARK: Sites

enum SiteKey {
    /// The key per-site settings use: the host without "www." ("apple.com").
    static func host(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}

/// Per-site values (page zoom, desktop website, permissions): persisted for normal tabs,
/// in memory only for private tabs (a private decision shadows the saved one and is
/// forgotten when the last private tab closes).
@MainActor
final class SiteValues<Value: Codable & Equatable> {
    private let defaultsKey: String
    private let defaults: UserDefaults
    private(set) var saved: [String: Value]
    private var privateValues: [String: Value] = [:]
    private var privateRemoved: Set<String> = []

    init(_ defaultsKey: String, defaults: UserDefaults = .standard) {
        self.defaultsKey = defaultsKey
        self.defaults = defaults
        if let data = defaults.data(forKey: defaultsKey),
           let stored = try? PropertyListDecoder().decode([String: Value].self, from: data) {
            saved = stored
        } else {
            saved = [:]
        }
        SiteValuesRegistry.register { [weak self] in self?.forgetPrivate() }
    }

    func value(for site: String, isPrivate: Bool = false) -> Value? {
        if isPrivate {
            if let value = privateValues[site] { return value }
            if privateRemoved.contains(site) { return nil }
        }
        return saved[site]
    }

    func set(_ value: Value?, for site: String, isPrivate: Bool = false) {
        if isPrivate {
            privateValues[site] = value
            if value == nil { privateRemoved.insert(site) } else { privateRemoved.remove(site) }
            return
        }
        guard saved[site] != value else { return }
        saved[site] = value
        save()
    }

    func removeAll() {
        saved = [:]
        save()
    }

    func forgetPrivate() {
        privateValues = [:]
        privateRemoved = []
    }

    private func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        defaults.set(try? encoder.encode(saved), forKey: defaultsKey)
    }
}

/// Lets every SiteValues forget its private decisions when private browsing ends.
@MainActor
enum SiteValuesRegistry {
    private static var forgetters: [() -> Void] = []

    static func register(_ forget: @escaping () -> Void) {
        forgetters.append(forget)
    }

    static func forgetPrivate() { forgetters.forEach { $0() } }
}

/// Private browsing ended (WebEngine.privateTabsClosed: the private data store is
/// dropped): private per-site decisions and the private downloads list go with it.
@MainActor
enum PrivateBrowsingEnded {
    static func run() {
        SiteValuesRegistry.forgetPrivate()
        Downloads.shared.forgetPrivate()
        CertificateExceptions.forgetPrivate()
        HTTPSFirst.forgetPrivate()
    }
}

// MARK: Toast

/// A small glass capsule over the page (Safari's "Downloading…", "Added to Reading
/// List"): above the bottom bar on iPhone, under the toolbar on iPad. One at a time.
@MainActor
final class Toast: UIView {
    private static weak var current: Toast?
    private let label = UILabel()
    private let icon = UIImageView()
    private var button: UIButton?
    private var action: (() -> Void)?

    static func show(_ text: String, symbol: String? = nil, in browser: BrowserViewController?,
                     actionTitle: String? = nil, duration: TimeInterval = 2.6, action: (() -> Void)? = nil) {
        guard let browser, browser.isViewLoaded else { return }
        current?.removeFromSuperview()
        let toast = Toast(text: text, symbol: symbol, actionTitle: actionTitle, action: action)
        current = toast
        browser.view.addSubview(toast)
        toast.translatesAutoresizingMaskIntoConstraints = false
        let guide = browser.view.safeAreaLayoutGuide
        let top = browser.showsPadChrome
        var constraints = [
            toast.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            toast.widthAnchor.constraint(lessThanOrEqualTo: guide.widthAnchor, constant: -32),
            toast.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ]
        constraints.append(top ? toast.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12)
                               : toast.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -12))
        NSLayoutConstraint.activate(constraints)
        toast.alpha = 0
        toast.transform = CGAffineTransform(translationX: 0, y: top ? -12 : 12).scaledBy(x: 0.96, y: 0.96)
        UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0) {
            toast.alpha = 1
            toast.transform = .identity
        }
        UIAccessibility.post(notification: .announcement, argument: text)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak toast] in toast?.dismiss() }
    }

    private init(text: String, symbol: String?, actionTitle: String?, action: (() -> Void)?) {
        self.action = action
        super.init(frame: .zero)
        accessibilityIdentifier = "toast"
        let glass = Design.glassView(cornerRadius: 22)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 14
        layer.shadowOffset = CGSize(width: 0, height: 4)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(stack)
        if let symbol {
            icon.image = Design.symbol(symbol, size: 15, weight: .semibold)
            icon.tintColor = Design.accent
            icon.setContentHuggingPriority(.required, for: .horizontal)
            stack.addArrangedSubview(icon)
        }
        label.text = text
        label.font = Design.font(.subheadline, weight: .semibold)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Design.textPrimary
        label.numberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        label.lineBreakMode = .byTruncatingMiddle
        stack.addArrangedSubview(label)
        if let actionTitle {
            var config = UIButton.Configuration.plain()
            config.title = actionTitle
            config.baseForegroundColor = Design.accent
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 2)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = Design.font(.subheadline, weight: .bold)
                return attributes
            }
            let button = UIButton(configuration: config, primaryAction: UIAction { [weak self] _ in
                self?.action?()
                self?.dismiss()
            })
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            stack.addArrangedSubview(button)
            self.button = button
        }
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor), glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: actionTitle == nil ? -18 : -10),
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -10),
        ])
        isAccessibilityElement = false
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(dismiss))
        swipe.direction = [.up, .down]
        addGestureRecognizer(swipe)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func dismiss() {
        UIView.animate(withDuration: 0.2, animations: { self.alpha = 0 }) { _ in self.removeFromSuperview() }
    }
}

// MARK: Presentation helpers

extension BrowserViewController {
    /// The selected tab's web view, if it has one and isn't blank.
    var selectedWebView: KiteWebView? {
        guard let tab = store.selected, !tab.isBlank else { return nil }
        return tab.webView
    }

    /// Presents a sheet/popover: a popover from `sourceView` on iPad (regular width), a
    /// sheet on iPhone.
    func presentPanel(_ controller: UIViewController, from sourceView: UIView? = nil, barButton: Bool = false) {
        if let popover = controller.popoverPresentationController {
            if let sourceView, sourceView.window != nil {
                popover.sourceView = sourceView
                popover.sourceRect = sourceView.bounds
            } else {
                popover.sourceView = view
                popover.sourceRect = CGRect(x: view.bounds.midX, y: view.safeAreaInsets.top + 8, width: 1, height: 1)
            }
        }
        presentOnTop(controller)
    }
}
