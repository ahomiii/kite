import Foundation

/// `Kite --mcp-stdio [Kite launch arguments…]`: a stdio MCP server for clients that
/// can't speak HTTP. It forwards newline-delimited JSON-RPC from stdin to Kite's
/// local endpoint and writes the replies to stdout. It reads the URL and token from
/// agent.json, starts Kite headless (no windows, no Dock icon; see AgentHeadless)
/// when it isn't running, and re-initializes transparently when Kite restarts.
/// Arguments after `--mcp-stdio` (e.g. `-KiteDataDir <dir> -agentPort <n>`) apply to
/// the bridge (which agent.json) and to the Kite it starts. `KITE_MCP_HEADLESS=0`
/// starts the normal app instead. No AppKit: the process stays tiny.
enum StdioBridge {
    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let bridge = Bridge()
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { bridge.receive(Data(trimmed.utf8)) }
            }
            bridge.finish()
        }
        dispatchMain()
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class Bridge: @unchecked Sendable {
    private let lock = NSLock()
    private let output = DispatchQueue(label: "kite.mcp.stdout")
    private let noRedirect = NoRedirectDelegate()
    private let session: URLSession
    private var config: AgentConfig?
    private var sessionID: String?
    private var protocolVersion: String?
    private var initializeBody: Data?
    private var inFlight = 0
    private var finishing = false
    private var launchAttempted = false

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 3600
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.connectionProxyDictionary = [:]   // never via a proxy
        session = URLSession(configuration: configuration, delegate: noRedirect, delegateQueue: nil)
    }

    private func log(_ text: String) { FileHandle.standardError.write(Data("kite-mcp: \(text)\n".utf8)) }

    private func write(_ data: Data) {
        output.sync {
            var line = data
            if let last = line.last, last == UInt8(ascii: "\n") { line.removeLast() }
            line.append(UInt8(ascii: "\n"))
            FileHandle.standardOutput.write(line)
        }
    }

    private func writeError(id: Any?, code: Int, message: String) {
        guard let id, !(id is NSNull) else { return }
        let object: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        if let data = try? JSONSerialization.data(withJSONObject: object) { write(data) }
    }

    func receive(_ body: Data) {
        let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let method = message?["method"] as? String
        let id = message?["id"]
        if method == "initialize" {
            lock.withLock { initializeBody = body; sessionID = nil }
        }
        lock.withLock { inFlight += 1 }
        Task {
            await self.forward(body, id: id, isInitialize: method == "initialize")
            self.lock.withLock { self.inFlight -= 1 }
            self.exitIfDone()
        }
    }

    func finish() {
        lock.withLock { finishing = true }
        exitIfDone()
    }

    private func exitIfDone() {
        let (done, id, config) = lock.withLock { (finishing && inFlight == 0, sessionID, self.config) }
        guard done else { return }
        // End the session so Kite hides its "controlled by automated software" bar.
        if let id, let config, kiteAlive(config), let url = config.url.flatMap(URL.init(string:)) {
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            request.timeoutInterval = 2
            request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
            request.setValue(id, forHTTPHeaderField: "Mcp-Session-Id")
            let semaphore = DispatchSemaphore(value: 0)
            session.dataTask(with: request) { _, _, _ in semaphore.signal() }.resume()
            _ = semaphore.wait(timeout: .now() + 2)
        }
        exit(0)
    }

    // MARK: Forwarding

    private enum Outcome { case ok(Data?), sessionGone, unauthorized, unreachable(String), failed(String) }

    private func forward(_ body: Data, id: Any?, isInitialize: Bool) async {
        for attempt in 0..<3 {
            guard let config = await ensureConfig(forceReload: attempt > 0) else {
                writeError(id: id, code: -32000, message: "Kite isn't reachable. Start Kite (and turn on Settings › AI agents › Allow AI agents to connect, kite://settings#agents) and retry.")
                return
            }
            let outcome = await post(body, config: config, isInitialize: isInitialize)
            switch outcome {
            case .ok(let data):
                if let data, !data.isEmpty { write(data) }
                return
            case .unauthorized:
                lock.withLock { self.config = nil }   // token rotated: reread agent.json
            case .sessionGone, .unreachable:
                if case .unreachable(let why) = outcome { log("Kite unreachable (\(why)); retrying") }
                lock.withLock { self.config = nil; sessionID = nil }
                if !isInitialize, !(await reinitialize()) { continue }
            case .failed(let message):
                writeError(id: id, code: -32000, message: message)
                return
            }
        }
        writeError(id: id, code: -32000, message: "Kite didn't answer. Is it running with the agent API enabled?")
    }

    /// Replays the client's initialize after Kite restarted, so the client never notices.
    private func reinitialize() async -> Bool {
        guard let body = lock.withLock({ initializeBody }), let config = await ensureConfig(forceReload: true) else { return false }
        guard case .ok = await post(body, config: config, isInitialize: true) else { return false }
        let note = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        _ = await post(note, config: config, isInitialize: false)
        return true
    }

    /// The Kite that proved itself (isKite) still runs. Checked before every request that
    /// carries the token: once it quits, another program (another user's) could take its
    /// port, and a cached config must then be proved again instead of trusted.
    private func kiteAlive(_ config: AgentConfig) -> Bool {
        guard let pid = config.pid, pid > 1 else { return false }
        return kill(pid, 0) == 0
    }

    private func post(_ body: Data, config: AgentConfig, isInitialize: Bool) async -> Outcome {
        guard let url = config.url.flatMap(URL.init(string:)) else { return .unreachable("no URL") }
        guard kiteAlive(config) else { return .unreachable("Kite quit") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("kite-mcp-stdio", forHTTPHeaderField: "User-Agent")
        // While this process lives the agent counts as connected (a headless Kite stays up).
        request.setValue(String(getpid()), forHTTPHeaderField: "X-Kite-Bridge-PID")
        let (sid, version) = lock.withLock { (sessionID, protocolVersion) }
        if !isInitialize, let sid { request.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id") }
        if !isInitialize, let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed("Bad response") }
            switch http.statusCode {
            case 200:
                if isInitialize {
                    let newID = http.value(forHTTPHeaderField: "Mcp-Session-Id")
                    let version = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
                        .flatMap { $0["result"] as? [String: Any] }?["protocolVersion"] as? String
                    lock.withLock { sessionID = newID; if let version { protocolVersion = version } }
                }
                if http.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true {
                    // Not used by Kite today; handle anyway: each `data:` event is one message.
                    let text = String(decoding: data, as: UTF8.self)
                    for event in text.components(separatedBy: "\n\n") {
                        let payload = event.split(separator: "\n").filter { $0.hasPrefix("data:") }
                            .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }.joined()
                        if !payload.isEmpty { write(Data(payload.utf8)) }
                    }
                    return .ok(nil)
                }
                return .ok(data)
            case 202, 204: return .ok(nil)
            case 401: return .unauthorized
            case 404 where !isInitialize: return .sessionGone
            case let code where [400, 403, 429].contains(code) && (data.first == UInt8(ascii: "{") || data.first == UInt8(ascii: "[")):
                return .ok(data)   // JSON-RPC error (user denied access, approval busy, no session)
            default:
                return .failed("Kite answered HTTP \(http.statusCode): \(String(decoding: data.prefix(300), as: UTF8.self))")
            }
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    // MARK: Finding (and starting) Kite

    private func ensureConfig(forceReload: Bool) async -> AgentConfig? {
        if !forceReload, let config = lock.withLock({ config }) { return config }
        if let config = AgentConfig.load(), config.enabled != false, let pid = config.pid, kill(pid, 0) == 0, config.url != nil {
            if await isKite(config) {
                lock.withLock { self.config = config }
                return config
            }
            log("the program on port \(config.port ?? 0) didn't prove it is Kite (agent.json is stale, or Kite is older than this bridge: restart Kite)")
        }
        if AgentConfig.load()?.enabled == false {
            log("the agent API is turned off in Kite's settings")
            return nil
        }
        guard lock.withLock({ () -> Bool in let first = !launchAttempted; launchAttempted = true; return first }) || forceReload else { return nil }
        launchKite()
        let deadline = Date().addingTimeInterval(20)
        var refused: String?   // an endpoint that failed the proof isn't asked again
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard let config = AgentConfig.load(), let pid = config.pid, kill(pid, 0) == 0, let url = config.url else { continue }
            let endpoint = "\(url) \(pid) \(config.token)"
            if endpoint == refused { continue }
            if await isKite(config) {
                lock.withLock { self.config = config }
                return config
            }
            refused = endpoint
        }
        return nil
    }

    /// Before the token goes anywhere: the endpoint must be on this Mac's loopback
    /// address and must prove that it holds the token (AgentProof). agent.json can be
    /// stale (Kite crashed and something else now listens on its port, with Kite's old
    /// pid reused): that program gets a random challenge and nothing else.
    private func isKite(_ config: AgentConfig) async -> Bool {
        guard let url = config.url.flatMap(URL.init(string:)), url.scheme == "http", url.host == "127.0.0.1" else { return false }
        var generator = SystemRandomNumberGenerator()
        let challenge = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.setValue(challenge, forHTTPHeaderField: AgentProof.challengeHeader)
        guard let (_, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return false }
        return http.value(forHTTPHeaderField: AgentProof.proofHeader) == AgentProof.proof(token: config.token, challenge: challenge)
    }

    private func launchKite() {
        let environment = ProcessInfo.processInfo.environment
        if environment["KITE_MCP_NO_LAUNCH"] != nil { log("Kite isn't running"); return }
        // Our own arguments after --mcp-stdio go to Kite too (data folder, port, profile…).
        var arguments = Array(CommandLine.arguments.dropFirst(2))
        if let dir = environment["KITE_PROFILE_DIR"], !arguments.contains("-KiteDataDir") { arguments += ["-KiteDataDir", dir] }
        let headless = environment["KITE_MCP_HEADLESS"] != "0"
        if headless { arguments = ["-KiteHeadless", "YES"] + arguments }
        // This binary lives in Kite.app/Contents/MacOS; open that bundle without activating it.
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard bundle.pathExtension == "app" else {
            // A bare `swift build` binary: start it directly, in its own session so it
            // outlives this bridge.
            log("starting \(executable.path)\(headless ? " headless" : "")")
            spawnDetached(executable.path, arguments)
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // -n: a new process even if another Kite (other profile or data folder) runs;
        // a second one on the same data folder hands over and quits (instance lock).
        process.arguments = ["-n", "-g", bundle.path] + (arguments.isEmpty ? [] : ["--args"] + arguments)
        log("starting Kite\(headless ? " headless" : "") (\(bundle.path))")
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    private func spawnDetached(_ path: String, _ arguments: [String]) {
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        var pid: pid_t = 0
        _ = posix_spawn(&pid, path, &actions, &attributes, argv, environ)
        for pointer in argv { free(pointer) }
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
    }
}
