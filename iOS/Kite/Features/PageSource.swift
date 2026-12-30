import UIKit
import WebKit

/// View Page Source (the Mac's ⌥⌘U): the page's HTML as the server sends it, in a native,
/// selectable, monospaced viewer with Find and Share. Like the Mac it asks for the page again
/// with the tab's own cookies (a private tab's stay private), in a throwaway session that
/// keeps nothing; if that fails (offline, a POST result), the current document.
@MainActor
enum PageSource {
    static func install() {
        // One group with Picture in Picture (shown only when the page has a video).
        PageMenu.register(order: 25) { tab, browser in
            guard tab.hasWebView, let scheme = tab.url?.scheme, ["http", "https", "file"].contains(scheme) else { return [] }
            let action = UIAction(title: "View Page Source", image: UIImage(systemName: "chevron.left.forwardslash.chevron.right")) { [weak tab, weak browser] _ in
                if let tab, let browser { show(tab, in: browser) }
            }
            action.accessibilityIdentifier = "menu.viewSource"
            return PagePictureInPicture.menuElements(for: tab, browser: browser) + [action]
        }
    }

    static func show(_ tab: Tab, in browser: BrowserViewController) {
        let viewer = PageSourceViewController(url: tab.url)
        let navigation = UINavigationController(rootViewController: viewer)
        navigation.view.tintColor = Design.accent
        browser.presentOnTop(navigation)
        if let webView = tab.webView { source(of: webView) { viewer.show($0) } }
    }

    /// The page's HTML (at most 4 MB of it).
    static func source(of webView: WKWebView, completion: @escaping @MainActor (String) -> Void) {
        let live = { (webView: WKWebView) in
            FeatureWorld.run("(document.doctype ? new XMLSerializer().serializeToString(document.doctype) + '\\n' : '') + document.documentElement.outerHTML", in: webView) { value in
                completion(value as? String ?? "")
            }
        }
        guard let url = webView.url, ["http", "https", "file"].contains(url.scheme ?? "") else { live(webView); return }
        FeatureWorld.run("navigator.userAgent", in: webView) { [weak webView] agent in
            guard let webView else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                Task {
                    if let text = await fetch(url, cookies: cookies, userAgent: agent as? String) { completion(text) } else { live(webView) }
                }
            }
        }
    }

    /// One request in an ephemeral session seeded with the tab's cookies, so domain, path,
    /// Secure and redirects follow the usual cookie rules and nothing outlives the call.
    nonisolated private static func fetch(_ url: URL, cookies: [HTTPCookie], userAgent: String?) async -> String? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        cookies.forEach { configuration.httpCookieStorage?.setCookie($0) }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        guard let (bytes, response) = try? await session.bytes(for: request),
              (response as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true else { return nil }
        // At most `limit` bytes: the page may be a video or a huge file.
        var data = Data()
        data.reserveCapacity(Int(min(max(response.expectedContentLength, 0), Int64(limit))))
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit { break }
            }
        } catch { return nil }
        let encoding = response.textEncodingName.map {
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringConvertIANACharSetNameToEncoding($0 as CFString)))
        }
        return encoding.flatMap { String(data: data, encoding: $0) } ?? String(decoding: data, as: UTF8.self)
    }

    static let limit = 4 << 20

    /// Light HTML colouring: tags, attribute names, quoted values, comments. Off the main
    /// thread; large pages stay plain.
    nonisolated static func highlighted(_ text: String, font: UIFont) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.label])
        guard text.utf16.count <= 600_000 else { return result }
        let rules: [(String, UIColor)] = [
            (#"</?[A-Za-z][^\s>/]*|/?>"#, Palette.tag),
            (#"\s[A-Za-z_:][-A-Za-z0-9_:.]*(?==)"#, Palette.attribute),
            (#"(?<==)\s*("[^"]*"|'[^']*')"#, Palette.value),   // only after `=`: an apostrophe in text is not a value
            (#"<!--[\s\S]*?-->|<!DOCTYPE[^>]*>|<!doctype[^>]*>"#, Palette.comment),
        ]
        let range = NSRange(location: 0, length: result.length)
        for (pattern, color) in rules {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: range) {
                result.addAttribute(.foregroundColor, value: color, range: match.range)
            }
        }
        return result
    }

    private enum Palette {
        static let tag = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.49, green: 0.51, blue: 1, alpha: 1) : UIColor(red: 0.26, green: 0.31, blue: 0.81, alpha: 1) }
        static let attribute = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.85, green: 0.62, blue: 0.95, alpha: 1) : UIColor(red: 0.55, green: 0.22, blue: 0.62, alpha: 1) }
        static let value = UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.98, green: 0.62, blue: 0.47, alpha: 1) : UIColor(red: 0.72, green: 0.26, blue: 0.11, alpha: 1) }
        static let comment = UIColor.secondaryLabel
    }
}

/// The source viewer: read-only, selectable text with WebKit-style find (⌘F, ⌘G) and Share.
@MainActor
final class PageSourceViewController: UIViewController {
    private let textView = UITextView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let pageURL: URL?
    private var source = ""

    init(url: URL?) {
        pageURL = url
        super.init(nibName: nil, bundle: nil)
        self.title = "Page Source"
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    private static var font: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        textView.isEditable = false
        textView.isSelectable = true
        textView.isFindInteractionEnabled = true
        textView.alwaysBounceVertical = true
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 24, right: 10)
        textView.font = Self.font
        textView.smartQuotesType = .no
        textView.autocorrectionType = .no
        textView.dataDetectorTypes = []
        textView.accessibilityIdentifier = "pageSource"
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimating()
        view.addSubview(spinner)
        // Under the bars at the top and bottom, but clear of side insets (the Duo's
        // outer display keeps its bar buttons in a column on the right).
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        ])

        if #available(iOS 26.0, *), let host = pageURL?.host { navigationItem.subtitle = host }
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        let find = UIBarButtonItem(image: UIImage(systemName: "magnifyingglass"), primaryAction: UIAction { [weak self] _ in
            self?.textView.findInteraction?.presentFindNavigator(showingReplace: false)
        })
        find.accessibilityLabel = "Find in Source"
        let share = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"), primaryAction: UIAction { [weak self] _ in
            self?.share()
        })
        share.accessibilityLabel = "Share Source"
        navigationItem.leftBarButtonItems = [share, find]
        navigationItem.leftBarButtonItems?.forEach { $0.isEnabled = false }
    }

    func show(_ text: String) {
        source = text
        let font = Self.font
        Task.detached(priority: .userInitiated) {
            let styled = PageSource.highlighted(text, font: font)
            await MainActor.run {
                self.spinner.stopAnimating()
                self.spinner.isHidden = true
                self.textView.attributedText = styled
                self.navigationItem.leftBarButtonItems?.forEach { $0.isEnabled = !text.isEmpty }
                if UIAccessibility.isReduceMotionEnabled { return }
                self.textView.alpha = 0
                UIView.animate(withDuration: 0.2) { self.textView.alpha = 1 }
            }
        }
    }

    private func share() {
        let name = Downloads.safeFilename(pageURL?.host ?? "Page Source", extension: "html")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try? source.write(to: file, atomically: true, encoding: .utf8)
        let controller = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        controller.popoverPresentationController?.barButtonItem = navigationItem.leftBarButtonItems?.first
        controller.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: file) }
        present(controller, animated: true)
    }
}
