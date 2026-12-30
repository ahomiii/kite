#if DEBUG
import AppKit
import WebKit

/// scripts/video-download-test.sh generates short media fixtures and verifies
/// the actual tracks of every output using a separate ffprobe installation.
@MainActor
enum VideoDownloadSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        if AppDelegate.isTestBackground, AppPaths.isOverridden, let siteList = LaunchArguments.string("KiteVideoSiteProbe") {
            let doDownload = LaunchArguments.bool("KiteVideoSiteDownload")
            Task {
                let passed = await runSiteProbe(app, urls: siteList.split(separator: ",").compactMap { URL(string: String($0)) }, download: doDownload)
                fflush(stdout); exit(passed ? 0 : 1)
            }
            return
        }
        guard AppDelegate.isTestBackground, AppPaths.isOverridden, let fixtures = LaunchArguments.string("KiteVideoTest") else { return }
        Task {
            do {
                try await run(app, fixtures: URL(fileURLWithPath: fixtures))
                print("VIDEO DOWNLOAD SELFTEST passed")
                fflush(stdout); exit(0)
            } catch {
                print("VIDEO DOWNLOAD SELFTEST failed: \(error.localizedDescription)")
                fflush(stdout); exit(1)
            }
        }
    }

    nonisolated private static let lyingTypes = ["application/json", "image/jpeg", "text/plain", "application/octet-stream"]
    nonisolated private static let lyingBodies = [
        "m": "\u{FEFF}#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=160x90\n/90.m3u8\n",
        "d": "<?xml version=\"1.0\"?>\n<!-- a comment -->\n<MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\" type=\"static\"><Period/></MPD>",
        "j": "{\"playlist\":\"#EXTM3U\"}", "h": "<!doctype html><p>MPD</p>", "x": "<?xml version=\"1.0\"?><rss/>", "t": "# a comment, not a playlist"]
    nonisolated private static let mislabelledScript = """
        const bodies = \((try? JSONEncoder().encode(lyingBodies)).map { String(decoding: $0, as: UTF8.self) } ?? "{}");
        const text = bytes => new TextDecoder('utf-8', { ignoreBOM: true }).decode(bytes), headers = { 'X-Player-Token': 'kite-lie' };
        const xhr = (url, type) => new Promise((resolve, reject) => {
          const x = new XMLHttpRequest(); x.open('GET', url); x.responseType = type; x.setRequestHeader('X-Player-Token', 'kite-lie');
          x.onload = () => resolve(x.response); x.onerror = reject; x.send();
        });
        const all = async stream => { const parts = []; const r = stream.getReader(); for (;;) { const { done, value } = await r.read(); if (done) break; parts.push(...value); } return text(new Uint8Array(parts)); };
        const ways = {
          text: async u => (await fetch(u, { headers })).text(),
          arrayBuffer: async u => text(await (await fetch(new Request(u, { headers }))).arrayBuffer()),
          bytes: async u => { const r = await fetch(u, { headers: new Headers(headers) }); return text(r.bytes ? await r.bytes() : await r.arrayBuffer()); },
          blob: async u => { const b = await (await fetch(u, { headers })).blob(); (window.kept ??= []).push(b); return text(await b.arrayBuffer()); },
          clone: async u => { const r = await fetch(u, { headers }); const c = r.clone(); const t = await c.text(); await r.arrayBuffer(); return t; },
          stream: async u => all((await fetch(u, { headers })).body),
          pipe: async u => all((await fetch(u, { headers })).body.pipeThrough(new TransformStream())),
          asked: async u => { const r = await fetch(u, { headers }); return r.body ? r.text() : ''; },
          xhr: u => xhr(u, ''), xhrBuffer: async u => text(await xhr(u, 'arraybuffer')),
        };
        window.finished = (async () => {
          const bare = s => s.replace(/^\\uFEFF/, '');
          for (const body of Object.keys(bodies)) for (let type = 0; type < 4; type++) {
            const got = await ways[location.search.slice(1)]('/item/' + type + '/' + body + '/' + type);
            if (bare(got) !== bare(bodies[body])) return 'changed: ' + type + body + ' ' + got;
          }
          return 'intact';
        })();
        """

    private static func run(_ app: AppDelegate, fixtures: URL) async throws {
        func require(_ value: Bool, _ message: String) throws { if !value { throw VideoError(message) } }
        func wait(_ message: String, _ match: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(35)
            while !match() {
                if Date() > deadline { throw VideoError(message) }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        let html = """
            <video preload="none" title="Demo clip"><source src="/90.mp4" label="90p"><source src="/180.mp4" label="180p"></video>
            <video preload="none" title="Stream" src="/master.m3u8"></video>
            <iframe title="Split tracks" allowfullscreen></iframe>
            <video preload="metadata" title="Page recording" id="recording"></video>
            <video preload="metadata" title="Player file" id="playerFile"></video>
            <script>
            fetch('/player-file').then(r => r.blob()).then(b => document.getElementById('playerFile').srcObject = b);
            document.querySelector('iframe').src = location.origin.replace('127.0.0.1', 'localhost') + '/embed';
            fetch('/90.mp4').then(r => r.blob()).then(b => recording.src = URL.createObjectURL(b));
            </script>
            <video preload="none" title="Unavailable" src="/missing.mp4"></video>
            <video preload="none" title="Web clip" src="/web.webm"></video>
            <video preload="none" title="Paced" src="/paced.mp4"></video>
            <video preload="none" title="Slow" src="/slow.mp4"></video>
            """
        let types = ["mkv":"video/x-matroska", "webm":"video/webm", "mp4":"video/mp4", "m4s":"video/iso.segment", "m3u8":"application/vnd.apple.mpegurl", "ts":"video/mp2t", "mpd":"application/dash+xml", "key":"application/octet-stream", "png":"image/png", "txt":"text/plain"]
        let server = try SelfTestHTTPServer(routeWithHeaders: { path, headers in
            if path == "/" { return .init(body: Data(html.utf8), headers: ["Set-Cookie":"fixture=1; Path=/; HttpOnly"]) }
            if path == "/slow.mp4" { return .init(type: "video/mp4", delay: 8) }
            if path == "/unloaded" {
                return .init(body: Data("<video title='Advertisement'></video><video></video><iframe allowfullscreen></iframe><script>document.querySelector('iframe').src=location.origin.replace('127.0.0.1','localhost')+'/placeholder'</script>".utf8))
            }
            if path == "/warm-player" {
                return .init(body: Data("<video title='Warm stream' data-hls='warm-master.m3u8'></video>".utf8))
            }
            if path == "/lazy-player" {
                return .init(body: Data("<title>Main feature</title><iframe allowfullscreen data-src='embed'></iframe>".utf8))
            }
            if path == "/click-host" {
                return .init(body: Data("<title>Click feature</title><button id='poster'>Play</button><iframe allowfullscreen data-src='click-embed'></iframe>".utf8))
            }
            if path == "/click-embed" {
                // Like streaming embeds: nothing loads until a real (trusted) click on the poster.
                return .init(body: Data("""
                <style>body{margin:0;background:#000}#play{position:fixed;left:40%;top:40%;width:20%;height:20%}</style>
                <button id='play' aria-label='Play'></button>
                <script>
                document.addEventListener('click', e => {
                  if (!e.isTrusted || window.started) return;
                  window.started = true;
                  const v = document.createElement('video');
                  v.muted = true;
                  v.src = '/click-master.m3u8';
                  document.body.append(v);
                  v.play().catch(() => {});
                });
                </script>
                """.utf8))
            }
            if path == "/placeholder" { return .init(body: Data("<video></video><video></video>".utf8)) }
            if path == "/sniff-embed-host" {
                let hostHTML = """
                <title>Embedded HLS Show</title>
                <iframe allowfullscreen></iframe>
                <script>document.querySelector('iframe').src = location.origin.replace('127.0.0.1', 'localhost') + '/sniff-embed-player';</script>
                """
                return .init(body: Data(hostHTML.utf8))
            }
            if path == "/sniff-embed-player" {
                let playerHTML = """
                <video id="p"></video>
                <script>
                fetch('/api/stream/token42', { headers: { 'X-Player-Token': 'kite-ok' } })
                  .then(r => r.text())
                  .then(() => { window.__sniffReady = true; });
                </script>
                """
                return .init(body: Data(playerHTML.utf8), headers: ["Set-Cookie": "embed_sess=ok; Path=/; HttpOnly"])
            }
            if path == "/api/stream/token42" || path == "/enc_video.m3u8" || path == "/enc_audio.m3u8" || path == "/v180_enc.png" || path == "/a180.ts" || path == "/hls.key" {
                let ref = headers["referer"] ?? ""
                let cookie = headers["cookie"] ?? ""
                let ua = headers["user-agent"] ?? ""
                // Strictly require the cross-origin iframe's Referer and Safari UA.
                guard ref.contains("localhost"), ua.contains("Safari/605.1.15") else {
                    return .init(status: "403 Forbidden")
                }
                if path == "/api/stream/token42" {
                    guard headers["x-player-token"] == "kite-ok" else { return .init(status: "403 Forbidden") }
                } else {
                    // Subsequent playlist/key/segment fetches from Kite's engine must carry the iframe host's cookie too.
                    guard cookie.contains("embed_sess=ok") else { return .init(status: "403 Forbidden") }
                }
                let mapped = path == "/api/stream/token42" ? "enc_master.txt" : String(path.dropFirst())
                let file = fixtures.appendingPathComponent(mapped)
                guard let type = types[file.pathExtension], let bytes = try? Data(contentsOf: file) else {
                    return .init(status: "404 Not Found")
                }
                return .init(type: type, body: bytes)
            }
            if path == "/xhr-dash" {
                let dashHTML = """
                <title>XHR Dash Clip</title>
                <video id="d"></video>
                <script>
                const xhr = new XMLHttpRequest();
                xhr.open('GET', '/api/dash/manifest');
                xhr.responseType = 'arraybuffer';
                xhr.onload = () => { window.__dashReady = true; };
                xhr.send();
                </script>
                """
                return .init(body: Data(dashHTML.utf8))
            }
            // Manifests (and other bodies) with a type that lies, at addresses that say nothing.
            if path.hasPrefix("/mislabelled?") {
                return .init(body: Data("<title>Mislabelled</title><script>\(Self.mislabelledScript)</script>".utf8))
            }
            if path.hasPrefix("/item/") {
                let parts = path.split(separator: "/").map(String.init)   // item, index of the type, body, anything
                guard parts.count == 4, let type = Int(parts[1]).map({ Self.lyingTypes[$0] }), let body = Self.lyingBodies[parts[2]] else { return .init(status: "404 Not Found") }
                return .init(type: type, body: Data(body.utf8))
            }
            if path == "/late-player" {
                return .init(body: Data("""
                <title>Late player</title><script>
                fetch('/item9', { headers: { 'X-Player-Token': 'kite-late' } }).then(r => r.text()).then(() => setTimeout(() => {
                  const video = document.createElement('video'); video.title = 'Late player'; document.body.append(video); window.late = true;
                }, 700));
                </script>
                """.utf8))
            }
            if path == "/item9", let bytes = try? Data(contentsOf: fixtures.appendingPathComponent("master.m3u8")) {
                return .init(type: "application/json", body: bytes)
            }
            if path == "/api/dash/manifest" {
                let file = fixtures.appendingPathComponent("master.mpd")
                guard let bytes = try? Data(contentsOf: file) else { return .init(status: "404 Not Found") }
                return .init(type: "application/octet-stream", body: bytes)
            }
            if path.hasPrefix("/api/dash/") {
                let name = String(path.dropFirst("/api/dash/".count))
                let file = fixtures.appendingPathComponent(name)
                guard !name.contains(".."), let type = types[file.pathExtension], let bytes = try? Data(contentsOf: file) else {
                    return .init(status: "404 Not Found")
                }
                return .init(type: type, body: bytes)
            }
            if path == "/published" {
                let links = """
                    <a href="/with-notes.mkv">Published short</a><a href="/with-notes.mkv">Same file</a>
                    <a href="/wrong.mp4">Mislabelled file</a><a href="/landing.mp4">Unrelated landing page</a>
                    <a href="/utility.command">Utility</a><a hidden href="/hidden.mp4">Invisible movie</a>
                    <a href="/download?id=42" download="Publisher copy.mp4">Download</a>
                    <a href="/stream?id=17" type="application/vnd.apple.mpegurl">Published stream</a>
                    <script type="application/ld+json">{"@graph":[{"@type":"VideoObject","name":"Metadata clip","contentUrl":"/asset?id=9","embedUrl":"/watch/9"},{"@type":"ImageObject","contentUrl":"/unrelated"}]}</script>
                    <div id="component"></div><script>
                      component.attachShadow({mode:'open'}).innerHTML='<video title="Component movie" preload="none" src="/90.mp4"></video>';
                    </script>
                    """
                return .init(body: Data(links.utf8), headers: ["Set-Cookie":"fixture=1; Path=/; HttpOnly"])
            }
            if path == "/wrong.mp4" { return .init(type: "video/mp4", body: Data("A plain text fixture with a misleading filename.".utf8)) }
            if path == "/landing.mp4" { return .init(body: Data("<html><video src='/90.mp4'></video></html>".utf8)) }
            if path == "/embed" { return .init(body: Data("<video title='Split tracks' preload='none' src='/master.mpd'></video>".utf8)) }
            let mediaRoutes = ["/click-master.m3u8": "master.m3u8", "/warm-master.m3u8": "master.m3u8", "/player-file": "paced.mp4", "/download?id=42": "90.mp4", "/stream?id=17": "master.m3u8", "/asset?id=9": "90.mp4"]
            let file = fixtures.appendingPathComponent(mediaRoutes[path] ?? String(path.dropFirst()))
            guard !path.contains(".."), let type = types[file.pathExtension], let bytes = try? Data(contentsOf: file) else {
                return .init(status: "404 Not Found")
            }
            if file.lastPathComponent == "180.mp4", headers["cookie"]?.contains("fixture=1") != true { return .init(status: "403 Forbidden") }
            return .init(type: type, body: bytes, chunkDelay: path == "/paced.mp4" ? 0.30 : nil)
        })
        defer { server.stop() }
        let port = await server.start()
        guard port != 0, let page = URL(string: "http://127.0.0.1:\(port)/"), let controller = app.windows.first, let window = controller.window else {
            throw VideoError("Test window or local server unavailable.")
        }
        let tab = controller.model.newTab(url: page)
        try await wait("Page did not load.") { tab.webView?.url == page && tab.webView?.isLoading == false }
        guard let playerWeb = tab.webView else { throw VideoError("Test player missing.") }
        let playerInfo = try await playerWeb.callAsyncJavaScript("""
            const v = document.getElementById('playerFile');
            for (let i=0; i<100 && !v.srcObject; i++) await new Promise(resolve => setTimeout(resolve, 50));
            return String(v.srcObject?.size || 0);
            """, arguments: [:], in: nil, contentWorld: .defaultClient) as? String
        guard let expectedBytes = playerInfo.flatMap(Int64.init), expectedBytes > 0 else { throw VideoError("The page did not attach its media file.") }
        let player = try await VideoSource.onPage(playerWeb, page: page).first { $0.title == "Player file" }
        try require(player?.blob?.size == expectedBytes, "The selected player did not resolve to its own media bytes.")
        let menu = AppMenu.build(controller: controller)
        guard let command = menu.item(withTitle: "Download video"), let action = command.action, let target = command.target else { throw VideoError("Menu command missing.") }
        if let toolbar = (controller.chrome as? BraveChrome)?.toolbar {
            toolbar.layoutSubtreeIfNeeded()
            try require(!toolbar.videoDownload.isHidden && toolbar.videoDownload.frame.maxX <= toolbar.appMenu.frame.minX, "Toolbar button missing or overlapping.")
        }
        if let bar = (controller.chrome as? ArcChrome)?.sidebar {
            bar.layoutSubtreeIfNeeded()
            try require(!bar.videoDownload.isHidden && bar.videoDownload.frame.minX >= bar.menuButton.frame.maxX, "Sidebar arrow missing or overlapping.")
        }
        let brave = (controller.chrome as? BraveChrome)?.toolbar
        let arc = (controller.chrome as? ArcChrome)?.sidebar
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        func applyArguments(_ domain: [String: Any]) {
            defaults.setVolatileDomain(domain, forName: UserDefaults.argumentDomain)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            brave?.layoutSubtreeIfNeeded()
            arc?.layoutSubtreeIfNeeded()
        }
        var disabled = arguments
        disabled[VideoDownloadPrefs.enabledKey] = false
        applyArguments(disabled)
        try require(AppMenu.build(controller: controller).item(withTitle: "Download video") == nil
                    && (brave?.videoDownload.isHidden ?? arc?.videoDownload.isHidden) == true,
                    "Disabling video downloads should hide the menu command and button.")
        var hidden = arguments
        hidden["showVideoDownloadButton"] = false
        applyArguments(hidden)
        try require(SettingsStore.value("showVideoDownloadButton") as? Bool == false
                    && (brave?.videoDownload.isHidden ?? arc?.videoDownload.isHidden) == true, "Downloads switch did not hide the arrow.")
        applyArguments(arguments)
        let pressed = brave?.videoDownload.accessibilityPerformPress() ?? arc?.videoDownload.accessibilityPerformPress() ?? false
        try require(pressed, "The toolbar arrow could not be activated.")
        try await wait("Toolbar arrow did not open the picker.") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
        try await wait("Toolbar picker did not close.") { window.attachedSheet == nil }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func select(_ popup: NSPopUpButton, title: String) throws {
            try require(popup.item(withTitle: title) != nil, "Missing option \(title), available: \(popup.itemTitles).")
            popup.selectItem(withTitle: title)
            if let action = popup.action { _ = NSApp.sendAction(action, to: popup.target, from: popup) }
        }
        VideoDownloadPrefs.reset()
        try require(VideoSource.cleanTitle("(3) Big Buck Bunny - YouTube", host: "www.youtube.com") == "Big Buck Bunny",
                    "YouTube title cleanup failed.")
        // Public builds refuse YouTube everywhere a video could come from (VideoPolicy.sites is empty).
        let tube = VideoSource(locations: [.init(url: URL(string: "https://rr3---sn-x.googlevideo.com/videoplayback?id=1")!, height: nil)],
                               protected: false, live: false, playing: false, documentOnly: false, frameURL: nil)
        let vimeo = VideoSource(locations: [.init(url: URL(string: "https://player.vimeo.com/video/1")!, height: nil)],
                                protected: false, live: false, playing: false, documentOnly: false, frameURL: nil)
        let embed = URL(string: "https://www.youtube-nocookie.com/embed/abc")!
        let allowsYouTube = VideoPolicy.sites.contains { $0.allows(URL(string: "https://youtu.be/abc")!) }
        try require(VideoPolicy.blocks(tube) == !allowsYouTube
                    && VideoPolicy.blocks(vimeo, page: embed) == !allowsYouTube
                    && !VideoPolicy.blocks(vimeo, page: URL(string: "https://example.com/post")!)
                    && VideoPolicy.blocks(arguments: ["--", "https://youtu.be/abc"]) == !allowsYouTube
                    && VideoPolicy.blocks(arguments: ["--", "www.youtube.com/watch?v=abc://"]) == !allowsYouTube
                    && !VideoPolicy.blocks(arguments: ["--extractor-args", "generic:impersonate", "--", "https://vimeo.com/1"]),
                    "YouTube download policy failed.")
        func dialog(expectPreparedQuality: String? = nil) async throws -> (NSWindow, [NSPopUpButton], NSButton, NSTextField) {
            _ = NSApp.sendAction(action, to: target, from: command)
            try await wait("Picker did not open.") { window.attachedSheet != nil }
            guard let sheet = window.attachedSheet, let root = sheet.contentView else { throw VideoError("Picker disappeared.") }
            let controls = descendants(root)
            let popups = ["Video", "Contents", "Quality", "Format"].compactMap { label in controls.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == label } }
            guard popups.count == 4,
                  let button = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Download" }),
                  let sizeField = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Estimated size" }) else {
                throw VideoError("Missing picker controls.")
            }
            if let expectPreparedQuality {
                try require(popups[2].isEnabled && popups[2].itemTitles.contains(expectPreparedQuality),
                            "The first presentation did not include the prepared quality menu.")
            }
            try await wait("Default inspection failed. " + controls.compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: " ")) { button.isEnabled }
            return (sheet, popups, button, sizeField)
        }
        var checkedDefaults = false
        func save(_ name: String, _ mode: VideoTracks, _ quality: String?, _ format: VideoFormat = .automatic,
                  expectTracks: VideoTracks? = nil, expectQuality: String? = nil, expectFormat: VideoFormat? = nil) async throws {
            let (_, popups, button, sizeField) = try await dialog()
            if !checkedDefaults {
                checkedDefaults = true
                try require(popups[1].titleOfSelectedItem == VideoTracks.both.rawValue && popups[2].indexOfSelectedItem == 0 && popups[3].titleOfSelectedItem == "Automatic", "Default mode or quality incorrect.")
                try require(!sizeField.stringValue.isEmpty && sizeField.stringValue != "Calculating…" && sizeField.stringValue != "—",
                            "Estimated size label did not populate: \(sizeField.stringValue)")
            }
            if let expectTracks { try require(popups[1].titleOfSelectedItem == expectTracks.rawValue, "Remembered tracks mismatch: got \(popups[1].titleOfSelectedItem ?? "nil"), expected \(expectTracks.rawValue).") }
            if let expectQuality { try require(popups[2].titleOfSelectedItem == expectQuality, "Remembered quality mismatch: got \(popups[2].titleOfSelectedItem ?? "nil"), expected \(expectQuality).") }
            if let expectFormat { try require(popups[3].titleOfSelectedItem == expectFormat.rawValue, "Remembered format mismatch: got \(popups[3].titleOfSelectedItem ?? "nil"), expected \(expectFormat.rawValue).") }
            if popups[0].titleOfSelectedItem != name {
                try select(popups[0], title: name)
                try await wait("Could not inspect \(name).") { button.isEnabled }
            }
            try select(popups[1], title: mode.rawValue)
            if let quality {
                try select(popups[2], title: quality)
            } else {
                popups[2].selectItem(at: 0)
                if let qAction = popups[2].action { _ = NSApp.sendAction(qAction, to: popups[2].target, from: popups[2]) }
            }
            try select(popups[3], title: format.rawValue)
            let previous = DownloadManager.shared.items.first
            button.performClick(nil)
            try await wait("Download did not start.") { DownloadManager.shared.items.first !== previous && window.attachedSheet == nil }
            guard let item = DownloadManager.shared.items.first else { throw VideoError("No download record.") }
            if name == "Paced" {
                brave?.showDownloadsBubbleIfHidden()
                var observed: Double = 0
                var samples = 0
                try await wait("Progress bar and byte count did not advance twice before the file finished.") {
                    guard !item.finished, item.statusDetail == nil, item.completedBytes > 0 else { return false }
                    let roots = arc.map { [$0.downloadCard as NSView] } ?? NSApp.windows.compactMap(\.contentView)
                    for root in roots {
                        let views = descendants(root)
                        guard let bar = views.compactMap({ $0 as? DownloadProgressBar }).first(where: {
                            !$0.isHiddenOrHasHiddenAncestor && !$0.isIndeterminate && $0.bounds.width > 0 &&
                            $0.doubleValue > observed && $0.doubleValue < 1
                        }), views.compactMap({ $0 as? NSTextField }).contains(where: {
                            !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains(" of ")
                        }) else { continue }
                        observed = bar.doubleValue
                        samples += 1
                        print("  Visible progress: \(Int(observed * 100))%, \(item.completedBytes) bytes"); fflush(stdout)
                        return samples >= 2
                    }
                    return false
                }
                if let brave, DownloadsBubble.shared.isShown {
                    DownloadsBubble.shared.show(controller: controller, anchor: brave.downloads)
                }
            }
            try await wait("Download timed out.") { item.finished || item.failed }
            try require(item.finished, "\(name): \(item.failureMessage ?? "failed")")
            print("  Saved \(item.filename)"); fflush(stdout)
        }
        try await save("Demo clip", .both, nil)
        try await save("Demo clip", .video, "90p")
        // Previous download chose Video only + 90p; reopening must remember both.
        try await save("Demo clip", .audio, nil, expectTracks: .video, expectQuality: "90p")
        try await save("Paced", .both, nil)
        try await save("Stream", .both, "90p")
        try await save("Split tracks", .both, nil)
        try await save("Page recording", .both, nil)
        try await save("Player file", .both, nil)
        for format in [VideoFormat.mp3, .wav, .flac, .m4a] { try await save("Demo clip", .audio, nil, format) }
        // Previous download chose Sound only + M4A; switching to Video only + MOV should persist MOV across next opens.
        try await save("Demo clip", .video, nil, .mov, expectTracks: .audio, expectFormat: .m4a)
        try await save("Split tracks", .both, nil, .mkv, expectTracks: .video, expectFormat: .mov)
        try await save("Web clip", .both, nil, .mp4, expectTracks: .both, expectFormat: .mkv)
        let (sheet, popups, button, _) = try await dialog()
        let beforeCancel = DownloadManager.shared.items.count
        try select(popups[0], title: "Unavailable")
        try await wait("Unavailable source had no error state.") {
            descendants(sheet.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }.contains { $0.contains("No downloadable file") }
        }
        try require(!button.isEnabled, "An unavailable selection could be submitted.")
        try select(popups[0], title: "Slow")
        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        try await wait("Cancel left the sheet open.") { window.attachedSheet == nil }
        try require(DownloadManager.shared.items.count == beforeCancel, "Cancel created a download.")

        let slowURL = page.appendingPathComponent("slow.mp4").absoluteString
        let format = ["format_id": "http", "ext": "mp4", "protocol": "http", "url": slowURL, "vcodec": "h264", "acodec": "aac"]
        let info: [String: Any] = ["id": "cancel", "title": "Cancel test", "extractor": "generic", "extractor_key": "Generic",
                                   "webpage_url": slowURL, "formats": [format]]
        guard let asset = try VideoAsset.read(info, fallback: nil, height: nil, page: page) else { throw VideoError("Cancel fixture invalid.") }
        var flagged = info
        flagged["has_drm"] = true
        do {
            _ = try VideoAsset.read(flagged, fallback: nil, height: nil, page: page)
            throw NSError(domain: "KiteVideoTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "A protected item was offered."])
        } catch is VideoError { }
        var uncertain = format
        uncertain["has_drm"] = "maybe"
        flagged.removeValue(forKey: "has_drm")
        flagged["formats"] = [uncertain]
        let excluded = try VideoAsset.read(flagged, fallback: nil, height: nil, page: page)
        try require(excluded == nil, "A rendition marked potentially protected was offered.")
        let publicPage = URL(string: "https://media.example/")!
        for host in ["localhost", "127.0.0.1", "[::1]", "192.168.1.1", "printer.local"] {
            try require(!VideoSource.allowed(URL(string: "http://" + host + "/clip.mp4"), from: publicPage),
                        "A public page offered an explicit local-network target.")
        }
        var unexpected = format
        unexpected["ext"] = "zip"
        var fake = info
        fake["formats"] = [unexpected]
        let archive = try VideoAsset.read(fake, fallback: nil, height: nil, page: page)
        try require(archive == nil, "An archive was advertised as a video.")
        var segmented: [String: Any] = format
        segmented["fragments"] = [["url": "file:///unavailable-media-fixture"]]
        fake["formats"] = [segmented]
        let offline = try VideoAsset.read(fake, fallback: nil, height: nil, page: page)
        try require(offline == nil, "A manifest advertised a non-web segment.")
        let privateModel = BrowserModel(isPrivate: true)
        let manager = DownloadManager.shared
        let before = server.hits("/slow.mp4")
        manager.saveVideo(asset, tracks: .both, quality: nil, format: .automatic, page: page, cookies: "# Netscape HTTP Cookie File\n", model: privateModel)
        guard let item = manager.items.first else { throw VideoError("Private transfer missing.") }
        try require(!item.isVisible(in: controller.model) && !item.agentVisible, "Private transfer leaked into another window.")
        try await wait("Private transfer never requested the file.") { server.hits("/slow.mp4") > before || item.failed }
        try require(!item.failed, item.failureMessage ?? "Private transfer failed.")
        manager.cancel(item)
        try await wait("Cancellation did not stop the transfer.") { item.videoTask == nil }
        try require(item.failed && item.failureMessage == "Canceled" && item.destination == nil, "Canceled transfer published a file.")
        manager.forgetPrivate(group: .user)

        let unloaded = page.appendingPathComponent("unloaded")
        let empty = controller.model.newTab(url: unloaded)
        try await wait("Unloaded-player page did not load.") { empty.webView?.url == unloaded && empty.webView?.isLoading == false }
        guard let web = empty.webView else { throw VideoError("Test page disappeared.") }
        // The page's script gives its frame an address after the load, so the embed can appear a moment later.
        var placeholders: [VideoSource] = [], urls: [URL] = []
        for attempt in 1...50 {
            placeholders = try await VideoSource.onPage(web, page: unloaded)
            urls = placeholders.compactMap { $0.locations.first?.url }
            if urls.count >= 2 { print("  Unloaded players found at attempt \(attempt)"); break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try require(urls.first == unloaded && urls.count == 2 && Set(urls).count == 2 && placeholders.first?.title == nil,
                    "Unloaded players must resolve their watch page and each distinct embed once: \(urls) \(placeholders.first?.title ?? "untitled")")

        // The same scan many times, each right after the page's load: the frame is often still empty then.
        for round in 1...12 {
            empty.webView?.reload()
            try await wait("Unloaded-player page did not reload.") { web.isLoading }
            try await wait("Unloaded-player page did not reload.") { !web.isLoading }
            let again = try await VideoSource.onPage(web, page: unloaded).compactMap { $0.locations.first?.url }
            try require(again == urls, "Reload \(round): a player frame that was still starting was missed. \(again.map(\.absoluteString))")
        }

        let published = page.appendingPathComponent("published")
        let linkedTab = controller.model.newTab(url: published)
        try await wait("Published links did not load.") { linkedTab.webView?.url == published && linkedTab.webView?.isLoading == false }
        guard let linkedWeb = linkedTab.webView else { throw VideoError("Test page disappeared.") }
        let menuSources = try await VideoSource.onPage(linkedWeb, page: published)
        try require(menuSources.map(\.title) == ["Component movie", "Published short", "Mislabelled file", "Unrelated landing page",
                                             "Publisher copy", "Published stream", "Metadata clip"],
                    "Picker did not isolate the visible media choices or discover the open web component.")
        try await save("Publisher copy", .both, nil)
        try await save("Published stream", .both, "90p")
        try await save("Metadata clip", .both, nil)
        try await save("Published short", .both, nil)
        guard let publishedFile = manager.items.first?.destination else { throw VideoError("Published video was not saved.") }
        let permissions = try FileManager.default.attributesOfItem(atPath: publishedFile.path)[.posixPermissions] as? NSNumber
        try require(permissions?.intValue == 0o600 && (try? publishedFile.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties) != nil,
                    "Published video lacks the expected permissions or download quarantine.")
        let savedNames = try FileManager.default.contentsOfDirectory(atPath: AppPaths.downloads.path)
        let (badSheet, choices, download, _) = try await dialog()
        try select(choices[0], title: "Unrelated landing page")
        try await wait("The landing page was not rejected.") {
            !download.isEnabled && descendants(badSheet.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }
                .contains { $0.contains("did not return") || $0.contains("No downloadable file") }
        }
        try select(choices[0], title: "Mislabelled file")
        try await wait("Could not inspect the mislabelled media fixture.") { download.isEnabled }
        download.performClick(nil)
        try await wait("The mislabelled file did not fail safely.") { manager.items.first?.filename.hasPrefix("Mislabelled file") == true && manager.items.first?.failed == true }
        let afterRejection = try FileManager.default.contentsOfDirectory(atPath: AppPaths.downloads.path)
        try require(Set(afterRejection) == Set(savedNames), "Rejected content left a file in Downloads.")

        // Native DRM & live playlist guards (must always refuse copy-protected or live streams).
        let drmHLS = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://fairplay-key",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXTINF:6.0,
        seg0.ts
        #EXT-X-ENDLIST
        """
        let drmCtx = VideoNativeContext(pageURL: page, userAgent: VideoTransfer.browserUserAgent)
        do {
            _ = try await VideoNativeEngine.inspectHLS(url: page.appendingPathComponent("drm.m3u8"), inlineManifest: drmHLS, title: "DRM", context: drmCtx)
            throw NSError(domain: "KiteVideoTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "DRM HLS playlist was accepted."])
        } catch is VideoError { }

        let liveHLS = """
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXTINF:6.0,
        seg0.ts
        """
        do {
            _ = try await VideoNativeEngine.inspectHLS(url: page.appendingPathComponent("live.m3u8"), inlineManifest: liveHLS, title: "Live", context: drmCtx)
            throw NSError(domain: "KiteVideoTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "Live HLS playlist was accepted."])
        } catch is VideoError { }

        let drmDASH = """
        <?xml version="1.0"?>
        <MPD type="static" mediaPresentationDuration="PT10S">
          <Period><AdaptationSet mimeType="video/mp4">
            <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
            <Representation id="1" bandwidth="500000"><BaseURL>180.mp4</BaseURL></Representation>
          </AdaptationSet></Period>
        </MPD>
        """
        do {
            _ = try await VideoNativeEngine.inspectDASH(url: page.appendingPathComponent("drm.mpd"), inlineManifest: drmDASH, title: "DRM DASH", context: drmCtx)
            throw NSError(domain: "KiteVideoTest", code: 4, userInfo: [NSLocalizedDescriptionKey: "DRM DASH manifest was accepted."])
        } catch is VideoError { }

        // Cross-origin iframe extensionless AES-128 HLS + disguised .png TS + separate audio + custom header + iframe cookie/referer/UA.
        if let embedCookie = HTTPCookie(properties: [
            .domain: "localhost", .path: "/", .name: "embed_sess", .value: "ok"
        ]) {
            await playerWeb.configuration.websiteDataStore.httpCookieStore.setCookie(embedCookie)
        }
        let embedPage = page.appendingPathComponent("sniff-embed-host")
        let embedTab = controller.model.newTab(url: embedPage)
        try await wait("Embedded HLS page did not load.") { embedTab.webView?.url == embedPage && embedTab.webView?.isLoading == false }
        try await Task.sleep(nanoseconds: 600_000_000)
        try await save("Embedded HLS Show", .both, "180p")

        let lazy = page.appendingPathComponent("lazy-player")
        let lazyTab = controller.model.newTab(url: lazy)
        try await wait("Deferred player page did not load.") { lazyTab.webView?.url == lazy && lazyTab.webView?.isLoading == false }
        guard let lazyWeb = lazyTab.webView else { throw VideoError("Test page disappeared.") }
        let deferred = try await VideoSource.onPage(lazyWeb, page: lazy)
        try require(deferred.first?.locations.first?.url == page.appendingPathComponent("embed") && deferred.first?.embedPlaceholder == true,
                    "The picker did not prioritize the declared lazy player.")

        // A click-to-play embed: Kite starts the player out of sight and finds its qualities
        // without the user (or the page) ever pressing play.
        let clickHost = page.appendingPathComponent("click-host")
        let clickTab = controller.model.newTab(url: clickHost)
        try await wait("Click-to-play page did not load.") { clickTab.webView?.url == clickHost && clickTab.webView?.isLoading == false }
        let (clickSheet, clickMenus, clickButton, _) = try await dialog()
        try await wait("The hidden player did not reveal the stream.") { clickButton.isEnabled }
        try require(clickMenus[2].itemTitles.contains("180p") && clickMenus[2].itemTitles.contains("90p"),
                    "The started embed lost a quality: \(clickMenus[2].itemTitles).")
        let pageFrameSrc = try await clickTab.webView?.callAsyncJavaScript("return document.querySelector('iframe').getAttribute('src') || ''",
                                                                           arguments: [:], in: nil, contentWorld: .defaultClient) as? String
        try require(pageFrameSrc == "" && server.hits("/click-master.m3u8") >= 1, "The probe touched the user's page.")
        print("  Click-to-play embed started out of sight")
        window.endSheet(clickSheet, returnCode: .alertSecondButtonReturn)
        try await wait("Click-to-play picker did not close.") { window.attachedSheet == nil }
        controller.model.close(clickTab)

        // This player never fetches the manifest. The request must come from Kite before the first click.
        let warm = page.appendingPathComponent("warm-player")
        let warmTab = controller.model.newTab(url: warm)
        try await wait("Kite did not inspect the player before the click.") { server.hits("/warm-master.m3u8") > 0 }
        try await wait("The initial quality menu was not prepared.") { warmTab.videoInspection.prepared(for: warm) != nil }
        let start = ProcessInfo.processInfo.systemUptime
        let (warmSheet, menus, _, _) = try await dialog(expectPreparedQuality: "180p")
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        try require(warmTab.webView?.url == warm && menus[2].itemTitles.contains("180p") &&
                    menus[2].itemTitles.contains("90p") && server.hits("/warm-master.m3u8") == 1,
                    "Opening the picker repeated the manifest request or lost a quality.")
        print(String(format: "  Warm picker showed both qualities in %.1f ms", elapsed))
        window.endSheet(warmSheet, returnCode: .alertSecondButtonReturn)
        try await wait("Warm picker did not close.") { window.attachedSheet == nil }

        // A player can switch media on the same URL immediately before the picker opens.
        _ = try await warmTab.webView?.callAsyncJavaScript(
            "document.querySelector('video').dataset.hls = '90.m3u8'", arguments: [:], in: nil, contentWorld: .defaultClient)
        let (changedSheet, changedMenus, _, _) = try await dialog()
        try require(!changedMenus[2].itemTitles.contains("180p"), "The previous video's quality survived revalidation.")
        window.endSheet(changedSheet, returnCode: .alertSecondButtonReturn)
        try await wait("Updated picker did not close.") { window.attachedSheet == nil }

        // A mapped transport stream can repeat its first segment as its initialization map.
        // Compare the assembled payload directly so a duplicate first segment cannot pass.
        let mapped = """
        #EXTM3U
        #EXT-X-TARGETDURATION:1
        #EXT-X-MAP:URI="v180_prefixed.ts"
        #EXTINF:1,
        v180_prefixed.ts
        #EXT-X-ENDLIST
        """
        let mappedAsset = try await VideoNativeEngine.inspectHLS(url: page.appendingPathComponent("mapped.m3u8"),
            inlineManifest: mapped, title: "Mapped TS", context: drmCtx)
        guard let plan = mappedAsset.variants.first?.nativePlan else { throw VideoError("Mapped TS plan missing.") }
        let output = try await VideoNativeEngine.download(plan: plan, tracks: .video, quality: nil, format: .automatic,
                                                           directory: fixtures, progress: { _ in })
        guard let first = output.first else { throw VideoError("Mapped TS output missing.") }
        let assembled = try Data(contentsOf: first)
        let expected = try Data(contentsOf: fixtures.appendingPathComponent("v180.ts"))
        try require(assembled == expected, "The mapped transport stream did not preserve the original packets.")
        try FileManager.default.removeItem(at: first)

        // Extensionless DASH manifest fetched via XHR ArrayBuffer.
        let dashPage = page.appendingPathComponent("xhr-dash")
        let dashTab = controller.model.newTab(url: dashPage)
        try await wait("XHR DASH page did not load.") { dashTab.webView?.url == dashPage && dashTab.webView?.isLoading == false }
        try await Task.sleep(nanoseconds: 400_000_000)
        try await save("XHR Dash Clip", .both, nil)

        // The same playlists as application/json, image/jpeg, text/plain and application/octet-stream, at neutral
        // addresses, in every way a page can read them, with no player there; other bodies are never taken for one.
        let lying = controller.model.newTab(url: page)
        for way in ["text", "arrayBuffer", "bytes", "blob", "clone", "stream", "pipe", "asked", "xhr", "xhrBuffer"] {
            guard let url = URL(string: "mislabelled?\(way)", relativeTo: page)?.absoluteURL else { continue }
            lying.load(url)
            try await wait("Mislabelled page did not load.") { lying.webView?.url == url && lying.webView?.isLoading == false }
            guard let web = lying.webView else { throw VideoError("Test page disappeared.") }
            let seen = try await web.callAsyncJavaScript("return await window.finished", arguments: [:], in: nil, contentWorld: .page) as? String
            try require(seen == "intact", "\(way): the page did not get its own data: \(seen ?? "nil").")
            var found: [VideoSniffer.CapturedStream] = []
            for _ in 0..<20 where found.count < 8 {   // a blob of a picture's type is read once a video (here: this question) comes
                try await Task.sleep(nanoseconds: 50_000_000)
                found = await VideoSniffer.read(from: web, frame: nil)?.streams ?? []
            }
            let kinds = Dictionary(grouping: found, by: \.kind).mapValues(\.count)
            try require(kinds == ["hls-master": 4, "dash": 4] && Set(found.compactMap(\.contentType)).count == 4
                        && found.allSatisfy { $0.manifest != nil && $0.headers?.contains { $0.key.lowercased() == "x-player-token" && $0.value == "kite-lie" } == true },
                        "\(way): mislabelled manifests missed: \(found.map { "\($0.url) \($0.kind) \($0.headers ?? [:])" }).")
        }
        print("  Mislabelled manifests found in every way a page reads them")
        // A failed read is still the page's own to handle.
        let rejected = try await lying.webView?.callAsyncJavaScript("""
            return await new Promise(resolve => {
              addEventListener('unhandledrejection', e => { e.preventDefault(); resolve(e.reason.name); }, { once: true });
              setTimeout(() => resolve('none'), 2000);
              const r = new Response('x'); r.text(); r.text();
            });
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        try require(rejected == "TypeError", "A failed read no longer reaches the page: \(rejected ?? "nil").")
        controller.model.close(lying)

        let latePage = page.appendingPathComponent("late-player")
        let lateTab = controller.model.newTab(url: latePage)
        try await wait("Late player page did not load.") { lateTab.webView?.url == latePage && lateTab.webView?.isLoading == false }
        _ = try await lateTab.webView?.callAsyncJavaScript("while (!window.late) await new Promise(r => setTimeout(r, 50));", arguments: [:], in: nil, contentWorld: .page)
        let (lateSheet, lateMenus, _, _) = try await dialog()
        try require(lateMenus[2].itemTitles.contains("180p") && lateMenus[2].itemTitles.contains("90p"),
                    "The player that came after its mislabelled playlist lost a quality: \(lateMenus[2].itemTitles).")
        window.endSheet(lateSheet, returnCode: .alertSecondButtonReturn)
        try await wait("Late player picker did not close.") { window.attachedSheet == nil }

    }

    private static func runSiteProbe(_ app: AppDelegate, urls: [URL], download: Bool) async -> Bool {
        guard let controller = app.windows.first, let window = controller.window, !urls.isEmpty else { return false }
        func wait(_ seconds: TimeInterval, until ready: () -> Bool) async -> Bool {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            while !ready() {
                if ProcessInfo.processInfo.systemUptime >= end { return false }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            return true
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        var passed = true
        for url in urls {
            print("SITE_START \(url.absoluteString)"); fflush(stdout)
            let tab = controller.model.newTab(url: url)
            defer { controller.model.close(tab) }
            _ = await wait(25) { tab.webView?.url == url && tab.webView?.isLoading == false }
            guard let web = tab.webView, VideoSource.webURL(web.url) else {
                print("LOAD_FAIL"); passed = false; continue
            }
            if let selectors = LaunchArguments.string("KiteVideoSiteClick") {
                for selector in selectors.split(separator: "|") {
                    var clicked = false
                    let end = Date().addingTimeInterval(12)
                    repeat {
                        let frames: [WKFrameInfo?] = [nil] + (await AgentFrames.subframes(web)).map(\.info)
                        for frame in frames {
                            clicked = (try? await web.callAsyncJavaScript(
                                "const el = document.querySelector(selector); el?.click(); return !!el;",
                                arguments: ["selector": String(selector)], in: frame, contentWorld: .defaultClient) as? Bool) == true
                            if clicked { break }
                        }
                        if !clicked { try? await Task.sleep(nanoseconds: 300_000_000) }
                    } while !clicked && Date() < end
                    if !clicked { print("SITE_CONTROL_MISSING \(selector)"); passed = false }
                }
            }
            // Allow page scripts and automatic preparation to run before timing the toolbar command.
            let settle = LaunchArguments.string("KiteVideoSiteSettle").flatMap(UInt64.init) ?? 4
            try? await Task.sleep(nanoseconds: min(settle, 60) * 1_000_000_000)
            let start = ProcessInfo.processInfo.systemUptime
            controller.downloadVideo()
            let sheet = window.attachedSheet
            guard let root = sheet?.contentView else {
                print("PICKER_MISSING"); passed = false; continue
            }
            defer {
                if let sheet, window.attachedSheet === sheet { window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            }
            let controls = descendants(root)
            let menus = controls.compactMap { $0 as? NSPopUpButton }
            guard let button = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Download" }),
                  let status = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Video status" }),
                  let videos = menus.first(where: { $0.accessibilityLabel() == "Video" }),
                  let quality = menus.first(where: { $0.accessibilityLabel() == "Quality" }) else {
                print("PICKER_CONTROLS_MISSING"); passed = false; continue
            }
            let initial = quality.isEnabled || quality.titleOfSelectedItem == "Original quality"
            let presented = (ProcessInfo.processInfo.systemUptime - start) * 1000
            _ = await wait(125) {
                button.isEnabled || menus.first(where: { $0.accessibilityLabel() == "Contents" })?.isEnabled == false &&
                    !["Looking for videos on this page…", "Checking available qualities…"].contains(status.stringValue)
            }
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            guard button.isEnabled else {
                print("INSPECT_FAIL \(status.stringValue) choices=\(videos.itemTitles)"); fflush(stdout)
                passed = false; continue
            }
            print(String(format: "PICKER_OK %.1f ms", ms) + String(format: " prepared=%@ presented=%.1f ms", initial ? "yes" : "no", presented) + " title=\(videos.titleOfSelectedItem ?? "") qualities=\(quality.itemTitles)"); fflush(stdout)
            if let expected = LaunchArguments.string("KiteVideoSiteExpectedTitle"),
               videos.titleOfSelectedItem?.localizedCaseInsensitiveContains(expected) != true {
                print("WRONG_VIDEO"); passed = false; continue
            }
            guard download else { continue }
            quality.selectItem(at: quality.numberOfItems - 1)
            if let action = quality.action { _ = NSApp.sendAction(action, to: quality.target, from: quality) }
            let previous = DownloadManager.shared.items.first
            button.performClick(nil)
            guard await wait(5, until: { DownloadManager.shared.items.first !== previous }),
                  let item = DownloadManager.shared.items.first else {
                print("DOWNLOAD_MISSING"); passed = false; continue
            }
            _ = await wait(180) { item.finished || item.failed }
            guard item.finished, let file = item.destination else {
                print("DOWNLOAD_FAIL \(item.failureMessage ?? "timeout")")
                if !item.failed { DownloadManager.shared.cancel(item) }
                passed = false; continue
            }
            print("DOWNLOAD_OK \(file.lastPathComponent)"); fflush(stdout)
        }
        return passed
    }
}
#endif
