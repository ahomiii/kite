import UIKit
import WebKit

/// Settings ▸ About Kite (a `Row.page` with the Kite header): version and engine, "Help Improve
/// Kite" (ImproveKite: the Mac's one switch and Delete Shared Data), the Terms of Use and
/// Privacy Notice (the Mac's Resources/Pages/terms.html), Support Kite, and the licenses of
/// what Kite includes (the ad blocker's lists and engine: Resources/Blocker/licenses; page
/// assets: NOTICE.md).
@MainActor
enum AboutKite {
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    /// The WebKit that renders pages, as WebKit numbers itself ("621.1.15…"): the framework's
    /// version without the platform's leading digits (iOS 8621.1.15 is WebKit 621.1.15).
    static var webKitVersion: String {
        let info = Bundle(for: WKWebView.self).infoDictionary
        guard let raw = (info?["CFBundleVersion"] ?? info?["CFBundleShortVersionString"]) as? String else { return "" }
        var parts = raw.split(separator: ".").map(String.init)
        if let major = parts.first.flatMap({ Int($0) }), major >= 1000 { parts[0] = String(major % 1000) }
        return parts.joined(separator: ".")
    }

    /// The Mac's "Support Kite" (Settings ▸ About ▸ Buy me a coffee).
    static let supportURL = URL(string: "https://buymeacoffee.com/arturberkovics")!

    static func sections(improve: ImproveKite) -> [SettingsRegistry.Section] {
        let device = GeneralSettings.device
        return [
            // The app's version is in the header above; search still finds it here.
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .info(title: "WebKit", detail: { webKitVersion }),
            ], keywords: ["Version \(version)"]),
            SettingsRegistry.Section(title: "Help Improve Kite",
                footer: "Once a day: usage and performance counters, diagnostic logs (hangs, crashes) and the prediction models Kite trains on this \(device). Never the pages you visit, your searches, what you type or anything personal.",
                rows: [
                    .toggle(title: "Share Anonymous Telemetry", symbol: nil, get: { improve.isEnabled }, set: { improve.isEnabled = $0 }),
                ]),
            SettingsRegistry.Section(title: nil, footer: nil, rows: improve.hasSharedData ? [
                .action(title: "Delete Shared Data", symbol: nil, destructive: true) { confirmDelete(from: $0, improve: improve) },
            ] : []),
            SettingsRegistry.Section(title: nil, footer: nil, rows: [
                .link(title: "Terms of Use and Privacy Notice", symbol: nil, detail: { nil }, open: { TermsViewController() }),
                .action(title: "Support Kite", symbol: nil, destructive: false) { SettingsViewController.openInKite(supportURL, from: $0) },
                .page(title: "Acknowledgements", symbol: nil, detail: { nil }, sections: {
                    [SettingsRegistry.Section(title: nil, footer: nil, rows: notices.map { notice in
                        .link(title: notice.title, symbol: nil, detail: { nil }, open: { TextFileViewController(title: notice.title, url: notice.url) })
                    })]
                }),
            ]),
        ]
    }

    private static func confirmDelete(from controller: UIViewController, improve: ImproveKite) {
        let alert = UIAlertController(title: "Delete Shared Data?",
                                      message: "Kite’s server erases everything this \(GeneralSettings.device) has sent. Anything you share later can’t be linked to it.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak controller] _ in
            improve.deleteSharedData { error in
                NotificationCenter.default.post(name: SettingsRegistry.didChange, object: nil)
                guard let error, let controller else { return }
                let failed = UIAlertController(title: "Couldn’t Delete Shared Data", message: error, preferredStyle: .alert)
                failed.addAction(UIAlertAction(title: "OK", style: .default))
                controller.present(failed, animated: true)
            }
        })
        controller.present(alert, animated: true)
    }

    // MARK: Acknowledgements

    private struct Notice { let title: String; let url: URL }

    /// Read when Acknowledgements is first shown or searched (a directory listing), never at launch.
    private static let notices: [Notice] = {
        var list: [Notice] = []
        if let folder = Bundle.main.resourceURL?.appendingPathComponent("Blocker/licenses", isDirectory: true),
           let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            list += files.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { Notice(title: name(of: $0), url: $0) }
        }
        if let notice = Bundle.main.url(forResource: "NOTICE", withExtension: "md") {
            list.insert(Notice(title: "Kite Pages and Icons", url: notice), at: 0)
        }
        return list
    }()

    /// "LICENSE-Brave-adblock-lists-MPL-2.0.txt" → "Brave adblock lists (MPL 2.0)".
    private static func name(of file: URL) -> String {
        var base = file.deletingPathExtension().lastPathComponent
        if base == "NOTICE" { return "Ad Blocker Notices" }
        if base == "FILTERS-NOTICE" { return "Filter List Notices" }
        if base.hasPrefix("LICENSE-") { base.removeFirst(8) }
        base = base.replacingOccurrences(of: "AdGuardFilters", with: "AdGuard Filters")
        let licenses = ["GPL-3.0", "MPL-2.0", "CC-BY-4.0", "MIT", "Apache-2.0"]
        for license in licenses where base.hasSuffix("-" + license) {
            let name = base.dropLast(license.count + 1).replacingOccurrences(of: "-", with: " ")
            return "\(name) (\(license.replacingOccurrences(of: "-", with: " ")))"
        }
        return base.replacingOccurrences(of: "-", with: " ")
    }
}

extension SettingsViewController {
    /// Closes Settings and opens `url` in a tab of the window Settings belongs to.
    static func openInKite(_ url: URL, from controller: UIViewController) {
        let window = controller.view.window
        let browser = BrowserViewController.all.first { $0.view.window === window } ?? BrowserViewController.all.first
        guard let browser else { return }
        browser.dismiss(animated: true) { browser.open(external: url) }
    }
}

/// The Terms of Use and Privacy Notice (the Mac's own page, bundled), in a web view with no
/// scripts and no storage. Its links open in a Kite tab (mail links in Mail).
@MainActor
final class TermsViewController: UIViewController, WKNavigationDelegate {
    private var webView: WKWebView!

    init() {
        super.init(nibName: nil, bundle: nil)
        title = "Terms and Privacy"
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.dataDetectorTypes = []
        webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.accessibilityIdentifier = "termsWebView"
        view.addSubview(webView)
        if let url = Self.pageURL { webView.loadFileURL(url, allowingReadAccessTo: url) }
    }

    static var pageURL: URL? { Bundle.main.url(forResource: "terms", withExtension: "html") }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        // The page itself and its own anchors (#privacy, #licenses).
        if url.isFileURL, url.path == Self.pageURL?.path { return .allow }
        guard action.navigationType == .linkActivated else { return .cancel }
        switch url.scheme {
        case "mailto": await UIApplication.shared.open(url)
        case "http", "https": SettingsViewController.openInKite(url, from: self)
        default: break
        }
        return .cancel
    }
}

/// A license or notice file, read off the main thread.
@MainActor
final class TextFileViewController: UIViewController {
    private let url: URL
    private let textView = UITextView()

    init(title: String, url: URL) {
        self.url = url
        super.init(nibName: nil, bundle: nil)
        self.title = title
        navigationItem.largeTitleDisplayMode = .never
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        textView.frame = view.bounds
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 12), weight: .regular)
        textView.adjustsFontForContentSizeCategory = true
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 24, right: 12)
        textView.dataDetectorTypes = .link
        view.addSubview(textView)
        let url = self.url
        let textView = self.textView
        DispatchQueue.global(qos: .userInitiated).async {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            DispatchQueue.main.async { textView.text = text }
        }
    }
}
