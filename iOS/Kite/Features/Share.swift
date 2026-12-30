import UIKit
import WebKit
import LinkPresentation

/// Safari's share sheet: the page's link (with its title and icon in the header) and
/// Kite's own activities: Add to Reading List, Add Bookmark, Add to Favorites, Copy Link as
/// Markdown, Find on Page, Save as PDF, Save as Web Archive, Print. The system's Copy covers the link. On
/// iPad the sheet is a popover from the button that opened it.
@MainActor
enum Share {
    static func install() {
        Panels.share = { tab, browser, sourceView in share(tab, in: browser, from: sourceView) }
        PageMenu.register(order: 200) { tab, browser in menu(for: tab, browser: browser) }
    }

    static func share(_ tab: Tab, in browser: BrowserViewController, from sourceView: UIView?) {
        guard let url = shareURL(tab) else { return }
        let item = LinkItem(url: url, title: tab.title, icon: tab.favicon)
        let controller = UIActivityViewController(activityItems: [item], applicationActivities: activities(for: tab, in: browser))
        // Safari's own Reading List / Print / Assign to Contact don't apply to Kite.
        controller.excludedActivityTypes = [.addToReadingList, .print, .assignToContact, .openInIBooks, .markupAsPDF]
        browser.presentPanel(controller, from: sourceView)
    }

    /// The page to share: the article's URL in Reader, never about:blank.
    static func shareURL(_ tab: Tab) -> URL? {
        let url = tab.features.readerSourceURL ?? tab.url
        guard let url, !tab.isBlank else { return nil }
        return url
    }

    static func activities(for tab: Tab, in browser: BrowserViewController) -> [UIActivity] {
        var list: [UIActivity] = [
            KiteActivity(id: "readingList", title: "Add to Reading List", symbol: "eyeglasses") { [weak tab, weak browser] in
                guard let tab, let url = shareURL(tab) else { return }
                DataSources.addToReadingList(tab.title, url)
                Toast.show("Added to Reading List", symbol: "eyeglasses", in: browser)
            },
            KiteActivity(id: "bookmark", title: "Add Bookmark", symbol: "book") { [weak tab, weak browser] in
                guard let tab, let url = shareURL(tab) else { return }
                DataSources.addBookmark(tab.title, url, false)
                Toast.show("Bookmark Added", symbol: "book", in: browser)
            },
            KiteActivity(id: "favorite", title: "Add to Favorites", symbol: "star") { [weak tab, weak browser] in
                guard let tab, let url = shareURL(tab) else { return }
                DataSources.addBookmark(tab.title, url, true)
                Toast.show("Added to Favorites", symbol: "star", in: browser)
            },
            KiteActivity(id: "markdown", title: "Copy Link as Markdown", symbol: "text.quote") { [weak tab, weak browser] in
                guard let tab, let url = shareURL(tab) else { return }
                UIPasteboard.general.string = markdownLink(title: tab.title, url: url)
                Toast.show("Link Copied as Markdown", symbol: "text.quote", in: browser, duration: 1.6)
            },
        ]
        if tab.hasWebView {
            list.append(KiteActivity(id: "find", title: "Find on Page", symbol: "doc.text.magnifyingglass") { [weak browser] in
                // After the sheet is gone (the find bar needs the web view on top).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if let browser { FindOnPage.present(in: browser) } }
            })
            list.append(KiteActivity(id: "pdf", title: "Save as PDF", symbol: "doc.richtext") { [weak tab, weak browser] in
                if let tab { savePDF(tab, in: browser) }
            })
            list.append(KiteActivity(id: "webArchive", title: "Save as Web Archive", symbol: "archivebox") { [weak tab, weak browser] in
                if let tab { saveWebArchive(tab, in: browser) }
            })
            list.append(KiteActivity(id: "print", title: "Print", symbol: "printer") { [weak tab, weak browser] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { if let tab { print(tab, from: browser) } }
            })
        }
        return list
    }

    // MARK: Page menu

    /// Sharing, copying, saving files and printing live in the share sheet (as in Safari). The
    /// page menu gets "Share…" only in the tab bar layout while its Share button has given way
    /// to a narrow window; the bottom bar's menu has Share in its top row.
    private static func menu(for tab: Tab, browser: BrowserViewController) -> [UIMenuElement] {
        guard let pad = browser.chrome as? PadChrome, !pad.showsShare, shareURL(tab) != nil else { return [] }
        let share = UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { [weak tab, weak browser] _ in
            guard let tab, let browser else { return }
            Self.share(tab, in: browser, from: nil)
        }
        share.accessibilityIdentifier = "menu.share"
        return [share]
    }

    // MARK: PDF and print

