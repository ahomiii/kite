import UIKit
import WebKit

/// Safari's link and image menus (touch and hold): open in a new / background / private
/// tab or a new window (iPad), download the linked file, add to Reading List, copy,
/// share; for images save to Photos, copy, share. Tapping the lifted link opens it in
/// the tab (TabWebDelegate's willCommit).
@MainActor
enum ContextMenus {
    static func install() {
        WebHooks.shared.contextMenu = { tab, info in configuration(for: tab, element: Element(info)) }
    }

    /// What was pressed. The image is read through WebKit's `_activatedElementInfo`
    /// (SPI; the public element info has only the link).
    struct Element {
        var link: URL?
        var imageURL: URL?
        var image: UIImage?

        init(link: URL?, imageURL: URL? = nil, image: UIImage? = nil) {
            self.link = link
            self.imageURL = imageURL
            self.image = image
        }

        @MainActor init(_ info: WKContextMenuElementInfo) {
            link = info.linkURL
            let key = "_activatedElementInfo"
            guard info.responds(to: NSSelectorFromString(key)), let activated = info.value(forKey: key) as? NSObject else { return }
            if activated.responds(to: NSSelectorFromString("imageURL")) { imageURL = activated.value(forKey: "imageURL") as? URL }
            if activated.responds(to: NSSelectorFromString("image")) { image = activated.value(forKey: "image") as? UIImage }
            if link == nil, activated.responds(to: NSSelectorFromString("URL")) {
                let url = activated.value(forKey: "URL") as? URL
                if url != imageURL { link = url }
            }
        }

        var hasImage: Bool { image != nil || imageURL != nil }
    }

    static func configuration(for tab: Tab, element: Element) -> UIContextMenuConfiguration? {
        guard element.link != nil || element.hasImage else { return nil }
        // No preview provider: WebKit lifts the pressed link or image (no extra web
        // content process per touch and hold).
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak tab] _ in
            guard let tab else { return nil }
            return UIMenu(title: element.link.map(menuTitle) ?? "", children: menuElements(for: tab, element: element))
        }
    }

    /// The link as the menu's header (no scheme, like Safari).
    static func menuTitle(_ url: URL) -> String {
        var text = url.absoluteString
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        return text
    }

    static var supportsWindows: Bool {
        UIApplication.shared.supportsMultipleScenes && UIDevice.current.userInterfaceIdiom == .pad
    }

    static func menuElements(for tab: Tab, element: Element) -> [UIMenuElement] {
        var groups: [[UIMenuElement]] = []
        weak let tab = tab
        if let link = element.link {
            let web = link.scheme == "http" || link.scheme == "https"
            var open: [UIMenuElement] = []
            if web || link.scheme == "data" || link.scheme == "blob" {
                open.append(action("Open in New Tab", "plus.square.on.square", id: "link.newTab") {
                    guard let tab, let store = tab.store else { return }
                    store.open(link, isPrivate: tab.isPrivate, select: true, afterCurrent: true, opener: tab)
                })
                open.append(action("Open in Background", "square.on.square.dashed", id: "link.background") {
                    guard let tab, let store = tab.store else { return }
                    store.open(link, isPrivate: tab.isPrivate, select: false, afterCurrent: true, opener: tab)
                    Toast.show("Opened in Background", symbol: "square.on.square", in: tab.browser, duration: 1.4)
                })
                if !(tab?.isPrivate ?? true) {
                    open.append(action("Open in New Private Tab", "hand.raised", id: "link.privateTab") {
                        guard let tab, let store = tab.store else { return }
                        store.open(link, isPrivate: true, select: true)
                    })
                }
                if web, supportsWindows {
                    open.append(action("Open in New Window", "macwindow.badge.plus", id: "link.newWindow") {
                        openInNewWindow(link, from: tab?.browser)
                    })
                }
            }
            if !open.isEmpty { groups.append(open) }
            var save: [UIMenuElement] = []
            if web || link.scheme == "data" || link.scheme == "blob" {
                save.append(action("Download Linked File", "arrow.down.circle", id: "link.download") {
                    if let tab { Downloads.shared.start(link, in: tab) }
                })
            }
            if web {
                save.append(action("Add to Reading List", "eyeglasses", id: "link.readingList") {
                    DataSources.addToReadingList("", link)
                    Toast.show("Added to Reading List", symbol: "eyeglasses", in: tab?.browser, duration: 1.6)
                })
            }
            save.append(action("Copy Link", "link", id: "link.copy") { UIPasteboard.general.url = link })
            save.append(action("Share…", "square.and.arrow.up", id: "link.share") {
                guard let browser = tab?.browser else { return }
                let controller = UIActivityViewController(activityItems: [link], applicationActivities: nil)
                browser.presentPanel(controller, from: nil)
            })
            groups.append(save)
        }
        if element.hasImage {
            var image: [UIMenuElement] = []
            image.append(action("Save to Photos", "square.and.arrow.down", id: "image.save") {
                loadImage(element) { picture in
                    guard let picture else { return }
                    UIImageWriteToSavedPhotosAlbum(picture, nil, nil, nil)
                    Toast.show("Saved to Photos", symbol: "photo", in: tab?.browser, duration: 1.6)
                }
            })
            image.append(action("Copy Image", "doc.on.doc", id: "image.copy") {
                loadImage(element) { picture in if let picture { UIPasteboard.general.image = picture } }
            })
            image.append(action("Share Image…", "square.and.arrow.up", id: "image.share") {
                loadImage(element) { picture in
                    guard let picture, let browser = tab?.browser else { return }
                    browser.presentPanel(UIActivityViewController(activityItems: [picture], applicationActivities: nil), from: nil)
                }
            })
            if element.link == nil, let url = element.imageURL, url.scheme == "http" || url.scheme == "https" {
                image.append(action("Open Image in New Tab", "photo.on.rectangle", id: "image.newTab") {
                    guard let tab, let store = tab.store else { return }
                    store.open(url, isPrivate: tab.isPrivate, select: true, afterCurrent: true, opener: tab)
                })
            }
            groups.append(image)
        }
        return groups.map { UIMenu(options: .displayInline, children: $0) }
    }

    private static func action(_ title: String, _ symbol: String, id: String, _ run: @escaping @MainActor () -> Void) -> UIAction {
        let action = UIAction(title: title, image: UIImage(systemName: symbol)) { _ in run() }
        action.accessibilityIdentifier = id
        return action
    }

    /// The full image (downloaded from its URL), else the one WebKit had on screen.
    static func loadImage(_ element: Element, completion: @escaping @MainActor (UIImage?) -> Void) {
        guard let url = element.imageURL, ["http", "https", "data"].contains(url.scheme ?? "") else {
            completion(element.image); return
        }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            let image = data.flatMap(UIImage.init(data:))
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(image ?? element.image) } }
        }.resume()
    }

    /// iPad: the link in a new window (scene); SceneDelegate opens the activity's URL.
    static func openInNewWindow(_ url: URL, from browser: BrowserViewController?) {
        let activity = NSUserActivity(activityType: Handoff.openWindowType)
        activity.webpageURL = url
        let options = UIScene.ActivationRequestOptions()
        options.requestingScene = browser?.view.window?.windowScene
        UIApplication.shared.requestSceneSessionActivation(nil, userActivity: activity, options: options)
    }
}
