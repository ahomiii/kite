import UIKit
import WebKit

/// Camera, microphone, location and motion & orientation, per site (Safari's Settings ▸
/// Websites: Ask / Deny / Allow). A remembered decision answers at once; otherwise Kite's
/// prompt names the site and offers Allow / Don't Allow with "Remember for this site".
/// Private tabs ask the same way but never write to disk (SiteValues).
@MainActor
enum SitePermissions {
    enum Kind: String, CaseIterable, Codable {
        case camera, microphone, location, motion

        var title: String {
            switch self {
            case .camera: "Camera"
            case .microphone: "Microphone"
            case .location: "Location"
            case .motion: "Motion & Orientation"
            }
        }
        /// "…would like to use your camera"
        var request: String {
            switch self {
            case .camera: "use your camera"
            case .microphone: "use your microphone"
            case .location: "use your current location"
            case .motion: "access motion and orientation"
            }
        }
        var symbol: String {
            switch self {
            case .camera: "video.fill"
            case .microphone: "mic.fill"
            case .location: "location.fill"
            case .motion: "gyroscope"
            }
        }
    }

    enum Decision: String, Codable, CaseIterable {
        case ask, deny, allow
        var title: String {
            switch self {
            case .ask: "Ask"
            case .deny: "Deny"
            case .allow: "Allow"
            }
        }
    }

    /// One store per kind: site → decision (no entry: ask).
    static let stores: [Kind: SiteValues<Decision>] = Dictionary(uniqueKeysWithValues: Kind.allCases.map {
        ($0, SiteValues<Decision>("kite.permission.\($0.rawValue)"))
    })

    static func decision(_ kind: Kind, site: String, isPrivate: Bool) -> Decision {
        stores[kind]?.value(for: site, isPrivate: isPrivate) ?? .ask
    }

    static func set(_ decision: Decision, _ kind: Kind, site: String, isPrivate: Bool) {
        stores[kind]?.set(decision == .ask ? nil : decision, for: site, isPrivate: isPrivate)
    }

    /// Sites with any saved decision, sorted.
    static var sites: [String] {
        Set(stores.values.flatMap { $0.saved.keys }).sorted()
    }

    /// The key of a security origin: its host without "www.".
    static func site(_ origin: WKSecurityOrigin) -> String {
        var host = origin.host.lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host.isEmpty ? origin.protocol : host
    }

