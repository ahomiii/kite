#if DEBUG
import AppKit
import PDFKit
import WebKit

/// Part of `-KiteSecuritySelfTest`: downloads the server refuses, asks a password for or breaks
/// off, the hidden partial files, and window.print(). Local server only; the sign-in sheet and
/// the print panel are replaced by hooks, so nothing is shown.
@MainActor
enum DownloadPrintChecks {
    private static let payload = Data((0..<1_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })

    static func run(_ app: AppDelegate, _ check: (Bool, String) -> Void) async {
        await leftovers(check)

        let payload = Self.payload
        let server = try? SelfTestHTTPServer(routeWithHeaders: { path, headers in
            typealias Response = SelfTestHTTPServer.Response
            let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
            let query = parts.count > 1 ? parts[1] : ""
            func page(_ body: String, status: String = "200 OK") -> Response {
                Response(status: status, body: Data("<!doctype html><title>fixture</title>\(body)".utf8))
            }
            func file(_ status: String, _ body: Data, _ extra: [String: String] = [:]) -> Response {
                Response(status: status, type: "application/octet-stream", body: body,
                         headers: ["Content-Disposition": "attachment; filename=\"kite-check.bin\""].merging(extra) { $1 })
            }
            let ranges = ["ETag": "\"v1\"", "Accept-Ranges": "bytes", "Last-Modified": "Mon, 01 Dec 2025 00:00:00 GMT"]
            let start = headers["range"].flatMap { Int($0.dropFirst("bytes=".count).prefix { $0 != "-" }) }
            switch parts[0] {
            case "/error": return file("\(query) Error", Data("error body".utf8))
            case "/error-page": return page("<p id=e>not here</p>", status: "404 Not Found")
            case "/links": return page("<a id=a href='/error?500' download='kite-check.bin'>x</a><a id=d href='data:text/plain,kite' download='kite-check.txt'>y</a>")
            case "/slow", "/then404", "/norange":   // 1.5 MB in about 2 s
                var slow = file("200 OK", payload, ranges)
                slow.chunkDelay = 0.04
                guard let start else { return parts[0] == "/then404" && Counter.next(path) > 1 ? file("404 Not Found", Data("gone".utf8)) : slow }
                if parts[0] == "/slow" {
                    return file("206 Partial Content", payload.subdata(in: start..<payload.count),
                                ranges.merging(["Content-Range": "bytes \(start)-\(payload.count - 1)/\(payload.count)"]) { $1 })
                }
                _ = Counter.next(path)
                return parts[0] == "/norange" ? file("200 OK", payload, ranges) : file("404 Not Found", Data("gone".utf8))
            case "/busy-once": return Counter.next(path) == 1 ? file("503 Service Unavailable", Data("busy".utf8)) : file("200 OK", payload)
            case "/auth", "/auth-page":
                guard headers["authorization"] == "Basic " + Data("user:pass".utf8).base64EncodedString() else {
                    return Response(status: "401 Unauthorized", type: "text/plain", body: Data("no".utf8),
                                    headers: ["WWW-Authenticate": "Basic realm=\"\(query)\""])
                }
                return parts[0] == "/auth" ? file("200 OK", Data("secret".utf8)) : page("<p>in</p>")
            case "/print": return page("""
                <p>outer text</p><iframe src='/print-frame'></iframe><script>
                var log = []; addEventListener('beforeprint', () => log.push('before'));
                addEventListener('afterprint', () => log.push('after'))</script>
                """)
            case "/print-frame": return page("<p>inner words</p>")
            case "/print-on-load": return page("<p>ticket</p><script>window.print(); document.title = 'went on'</script>")
            default: return page("<p>page</p>")
            }
        })
        guard let server, await server.start() != 0 else { check(false, "download checks: the local server starts"); return }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        let controller = app.openWindow(model: BrowserModel(isPrivate: false))
        defer { controller.close() }
        await downloads(controller, base, check)
        await signIn(app, controller, base, check)
        await printing(app, controller, base, check)
    }

    private enum Counter {
        nonisolated(unsafe) private static var counts: [String: Int] = [:]
        private static let lock = NSLock()
        static func next(_ key: String) -> Int { lock.withLock { counts[key, default: 0] += 1; return counts[key]! } }
    }

    private static func sleep(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private static func until(_ timeout: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if done() { return true }; await sleep(0.03) }
        return done()
    }

