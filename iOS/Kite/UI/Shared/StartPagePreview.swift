import UIKit
import WebKit

/// The page behind a start page tile, shown live in its long-press menu (Safari's link
/// preview). Its own web view in the normal session (signed-in pages look signed in);
/// nothing is recorded in history and no icon is fetched (no tab, no delegate). Built only
/// when the menu opens; the web view goes when the preview closes.
@MainActor
final class StartPagePreviewController: UIViewController {
    let url: URL
    private var webView: WKWebView?

    init(url: URL) {
        self.url = url
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Design.pageBackground
        let webView = WKWebView(frame: view.bounds, configuration: WebEngine.shared.makeConfiguration(isPrivate: false))
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isOpaque = false
        webView.backgroundColor = Design.pageBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsLinkPreview = false
        webView.isUserInteractionEnabled = false
        view.addSubview(webView)
        webView.load(URLRequest(url: url))
        self.webView = webView
    }

    /// A phone-shaped preview: the window's width, about two thirds of its height.
    func fit(in bounds: CGRect) {
        let width = min(bounds.width, 440)
        preferredContentSize = CGSize(width: width, height: min(bounds.height * 0.66, width * 1.5))
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard presentingViewController == nil, parent == nil else { return }
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
    }
}
