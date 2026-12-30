import AppKit

/// Page-action buttons inside Brave's omnibox (left of the Shields separator):
/// reader mode, picture in picture. They share the
/// omnibox's single accessory slot through one container per omnibox.
@MainActor
enum PageActions {
    private static let containers = NSMapTable<BraveOmnibox, PageActionsView>.weakToStrongObjects()
    private static let watched = NSHashTable<BrowserModel>.weakObjects()
    private static var interfaceObserver: NSObjectProtocol?

    /// Start following a window's model (selection, audio) — once per window,
    /// the first time a page in it finishes loading.
    static func watch(_ model: BrowserModel?) {
        guard let model, !watched.contains(model) else { return }
        watched.add(model)
        model.observe { [weak model] event in
            guard let model else { return }
            switch event {
            case .selection, .structure:
                if let tab = model.selectedTab { refresh(for: tab) } else { refreshWindow(of: model) }
            case .tab(let tab, .audio) where tab === model.selectedTab:
                // Players often add their <video> after load: look again when sound starts.
                if tab.isAudible, let webView = tab.webView {
                    FeatureWorld.run("!!document.querySelector('video')", in: webView) { [weak tab] value in
                        guard let tab else { return }
                        TabFeatureState.of(tab).hasVideo = value as? Bool ?? false
                        refresh(for: tab)
                    }
                } else {
                    refresh(for: tab)
                }
            default: break
            }
        }
        if interfaceObserver == nil {
            interfaceObserver = NotificationCenter.default.addObserver(forName: .interfaceDidChange, object: nil, queue: .main) { _ in
                // After every window swapped its chrome.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        for controller in (NSApp.delegate as? AppDelegate)?.windows ?? [] {
                            if let tab = controller.model.selectedTab { refresh(for: tab) }
                        }
                    }
                }
            }
        }
    }

    private static func refreshWindow(of model: BrowserModel) {
        guard let controller = (NSApp.delegate as? AppDelegate)?.windows.first(where: { $0.model === model }),
              let chrome = controller.chrome as? BraveChrome else { return }
        let box = container(for: chrome.toolbar.omnibox)
        box.set(nil, key: "reader")
        box.set(nil, key: "pip")
    }

    /// Updates the buttons if `tab` is the selected tab of a Brave window.
    static func refresh(for tab: Tab) {
        guard let model = tab.owner, model.selectedTab === tab,
              let controller = (NSApp.delegate as? AppDelegate)?.windows.first(where: { $0.model === model }),
              let chrome = controller.chrome as? BraveChrome else { return }
        let box = container(for: chrome.toolbar.omnibox)
        let palette = chrome.palette

        if ReaderMode.isAvailable(tab) {
            let active = ReaderMode.isActive(tab)
            let button = box.button("reader", symbol: "doc.plaintext", label: "Reader mode") { [weak controller] in
                if let tab = controller?.model.selectedTab { ReaderMode.toggle(tab) }
            }
            button.tint = active ? palette.toolbarIconActivated : palette.omniboxIcon
            button.toolTip = active ? "Exit reader mode" : "Reader mode"
            box.set(button, key: "reader")
        } else {
            box.set(nil, key: "reader")
        }

        if tab.isAudible, TabFeatureState.existing(tab)?.hasVideo ?? false {
            let button = box.button("pip", symbol: "pip.enter", label: "Picture in picture") { [weak controller] in
                if let webView = controller?.model.selectedTab?.webView { PictureInPicture.toggle(in: webView) }
            }
            button.tint = palette.omniboxIcon
            box.set(button, key: "pip")
        } else {
            box.set(nil, key: "pip")
        }
    }

    private static func container(for omnibox: BraveOmnibox) -> PageActionsView {
        if let box = containers.object(forKey: omnibox) { return box }
        let box = PageActionsView(omnibox: omnibox)
        // Keep anything another feature put in the slot before us.
        if let existing = omnibox.accessory { box.set(existing, key: "external") }
        containers.setObject(box, forKey: omnibox)
        return box
    }
}

/// Horizontal row of 28 pt page-action views; becomes the omnibox accessory
/// while it has at least one item.
@MainActor
final class PageActionsView: NSView {
    private weak var omnibox: BraveOmnibox?
    private static let order = ["external", "pip", "reader"]
    private var items: [String: NSView] = [:]
    private var buttons: [String: IconButton] = [:]

    init(omnibox: BraveOmnibox) {
        self.omnibox = omnibox
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// A reusable button for `key`.
    func button(_ key: String, symbol: String, label: String, action: @escaping () -> Void) -> IconButton {
        let button = buttons[key] ?? IconButton(symbol: symbol, size: 28, pointSize: 15, label: label)
        button.onClick = action
        buttons[key] = button
        return button
    }

    func set(_ view: NSView?, key: String) {
        if let old = items[key], old !== view { old.removeFromSuperview() }
        items[key] = view
        relayout()
    }

    private func relayout() {
        var x: CGFloat = 0
        for key in Self.order {
            guard let view = items[key] else { continue }
            if view.superview !== self { addSubview(view) }
            let size = view.frame.size == .zero ? NSSize(width: 28, height: 28) : view.frame.size
            view.frame = NSRect(x: x, y: 0, width: size.width, height: size.height)
            x += size.width + 2
        }
        let width = max(0, x - 2)
        frame.size = NSSize(width: width, height: 28)
        guard let omnibox else { return }
        if items.isEmpty {
            if omnibox.accessory === self { omnibox.accessory = nil }
        } else if omnibox.accessory !== self {
            omnibox.accessory = self
        } else {
            omnibox.needsLayout = true
        }
    }
}
