import UIKit
import ImageIO
import PhotosUI
import UniformTypeIdentifiers

// The start page's picture (Kite's landscape, the user's photo, or none), its settings and
// the start page's show/hide switches (Settings ▸ Start Page).

extension Preferences {
    enum StartPageBackground: String, CaseIterable {
        case kite, photo, none

        var title: String {
            switch self {
            case .kite: "Kite"
            case .photo: "Your Photo"
            case .none: "None"
            }
        }
    }

    enum StartPageKey {
        static let background = "startPageBackground"
        static let favorites = "startPageShowFavorites"
        /// The Mac's `NTPSettings.showTopSites` key.
        static let frequent = "ntpShowTopSites"
        static let readingList = "startPageShowReadingList"
        /// Frequently visited sites removed from the start page (`BookmarkStore.key`).
        static let hiddenSites = "startPageHiddenSites"
        static let all = [background, favorites, frequent, readingList, hiddenSites]
    }

    var startPageBackground: StartPageBackground {
        get { StartPageBackground(rawValue: defaults.string(forKey: StartPageKey.background) ?? "") ?? .kite }
        set { set(newValue.rawValue, for: StartPageKey.background) }
    }
    var startPageShowsFavorites: Bool { get { bool(StartPageKey.favorites) } set { set(newValue, for: StartPageKey.favorites) } }
    var startPageShowsFrequent: Bool { get { bool(StartPageKey.frequent) } set { set(newValue, for: StartPageKey.frequent) } }
    var startPageShowsReadingList: Bool { get { bool(StartPageKey.readingList) } set { set(newValue, for: StartPageKey.readingList) } }
    var startPageHiddenSites: [String] {
        get { defaults.stringArray(forKey: StartPageKey.hiddenSites) ?? [] }
        set { set(Array(newValue.suffix(200)), for: StartPageKey.hiddenSites) }
    }
}

@MainActor
enum StartPageFeature {
    static func install() {
        Preferences.shared.defaults.register(defaults: [
            Preferences.StartPageKey.favorites: true,
            Preferences.StartPageKey.frequent: true,
            Preferences.StartPageKey.readingList: true,
        ])
        StartPageWallpaper.observeMemoryWarnings()
        #if DEBUG
        // UI tests: `-KiteStartPagePrivate YES` opens a private tab once the window is up.
        if UserDefaults.standard.bool(forKey: "KiteStartPagePrivate") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { BrowserViewController.all.first?.newTab(focus: false, isPrivate: true) }
        }
        #endif
        let prefs = Preferences.shared
        SettingsRegistry.register(order: SettingsRegistry.Order.startPage) {
            SettingsRegistry.Section(title: "Start Page", footer: nil, rows: [
                .link(title: "Background", symbol: "photo", detail: { prefs.startPageBackground.title },
                      open: { StartPageBackgroundViewController() }),
                .toggle(title: "Favorites", symbol: "star", get: { prefs.startPageShowsFavorites }, set: { prefs.startPageShowsFavorites = $0 }),
                .toggle(title: "Frequently Visited", symbol: "clock", get: { prefs.startPageShowsFrequent }, set: { prefs.startPageShowsFrequent = $0 }),
                .toggle(title: "Reading List", symbol: "eyeglasses", get: { prefs.startPageShowsReadingList }, set: { prefs.startPageShowsReadingList = $0 }),
            ])
        }
    }
}

// MARK: Picture

/// The picture behind the start page, decoded once off the main thread (an ImageIO
/// thumbnail no larger than the screen needs) and shared by every start page of every
/// window as layer contents. Kite's picture is the Mac's (Resources/Pages/welcome-landscape.jpg,
/// bundled at the app's root). Dropped on a memory warning while no start page is on screen.
@MainActor
enum StartPageWallpaper {
    /// Posted when the background setting or the user's photo changes.
    static let didChange = Notification.Name("KiteStartPageWallpaperDidChange")
    /// The landscape's night sky (the Mac's `BraveNewTabPage` background): shown until the
    /// picture has decoded, never a flash of another colour.
    static let nightSky = Design.startPageNightSky

    private(set) static var image: CGImage?
    /// Which picture `image` is.
    private(set) static var imageSource: Preferences.StartPageBackground?
    private static var loading = false
    private static var generation = 0
    private static var waiters: [(CGImage?) -> Void] = []
    /// Start pages alive (any window); `isOnScreen` tells which are showing.
    private static let pages = NSHashTable<StartPageController>.weakObjects()