    static func kinds(for type: WKMediaCaptureType) -> [Kind] {
        switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        case .cameraAndMicrophone: [.camera, .microphone]
        @unknown default: [.camera, .microphone]
        }
    }

    // MARK: Install

    static func install() {
        WebHooks.shared.mediaPermission = { tab, origin, type in
            await request(kinds(for: type), site: site(origin), tab: tab) ? .grant : .deny
        }
        PageMenu.register(order: 150) { tab, _ in menu(for: tab) }
        SettingsRegistry.register(order: SettingsRegistry.Order.websites) { settingsSection() }
    }

    // MARK: Requests

    /// Answers a site's request: the remembered decisions, else the prompt.
    static func request(_ kinds: [Kind], site: String, tab: Tab) async -> Bool {
        let remembered = kinds.map { decision($0, site: site, isPrivate: tab.isPrivate) }
        if remembered.contains(.deny) { return false }
        if remembered.allSatisfy({ $0 == .allow }) { return true }
        guard let browser = tab.browser, browser.store.selected === tab else { return false }
        let (allow, remember) = await PermissionPrompt.ask(kinds, site: site, in: browser)
        if remember {
            for kind in kinds { set(allow ? .allow : .deny, kind, site: site, isPrivate: tab.isPrivate) }
        }
        return allow
    }

    // MARK: Page menu ("Website Settings")

    private static func menu(for tab: Tab) -> [UIMenuElement] {
        guard let site = SiteKey.host(tab.url) else { return [] }
        let rows = Kind.allCases.map { kind -> UIMenuElement in
            let current = decision(kind, site: site, isPrivate: tab.isPrivate)
            let options = Decision.allCases.map { option in
                UIAction(title: option.title, state: option == current ? .on : .off) { [weak tab] _ in
                    set(option, kind, site: site, isPrivate: tab?.isPrivate ?? false)
                }
            }
            return UIMenu(title: kind.title, subtitle: current.title, image: UIImage(systemName: kind.symbol), children: options)
        }
        let menu = UIMenu(title: "Website Settings", subtitle: site, image: UIImage(systemName: "gearshape"), children: rows)
        return [menu]
    }

    // MARK: Settings

    /// Settings ▸ Settings for Websites, in Safari's order: Page Zoom, Request Desktop Website
    /// (on iPad with the default under it), Reader, then the permissions.
    private static func settingsSection() -> SettingsRegistry.Section {
        var rows: [SettingsRegistry.Row] = []
        rows.append(.link(title: "Page Zoom", symbol: "textformat.size", detail: {
            PageZoom.values.saved.isEmpty ? nil : "\(PageZoom.values.saved.count)"
        }, open: {
            SiteValuesViewController(title: "Page Zoom", options: PageZoom.steps.map(PageZoom.percent),
                                     entries: { PageZoom.values.saved.mapValues { zoom in PageZoom.steps.firstIndex { abs($0 - zoom) < 0.001 } ?? 3 } },
                                     set: { site, index in PageZoom.values.set(PageZoom.steps[index] == 1 ? nil : PageZoom.steps[index], for: site) },
                                     remove: { site in PageZoom.values.set(nil, for: site) })
        }))
        rows.append(.link(title: "Request Desktop Website", symbol: "desktopcomputer", detail: {
            DesktopSite.values.saved.isEmpty ? nil : "\(DesktopSite.values.saved.count)"
        }, open: {
            SiteValuesViewController(title: "Desktop Website", options: ["Mobile", "Desktop"],
                                     entries: { DesktopSite.values.saved.mapValues { $0 ? 1 : 0 } },
                                     set: { site, index in DesktopSite.values.set(index == 1, for: site) },
                                     remove: { site in DesktopSite.values.set(nil, for: site) })
        }))
        if GeneralSettings.isPad {
            let prefs = Preferences.shared
            rows.append(.toggle(title: "Desktop Websites by Default", symbol: "macwindow",
                                get: { prefs.requestDesktopOnIPad }, set: { prefs.requestDesktopOnIPad = $0 }))
        }
        rows.append(.link(title: "Reader", symbol: "doc.plaintext", detail: {
            Reader.automatic.saved.isEmpty ? nil : "\(Reader.automatic.saved.count)"
        }, open: {
            SiteValuesViewController(title: "Reader", options: ["Off", "On"],
                                     entries: { Reader.automatic.saved.mapValues { $0 ? 1 : 0 } },
                                     set: { site, index in Reader.automatic.set(index == 1 ? true : nil, for: site) },
                                     remove: { site in Reader.automatic.set(nil, for: site) })
        }))
        rows += Kind.allCases.map { kind in
            .link(title: kind.title, symbol: kind.symbol, detail: {
                let count = stores[kind]?.saved.count ?? 0
                return count == 0 ? nil : "\(count)"
            }, open: {
                SiteValuesViewController(title: kind.title, options: Decision.allCases.map(\.title),
                                         entries: { (stores[kind]?.saved ?? [:]).mapValues { Decision.allCases.firstIndex(of: $0) ?? 0 } },
                                         set: { site, index in set(Decision.allCases[index], kind, site: site, isPrivate: false) },
                                         remove: { site in set(.ask, kind, site: site, isPrivate: false) })
            })
        }
        if !sites.isEmpty {
            rows.append(.action(title: "Reset All Permissions", symbol: "arrow.counterclockwise", destructive: true) { controller in
                confirmReset(from: controller)
            })
        }
        return SettingsRegistry.Section(title: "Settings for Websites", footer: nil, rows: rows)
    }

    /// The Mac's "Reset all permissions": every site asks again (camera, microphone,
    /// location, motion; private decisions too).
    static func resetAll() {
        for store in stores.values {
            store.removeAll()
            store.forgetPrivate()
        }
    }

    private static func confirmReset(from controller: UIViewController) {
        let alert = UIAlertController(title: "Reset All Permissions?",
                                      message: "Websites will ask again before using your camera, microphone, location or motion.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Reset", style: .destructive) { _ in
            resetAll()
            // Settings rebuilds its rows (the reset row goes).
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil, userInfo: ["key": "sitePermissions"])
        })
        controller.present(alert, animated: true)
    }
}

// MARK: - Geolocation and motion (WKUIDelegate)

