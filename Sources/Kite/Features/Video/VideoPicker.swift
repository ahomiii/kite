import AppKit
import WebKit

extension BrowserWindowController {
    func downloadVideo() {
        guard VideoDownloadPrefs.enabled, let window, window.attachedSheet == nil, let tab = model.selectedTab, let web = tab.webView,
              let page = web.url, VideoSource.webURL(page) else { return }
        VideoPicker(page: page, web: web, model: model, controller: self, cache: tab.videoInspection).show(in: window)
    }

    func prewarmVideoDownload() {
        if VideoDownloadPrefs.enabled, let tab = model.selectedTab { tab.videoInspection.prewarm(tab: tab) }
    }
}

/// Persisted user choices for Download video so the picker keeps the user's
/// preferred contents, quality, and format across downloads until changed.
@MainActor
enum VideoDownloadPrefs {
    static let enabledKey = "videoDownloadsEnabled"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static var showButton: Bool { enabled && UserDefaults.standard.bool(forKey: "showVideoDownloadButton") }

    private static let tracksKey = "videoDownloadTracks"
    private static let videoFormatKey = "videoDownloadVideoFormat"
    private static let audioFormatKey = "videoDownloadAudioFormat"
    private static let videoQualityKey = "videoDownloadVideoQuality"
    private static let audioQualityKey = "videoDownloadAudioQuality"

    static var tracks: VideoTracks {
        get { UserDefaults.standard.string(forKey: tracksKey).flatMap(VideoTracks.init(rawValue:)) ?? .both }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: tracksKey) }
    }

    static func format(for tracks: VideoTracks) -> VideoFormat {
        let key = tracks == .audio ? audioFormatKey : videoFormatKey
        let choices = VideoFormat.choices(for: tracks)
        guard let raw = UserDefaults.standard.string(forKey: key),
              let parsed = VideoFormat(rawValue: raw), choices.contains(parsed) else { return .automatic }
        return parsed
    }

    static func setFormat(_ format: VideoFormat, for tracks: VideoTracks) {
        let key = tracks == .audio ? audioFormatKey : videoFormatKey
        UserDefaults.standard.set(format.rawValue, forKey: key)
    }

    /// 0 = Highest available; positive values = target height (p) or audio bitrate (kb/s).
    static func quality(for tracks: VideoTracks) -> Int {
        let key = tracks == .audio ? audioQualityKey : videoQualityKey
        return max(0, UserDefaults.standard.integer(forKey: key))
    }

    static func setQuality(_ value: Int, for tracks: VideoTracks) {
        let key = tracks == .audio ? audioQualityKey : videoQualityKey
        UserDefaults.standard.set(max(0, value), forKey: key)
    }

    static func reset() {
        let d = UserDefaults.standard
        for key in [tracksKey, videoFormatKey, audioFormatKey, videoQualityKey, audioQualityKey] {
            d.removeObject(forKey: key)
        }
    }
}

@MainActor
private final class VideoPicker: NSObject {
    private let page: URL
    private let web: WKWebView
    private let document: UUID
    private let cache: VideoInspectionCache
    private let model: BrowserModel
    private weak var controller: BrowserWindowController?
    private let alert = NSAlert()
    private var submit: NSButton!
    private let video = NSPopUpButton(), tracks = NSPopUpButton(), quality = NSPopUpButton(), format = NSPopUpButton()
    private let sizeLabel = NSTextField(labelWithString: "Calculating…")
    private let status = NSTextField(wrappingLabelWithString: "")
    private var inspection: Task<Void, Never>?
    private var previewAsset: VideoAsset?
    private var cookies = ""
    private var httpCookies: [HTTPCookie] = []
    private var desiredTracks = VideoDownloadPrefs.tracks
    private var desiredVideoFormat = VideoDownloadPrefs.format(for: .both)
    private var desiredAudioFormat = VideoDownloadPrefs.format(for: .audio)
    private var desiredVideoQuality = VideoDownloadPrefs.quality(for: .both)
    private var desiredAudioQuality = VideoDownloadPrefs.quality(for: .audio)
    private struct Choice {
        let source: VideoSource
        var asset: VideoAsset?
    }
    private var choices: [Choice] = []
    private var closeObserver: NSObjectProtocol?

    init(page: URL, web: WKWebView, model: BrowserModel, controller: BrowserWindowController, cache: VideoInspectionCache) {
        self.document = cache.document
        self.cache = cache
        self.page = page
        self.web = web
        self.model = model
        self.controller = controller
    }

