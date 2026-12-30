#if DEBUG
import AppKit
import Network
import WebKit

/// Regression tests: downloads, media, session data, page features, Chromium (see Regression.swift).
/// The cases are in MediaDownloadCases, MediaSessionCases, MediaPageCases and MediaChromiumCases.
/// Heavy cases whose bug has nothing to do with the engine run on WebKit only.
@MainActor
enum MediaDataRegression {
    static let group = RegressionGroup(name: "media", cases: MediaDownloadCases.cases + MediaSessionCases.cases
        + MediaPageCases.cases + MediaChromiumCases.cases)

    typealias Item = DownloadManager.Item
    typealias Response = SelfTestHTTPServer.Response

    /// The cases with a longer limit: on a busy Mac the main thread alone can stand still for many seconds.
    static func patient(_ cases: [RegressionCase]) -> [RegressionCase] {
        cases.map { item in
            var item = item
            item.timeout = 90
            return item
        }
    }

    /// A file the server sends as a download, `chunkDelay` seconds between its 32 KB pieces.
    nonisolated static func file(_ name: String, _ body: Data, chunkDelay: Double? = nil) -> Response {
        var response = Response(type: "application/octet-stream", body: body,
                                headers: ["Content-Disposition": "attachment; filename=\"\(name)\""])
        response.chunkDelay = chunkDelay
        return response
    }

    /// Starts a WebKit download of `url` from `tab`, as a page does.
    static func begin(_ t: RegressionTest, _ tab: Tab, _ url: String) async -> Item? {
        guard let view = tab.webView, let target = URL(string: url) else { return nil }
        let download = await view.startDownload(using: URLRequest(url: target))
        DownloadManager.shared.track(download, isPrivate: tab.isPrivate, webView: view)
        let item = DownloadManager.shared.items.first { $0.download === download }
        t.afterwards { forget(item) }
        return item
    }

    /// Takes the item off the list, with its file.
    static func forget(_ item: Item?) {
        guard let item else { return }
        if item.finished, let file = item.destination { try? FileManager.default.removeItem(at: file) }
        DownloadManager.shared.remove(item)
    }

    /// A list entry of no transfer.
    static func entry(_ t: RegressionTest, isPrivate: Bool = false, finished: Bool = false) -> Item {
        let item = Item(download: nil, isPrivate: isPrivate, agentVisible: false)
        item.filename = "entry.bin"
        if finished { item.finished = true; item.completedAt = Date() }
        t.afterwards { DownloadManager.shared.remove(item) }
        return item
    }

    static func contents(_ item: Item?) -> Data? { item?.destination.flatMap { try? Data(contentsOf: $0) } }

    static func describe(_ item: Item?) -> String {
        guard let item else { return "no download" }
        let errors = Mirror(reflecting: HealthMonitor.shared).descendant("events").map { "\($0)".components(separatedBy: "os_").dropFirst().map { $0.prefix { $0 != "\"" } }.suffix(3).joined(separator: " ") } ?? ""
        return "\(item.finished ? "finished" : item.failed ? "failed" : item.isPaused ? "paused" : "running") \(item.filename) \(item.failureMessage ?? "")\(item.failed ? ", last errors \(errors)" : "")"
    }

    /// Until the case ends, reading the run's downloads folder first runs `body`, on the thread that reads it (macOS's
    /// privacy prompt can block there).
    static func onReadingDownloads(_ t: RegressionTest, _ body: @escaping @Sendable () -> Void) {
        let selector = #selector(FileManager.contentsOfDirectory(atPath:))
        guard let method = class_getInstanceMethod(FileManager.self, selector) else { t.check(false, "FileManager's method"); return }
        typealias Read = @convention(c) (AnyObject, Selector, NSString, UnsafeMutableRawPointer?) -> NSArray?
        let original = method_getImplementation(method), read = unsafeBitCast(original, to: Read.self)
        let folder = AppPaths.downloads.path
        let block: @convention(block) (AnyObject, NSString, UnsafeMutableRawPointer?) -> NSArray? = { manager, path, error in
            if path as String == folder { body() }
            return read(manager, selector, path, error)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        t.afterwards { method_setImplementation(method, original) }
    }

    /// Another invisible Kite (on WebKit) with `folder` as its data folder, stopped when the case ends.
    static func launch(_ t: RegressionTest, folder: URL) -> Process? {
        guard let program = Bundle.main.executableURL else { t.check(false, "Kite's program"); return nil }
        let kite = Process()
        kite.executableURL = program
        kite.arguments = ["-KiteBackground", "YES", "-KiteDataDir", folder.path, "-restoreSession", "NO", "-agentAPIEnabled", "NO",
                          "-KitePasswordStore", "memory", "-KiteMuteAll", "YES", "-KiteEngineMode", "webkit"]
        kite.standardOutput = FileHandle.nullDevice
        kite.standardError = FileHandle.nullDevice
        guard (try? kite.run()) != nil else { t.check(false, "another Kite starts"); return nil }
        t.afterwards { if kite.isRunning { kill(kite.processIdentifier, SIGKILL); kite.waitUntilExit() } }
        return kite
    }

    /// The value of a script's `return` (it may await).
    static func call(_ tab: Tab, _ body: String) async -> Any? {
        try? await tab.webView?.kiteCallAsync(body, world: .page)
    }
}

/// Answers every request with a body whose size it never says, in small pieces, for `seconds`.
final class MediaUnsizedServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kite.regression.unsized")
    private let pieces: Int

    init(seconds: Double) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        pieces = Int(seconds * 20)
    }

    func start() async -> UInt16 {
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
        for _ in 0..<200 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return 0
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, _, _ in
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"unsized.bin\"\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in self?.piece(0, to: connection) })
        }
    }

    private func piece(_ n: Int, to connection: NWConnection) {
        guard n < pieces else { connection.cancel(); return }
        connection.send(content: Data(repeating: 7, count: 16 * 1024), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { connection.cancel(); return }
            self.queue.asyncAfter(deadline: .now() + 0.05) { self.piece(n + 1, to: connection) }
        })
    }
}
#endif