    private static func open(_ controller: BrowserWindowController, _ url: String, select: Bool = true) async -> Tab {
        let tab = controller.model.newTab(url: URL(string: url), select: select)
        if select { controller.showSelectedTab() } else { tab.loadInBackground(size: NSSize(width: 800, height: 600)) }
        _ = await until(8) { tab.webView?.isLoading == false && tab.committedURL != nil }
        return tab
    }

    private static func js(_ tab: Tab, _ body: String) async -> String {
        guard let webView = tab.webView else { return "no web view" }
        do { return "\(try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page) ?? "nil")" }
        catch { return "error: \(error.localizedDescription)" }
    }

    /// Everything in the downloads folder, hidden files too.
    private static func files() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: AppPaths.downloads.path)) ?? [])
    }

    private static var recordFolder: String { AppPaths.support.appendingPathComponent("Partial Downloads").path }

    private static func isRecorded(_ file: URL?) -> Bool {
        guard let file, let records = try? FileManager.default.contentsOfDirectory(atPath: recordFolder) else { return false }
        return records.contains { (try? Data(contentsOf: URL(fileURLWithPath: recordFolder + "/" + $0)))?.range(of: Data(file.path.utf8) + [0]) != nil }
    }

    /// The download that `start` starts.
    private static func item(_ start: () async -> Void) async -> DownloadManager.Item? {
        let last = DownloadManager.shared.items.first
        await start()
        _ = await until(8) { DownloadManager.shared.items.first !== last }
        let item = DownloadManager.shared.items.first
        return item === last ? nil : item
    }

    private static func begin(_ tab: Tab, _ url: String, agent: Bool = false) async -> DownloadManager.Item? {
        await item {
            let download = await tab.webView?.startDownload(using: URLRequest(url: URL(string: url)!))
            if let download { DownloadManager.shared.track(download, isPrivate: tab.isPrivate, webView: tab.webView, skipPrompt: agent) }
        }
    }

    private static func over(_ item: DownloadManager.Item?, _ timeout: Double = 12) async -> Bool {
        await until(timeout) { item.map { $0.finished || $0.failed } ?? true }
    }

    private static func describe(_ item: DownloadManager.Item?) -> String {
        guard let item else { return "no download" }
        return "\(item.finished ? "done" : item.failed ? "failed" : "running"), \(item.failureMessage ?? "no reason")"
    }

    private static func forget(_ item: DownloadManager.Item?) {
        guard let item else { return }
        if item.finished, let file = item.destination { try? FileManager.default.removeItem(at: file) }
        DownloadManager.shared.remove(item)
    }

    // MARK: Server errors, cancel, pause

    private static func downloads(_ controller: BrowserWindowController, _ base: String, _ check: (Bool, String) -> Void) async {
        let manager = DownloadManager.shared
        let tab = await open(controller, base + "/links")
        let before = files()

        func refused(_ item: DownloadManager.Item?, _ status: String, _ way: String) async {
            let ended = await over(item)
            await sleep(0.2)
            check(ended && item?.failed == true && item?.finished == false && item?.failureMessage?.contains("(\(status))") == true && files() == before,
                  "an HTTP \(status) is a failed download with a reason and no file: \(way) (\(describe(item)), \(files().subtracting(before).sorted()))")
            forget(item)
        }
        await refused(await item { tab.load(URL(string: base + "/error?404")!) }, "404", "a page load that turns into a download")
        await refused(await item { _ = await js(tab, "document.getElementById('a').click()") }, "500", "a link with the download attribute")
        await refused(await begin(tab, base + "/error?403", agent: true), "403", "the agents' download tool")
        let linked = await item {
            guard let webView = tab.webView, let delegate = webView.navigationDelegate as? NSObject else { return }
            let selector = NSSelectorFromString("_webView:contextMenuDidCreateDownload:")
            guard delegate.responds(to: selector) else { return }
            let download = await webView.startDownload(using: URLRequest(url: URL(string: base + "/error?410")!))
            delegate.perform(selector, with: webView, with: download)
        }
        check(linked != nil, "Download Linked File reaches the download list")
        await refused(linked, "410", "Download Linked File")

        let data = await item { _ = await js(tab, "document.getElementById('d').click()") }
        _ = await over(data)
        check(data?.finished == true, "a data: link still downloads (\(describe(data)))")
        forget(data)

        tab.load(URL(string: base + "/error-page")!)
        _ = await until(8) { tab.committedURL?.path == "/error-page" && tab.webView?.isLoading == false }
        let shown = await js(tab, "return document.getElementById('e').textContent")
        check(shown == "not here", "a page with an error status still shows in its tab (\(shown))")
        guard let webView = tab.webView else { check(false, "download checks: the tab has a web view"); return }

        let retried = await begin(tab, base + "/busy-once")
        _ = await over(retried)
        let first = describe(retried)
        if let retried { manager.resume(retried, using: webView) }
        _ = await until(8) { retried?.finished == true }
        check(retried?.finished == true && retried?.failureMessage == nil && saved(retried) == payload,
              "a refused download can be tried again (\(first); then \(describe(retried)))")
        forget(retried)

        // Cancel.
        let cancelled = await begin(tab, base + "/slow?cancel")
        _ = await until(8) { size(cancelled?.partial) > 200_000 }
        let partial = cancelled?.partial
        check(partial.map { files().contains($0.lastPathComponent) } == true && isRecorded(partial), "a running download has a partial file, and it is recorded")
        if let cancelled { manager.cancel(cancelled) }
        let cleared = await until(4) { files() == before }
        check(cleared && cancelled?.failed == true && cancelled?.failureMessage == "Canceled" && !FileManager.default.fileExists(atPath: recordFolder),
              "cancelling a download deletes its partial file and the record of it (\(describe(cancelled)), \(files().subtracting(before).sorted()))")
        forget(cancelled)

        // Pause and resume: the server continues, starts again, or has lost the file.
        for (path, whole) in [("/slow?resume", true), ("/norange?resume", true), ("/then404?resume", false)] {
            let item = await begin(tab, base + path)
            _ = await until(8) { size(item?.partial) > 200_000 }
            guard let item else { check(false, "\(path): starts"); continue }
            manager.pause(item)
            _ = await until(4) { item.resumeData != nil }
            await sleep(0.2)
            let kept = item.isPaused && item.partial.map { files().contains($0.lastPathComponent) } == true && isRecorded(item.partial)
            manager.resume(item, using: webView)
            _ = await until(4) { !item.isPaused }
            let ended = await over(item)
            if whole {
                check(kept && ended && item.finished && saved(item) == payload && files().subtracting(before).count == 1,
                      "a paused download keeps its partial file and resumes to the whole file: \(path) (\(describe(item)), \(size(item.destination)) bytes)")
            } else {
                await sleep(0.2)
                check(kept && ended && item.failed && item.failureMessage?.contains("(404)") == true && files() == before,
                      "a resume the server answers with an error fails, and its error page is not saved (\(describe(item)), \(files().subtracting(before).sorted()))")
            }
            forget(item)
        }
        let paused = await begin(tab, base + "/slow?paused")
        _ = await until(8) { size(paused?.partial) > 200_000 }
        if let paused {
            manager.pause(paused)
            _ = await until(4) { paused.resumeData != nil }
            manager.cancel(paused)
        }
        check(await until(4) { files() == before }, "cancelling a paused download deletes its partial file (\(files().subtracting(before).sorted()))")
        forget(paused)
        let quitting = await begin(tab, base + "/slow?quit")
        _ = await until(8) { size(quitting?.partial) > 200_000 }
        manager.willTerminate()
        check(files() == before, "quitting deletes the partial file of a running download (\(files().subtracting(before).sorted()))")
        forget(quitting)
        controller.model.close(tab)
    }

    private static func size(_ file: URL?) -> Int {
        file.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int } ?? 0
    }

    private static func saved(_ item: DownloadManager.Item?) -> Data? { item?.destination.flatMap { try? Data(contentsOf: $0) } }

    /// What a crash left: only recorded files go, and not those of a Kite that still runs.
    private static func leftovers(_ check: (Bool, String) -> Void) async {
        let folder = AppPaths.downloads.appendingPathComponent("kite-check-\(UUID().uuidString)")
        let records = folder.appendingPathComponent("records")
        try? FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func make(_ name: String) -> URL {
            let file = folder.appendingPathComponent(name)
            try? Data("x".utf8).write(to: file)
            return file
        }
        let crashed = make(".kite-crashed.download"), unrecorded = make(".kite-other.download"), own = make("notes.txt"), running = make(".kite-running.download")
        let record = records.appendingPathComponent("crashed")
        try? (Data((crashed.path + "\0" + own.path + "\0").utf8) + Data(unrecorded.path.utf8)).write(to: record)   // the last one cut off
        let other = PartialDownloads(folder: records)   // another Kite, still running
        await withCheckedContinuation { done in other.add(running) { done.resume() } }
        await withCheckedContinuation { done in PartialDownloads(folder: records).cleanLeftovers { done.resume() } }
        let exists = { (file: URL) in FileManager.default.fileExists(atPath: file.path) }
        check(!exists(crashed) && !exists(record), "a crash's recorded partial file is deleted at the next launch")
        check(exists(unrecorded) && exists(own), "files Kite didn't record, or that aren't partial downloads, stay")
        check(exists(running) && exists(records), "a partial file of a Kite that still runs stays")
        other.discardAllBeforeQuit()
        check(!exists(running) && !exists(records), "quitting deletes the partial files, and leaves no record")
    }

    // MARK: HTTP sign-in

    private static func signIn(_ app: AppDelegate, _ controller: BrowserWindowController, _ base: String, _ check: (Bool, String) -> Void) async {
        let tab = await open(controller, base + "/page")
        let before = files()
        var asked: [String] = [], answer: URLCredential?
        Dialogs.credentialsForTesting = { asked.append($0); return answer }
        defer { Dialogs.credentialsForTesting = nil; UserWindow.testWindowsCount = false }
        let right = URLCredential(user: "user", password: "pass", persistence: .forSession)
        answer = right

        func refused(_ item: DownloadManager.Item?, _ name: String) async {
            _ = await over(item)
            await sleep(0.2)
            check(item?.failed == true && item?.failureMessage?.contains("sign-in (401)") == true && files() == before, "\(name) (\(describe(item)), asked \(asked.count))")
            forget(item)
        }
        await refused(await begin(tab, base + "/auth?one"), "a download that needs a password fails in a window nobody sees")
        check(asked.isEmpty, "…without asking")
        UserWindow.testWindowsCount = true
        await refused(await begin(tab, base + "/auth?one", agent: true), "an agent's download that needs a password fails")
        let hidden = app.openWindow(model: BrowserModel(isPrivate: false), hidden: true)
        let agentTab = await open(hidden, base + "/page")
        await refused(await begin(agentTab, base + "/auth?one"), "a download from an agent's off-screen window that needs a password fails")
        check(asked.isEmpty, "…and neither asks the user")

        answer = nil
        await refused(await begin(tab, base + "/auth?one"), "cancelling the sign-in sheet fails the download")
        check(asked.count == 1, "the sign-in sheet shows for the user's own download (\(asked))")
        answer = right
        let first = await begin(tab, base + "/auth?one")
        _ = await over(first)
        check(first?.finished == true && saved(first) == Data("secret".utf8) && asked.count == 2 && asked.last?.hasPrefix("Sign in to 127.0.0.1") == true,
              "the right password downloads the file (\(describe(first)), asked \(asked))")
        forget(first)
        let second = await begin(tab, base + "/auth?one", agent: true)
        _ = await over(second)
        check(second?.finished == true && asked.count == 2, "the next download uses that password without asking (\(describe(second)), asked \(asked.count))")
        forget(second)
        // Signing in to a page counts for the site's downloads too, in the same kind of window only.
        tab.load(URL(string: base + "/auth-page?two")!)
        _ = await until(8) { tab.committedURL?.path == "/auth-page" }
        let count = asked.count
        let third = await begin(tab, base + "/auth?two")
        _ = await over(third)
        check(count == 3 && third?.finished == true && asked.count == 3, "a page's sign-in is used for its downloads (\(describe(third)), asked \(asked.count))")
        forget(third)
        let privateWindow = app.openWindow(model: BrowserModel(isPrivate: true))
        let privateTab = await open(privateWindow, base + "/page")
        answer = nil
        await refused(await begin(privateTab, base + "/auth?two"), "a private window doesn't use a normal window's password")
        check(asked.count == 4, "…it asks (\(asked.count))")
        privateWindow.close()
        hidden.close()
        controller.model.close(tab)
    }

    // MARK: window.print()

    private static func printing(_ app: AppDelegate, _ controller: BrowserWindowController, _ base: String, _ check: (Bool, String) -> Void) async {
        var jobs: [(operation: NSPrintOperation, close: @MainActor () -> Void)] = []
        SavePage.printPanelForTesting = { jobs.append(($0, $1)) }
        defer { SavePage.printPanelForTesting = nil; UserWindow.testWindowsCount = false }
        let tab = await open(controller, base + "/print")
        let printFrame = "window.step = 'called'; frames[0].print(); window.step = 'went on'; return step"

        let ignored = await js(tab, printFrame)
        check(jobs.isEmpty && ignored == "went on", "window.print() does nothing in a window nobody sees, and the page goes on (\(ignored))")
        UserWindow.testWindowsCount = true
        let hidden = app.openWindow(model: BrowserModel(isPrivate: false), hidden: true)
        let agentTab = await open(hidden, base + "/print")
        let agents = await js(agentTab, printFrame)
        let agentCall = AgentHooks.Call("click", client: "self-test", target: tab)
        AgentHooks.callStarted(agentCall)
        let driven = await js(tab, printFrame)
        AgentHooks.callEnded(agentCall, on: tab)
        check(jobs.isEmpty && agents == "went on" && driven == "went on",
              "nor in an agent's off-screen window, nor in a tab an agent's call works in (\(agents), \(driven), \(jobs.count) panels)")
        hidden.close()

        // In front: the frame that asked, and its script waits for the panel.
        var went = false
        let script = Task { @MainActor in let value = await js(tab, printFrame); went = true; return value }
        _ = await until(5) { !jobs.isEmpty }
        await sleep(0.3)
        check(jobs.count == 1 && !went, "window.print() opens the print panel in the front tab, and the script waits (\(jobs.count) panels)")
        if let job = jobs.first, let window = controller.window {
            let pdf = AppPaths.downloads.appendingPathComponent("kite-check-print.pdf")
            let text = await printed(job.operation, to: pdf, in: window)
            check(text.contains("inner words") && !text.contains("outer text"), "it prints the frame that asked (“\(text.prefix(60))”)")
            job.close()
        }
        _ = await until(5) { went }
        let after = went ? await script.value : "still waiting"
        let events = await js(tab, "await new Promise(r => setTimeout(r, 300)); return log.join()")
        check(after == "went on" && events == "before,after", "after printing, the script goes on and the page got beforeprint and afterprint (\(after), \(events))")

        // A loop of print() calls.
        let start = Date()
        _ = await js(tab, "for (let i = 0; i < 4; i++) window.print(); return 1")
        check(jobs.count == 1 && Date().timeIntervalSince(start) > 0.8, "a page calling print() in a loop gets no second panel (\(jobs.count))")
        await sleep(max(0, ScriptPrint.pause(after: 1) - Date().timeIntervalSince(start) + 0.2))
        let again = Task { @MainActor in await js(tab, "window.print(); return 1") }
        check(await until(3) { jobs.count == 2 }, "later it may ask again (\(jobs.count))")
        jobs.last?.close()
        _ = await again.value
        check((1...8).map(ScriptPrint.pause) == [2, 4, 8, 16, 32, 32, 32, 32], "each panel doubles the pause, up to 32 seconds")

        // A background tab.
        jobs = []
        let background = await open(controller, base + "/print-on-load", select: false)
        _ = await until(5) { background.webView?.title == "went on" }
        check(jobs.isEmpty && background.webView?.title == "went on", "a background tab that prints shows nothing, and its script goes on")
        controller.model.select(background)
        check(await until(3) { jobs.count == 1 }, "its print panel opens when the tab comes to the front (\(jobs.count))")
        jobs.last?.close()
        controller.model.select(tab)
        controller.model.select(background)
        await sleep(0.5)
        check(jobs.count == 1, "once (\(jobs.count))")
        controller.model.select(tab)
        let moved = await open(controller, base + "/print-on-load", select: false)
        moved.load(URL(string: base + "/page")!)
        _ = await until(5) { moved.committedURL?.path == "/page" }
        controller.model.select(moved)
        await sleep(0.5)
        check(jobs.count == 1, "not for a page that is gone by then (\(jobs.count))")
        for tab in [tab, background, moved] { controller.model.close(tab) }
    }

    /// Runs the job into a file, without panels, and reads its text.
    private static func printed(_ operation: NSPrintOperation, to file: URL, in window: NSWindow) async -> String {
        operation.printInfo.jobDisposition = .save
        operation.printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        _ = await until(10) { size(file) > 0 }
        await sleep(0.3)
        defer { try? FileManager.default.removeItem(at: file) }
        return PDFDocument(url: file)?.string ?? "no file"
    }
}
#endif
