#if DEBUG
import AppKit
import WebKit
import os

/// MediaDataRegression: downloads, the video downloader and its tools.
@MainActor
enum MediaDownloadCases {
    private typealias Media = MediaDataRegression
    private static var manager: DownloadManager { .shared }

    private static func hiddenFiles() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: AppPaths.downloads.path)) ?? []).filter { $0.hasPrefix(".kite-") })
    }

    private static func video(_ page: String = "https://video.example/watch") -> VideoNativeContext {
        VideoNativeContext(pageURL: URL(string: page)!, userAgent: "Kite")
    }

    /// 0.3 s of sound: AC-3, 48 kHz, mono (made with ffmpeg's sine source).
    private static let ac3 = "C3fqFQBAL4QrAcd6r14b4y/oRBp5++Kz9fhs/HwQG93cw3ds59aXiHk4sKOqjuIuRlRlRwc0zISoyoogUZJ4/kSnCduYT6u1e132p7DfPq0NKARkOLoPUgJJQCGyE216Je5AgDsrlmj2ZC1JAPs/pffqiAJKASwyuMxhz5QAggQLd6x2AEAvhCkCTRPH8kSFL586TQ0r2G+1pUut9SpqTL+ykEH4QgDcWaKwOYKg0ShkgHZMJ7HFsbqwpl+audIyQDU7BayFqfpcJNeUhtKZIAiv0EM76QSMAWhYBSbskA3JWu6Eoq7Qtf/pW7ZGSAcfRnksqO+KFVz3U7xTIADXlwt3sT8AQC+EKQJNE8fyxTfkaT59DQva1us9f0nuxMlMv7KQRATaESJCo8ncYrd9NmSAZ4jbP0QncvO+nwcTkjJAPRm/6b0QvoEuP+Sp9tkgB9FcPOSjBB41+E/bpKyQDEjKYtBe1gZaK9pq71ZIACs1wW+hJBkl1gIVQVsgADkMC3cjDQBAL4QpAk0Tx/LFeE6pPnuxK5rvq1GnSe8Eyoy/spA1kEGep5wcB4giHkz1ZIBew2L8cZYucOcOr6VrMkAFmgQsfTFDBKw4OqEamSAFIpMngTSyqy0AM7qWjJALsAdeVAONuR/J1H9tdkgBL1dJVrDUofTfDFHF0yAAiF0Ld2AWAEAvhCkCTRPH8h3Urp86fQ0lKnSrpKdJ7sTKTL+ykBoXoMWrFA1VUYEFhHRkgF59EvneoK5FFa6sUWwyQAzbxmQ+A6bJn0iCcjpZIAEjJghZegCPaMALqwRskAwvQuIvp1375XXZFC+WSAHroo7v1BkCsrQTiejLIAB3Lgt3sdkAQC+EKQJNE8fy5XfPnz58+dPYaqk9fv0GxM6Mv7KQ+Bkvu8vOe1lGP61b42SAZnd7OBwB8n0+7vznlLJAEN6UgzdT6OAKmKwnThkgHOLy5yFh3lAqP9+w8oyQDZ6tbWlhJr6Jx+gj9aZIAigFENUCPSOP3RY/ibsgAOvWC3eM0QBAL4QpAk0Tx/LEOmlhPntxK9ra61GFcSa4aky/spDYFH7CqZzqg2i+ZdtUZIB0tAOnymA6DVivjUXVMkAQobqBsM6oxXNIqdJNmSAZYgPMDPIce7EfvMnirJAPnmv9O0I30Kuv/Kr+tkgB4GZOki/Q/C0PEzVIqyAAB/8LdxTuAEAvhCkCTRPH8sWEr58qVP2rmuqrKnVJ7rfpjL+ykMIKvhglCt79sL2G4uVkgAWzgC1aIoMWXGA9Uh2yQAxkdGAaFmZ+3yB/iDkZIBeQlb3URnuGO6+q8FrMkAG+jg2/UjjuirISJwimSAEgrgi0UZCWevsLbaUjIAD34Qt3P1QAQC+EKQJNE8fyJDhOqZF7rc5oWus9r0n1NMlMv7KQu35V5l8526IMXUAu12SAFXYYp6tYi1tJUN0MZTJABSYUJsLZwpzTGDNcGRkgF98Cv/uJa6vHT60a3QyQA28MGtuNQdFnECMZz5ZIABzKwK5fJAuKJQDqoJsgAC3SC3dSsABAL4QqAcJ8+dXaV7XpK0T0y/npDx/eTzYbL2bzbEAEP4f9yGkCkE2xMBkXuvXhvgMfA/2AoITx/fYxxIhlY6gDLoyR2rILtrGS5BGocJgWriQ4b6uBsKpOFjfFSmprOLprQNIqWRzPrOiUgP+dXz58+fPnz58+AQAACj0="

    static let cases: [RegressionCase] = MediaDataRegression.patient([
        RegressionCase("15a251a5 private-dock-progress", "A private window's download showed in the Dock's progress") { t in
            let normal = Media.entry(t), secret = Media.entry(t, isPrivate: true)
            let shown = DownloadProgressMonitor.dockItems([secret, normal])
            t.check(shown.count == 1 && shown.first === normal, "only the normal window's download counts", "\(shown.count) items")
        },

        RegressionCase("3476610f downloads-folder-prompt", "The whole browser froze while macOS asked for access to the Downloads folder", engine: .webkit) { t in
            guard let (_, port) = await t.server({ _, _ in Media.file("prompt.bin", Data("x".utf8)) }),
                  let tab = await t.tab("about:blank", in: t.window(), timeout: 40) else { return }
            // The prompt: the first access to the folder doesn't return for a second.
            final class Seen: @unchecked Sendable { var called = false, onMain = false }
            let seen = Seen()
            Media.onReadingDownloads(t) {
                seen.called = true
                seen.onMain = Thread.isMainThread
                Thread.sleep(forTimeInterval: 1)
            }
            let item = await Media.begin(t, tab, "http://127.0.0.1:\(port)/")
            t.check(await t.until(30) { seen.called }, "the download asks for its folder")
            let done = await t.until(30) { item?.finished == true }
            t.check(!seen.onMain, "the folder is read off the main thread")
            t.check(done, "the download finishes once the folder answers", Media.describe(item))
        },

        RegressionCase("3476610f test-downloads-folder", "Test runs saved files into the user's real Downloads folder", engine: .webkit) { t in
            guard let folder = AppPaths.overrideFolder?.appendingPathComponent("Downloads").standardizedFileURL.path else { t.check(false, "a run with its own folder"); return }
            // Checked before anything is saved: a run without the fix must not write there either.
            guard t.check(AppPaths.downloads.standardizedFileURL.path == folder, "downloads go to the run's own folder", AppPaths.downloads.path),
                  t.check(Preferences.shared.resolvedDownloadFolder.standardizedFileURL.path == folder, "whatever folder the settings name") else { return }
            guard let (_, port) = await t.server({ _, _ in Media.file("own.bin", Data("x".utf8)) }),
                  let tab = await t.tab("about:blank", in: t.window(), timeout: 40) else { return }
            let item = await Media.begin(t, tab, "http://127.0.0.1:\(port)/")
            _ = await t.until(30) { item?.finished == true }
            t.check(item?.destination?.deletingLastPathComponent().standardizedFileURL.path == folder, "a download is saved there", Media.describe(item))
        },

        RegressionCase("63761a26 same-name-together", "Two downloads of the same name started together were written to the same file", engine: .webkit) { t in
            let first = Data(repeating: 1, count: 1_200_000), second = Data(repeating: 2, count: 1_200_000)
            guard let (_, port) = await t.server({ path, _ in Media.file("together.bin", path == "/1" ? first : second, chunkDelay: 0.04) }),
                  let tab = await t.tab("about:blank", in: t.window(), timeout: 40) else { return }
            // Both ask for a name before either has one.
            Media.onReadingDownloads(t) { Thread.sleep(forTimeInterval: 0.3) }
            let a = await Media.begin(t, tab, "http://127.0.0.1:\(port)/1"), b = await Media.begin(t, tab, "http://127.0.0.1:\(port)/2")
            t.check(await t.until(30) { a?.destination != nil && b?.destination != nil }, "both start")
            t.check(a?.destination != b?.destination, "each has a file of its own", "\(a?.filename ?? "") \(b?.filename ?? "")")
            _ = await t.until(30) { a?.finished == true && b?.finished == true }
            t.check(Media.contents(a) == first && Media.contents(b) == second, "each file holds its own download", "\(Media.describe(a)), \(Media.describe(b))")
        },

        RegressionCase("6d1d1d77 resume-by-address", "Resuming a paused download could act on another of the same address, or start twice", engine: .webkit) { t in
            let body = Data(repeating: 3, count: 1_500_000)
            let requests = OSAllocatedUnfairLock(initialState: 0)
            guard let (server, port) = await t.server({ _, _ in   // the two first ones are still running when they are paused
                Media.file("resume.bin", body, chunkDelay: requests.withLock({ $0 += 1; return $0 }) <= 2 ? 0.3 : 0.02)
            }),
                  let tab = await t.tab("about:blank", in: t.window(), timeout: 40), let view = tab.webView else { return }
            let url = "http://127.0.0.1:\(port)/same"
            guard let a = await Media.begin(t, tab, url), let b = await Media.begin(t, tab, url) else { t.check(false, "both start"); return }
            _ = await t.until(30) { a.completedBytes > 0 && b.completedBytes > 0 && a.partial != nil && b.partial != nil }
            manager.pause(a); manager.pause(b)
            await t.sleep(0.3)
            t.equal(server.hits("/same"), 2, "requests before resuming")
            manager.resume(a, using: view)
            manager.resume(a, using: view)
            t.check(await t.until(30) { !a.isPaused }, "the resumed one runs")
            await t.sleep(0.3)
            t.equal(server.hits("/same"), 3, "it starts once")
            t.check(b.isPaused && !b.finished, "the other one stays paused", Media.describe(b))
            t.check(await t.until(30) { a.finished } && Media.contents(a) == body, "the resumed file is whole", Media.describe(a))
        },

        RegressionCase("b5d84686 restart-in-private", "A restarted download was mixed up with a private window's download of the same address", engine: .webkit) { t in
            let body = Data(repeating: 4, count: 600_000)
            let requests = OSAllocatedUnfairLock(initialState: 0)
            guard let (_, port) = await t.server({ _, _ in
                let request = requests.withLock { $0 += 1; return $0 }
                var response = Media.file("mixed.bin", body, chunkDelay: request == 1 ? 0.5 : 0.02)
                // The normal window's second try: its answer comes after the private one's.
                if request == 2 { response.delay = 0.8 }
                return response
            }),
                  let tab = await t.tab("about:blank", in: t.window(), timeout: 40),
                  let secretTab = await t.tab("about:blank", in: t.window(isPrivate: true), timeout: 40), let view = tab.webView else { return }
            let url = "http://127.0.0.1:\(port)/mixed"
            guard let normal = await Media.begin(t, tab, url) else { t.check(false, "the first starts"); return }
            _ = await t.until(30) { normal.completedBytes > 0 && normal.partial != nil }
            manager.pause(normal)
            await t.sleep(0.2)
            // The normal one starts again from its first byte (this server can't continue it), and a private one at once.
            t.check(normal.resumeData == nil, "it can't be continued")
            manager.resume(normal, using: view)
            await t.sleep(0.2)
            guard let secret = await Media.begin(t, secretTab, url) else { t.check(false, "the private one starts"); return }
            _ = await t.until(30) { normal.finished && secret.finished }
            t.check(normal.destination != secret.destination && Media.contents(normal) == body && Media.contents(secret) == body,
                    "two whole files", "\(Media.describe(normal)), \(Media.describe(secret))")
            t.check(!manager.canResume(secret, using: view), "a normal window can't carry on the private one")
        },

        RegressionCase("b5d84686 list-of-20", "Starting a 21st download dropped the oldest from the list although it was still running") { t in
            let running = Media.entry(t)
            manager.adoptExternal(running)
            for _ in 0..<22 { manager.adoptExternal(Media.entry(t, finished: true)) }
            t.check(manager.items.contains { $0 === running }, "the running download is still listed")
            t.check(manager.items.count <= 20, "finished ones make room", "\(manager.items.count)")
        },

        RegressionCase("c2446b9a remove-running", "Removing a running download from the list left it running, with its name taken", engine: .webkit) { t in
            guard let (_, port) = await t.server({ _, _ in Media.file("removed.bin", Data(repeating: 5, count: 4_000_000), chunkDelay: 0.1) }),
                  let tab = await t.tab("about:blank", in: t.window(), timeout: 40) else { return }
            let before = hiddenFiles()
            guard let item = await Media.begin(t, tab, "http://127.0.0.1:\(port)/") else { t.check(false, "it starts"); return }
            _ = await t.until(30) { item.completedBytes > 0 && hiddenFiles().count > before.count }
            guard let destination = item.destination else { t.check(false, "it has a file"); return }
            manager.remove(item)
            t.check(!manager.reservedDestinations.contains(destination.path), "its name is free again")
            t.check(await t.until(30) { hiddenFiles() == before }, "its partial file goes")
            let bytes = item.download?.progress.completedUnitCount
            await t.sleep(0.4)
            t.check(item.download?.progress.completedUnitCount == bytes, "the transfer is over", "\(bytes ?? -1) bytes, then \(item.download?.progress.completedUnitCount ?? -1)")
        },

        RegressionCase("c2446b9a clear-all-private", "Clear All in a window's downloads list also cleared the private windows' downloads") { t in
            let window = t.window(), mine = Media.entry(t, finished: true), secret = Media.entry(t, isPrivate: true, finished: true)
            manager.insertForTesting(mine)
            manager.insertForTesting(secret)
            guard let tab = await t.tab("kite://settings", in: window, timeout: 40) else { return }
            let answer = await Media.call(tab, "return await kite.call('downloads.clear')") as? Bool
            t.equal(answer, true, "the page's Clear All answers")
            t.check(!manager.items.contains { $0 === mine }, "the window's own download is cleared")
            t.check(manager.items.contains { $0 === secret }, "the private window's stays")
        },

        RegressionCase("f5f7308d unknown-size", "A download of unknown size showed a stuck, nearly empty progress bar", engine: .webkit) { t in
            guard let server = try? MediaUnsizedServer(seconds: 20), let tab = await t.tab("about:blank", in: t.window(), timeout: 40) else { t.check(false, "setup"); return }
            t.afterwards { server.stop() }
            let port = await server.start()
            guard let item = await Media.begin(t, tab, "http://127.0.0.1:\(port)/") else { t.check(false, "it starts"); return }
            t.check(await t.until(30) { item.completedBytes > 0 }, "bytes arrive", Media.describe(item))
            t.check(item.displayFraction == nil, "no fraction is made up", "\(item.displayFraction ?? -1)")
            let bar = DownloadProgressBar()
            bar.display(item)
            t.check(bar.isIndeterminate, "the bar shows that it doesn't know")
        },

        RegressionCase("b15ba114 quick-download-card", "Quick downloads showed nothing in the sidebar") { t in
            let old = Preferences.shared.interface
            Preferences.shared.interface = .arc
            t.afterwards { Preferences.shared.interface = old }
            let window = t.window()
            guard let sidebar = (window.chrome as? ArcChrome)?.sidebar else { t.check(false, "a window with the sidebar"); return }
            let item = Media.entry(t, finished: true)
            manager.insertForTesting(item)
            t.check(await t.until(30) { !sidebar.downloadCard.isHidden }, "a download that was over at once has a card")
            item.completedAt = Date().addingTimeInterval(-7.6)
            sidebar.downloadsChanged()
            t.check(!sidebar.downloadCard.isHidden, "it stays a few seconds")
            t.check(await t.until(30) { sidebar.downloadCard.isHidden }, "and then goes")
        },

        RegressionCase("6d1d1d77 long-extension", "Files with a very long extension got a name over the limit, or none") { t in
            let long = String(repeating: "x", count: 300)
            for name in ["a." + long, "é." + long, String(repeating: "n", count: 250) + "." + long] {
                let safe = DownloadManager.safeFilename(name)
                t.check(safe.utf8.count <= 200 && safe.first == name.first, "\(name.prefix(6))…", "\(safe.utf8.count) bytes: \(safe.prefix(12))")
            }
            t.check(DownloadManager.safeFilename(String(repeating: "n", count: 250) + "." + long).utf8.count > 100, "a long name keeps its beginning")
        },

        // MARK: Video

        RegressionCase("62adfeb4 video-after-return", "Returning to a tab no longer looked for the video it had got meanwhile", engine: .webkit) { t in
            let stream = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=160x90,CODECS=\"avc1.42e01e,mp4a.40.2\"\n90.m3u8\n"
            let playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:1,\n90.ts\n#EXT-X-ENDLIST\n"
            guard let (server, port) = await t.server({ path, _ in
                switch path {
                case "/master.m3u8": Media.Response(type: "application/vnd.apple.mpegurl", body: Data(stream.utf8))
                case "/90.m3u8": Media.Response(type: "application/vnd.apple.mpegurl", body: Data(playlist.utf8))
                default: Media.Response(body: Data("<!doctype html><title>v</title><p id=p>text</p>".utf8))
                }
            }) else { return }
            if !VideoDownloadPrefs.enabled { VideoSniffer.setEnabled(true); t.afterwards { VideoSniffer.setEnabled(false) } }
            let window = t.window()
            guard let tab = await t.tab("http://127.0.0.1:\(port)/watch", in: window, timeout: 40),
                  await t.tab("http://127.0.0.1:\(port)/other", in: window, timeout: 40) != nil else { return }
            guard t.check(await t.until(30) { window.model.selectedTab !== tab }, "the tab is in the background") else { return }
            await t.sleep(0.3)
            _ = await t.js(tab, "document.getElementById('p').innerHTML = \"<video title='Late' data-hls='master.m3u8'></video>\"; 1")
            await t.sleep(1.2)
            t.equal(server.hits("/master.m3u8"), 0, "nothing looks at a video that came in the background")
            window.model.select(tab)
            t.check(await t.until(30) { server.hits("/master.m3u8") > 0 }, "coming back, Kite finds the video")
        },

        RegressionCase("63761a26 hostile-hls", "A page's video playlist with huge numbers crashed Kite") { t in
            for (name, lines) in [("empty byte range", "#EXT-X-BYTERANGE:"), ("huge byte range", "#EXT-X-BYTERANGE:9223372036854775807@9223372036854775807"),
                                  ("huge byte range, then the next", "#EXT-X-BYTERANGE:9223372036854775807@0\na.ts\n#EXT-X-BYTERANGE:5"),
                                  ("huge sequence number", "#EXT-X-MEDIA-SEQUENCE:18446744073709551615"), ("empty map range", "#EXT-X-MAP:URI=\"m.mp4\",BYTERANGE=\"\"")] {
                let playlist = "#EXTM3U\n\(lines)\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST\n"
                let asset = try? await VideoNativeEngine.inspectHLS(url: URL(string: "https://video.example/a.m3u8")!, inlineManifest: playlist, title: "T", context: video())
                t.check(asset?.variants.count == 1, name)
            }
        },

        RegressionCase("63761a26 hostile-dash", "A page's video manifest with huge numbers crashed Kite") { t in
            let huge = "9223372036854775807"
            for (name, duration, template) in [
                ("endless repeats", "PT10S", "<SegmentTemplate media=\"$Number$.m4s\" startNumber=\"\(huge)\"><SegmentTimeline><S d=\"9\" r=\"\(huge)\"/></SegmentTimeline></SegmentTemplate>"),
                ("huge times", "PT10S", "<SegmentTemplate media=\"$Time$.m4s\"><SegmentTimeline><S t=\"\(huge)\" d=\"\(huge)\" r=\"3\"/><S d=\"1\"/></SegmentTimeline></SegmentTemplate>"),
                ("a duration of 10^30 seconds", "PT1000000000000000000000000000000S", "<SegmentTemplate media=\"$Time$.m4s\" duration=\"1000000000000000000\" startNumber=\"\(huge)\"/>"),
                ("a number a gigabyte wide", "PT4S", "<SegmentTemplate media=\"$Number%0999999999d$.m4s\" duration=\"2\"/>"),
            ] {
                let manifest = """
                    <MPD mediaPresentationDuration="\(duration)"><Period><AdaptationSet contentType="video" mimeType="video/mp4">\(template)
                    <Representation id="v" bandwidth="9223372036854775807" height="90"/></AdaptationSet></Period></MPD>
                    """
                let asset = try? await VideoNativeEngine.inspectDASH(url: URL(string: "https://video.example/a.mpd")!, inlineManifest: manifest, title: "T", context: video())
                let segments: Int = if case .dash(let plan)? = asset?.variants.first?.nativePlan { plan.videoReps.first?.mediaSegments.count ?? 0 } else { 0 }
                t.check((1...100_000).contains(segments), name, "\(segments) segments")
            }
        },

        RegressionCase("63761a26 hostile-estimate", "A size estimate from a page's huge numbers crashed Kite") { t in
            for value in [Double.infinity, .nan, 1e300, -1e300] {
                let bytes = VideoFormat.estimateBytes(value)
                t.check(bytes >= 0, "\(value)", "\(bytes)")
            }
            t.equal(VideoFormat.addBytes(.max, .max), .max, "two huge sizes")
            t.equal(VideoFormat.estimateBytes(1000.4), 1000, "an ordinary size")
        },

        RegressionCase("c2446b9a dash-total", "A hostile video manifest could list segments without end in many representations", engine: .webkit) { t in
            // Four representations as long as one may be reach the limit of 400,000; a fifth, however short, is left out.
            func representation(_ id: Int, _ segments: Int) -> String {
                "<Representation id=\"v\(id)\" bandwidth=\"1000\" height=\"90\"><SegmentList>" + String(repeating: "<SegmentURL media=\"a\"/>", count: segments) + "</SegmentList></Representation>"
            }
            let representations = (0..<4).map { representation($0, 100_000) }.joined() + representation(4, 10)
            let manifest = """
                <MPD mediaPresentationDuration="PT10S"><Period><AdaptationSet contentType="video" mimeType="video/mp4">\(representations)</AdaptationSet></Period></MPD>
                """
            let asset = try? await VideoNativeEngine.inspectDASH(url: URL(string: "https://video.example/a.mpd")!, inlineManifest: manifest, title: "T", context: video())
            let segments: Int = if case .dash(let plan)? = asset?.variants.first?.nativePlan { plan.videoReps.reduce(0) { $0 + $1.mediaSegments.count } } else { 0 }
            t.equal(segments, 400_000, "all representations together are bounded")
        },

        // MARK: Video tools in the app

        RegressionCase("bbe914d5 one-ytdlp-program", "The first video download after an install or update waited 13 to 22 s") { t in
            guard let tools = Bundle.main.resourceURL?.appendingPathComponent("VideoTools"),
                  let files = FileManager.default.enumerator(at: tools, includingPropertiesForKeys: nil)?.allObjects as? [URL], !files.isEmpty else {
                t.check(false, "the app has its video tools"); return
            }
            // macOS checks each library separately the first time it loads.
            let libraries = files.filter { ["so", "dylib"].contains($0.pathExtension) || $0.lastPathComponent == "Python" }
            t.check(libraries.count <= 1, "yt-dlp is one program (and curl's library)", "\(libraries.count): \(libraries.prefix(4).map(\.lastPathComponent))")
            let program = (try? FileHandle(forReadingFrom: tools.appendingPathComponent("yt-dlp")))?.readData(ofLength: 4)
            t.check(program == Data([0xCF, 0xFA, 0xED, 0xFE]) || program == Data([0xCA, 0xFE, 0xBA, 0xBE]), "yt-dlp is a Mach-O program")
        },

        RegressionCase("bbe914d5 ac3-to-mka", "A video's AC-3 sound could not be saved as .mka") { t in
            let folder = t.folder(), source = folder.appendingPathComponent("a.ac3"), output = folder.appendingPathComponent("a.mka")
            guard let sound = Data(base64Encoded: ac3), (try? sound.write(to: source)) != nil,
                  let ffmpeg = Bundle.main.resourceURL?.appendingPathComponent("VideoTools/ffmpeg") else { t.check(false, "setup"); return }
            let process = Process()
            process.executableURL = ffmpeg
            process.arguments = ["-nostdin", "-loglevel", "error", "-f", "ac3", "-i", source.path, "-c", "copy", output.path]
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { t.check(false, "Kite's ffmpeg starts"); return }
            t.check(await t.until(30) { !process.isRunning } && process.terminationStatus == 0, "ffmpeg writes the .mka")
            t.check((try? Data(contentsOf: output))?.range(of: Data("A_AC3".utf8)) != nil, "it holds the AC-3 sound")
        },
    ])
}
#endif