    static var photoFile: URL { BrowserData.directory.appendingPathComponent("Start Page Background.jpg", isDirectory: false) }
    static var hasPhoto: Bool { FileManager.default.fileExists(atPath: photoFile.path) }

    static var setting: Preferences.StartPageBackground {
        let value = Preferences.shared.startPageBackground
        return value == .photo && !hasPhoto ? .kite : value
    }

    static func crop(for source: Preferences.StartPageBackground?) -> StartPageCrop { source == .photo ? .centered : .kite }

    static func register(_ page: StartPageController) { pages.add(page) }

    /// The current setting's picture (nil for None, or when it can't be decoded).
    static func load(_ completion: @escaping (CGImage?) -> Void) {
        let source = setting
        if source == .none { completion(nil); return }
        if let image, imageSource == source { completion(image); return }
        waiters.append(completion)
        guard !loading else { return }
        loading = true
        let started = generation
        let file = source == .photo ? photoFile : Bundle.main.url(forResource: "welcome-landscape", withExtension: "jpg")
        let maxPixels = screenPixels()
        DispatchQueue.global(qos: .userInitiated).async {
            let decoded = file.flatMap { decode($0, maxPixels: maxPixels) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // The setting changed meanwhile: that change started its own load.
                    guard started == generation else { return }
                    image = decoded
                    imageSource = source
                    loading = false
                    let callbacks = waiters
                    waiters = []
                    callbacks.forEach { $0(decoded) }
                }
            }
        }
    }

    /// The longest side of the largest screen in pixels, at least that of the largest phone
    /// panel (the iPhone Duo's inner display, 2853 px): an aspect-filled picture never needs
    /// more along its long side, one decode serves both of a folding phone's displays, and
    /// the thumbnail decode never upscales a smaller picture (Kite's is 1180 px tall).
    static func screenPixels() -> Int {
        let screens = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }
        let side = screens.map { max($0.nativeBounds.width, $0.nativeBounds.height) }.max() ?? 0
        return Int(min(max(side, 2880), 4096))
    }

    nonisolated static func decode(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    static func setBackground(_ value: Preferences.StartPageBackground) {
        guard Preferences.shared.startPageBackground != value else { return }
        Preferences.shared.startPageBackground = value
        changed()
    }

    private static func changed() {
        generation += 1
        image = nil
        imageSource = nil
        loading = false
        NotificationCenter.default.post(name: didChange, object: nil)
        if !waiters.isEmpty {
            let pending = waiters
            waiters = []
            for waiter in pending { load(waiter) }
        }
    }

    /// The user's photo from the picker: downsampled to the screen and stored as a JPEG in
    /// Application Support (the original may be large or in iCloud). Replies an error.
    static func install(_ provider: NSItemProvider, reply: @escaping @MainActor (String?) -> Void) {
        let destination = photoFile
        let maxPixels = screenPixels()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, error in
            // The file only exists during this call: decode and store it now.
            let failure: String? = {
                guard let url else { return error == nil ? "Kite can’t open this photo." : "Kite couldn’t load this photo." }
                guard let image = decode(url, maxPixels: maxPixels) else { return "Kite can’t open this photo." }
                return write(image, to: destination) ? nil : "Kite couldn’t save this photo."
            }()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if failure == nil {
                        Preferences.shared.startPageBackground = .photo
                        changed()
                    }
                    reply(failure)
                }
            }
        }
    }

    nonisolated static func write(_ image: CGImage, to destination: URL) -> Bool {
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".start-\(UUID().uuidString).jpg")
        guard let output = CGImageDestinationCreateWithURL(temp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { try? FileManager.default.removeItem(at: temp); return false }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: destination)
            }
            return true
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
    }

    static func removePhoto() {
        try? FileManager.default.removeItem(at: photoFile)
        if Preferences.shared.startPageBackground == .photo { Preferences.shared.startPageBackground = .kite }
        changed()
    }

    // MARK: Memory

    static func observeMemoryWarnings() {
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { releaseIfHidden() }
        }
    }

    /// Frees the decoded picture (about 3.7 MB for Kite's, up to ~20 MB for a photo) when no
    /// start page shows it; the next one to appear decodes it again.
    static func releaseIfHidden() {
        let live = pages.allObjects
        guard !live.contains(where: \.isOnScreen) else { return }
        live.forEach { $0.dropPicture() }
        image = nil
        imageSource = nil
    }
}

// MARK: Settings ▸ Start Page ▸ Background