extension TabWebDelegate {
    /// WebKit SPI (WKUIDelegatePrivate): without it WebKit shows its own prompt naming the app.
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func _webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
                  initiatedBy frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let tab = self.tab
        Task { @MainActor in
            decisionHandler(await SitePermissions.request([.location], site: SitePermissions.site(origin), tab: tab) ? .grant : .deny)
        }
    }

    /// Older form of the same SPI.
    @objc(_webView:requestGeolocationPermissionForFrame:decisionHandler:)
    func _webView(_ webView: WKWebView, requestGeolocationPermissionFor frame: WKFrameInfo,
                  decisionHandler: @escaping (Bool) -> Void) {
        let tab = self.tab
        Task { @MainActor in
            decisionHandler(await SitePermissions.request([.location], site: SitePermissions.site(frame.securityOrigin), tab: tab))
        }
    }

    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        let tab = self.tab
        Task { @MainActor in
            decisionHandler(await SitePermissions.request([.motion], site: SitePermissions.site(origin), tab: tab) ? .grant : .deny)
        }
    }
}

// MARK: - Prompt

/// Kite's permission prompt: a compact sheet with the site, what it asks for, Allow /
/// Don't Allow and "Remember for this site". One at a time; later requests wait.
@MainActor
final class PermissionPrompt: UIViewController {
    private static var queue: [() -> Void] = []
    private static var showing = false

    /// The user's answer: allowed, and whether to remember it.
    static func ask(_ kinds: [SitePermissions.Kind], site: String, in browser: BrowserViewController) async -> (Bool, Bool) {
        await withCheckedContinuation { continuation in
            let show = {
                let prompt = PermissionPrompt(kinds: kinds, site: site) { allow, remember in
                    continuation.resume(returning: (allow, remember))
                    showing = false
                    if !queue.isEmpty { queue.removeFirst()() }
                }
                showing = true
                prompt.present(in: browser)
            }
            if showing { queue.append(show) } else { show() }
        }
    }

    private let kinds: [SitePermissions.Kind]
    private let site: String
    private var completion: ((Bool, Bool) -> Void)?
    private let remember = UISwitch()
    private let stack = UIStackView()
    private let titleLabel = UILabel()

    /// The content's height (the sheet is as tall as the prompt, no taller): tile, title,
    /// switch row, buttons and the spacing between them.
    func fittingHeight(width: CGFloat) -> CGFloat {
        let textWidth = max(width, 280) - 2 * 16 - 16
        let title = titleLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let row = max(31, Design.font(.subheadline).lineHeight)
        let button = max(50, Design.font(.body).lineHeight + 30)
        return 28 + 64 + 18 + ceil(title) + 18 + row + 26 + button + 16
    }

    init(kinds: [SitePermissions.Kind], site: String, completion: @escaping (Bool, Bool) -> Void) {
        self.kinds = kinds
        self.site = site
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    static func message(_ kinds: [SitePermissions.Kind]) -> String {
        if Set(kinds) == [.camera, .microphone] { return "use your camera and microphone" }
        return kinds.map(\.request).joined(separator: " and ")
    }

    func present(in browser: BrowserViewController) {
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            let width = browser.view.bounds.width
            sheet.detents = [.custom(identifier: .init("permission")) { [weak self] context in
                min(self?.fittingHeight(width: min(width, 500)) ?? 340, context.maximumDetentValue)
            }]
            sheet.prefersGrabberVisible = false
            sheet.preferredCornerRadius = 28
        }
        isModalInPresentation = false
        presentationController?.delegate = self
        browser.presentOnTop(self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.accessibilityIdentifier = "permissionPrompt"

        // The request's symbol on the Kite tile (the icon's slate gradient).
        let tile = GradientTile(symbol: kinds.first?.symbol ?? "hand.raised.fill")

        let title = titleLabel
        title.numberOfLines = 0
        title.textAlignment = .center
        title.adjustsFontForContentSizeCategory = true
        let attributed = NSMutableAttributedString(string: "“\(site)”", attributes: [.font: Design.font(.title3, weight: .bold)])
        attributed.append(NSAttributedString(string: " would like to \(Self.message(kinds))", attributes: [.font: Design.font(.title3, weight: .regular)]))
        title.attributedText = attributed
        title.textColor = Design.textPrimary

        let rememberLabel = UILabel()
        rememberLabel.text = "Remember for this website"
        rememberLabel.font = Design.font(.subheadline)
        rememberLabel.adjustsFontForContentSizeCategory = true
        rememberLabel.textColor = Design.textSecondary
        remember.isOn = true
        remember.onTintColor = Design.accent
        remember.accessibilityLabel = "Remember for this website"
        let rememberRow = UIStackView(arrangedSubviews: [rememberLabel, remember])
        rememberRow.spacing = 12
        rememberRow.alignment = .center

        var allowConfig = UIButton.Configuration.filled()
        allowConfig.title = "Allow"
        allowConfig.baseBackgroundColor = Design.accent
        allowConfig.baseForegroundColor = Design.onAccent
        allowConfig.cornerStyle = .capsule
        allowConfig.buttonSize = .large
        let allow = UIButton(configuration: allowConfig, primaryAction: UIAction { [weak self] _ in self?.finish(true) })
        allow.accessibilityIdentifier = "permission.allow"

        var denyConfig = UIButton.Configuration.gray()
        denyConfig.title = "Don’t Allow"
        denyConfig.baseForegroundColor = Design.textPrimary
        denyConfig.cornerStyle = .capsule
        denyConfig.buttonSize = .large
        let deny = UIButton(configuration: denyConfig, primaryAction: UIAction { [weak self] _ in self?.finish(false) })
        deny.accessibilityIdentifier = "permission.deny"

        let buttons = UIStackView(arrangedSubviews: [deny, allow])
        buttons.spacing = 12
        buttons.distribution = .fillEqually

        [tile, title, rememberRow, buttons].forEach { stack.addArrangedSubview($0) }
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 18
        stack.setCustomSpacing(26, after: rememberRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: 64), tile.heightAnchor.constraint(equalToConstant: 64),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
        ])
    }

    private func finish(_ allow: Bool) {
        let remember = remember.isOn
        let completion = self.completion
        self.completion = nil
        dismiss(animated: true)
        completion?(allow, remember)
    }
}

