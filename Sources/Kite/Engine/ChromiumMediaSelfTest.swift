#if DEBUG
import AppKit
import WebKit

/// Debug-only checks of downloads, the video downloader and media state in Chromium tabs (docs/chromium-engine.md,
/// "Downloads", "Video downloads", "Sound and picture in picture"). Pages come from a loopback server it starts
/// (127.0.0.1, and localhost as a second site); media from `<fixtures>/clip.mp4` when given:
///
///   scripts/chromium-test.sh -KiteChromiumMediaSelfTest auto
///
/// Prints "CHROMIUM MEDIA SELFTEST: n passed, m failed" and quits.
@MainActor
enum ChromiumMediaSelfTest {
    static func runIfRequested(_ app: AppDelegate) {
        guard AppDelegate.isBackground, AppPaths.isOverridden, let fixtures = LaunchArguments.string("KiteChromiumMediaSelfTest") else { return }
        SessionStore.shared.windowsProvider = nil
        Task { @MainActor in
            let runner = Runner(app, fixtures: fixtures == "YES" ? nil : URL(fileURLWithPath: fixtures))
            await runner.run()
            print("CHROMIUM MEDIA SELFTEST: \(runner.passed) passed, \(runner.failed) failed")
            fflush(stdout)
            exit(runner.failed == 0 ? 0 : 1)
        }
    }

    @MainActor private final class Runner {
        let app: AppDelegate
        let fixtures: URL?
        var passed = 0, failed = 0
        init(_ app: AppDelegate, fixtures: URL?) { self.app = app; self.fixtures = fixtures }

        func check(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if condition { passed += 1; print("  ok   \(name)") } else { failed += 1; print("  FAIL \(name) \(detail())") }
            fflush(stdout)
        }

        func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

        func until(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end { if condition() { return true }; await sleep(0.05) }
            return condition()
        }

        /// The download that `start` makes Chromium begin.
        func download(_ start: () async -> Void) async -> DownloadManager.Item? {
            let before = Set(DownloadManager.shared.items.map(ObjectIdentifier.init))
            await start()
            _ = await until(10) { DownloadManager.shared.items.contains { !before.contains(ObjectIdentifier($0)) } }
            return DownloadManager.shared.items.first { !before.contains(ObjectIdentifier($0)) }
        }

        func over(_ item: DownloadManager.Item?, _ timeout: Double = 15) async -> Bool {
            await until(timeout) { item.map { $0.finished || $0.failed } ?? true }
        }

        func contents(_ item: DownloadManager.Item?) -> String {
            item?.destination.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "nil"
        }

