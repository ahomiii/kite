#if DEBUG
import AppKit
import Network
import WebKit

// What the performance cases measure with: CPU time of the main thread (it doesn't depend on how busy the Mac is),
// calls of system methods, main-thread stalls, a server whose answer never ends.

enum PerfClock {
    /// CPU time this thread has used so far (ms).
    static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
    static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    /// CPU time (ms) the main thread spends while `body` runs.
    @MainActor static func mainCPU(_ body: @MainActor () async -> Void) async -> Double {
        let start = cpu()
        await body()
        return cpu() - start
    }
    @MainActor static func mainCPU(_ body: @MainActor () -> Void) -> Double {
        let start = cpu()
        body()
        return cpu() - start
    }
    /// This process's memory footprint (MB).
    static func footprint() -> Double { Double(TaskManager.usage(of: getpid())?.footprint ?? 0) / 1_048_576 }
}

/// A number several threads count.
final class PerfCount: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    func add(_ more: Int = 1) { lock.withLock { number += more } }
    var value: Int { lock.withLock { number } }
}

/// Weak, for "is it gone" checks.
final class PerfWeak<T: AnyObject> {
    weak var object: T?
    init(_ object: T?) { self.object = object }
}

@MainActor
extension RegressionTest {
    /// Replaces an Objective-C method until the case ends. `make` gets the present implementation and returns the
    /// block that stands in for it.
    func replace(_ type: AnyClass, _ selector: String, _ make: (IMP) -> Any) {
        guard let method = class_getInstanceMethod(type, NSSelectorFromString(selector)) else { check(false, "\(type) has \(selector)"); return }
        let old = method_getImplementation(method)
        let new = imp_implementationWithBlock(make(old))
        method_setImplementation(method, new)
        afterwards { method_setImplementation(method, old) }
    }

    /// A stored property the app keeps to itself, read.
    func stored(_ object: Any, _ name: String) -> Any? {
        guard let value = Mirror(reflecting: object).children.first(where: { $0.label == name })?.value else { check(false, "\(type(of: object)) has \(name)"); return nil }
        let mirror = Mirror(reflecting: value)
        return mirror.displayStyle == .optional ? mirror.children.first?.value : value
    }

    /// The same, set (Swift classes have Objective-C instance variables too). `T` is the property's exact type.
    @discardableResult
    func store<T>(_ value: T, in object: AnyObject, _ name: String) -> Bool {
        guard let variable = class_getInstanceVariable(type(of: object), name) else { return check(false, "\(type(of: object)) has \(name)") }
        let place = Unmanaged.passUnretained(object).toOpaque() + ivar_getOffset(variable)
        place.assumingMemoryBound(to: T.self).pointee = value
        return true
    }

    /// Runs `body` while a second Kite, with a profile folder of its own, waits in `main` after its background launch
    /// work began (the benchmarks' pause). It is killed there: no window, no website data.
    func pausedLaunch<T>(_ data: URL, _ body: (pid_t) async -> T) async -> T? {
        // The bare program, outside an app: macOS gives it no Dock icon and never makes it the active app.
        let files = FileManager.default, place = folder(), program = place.appendingPathComponent("MacOS/Kite")
        try? files.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? files.copyItem(at: Bundle.main.executableURL!, to: program)
        try? files.createSymbolicLink(at: place.appendingPathComponent("Frameworks"), withDestinationURL: Bundle.main.privateFrameworksURL!)
        let kite = Process()
        kite.executableURL = program
        kite.arguments = ["-KiteBackground", "YES", "-KiteDataDir", data.path, "-restoreSession", "NO", "-agentAPIEnabled", "NO",
                          "-KitePasswordStore", "memory", "-KiteMuteAll", "YES"]
        kite.environment = ProcessInfo.processInfo.environment.merging(["KITE_BENCH": "1", "KITE_BENCH_PAUSE": "60"]) { $1 }
        kite.standardOutput = FileHandle.nullDevice
        kite.standardError = FileHandle.nullDevice
        do { try kite.run() } catch { check(false, "a second Kite starts"); return nil }
        defer { kill(kite.processIdentifier, SIGKILL) }
        return await body(kite.processIdentifier)
    }