extension PermissionPrompt: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        // Swiped away: deny this time, remember nothing.
        let completion = self.completion
        self.completion = nil
        completion?(false, false)
    }
}

/// A rounded tile with the Kite icon's white → slate gradient and a symbol on it.
final class GradientTile: UIView {
    private let gradient = CAGradientLayer()

    init(symbol: String) {
        super.init(frame: .zero)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.addSublayer(gradient)
        let image = UIImageView(image: Design.symbol(symbol, size: 26, weight: .semibold))
        image.tintColor = Design.accent
        image.contentMode = .center
        image.translatesAutoresizingMaskIntoConstraints = false
        addSubview(image)
        NSLayoutConstraint.activate([image.centerXAnchor.constraint(equalTo: centerXAnchor), image.centerYAnchor.constraint(equalTo: centerYAnchor)])
        layer.borderWidth = 1
        isAccessibilityElement = false
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: GradientTile, _: UITraitCollection) in self.updateColors() }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateColors() {
        gradient.colors = [Design.backdropTop.resolvedColor(with: traitCollection).cgColor,
                           Design.backdropBottom.resolvedColor(with: traitCollection).cgColor]
        layer.borderColor = Design.tileStroke.resolvedColor(with: traitCollection).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradient.frame = bounds
    }
}

// MARK: - Per-site list (Settings)

/// Settings ▸ a per-site setting: each site with its value (a menu to change it), swipe
/// to remove, Clear All.
@MainActor
final class SiteValuesViewController: UITableViewController {
    private let options: [String]
    private let entries: () -> [String: Int]
    private let setValue: (String, Int) -> Void
    private let remove: (String) -> Void
    private var rows: [(site: String, index: Int)] = []

    init(title: String, options: [String], entries: @escaping () -> [String: Int],
         set: @escaping (String, Int) -> Void, remove: @escaping (String) -> Void) {
        self.options = options
        self.entries = entries
        self.setValue = set
        self.remove = remove
        super.init(style: .insetGrouped)
        self.title = title
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "site")
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Clear All", primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            for row in rows { remove(row.site) }
            reload()
        })
        reload()
    }

    private func reload() {
        rows = entries().map { ($0.key, $0.value) }.sorted { $0.site < $1.site }
        navigationItem.rightBarButtonItem?.isEnabled = !rows.isEmpty
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 1 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        rows.isEmpty ? "No websites yet." : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "site", for: indexPath)
        let row = rows[indexPath.row]
        var content = UIListContentConfiguration.valueCell()
        content.text = row.site
        content.secondaryText = options[min(row.index, options.count - 1)]
        cell.contentConfiguration = content
        let button = UIButton(type: .system)
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: options.enumerated().map { index, title in
            UIAction(title: title, state: index == row.index ? .on : .off) { [weak self] _ in
                self?.setValue(row.site, index)
                self?.reload()
            }
        })
        button.setImage(UIImage(systemName: "chevron.up.chevron.down"), for: .normal)
        button.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
        cell.accessoryView = button
        return cell
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let site = rows[indexPath.row].site
        return UISwipeActionsConfiguration(actions: [UIContextualAction(style: .destructive, title: "Remove") { [weak self] _, _, done in
            self?.remove(site)
            self?.reload()
            done(true)
        }])
    }
}