    /// The whole page as a PDF (WebKit's paginated print rendering), saved in Downloads
    /// (Files ▸ On My iPhone ▸ Kite ▸ Downloads) and listed with the downloads.
    static func savePDF(_ tab: Tab, in browser: BrowserViewController?, completion: ((URL?) -> Void)? = nil) {
        guard let webView = tab.webView else { completion?(nil); return }
        let name = Downloads.safeFilename(tab.title.isEmpty ? (tab.url?.host ?? "Page") : tab.title, extension: "pdf")
        let printFormatter = webView.viewPrintFormatter()
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(printFormatter, startingAtPageAt: 0)
        // A4/Letter-ish page with Safari-like margins.
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        renderer.setValue(NSValue(cgRect: page), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: page.insetBy(dx: 36, dy: 36)), forKey: "printableRect")
        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, page, [kCGPDFContextTitle as String: tab.title])
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: renderer.numberOfPages))
        for index in 0..<max(renderer.numberOfPages, 1) {
            UIGraphicsBeginPDFPage()
            if index < renderer.numberOfPages { renderer.drawPage(at: index, in: UIGraphicsGetPDFContextBounds()) }
        }
        UIGraphicsEndPDFContext()
        if data.length > 0, renderer.numberOfPages > 0 {
            finishPDF(data as Data, name: name, tab: tab, browser: browser, completion: completion)
            return
        }
        // Nothing paginated (a page still loading): a single tall page from WebKit.
        webView.createPDF { result in
            MainActor.assumeIsolated {
                guard case .success(let data) = result else {
                    Toast.show("Couldn’t Save PDF", symbol: "exclamationmark.triangle", in: browser)
                    completion?(nil)
                    return
                }
                finishPDF(data, name: name, tab: tab, browser: browser, completion: completion)
            }
        }
    }

    private static func finishPDF(_ data: Data, name: String, tab: Tab, browser: BrowserViewController?, completion: ((URL?) -> Void)?) {
        guard let file = Downloads.shared.saveFile(data, name: name, source: tab.url, isPrivate: tab.isPrivate) else {
            Toast.show("Couldn’t Save PDF", symbol: "exclamationmark.triangle", in: browser)
            completion?(nil)
            return
        }
        Toast.show("Saved “\(file.lastPathComponent)”", symbol: "arrow.down.circle", in: browser, actionTitle: "Show") { [weak browser] in
            if let browser { Panels.showDownloads(browser) }
        }
        completion?(file)
    }

    /// The page with its images, styles and scripts as one `.webarchive` (WebKit's own
    /// format; Kite and Safari open it), saved in Downloads like Save as PDF.
    static func saveWebArchive(_ tab: Tab, in browser: BrowserViewController?, completion: ((URL?) -> Void)? = nil) {
        guard let webView = tab.webView else { completion?(nil); return }
        let name = Downloads.safeFilename(tab.title.isEmpty ? (tab.url?.host ?? "Page") : tab.title, extension: "webarchive")
        webView.createWebArchiveData { result in
            MainActor.assumeIsolated {
                guard case .success(let data) = result,
                      let file = Downloads.shared.saveFile(data, name: name, source: tab.url, isPrivate: tab.isPrivate) else {
                    Toast.show("Couldn’t Save Web Archive", symbol: "exclamationmark.triangle", in: browser)
                    completion?(nil)
                    return
                }
                Toast.show("Saved “\(file.lastPathComponent)”", symbol: "arrow.down.circle", in: browser, actionTitle: "Show") { [weak browser] in
                    if let browser { Panels.showDownloads(browser) }
                }
                completion?(file)
            }
        }
    }

    /// The Mac's Copy URL as Markdown: `[title](url)`.
    static func markdownLink(title: String, url: URL) -> String {
        let text = title.isEmpty ? (url.host ?? url.absoluteString) : title
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        return "[\(escaped)](\(url.absoluteString))"
    }

    static func print(_ tab: Tab, from browser: BrowserViewController?) {
        guard let webView = tab.webView else { return }
        let info = UIPrintInfo.printInfo()
        info.jobName = tab.title.isEmpty ? (tab.url?.host ?? "Kite") : tab.title
        info.outputType = .general
        let controller = UIPrintInteractionController.shared
        controller.printInfo = info
        controller.printFormatter = webView.viewPrintFormatter()
        if let browser, browser.showsPadChrome {
            let view = browser.view!
            controller.present(from: CGRect(x: view.bounds.midX, y: view.safeAreaInsets.top, width: 1, height: 1), in: view, animated: true)
        } else {
            controller.present(animated: true)
        }
    }
}

/// The shared link, with the page's title and icon for the share sheet's header.
final class LinkItem: NSObject, UIActivityItemSource {
    let url: URL
    let title: String
    let icon: UIImage?

    init(url: URL, title: String, icon: UIImage?) {
        self.url = url
        self.title = title
        self.icon = icon
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { url }
    func activityViewController(_ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?) -> Any? { url }
    func activityViewController(_ controller: UIActivityViewController, subjectForActivityType type: UIActivity.ActivityType?) -> String { title }

    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.originalURL = url
        metadata.url = url
        metadata.title = title.isEmpty ? url.host : title
        if let icon { metadata.iconProvider = NSItemProvider(object: icon) }
        return metadata
    }
}

/// One of Kite's share-sheet actions.
final class KiteActivity: UIActivity {
    private let id: String
    private let title: String
    private let symbol: String
    private let run: @MainActor () -> Void

    init(id: String, title: String, symbol: String, run: @escaping @MainActor () -> Void) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.run = run
        super.init()
    }

    override class var activityCategory: UIActivity.Category { .action }
    override var activityType: UIActivity.ActivityType? { UIActivity.ActivityType("local.kite.browser.\(id)") }
    override var activityTitle: String? { title }
    override var activityImage: UIImage? { UIImage(systemName: symbol) }
    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }

    override func perform() {
        MainActor.assumeIsolated { run() }
        activityDidFinish(true)
    }
}