        func run() async {
            check(EngineMode.running == .chromium && ChromiumRuntime.shared.isStarted, "the engine started")
            guard ChromiumRuntime.shared.isStarted, let controller = app.windows.first, let window = controller.window else { return }
            let clip = fixtures.flatMap { try? Data(contentsOf: $0.appendingPathComponent("clip.mp4")) }
            let slow = Data((0..<(3 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            let server: SelfTestHTTPServer
            do {
                server = try SelfTestHTTPServer(routeWithHeaders: { path, _ in
                    let route = String(path.split(separator: "?").first ?? "")
                    switch route {
                    case "/":
                        return .init(body: Data("""
                            <!doctype html><title>Media</title>
                            <video id="v" title="Demo clip" preload="metadata" src="/clip.mp4"></video>
                            <iframe id="f" allowfullscreen width="320" height="180"></iframe>
                            <script>
                            document.cookie = 'js=1; path=/';
                            document.getElementById('f').src = location.origin.replace('127.0.0.1', 'localhost') + '/embed';
                            </script>
                            """.utf8), headers: ["Set-Cookie": "sess=abc; HttpOnly; Path=/"])
                    case "/solo":
                        return .init(body: Data("<!doctype html><title>Solo</title><video title=\"Demo clip\" preload=\"none\" src=\"/clip.mp4\"></video>".utf8))
                    case "/embed":
                        return .init(body: Data("""
                            <!doctype html><title>Embed</title><video title="Embedded show"></video>
                            <script>fetch('/stream/master.m3u8').then(r => r.text());</script>
                            """.utf8))
                    case "/stream/master.m3u8":
                        return .init(type: "application/vnd.apple.mpegurl", body: Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=320x180\n180.m3u8\n".utf8))
                    case "/stream/180.m3u8":
                        return .init(type: "application/vnd.apple.mpegurl", body: Data("#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:1.0,\n/clip.mp4\n#EXT-X-ENDLIST\n".utf8))
                    case "/clip.mp4":
                        return .init(type: "video/mp4", body: clip ?? Data())
                    case "/report", "/report-agent":
                        return .init(type: "text/plain", body: Data("hello report".utf8),
                                     headers: ["Content-Disposition": "attachment; filename=\"report.txt\""])
                    case "/slow":
                        return .init(type: "application/octet-stream", body: slow,
                                     headers: ["Content-Disposition": "attachment; filename=\"slow.bin\""], chunkDelay: 0.02)
                    case "/tone":
                        return .init(body: Data("<!doctype html><title>Tone</title><p>Sound</p>".utf8))
                    default:
                        return .init(status: "404 Not Found", type: "text/plain", body: Data("no".utf8))
                    }
                })
            } catch {
                check(false, "the test server", error.localizedDescription); return
            }
            defer { server.stop() }
            let port = await server.start()
            guard port != 0, let page = URL(string: "http://127.0.0.1:\(port)/") else { check(false, "the test server listens"); return }
            let folder = Preferences.shared.resolvedDownloadFolder
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = await until(10) { ChromiumDownloads.shared.isReady }
            check(ChromiumDownloads.shared.isReady, "Chromium's downloads are wired (settings, watch)")

            let tab = controller.model.newTab(url: page, select: true)
            _ = await until(10) { tab.webView != nil }
            guard let view = tab.webView as? ChromiumWebView else { check(false, "a Chromium tab"); return }
            _ = await until(15) { view.url == page && !view.isLoading }
            check(view.url == page, "the page loads", view.url?.absoluteString ?? "nil")

            await downloads(tab: tab, view: view, page: page, folder: folder)
            await video(tab: tab, view: view, page: page, window: window, controller: controller, server: server, hasClip: clip != nil)
            await media(controller: controller, page: page)
        }

        // MARK: Downloads

        func downloads(tab: Tab, view: ChromiumWebView, page: URL, folder: URL) async {
            let staging = ChromiumDownloads.shared.stagingFolder

            // A link whose answer is an attachment (a navigation that becomes a download).
            let report = await download { _ = view.load(URLRequest(url: page.appendingPathComponent("report"))) }
            check(report?.chromium != nil, "a Content-Disposition answer becomes a Kite download")
            _ = await over(report)
            check(report?.finished == true && report?.destination == folder.appendingPathComponent("report.txt"),
                  "it is saved into Kite's download folder under the server's name",
                  "\(report?.destination?.path ?? "nil") \(report?.failureMessage ?? "")")
            check(contents(report) == "hello report", "the file holds the server's bytes", contents(report))
            _ = await until(3) { view.url == page && !view.isLoading }
            check(view.url == page, "the tab stays on its page", view.url?.absoluteString ?? "nil")
            let quarantine = report?.destination.flatMap { try? $0.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties }
            check(quarantine?[kLSQuarantineAgentNameKey as String] as? String == AppInfo.name, "the file is quarantined as Kite's",
                  String(describing: quarantine))
            check(report?.agentVisible == true && report?.isPrivate == false, "a normal window's download is a normal, listed one")

            let again = await download { _ = view.load(URLRequest(url: page.appendingPathComponent("report"))) }
            _ = await over(again)
            check(again?.destination?.lastPathComponent == "report 2.txt", "a second file of the same name gets Kite's numbering",
                  again?.destination?.lastPathComponent ?? "nil")

            // blob: and data: links with the download attribute (no navigation: Chromium's own download path).
            let blob = await download {
                _ = try? await view.evaluatePage(expression: """
                    (() => { const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob(['from a blob'], {type: 'text/plain'}));
                      a.download = 'blob.txt'; document.body.appendChild(a); a.click(); a.remove(); return 1; })()
                    """, awaitPromise: false)
            }
            _ = await over(blob)
            check(blob?.finished == true && blob?.filename == "blob.txt" && contents(blob) == "from a blob",
                  "a blob: link with download= is saved", "\(blob?.filename ?? "nil") \(contents(blob)) \(blob?.failureMessage ?? "")")
            // A page gets one download without asking; the next one asks "download multiple files" (Chromium's limit).
            _ = view.load(URLRequest(url: page))
            _ = await until(15) { view.url == page && !view.isLoading }
            let data = await download {
                _ = try? await view.evaluatePage(expression: """
                    (() => { const a = document.createElement('a'); a.href = 'data:text/plain;base64,ZnJvbSBkYXRh';
                      a.download = 'data.txt'; document.body.appendChild(a); a.click(); a.remove(); return 1; })()
                    """, awaitPromise: false)
            }
            _ = await over(data)
            check(data?.finished == true && data?.filename == "data.txt" && contents(data) == "from data",
                  "a data: link with download= is saved", "\(data?.filename ?? "nil") \(contents(data))")

            // Pause, resume, progress.
            let slowItem = await download { _ = view.load(URLRequest(url: page.appendingPathComponent("slow"))) }
            _ = await until(10) { (slowItem?.completedBytes ?? 0) > 64 * 1024 }
            check((slowItem?.completedBytes ?? 0) > 0 && slowItem?.totalBytes == 3 * 1024 * 1024, "progress comes through (bytes and total)",
                  "\(slowItem?.completedBytes ?? -1) of \(slowItem?.totalBytes ?? -1)")
            check(slowItem?.isPausable == true, "Chromium downloads can pause (the list shows the button)")
            if let slowItem {
                DownloadManager.shared.pause(slowItem)
                await sleep(0.6)
                let paused = slowItem.completedBytes
                await sleep(0.8)
                check(slowItem.isPaused && !slowItem.finished && slowItem.completedBytes == paused && paused < slowItem.totalBytes,
                      "pause stops the transfer", "paused \(slowItem.isPaused) \(paused) → \(slowItem.completedBytes)")
                check(DownloadManager.shared.canResume(slowItem, using: view), "a paused Chromium download can resume")
                DownloadManager.shared.resume(slowItem, using: view)
                _ = await until(2) { !slowItem.isPaused }
                check(!slowItem.isPaused, "resume continues it")
                _ = await over(slowItem, 30)
                let size = (slowItem.destination.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }) ?? -1
                check(slowItem.finished && size == 3 * 1024 * 1024, "the resumed file is whole", "size \(size) \(slowItem.failureMessage ?? "")")
            }
            let filesBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            let cancelled = await download { _ = view.load(URLRequest(url: page.appendingPathComponent("slow"))) }
            _ = await until(10) { (cancelled?.completedBytes ?? 0) > 0 }
            if let cancelled { DownloadManager.shared.cancel(cancelled) }
            await sleep(1)
            check(cancelled?.failed == true && cancelled?.failureMessage == "Canceled", "cancel ends it", cancelled?.failureMessage ?? "nil")
            let filesAfter = Set((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            check(filesAfter == filesBefore, "a cancelled download leaves no file", filesAfter.subtracting(filesBefore).joined(separator: ", "))

            // Agents' download tool.
            let agent = try? await ChromiumDownloads.shared.startAgentDownload(page.appendingPathComponent("report-agent"), from: tab)
            _ = await over(agent)
            check(agent?.finished == true && agent?.skipPrompt == true && agent?.agentVisible == true && contents(agent) == "hello report",
                  "an agent's download goes through Chromium into Kite's list", "\(agent?.failureMessage ?? "nil") \(contents(agent))")
            let missing = try? await ChromiumDownloads.shared.startAgentDownload(page.appendingPathComponent("missing"), from: tab)
            _ = await over(missing)
            check(missing == nil || missing?.failed == true, "an agent's download of a missing file fails", missing?.failureMessage ?? "not started")

            await sleep(0.5)
            let staged = (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []
            check(staged.isEmpty, "nothing stays in the staging folder", staged.joined(separator: ", "))
            let listed = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.filter { !$0.hasPrefix(".") }.sorted() ?? []
            check(!listed.contains { $0.hasSuffix(".crdownload") }, "no Chromium partial file in the download folder", listed.joined(separator: ", "))
            if let report {
                DownloadManager.shared.remove(report)
                check(FileManager.default.fileExists(atPath: folder.appendingPathComponent("report.txt").path), "removing a row keeps the file")
            }
        }

        // MARK: Video

        func video(tab: Tab, view: ChromiumWebView, page: URL, window: NSWindow, controller: BrowserWindowController, server: SelfTestHTTPServer, hasClip: Bool) async {
            guard VideoDownloadPrefs.enabled else { check(false, "video downloads are on (-videoDownloadsEnabled YES)"); return }
            _ = view.load(URLRequest(url: page))
            _ = await until(15) { view.url == page && !view.isLoading }
            await sleep(1)
            let controllerHandlers = (view.configuration.userContentController as? KiteUserContentController)?.handlers
            check(controllerHandlers?["kiteVideoReady"]?.handler is PageMessageReceiver, "kiteVideoReady takes Chromium messages")
            let ready = PageMessage(name: "kiteVideoReady", body: NSNull(), world: PageWorld(FeatureWorld.world), isMainFrame: true,
                                    origin: PageOrigin(string: page.absoluteString), frame: .chromium(extensionFrameId: 0, engineFrame: nil), webView: view)
            let answer: String? = await withCheckedContinuation { continuation in
                view.deliver(ready, isolated: true) { _, error in continuation.resume(returning: error) }
            }
            check(answer == nil, "kiteVideoReady is delivered", answer ?? "")

            let sources = (try? await VideoSource.onPage(view, page: page)) ?? []
            let demo = sources.first { $0.title == "Demo clip" }
            check(demo?.locations.first?.url.path == "/clip.mp4", "the page's <video> is found",
                  sources.map { "\($0.title ?? "?") \($0.locations.map(\.url.absoluteString))" }.joined(separator: "; "))
            let main = await VideoSniffer.read(from: view, frame: nil)
            check(main != nil, "the sniffer answers in the main frame")
            if let tabId = view.page.tabId {
                let frames = await ChromiumBridge.shared.subframes(tab: tabId)
                check(frames.contains { $0.url.host == "localhost" }, "the cross-site frame is listed", frames.map(\.url.absoluteString).joined(separator: ", "))
                var embedded: VideoSniffer.FrameCapture?
                for _ in 0..<20 {
                    for frame in frames where frame.url.host == "localhost" { embedded = await VideoSniffer.read(from: view, chromiumFrame: frame.id) }
                    if embedded?.streams.isEmpty == false { break }
                    await sleep(0.2)
                }
                check(embedded?.streams.contains { $0.url.hasSuffix("/stream/master.m3u8") && $0.kind == "hls-master" } == true,
                      "a stream fetched in a cross-site frame is sniffed there", String(describing: embedded?.streams.map(\.url)))
            }

            let cookies = await VideoTransfer.pageCookies(view, page: page)
            check(cookies.contains { $0.name == "sess" && $0.value == "abc" && $0.isHTTPOnly } && cookies.contains { $0.name == "js" },
                  "the tab's cookies (HttpOnly too) come from Chromium", cookies.map { "\($0.name)=\($0.value)" }.joined(separator: " "))

            // The picker, as the menu command opens it, downloads with the tab's cookies and User-Agent.
            guard hasClip else { print("  note no fixture clip: the picker download is skipped"); return }
            let solo = page.appendingPathComponent("solo")
            _ = view.load(URLRequest(url: solo))
            _ = await until(15) { view.url == solo && !view.isLoading }
            await sleep(0.5)
            let menu = AppMenu.build(controller: controller)
            guard let command = menu.item(withTitle: "Download video"), let action = command.action else {
                check(false, "the Download video command"); return
            }
            _ = NSApp.sendAction(action, to: command.target, from: command)
            _ = await until(10) { window.attachedSheet != nil }
            guard let sheet = window.attachedSheet, let root = sheet.contentView else { check(false, "the picker opens"); return }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let controls = descendants(root)
            guard let button = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Download" }) else {
                check(false, "the picker's controls", controls.compactMap { ($0 as? NSButton)?.title ?? ($0 as? NSTextField)?.stringValue }.joined(separator: " | "))
                window.endSheet(sheet)
                return
            }
            if let videos = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Video" }) {
                check(!videos.itemTitles.isEmpty, "the picker lists the page's video", videos.itemTitles.joined(separator: ", "))
            }
            _ = await until(30) { button.isEnabled }
            check(button.isEnabled, "the picker inspects the video")
            let saved = await download { button.performClick(nil) }
            _ = await over(saved, 60)
            check(saved?.finished == true && saved?.destination?.pathExtension == "mp4", "the video is saved",
                  "\(saved?.filename ?? "nil") \(saved?.failureMessage ?? "")")
            // Kite's own requests for the file (not the page's player): the tab's cookies and Chromium's User-Agent.
            let requests = server.receivedRequests.filter { $0.hasPrefix("GET /clip.mp4") }
            let own = requests.filter { !$0.lowercased().contains("sec-fetch-dest: video") && $0.contains("Host: 127.0.0.1") }
            check(!own.isEmpty && own.allSatisfy { $0.contains("sess=abc") }, "Kite's media requests carry the tab's cookies",
                  requests.map { $0.replacingOccurrences(of: "\r\n", with: " | ") }.joined(separator: " ## "))
            check(!own.isEmpty && own.allSatisfy { $0.contains("Chrome/") }, "Kite's media requests carry Chromium's User-Agent")
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
        }

        // MARK: Sound, mute, picture in picture

        func media(controller: BrowserWindowController, page: URL) async {
            let tonePage = page.appendingPathComponent("tone")
            let tab = controller.model.newTab(url: tonePage, select: true)
            _ = await until(10) { tab.webView != nil }
            guard let view = tab.webView as? ChromiumWebView else { check(false, "a Chromium tab for sound"); return }
            _ = await until(15) { view.url == tonePage && !view.isLoading }
            // Web Audio (a media element's load waits until a hidden page is shown, and the test's windows never are).
            let played = try? await view.evaluatePage(expression: """
                (async () => { const c = new AudioContext(); const o = c.createOscillator(); o.connect(c.destination); o.start();
                  window.kiteTone = c; await c.resume(); return c.state; })()
                """, awaitPromise: true)
            // Test browsers are muted, and Chromium reports a muted tab as silent: the tab follows the engine's state.
            _ = await until(3) { tab.isAudible == view.isAudible && view.isAudible }
            check(tab.isAudible == view.isAudible && (played as? String) == "running", "the tab's sound follows the engine's",
                  "audio: \(String(describing: played)), engine audible: \(view.isAudible), tab: \(tab.isAudible), muted: \(view.isMuted)")
            check(view.page.delegate.map { ($0 as AnyObject).responds(to: NSSelectorFromString("tabDidChangeAudio:")) } == true,
                  "the tab hears the engine's sound changes")
            check(WebKitPrivate.isPlayingAudio(view) == view.isAudible, "isPlayingAudio answers for Chromium tabs")
            tab.setMuted(true)
            check(view.isMuted && tab.isMuted, "Mute Tab mutes the Chromium tab")
            _ = try? await view.evaluatePage(expression: "window.kiteTone.close().then(() => true)", awaitPromise: true)
            _ = await until(8) { !tab.isAudible }
            check(!tab.isAudible, "it stops being audible when the sound stops")

            // Picture in picture opens a window on screen, so the test feeds the engine's report instead.
            let receiver = view.page.delegate as AnyObject?
            let selector = NSSelectorFromString("tab:didChangePictureInPicture:")
            check(receiver?.responds(to: selector) == true, "the tab hears picture in picture changes")
            _ = receiver?.perform(selector, with: view.page, with: ["active": true, "kind": "video"] as NSDictionary)
            check(tab.isInPictureInPicture && view.isInPictureInPicture, "picture in picture marks the tab (it isn't slept)")
            _ = receiver?.perform(selector, with: view.page, with: ["active": false, "kind": "video"] as NSDictionary)
            check(!tab.isInPictureInPicture, "leaving picture in picture clears it")
            controller.model.close(tab)
        }
    }
}
#endif