    private var selected: VideoAsset? {
        let index = video.indexOfSelectedItem
        return choices.indices.contains(index) ? choices[index].asset : nil
    }
    private var selectedTracks: VideoTracks { VideoTracks(rawValue: tracks.titleOfSelectedItem ?? "") ?? .both }
    private var selectedQuality: Int? { quality.selectedItem?.representedObject as? Int }
    private var selectedFormat: VideoFormat { VideoFormat(rawValue: format.titleOfSelectedItem ?? "") ?? .automatic }

    private func desiredFormat(for mode: VideoTracks) -> VideoFormat {
        mode == .audio ? desiredAudioFormat : desiredVideoFormat
    }

    private func desiredQuality(for mode: VideoTracks) -> Int {
        mode == .audio ? desiredAudioQuality : desiredVideoQuality
    }

    func show(in window: NSWindow) {
        alert.messageText = "Download video"
        alert.informativeText = "Choose what to save to Downloads."
        submit = alert.addButton(withTitle: "Download")
        submit.isEnabled = false
        alert.addButton(withTitle: "Cancel")
        for mode in VideoTracks.allCases { tracks.addItem(withTitle: mode.rawValue) }
        tracks.selectItem(withTitle: desiredTracks.rawValue)
        quality.addItem(withTitle: "Highest available")
        loadFormatChoices(for: desiredTracks)
        let provisionalTitle = VideoSource.cleanTitle(web.title, host: page.host) ?? "Finding videos…"
        video.addItem(withTitle: provisionalTitle)
        video.target = self; video.action = #selector(selectVideo)
        tracks.target = self; tracks.action = #selector(userSelectedTracks)
        quality.target = self; quality.action = #selector(userSelectedQuality)
        format.target = self; format.action = #selector(userSelectedFormat)

        let grid = NSGridView()
        for (label, popup) in [("Video", video), ("Contents", tracks), ("Quality", quality), ("Format", format)] {
            let text = NSTextField(labelWithString: label)
            popup.setAccessibilityLabel(label)
            popup.isEnabled = popup === tracks || popup === format
            popup.lineBreakMode = .byTruncatingTail
            grid.addRow(with: [text, popup])
            popup.widthAnchor.constraint(equalToConstant: 276).isActive = true
        }
        let sizeCaption = NSTextField(labelWithString: "Estimated size")
        sizeLabel.setAccessibilityLabel("Estimated size")
        sizeLabel.textColor = .secondaryLabelColor
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        grid.addRow(with: [sizeCaption, sizeLabel])
        grid.rowSpacing = 8; grid.columnSpacing = 12; grid.rowAlignment = .firstBaseline

        status.setAccessibilityLabel("Video status")
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.preferredMaxLayoutWidth = 370
        status.stringValue = "Looking for videos on this page…"
        let stack = NSStackView(views: [grid, status])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 12
        stack.frame = NSRect(x: 0, y: 0, width: 382, height: 206)
        stack.distribution = .gravityAreas
        if let preview = cache.prepared(for: page) {
            previewAsset = preview.asset
            choices = [Choice(source: preview.source)]
            reloadVideos(select: 0, previewTitle: preview.asset.title)
            applyTracksSelection()
        }
        alert.accessoryView = stack
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, window.attachedSheet === self.alert.window else { return }
                window.endSheet(self.alert.window, returnCode: .alertSecondButtonReturn)
            }
        }
        alert.beginSheetModal(for: window) { [self] response in
            inspection?.cancel()
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            if response == .alertFirstButtonReturn { saveSelection() }
        }
        inspection = Task {
            do {
                // Run DOM discovery and cookie lookup concurrently so video names appear immediately.
                async let sourcesTask = VideoSource.onPage(web, page: page)
                async let cookiesTask = VideoTransfer.pageCookies(web, page: page)
                let sources = try await sourcesTask
                try Task.checkCancellation()
                let stored = await cookiesTask
                try Task.checkCancellation()
                guard cache.document == document, web.url == page else { throw VideoError("The page changed. Open Download video again.") }
                httpCookies = stored
                cookies = VideoTransfer.cookieJar(page: page, cookies: stored)
                let previous = choices.first?.source
                let matchesPreview = sources.first.map { source in
                    !source.protected && !source.live && (previous?.title == nil || source.title == previous?.title) &&
                    source.frameURL == previous?.frameURL && source.locations == previous?.locations
                } ?? false
                let preview = matchesPreview ? previewAsset : nil
                choices = sources.map { Choice(source: $0) }
                reloadVideos(select: 0)
                inspectSelection(preview: preview)
            } catch {
                if !Task.isCancelled {
                    sizeLabel.stringValue = "—"
                    tracks.isEnabled = false; quality.isEnabled = false; format.isEnabled = false
                    status.stringValue = error.localizedDescription
                }
            }
        }
    }

    private func saveSelection() {
        guard submit.isEnabled, cache.document == document, web.url == page,
              model.selectedTab?.webView === web, let asset = selected else { return }
        let chosenTracks = selectedTracks
        let chosenQuality = selectedQuality
        let chosenFormat = selectedFormat
        let index = video.indexOfSelectedItem
        let chosenSource = choices.indices.contains(index) ? choices[index].source : nil
        let jar = chosenSource.map { VideoTransfer.cookieJar(pages: $0.cookieContextURLs(page: page), cookies: httpCookies) } ?? cookies
        DownloadManager.shared.saveVideo(asset, tracks: chosenTracks, quality: chosenQuality,
                                         format: chosenFormat, page: page, cookies: jar,
                                         httpCookies: httpCookies, referer: chosenSource?.frameURL,
                                         model: model, hostWindow: controller?.window)
        if !AppDelegate.isBackground, let controller {
            (controller.chrome as? BraveChrome)?.toolbar.showDownloadsBubbleIfHidden()
            (controller.chrome as? ArcChrome)?.showOverlay()
        }
    }

    private func persistPreferences(tracks: VideoTracks? = nil, quality: Int?? = nil, format: VideoFormat? = nil) {
        guard !model.isPrivate else { return }
        if let tracks { VideoDownloadPrefs.tracks = tracks }
        let mode = tracks ?? selectedTracks
        if let quality {
            VideoDownloadPrefs.setQuality(quality ?? 0, for: mode)
        }
        if let format {
            VideoDownloadPrefs.setFormat(format, for: mode)
        }
    }

    private func reloadVideos(select index: Int, previewTitle: String? = nil) {
        video.removeAllItems()
        for (i, choice) in choices.enumerated() {
            let title = choice.asset?.title ?? (i == index ? previewTitle : nil) ?? choice.source.title ?? page.host ?? "Video"
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            if choice.source.publishedLink == true || choice.source.embedPlaceholder == true, let host = choice.source.locations.first?.url.host {
                item.toolTip = host
                if host != page.host { item.title += " (" + host + ")" }
            }
            if video.itemTitles.contains(item.title) { item.title += " (\(i + 1))" }
            video.menu?.addItem(item)
        }
        video.selectItem(at: index)
        video.isEnabled = choices.count > 1
    }

    @objc private func selectVideo() { inspectSelection(preview: nil) }

    private func inspectSelection(preview: VideoAsset?) {
        inspection?.cancel()
        previewAsset = preview
        let index = video.indexOfSelectedItem
        guard choices.indices.contains(index) else { return }
        tracks.selectItem(withTitle: desiredTracks.rawValue)
        if selected != nil { applyTracksSelection(); return }
        if preview != nil {
            applyTracksSelection()
        } else {
            tracks.isEnabled = true
            for item in tracks.itemArray { item.isEnabled = true }
            loadFormatChoices(for: desiredTracks)
            quality.isEnabled = false
            submit.isEnabled = false
            quality.removeAllItems(); quality.addItem(withTitle: "Highest available")
            sizeLabel.stringValue = "Calculating…"
            status.stringValue = "Checking available qualities…"
        }
        let source = choices[index].source
        let sourceCookies = VideoTransfer.cookieJar(pages: source.cookieContextURLs(page: page), cookies: httpCookies)
        let rawCookies = httpCookies
        inspection = Task {
            do {
                let assets = try await cache.inspect(
                    source: source, page: page, cookies: sourceCookies, httpCookies: rawCookies
                )
                try Task.checkCancellation()
                guard cache.document == document, web.url == page else { throw VideoError("The page changed. Open Download video again.") }
                previewAsset = nil
                choices.replaceSubrange(index...index, with: assets.map { Choice(source: source, asset: $0) })
                reloadVideos(select: index)
                applyTracksSelection()
            } catch {
                if !Task.isCancelled {
                    previewAsset = nil
                    tracks.isEnabled = false; quality.isEnabled = false; format.isEnabled = false
                    sizeLabel.stringValue = "—"
                    status.stringValue = error.localizedDescription
                }
            }
        }
    }

    @objc private func userSelectedTracks() {
        desiredTracks = selectedTracks
        persistPreferences(tracks: desiredTracks)
        if selected == nil && previewAsset == nil { loadFormatChoices(for: desiredTracks) }
        else { applyTracksSelection() }
    }

    @objc private func userSelectedQuality() {
        let mode = selectedTracks
        let value = selectedQuality ?? 0
        if mode == .audio { desiredAudioQuality = value } else { desiredVideoQuality = value }
        persistPreferences(quality: selectedQuality)
        updateSizeAndNote()
    }

    @objc private func userSelectedFormat() {
        let mode = selectedTracks
        let chosen = selectedFormat
        if mode == .audio { desiredAudioFormat = chosen } else { desiredVideoFormat = chosen }
        persistPreferences(format: chosen)
        updateSizeAndNote()
    }

    private func loadFormatChoices(for mode: VideoTracks) {
        let preferredFormat = desiredFormat(for: mode)
        format.removeAllItems()
        for option in VideoFormat.choices(for: mode) { format.addItem(withTitle: option.rawValue) }
        if format.itemTitles.contains(preferredFormat.rawValue) {
            format.selectItem(withTitle: preferredFormat.rawValue)
        }
        format.isEnabled = true
    }

    private func applyTracksSelection() {
        guard let asset = selected ?? previewAsset else { return }
        tracks.isEnabled = true
        tracks.autoenablesItems = false
        for (index, mode) in VideoTracks.allCases.enumerated() {
            tracks.item(at: index)?.isEnabled = asset.bestVariant(for: mode, quality: nil) != nil
        }
        if tracks.selectedItem?.isEnabled == false {
            tracks.selectItem(at: tracks.itemArray.firstIndex(where: { $0.isEnabled }) ?? 0)
        }
        let mode = selectedTracks
        loadFormatChoices(for: mode)

        let values = asset.qualities(for: mode)
        quality.removeAllItems()
        quality.addItem(withTitle: values.first.map { "Highest available (\($0)\(mode == .audio ? " kb/s" : "p"))" } ?? "Original quality")
        for value in values {
            quality.addItem(withTitle: "\(value)\(mode == .audio ? " kb/s" : "p")")
            quality.lastItem?.representedObject = value
        }
        let targetQuality = desiredQuality(for: mode)
        if targetQuality > 0 {
            if let exactIndex = quality.itemArray.firstIndex(where: { ($0.representedObject as? Int) == targetQuality }) {
                quality.selectItem(at: exactIndex)
            } else if let lower = values.first(where: { $0 <= targetQuality }),
                      let lowerIndex = quality.itemArray.firstIndex(where: { ($0.representedObject as? Int) == lower }) {
                // Target resolution isn't on this video; pick the nearest lower quality without overwriting the saved target.
                quality.selectItem(at: lowerIndex)
            } else {
                quality.selectItem(at: 0)
            }
        } else {
            quality.selectItem(at: 0)
        }
        quality.isEnabled = !values.isEmpty
        updateSizeAndNote()
        submit.isEnabled = selected != nil && asset.bestVariant(for: mode, quality: nil) != nil
    }

    private func updateSizeAndNote() {
        guard let asset = selected ?? previewAsset else { return }
        let mode = selectedTracks
        let chosenQuality = selectedQuality
        let chosenFormat = selectedFormat
        if let est = asset.estimatedSize(for: mode, quality: chosenQuality, format: chosenFormat), est.bytes > 0 {
            let text = DownloadText.bytes.string(fromByteCount: est.bytes)
            sizeLabel.stringValue = est.exact ? text : "~\(text)"
            sizeLabel.textColor = .labelColor
        } else {
            sizeLabel.stringValue = "Size unavailable"
            sizeLabel.textColor = .secondaryLabelColor
        }
        if !asset.variants.contains(where: { $0.hasAudio }) {
            status.stringValue = "This source has no sound track."
        } else if chosenFormat == .automatic {
            status.stringValue = "Automatic preserves the source quality."
        } else if let variant = asset.bestVariant(for: mode, quality: chosenQuality) {
            let pair = variant.selectedStreams(for: mode, quality: chosenQuality, format: chosenFormat)
            let vCodec = pair.video?.vcodec ?? ""
            let aCodec = pair.audio?.acodec ?? pair.video?.acodec ?? ""
            if chosenFormat.needsTranscode(tracks: mode, video: vCodec, audio: aCodec) {
                status.stringValue = "Kite will convert incompatible tracks to \(chosenFormat.rawValue)."
            } else {
                status.stringValue = "Saves directly as \(chosenFormat.rawValue) at original quality."
            }
        } else {
            status.stringValue = "Kite converts tracks when the chosen format requires it."
        }
    }
}