/// Kite's picture, the user's photo (PHPicker: no photo library permission needed) or none.
@MainActor
final class StartPageBackgroundViewController: UITableViewController, PHPickerViewControllerDelegate {
    private var thumbnails: [Preferences.StartPageBackground: UIImage] = [:]
    private var busy = false

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Background"
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        tableView.rowHeight = 64
        loadThumbnails()
    }

    private func loadThumbnails() {
        let kite = Bundle.main.url(forResource: "welcome-landscape", withExtension: "jpg")
        let photo = StartPageWallpaper.hasPhoto ? StartPageWallpaper.photoFile : nil
        let pixels = Int(44 * (view.window?.screen.scale ?? 3))
        DispatchQueue.global(qos: .userInitiated).async {
            let images = [(Preferences.StartPageBackground.kite, kite), (.photo, photo)].compactMap { kind, url in
                url.flatMap { StartPageWallpaper.decode($0, maxPixels: pixels * 2) }.map { (kind, $0) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for (kind, image) in images { self.thumbnails[kind] = UIImage(cgImage: image) }
                    self.tableView.reloadData()
                }
            }
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { StartPageWallpaper.hasPhoto ? 2 : 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? Preferences.StartPageBackground.allCases.count : 2
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
        var content = UIListContentConfiguration.cell()
        cell.accessoryType = .none
        cell.accessoryView = nil
        if indexPath.section == 0 {
            let kind = Preferences.StartPageBackground.allCases[indexPath.row]
            content.text = kind == .photo && !StartPageWallpaper.hasPhoto ? "Choose a Photo…" : kind.title
            content.textProperties.color = kind == .photo && !StartPageWallpaper.hasPhoto ? Design.accent : Design.textPrimary
            content.image = thumbnails[kind] ?? swatch(for: kind)
            content.imageProperties.maximumSize = CGSize(width: 44, height: 44)
            content.imageProperties.reservedLayoutSize = CGSize(width: 44, height: 44)
            content.imageProperties.cornerRadius = 10
            if kind == StartPageWallpaper.setting && !(kind == .photo && busy) { cell.accessoryType = .checkmark }
            if kind == .photo && busy {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            }
        } else {
            content.text = indexPath.row == 0 ? "Choose Another Photo…" : "Remove Photo"
            content.textProperties.color = indexPath.row == 0 ? Design.accent : .systemRed
        }
        cell.contentConfiguration = content
        cell.tintColor = Design.accent
        return cell
    }

    /// The gradient the page shows without a picture (and a placeholder while thumbnails decode).
    private func swatch(for kind: Preferences.StartPageBackground) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 44, height: 44))
        let traits = traitCollection
        return renderer.image { context in
            let colors: [CGColor] = switch kind {
            case .none: [Design.backdropTop.resolvedColor(with: traits).cgColor, Design.backdropBottom.resolvedColor(with: traits).cgColor]
            case .kite: [Design.startPageNightSky.cgColor, Design.startPageNightSky.cgColor]
            case .photo: [Design.fieldFill.resolvedColor(with: traits).cgColor, Design.fieldFill.resolvedColor(with: traits).cgColor]
            }
            let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1])!
            context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 44), options: [])
            if kind == .photo {
                let symbol = Design.symbol("photo.badge.plus", size: 17, weight: .medium)?
                    .withTintColor(Design.accent.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
                symbol?.draw(at: CGPoint(x: (44 - (symbol?.size.width ?? 0)) / 2, y: (44 - (symbol?.size.height ?? 0)) / 2))
            }
            context.cgContext.setStrokeColor(Design.hairline.resolvedColor(with: traits).cgColor)
            context.cgContext.stroke(CGRect(x: 0, y: 0, width: 44, height: 44).insetBy(dx: 0.5, dy: 0.5))
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 1 {
            if indexPath.row == 0 { choosePhoto() } else { removePhoto() }
            return
        }
        let kind = Preferences.StartPageBackground.allCases[indexPath.row]
        if kind == .photo && !StartPageWallpaper.hasPhoto { choosePhoto(); return }
        KiteHaptics.selection()
        StartPageWallpaper.setBackground(kind)
        tableView.reloadData()
    }

    private func choosePhoto() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func removePhoto() {
        StartPageWallpaper.removePhoto()
        thumbnails[.photo] = nil
        tableView.reloadData()
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        MainActor.assumeIsolated {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider, provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { return }
            busy = true
            tableView.reloadData()
            StartPageWallpaper.install(provider) { [weak self] error in
                guard let self else { return }
                self.busy = false
                if let error {
                    let alert = UIAlertController(title: error, message: nil, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default))
                    self.present(alert, animated: true)
                }
                self.loadThumbnails()
                self.tableView.reloadData()
            }
        }
    }
}