    /// A process's stacks and loaded images (`sample`).
    func sample(_ pid: pid_t) async -> String {
        let sample = Process(), report = folder().appendingPathComponent("sample.txt")
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = ["\(pid)", "1", "100", "-file", report.path]
        sample.standardOutput = FileHandle.nullDevice
        sample.standardError = FileHandle.nullDevice
        try? sample.run()
        _ = await until(40) { !sample.isRunning }
        return (try? String(contentsOf: report, encoding: .utf8)) ?? ""
    }

    /// Kite's isolated world of the page.
    func kiteJS(_ view: WKWebView?, _ body: String) async -> Any? {
        guard let view else { return nil }
        return try? await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: FeatureWorld.world)
    }

    /// A web view of the case's own, in no window, whose pages get `scripts` (document start, every frame, Kite's world).
    func plainView(_ scripts: [String], setUp: (WKWebViewConfiguration) -> Void = { _ in }) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        for script in scripts {
            configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: FeatureWorld.world))
        }
        setUp(configuration)
        return WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
    }

    func load(_ view: WKWebView, _ url: String) async -> Bool {
        guard let target = URL(string: url) else { return check(false, "address \(url)") }
        view.load(URLRequest(url: target))
        return check(await until(40) { !view.isLoading && view.url == target }, "\(url) loads")
    }

    func endless(_ paths: Set<String>, type: String, start: String = "", other: String = "", pause: Int = 0) async -> PerfEndlessServer? {
        guard let server = try? PerfEndlessServer(paths, type: type, start: start, other: other, pause: pause), await server.start() else { check(false, "endless server"); return nil }
        afterwards { server.stop() }
        return server
    }
}

/// An HTTP server on 127.0.0.1 whose answer to `paths` never ends (as fast as the client reads). Other paths get `other`.
final class PerfEndlessServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "kite.regression.endless")
    private let paths: Set<String>, type: String, first: Data, other: Data
    /// Milliseconds between two pieces.
    private let pause: Int
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var bytes = 0, begun = 0, ended = 0
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    /// Bytes the endless answers have handed to the network, and how many began and were hung up on.
    var sent: Int { lock.withLock { bytes } }
    var started: Int { lock.withLock { begun } }
    var closed: Int { lock.withLock { ended } }

    init(_ paths: Set<String>, type: String, start: String, other: String, pause: Int) throws {
        self.pause = pause
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        (self.paths, self.type, first, self.other) = (paths, type, Data(start.utf8), Data(other.utf8))
    }

    func start() async -> Bool {
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
        for _ in 0..<200 where port == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        return port != 0
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections.forEach { $0.cancel() }; connections = [] }
    }

    private func serve(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, let line = String(data: data, encoding: .utf8)?.split(separator: "\r\n").first else { connection.cancel(); return }
            let parts = line.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1].split(separator: "?").first ?? "/") : "/"
            guard self.paths.contains(path) else {
                let status = self.other.isEmpty ? "404 Not Found" : "200 OK"
                let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(self.other.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + self.other, completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            self.lock.withLock { self.begun += 1 }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(self.type)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + self.first, completion: .contentProcessed { _ in self.more(connection) })
        }
    }

    private static let chunk = Data(String(repeating: "#EXTINF:4,\nsegment.ts\n", count: 3000).utf8)

    private func more(_ connection: NWConnection) {
        connection.send(content: Self.chunk, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { self.lock.withLock { self.ended += 1 }; connection.cancel(); return }
            self.lock.withLock { self.bytes += Self.chunk.count }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(self.pause)) { self.more(connection) }
        })
    }
}
#endif
