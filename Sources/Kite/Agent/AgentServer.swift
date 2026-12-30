import CryptoKit
import Foundation
import Network

/// Connection details agents read: `~/Library/Application Support/Kite/agent.json`
/// (mode 0600): `{url, port, token, pid, app, enabled}`. The token is generated
/// once and kept across launches.
struct AgentConfig: Codable {
    var url: String?
    var port: Int?
    var token: String
    var pid: Int32?
    var app: String?
    var enabled: Bool?

    static var fileURL: URL { AppPaths.support.appendingPathComponent("agent.json") }

    static func load() -> AgentConfig? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(AgentConfig.self, from: data)
    }

    @discardableResult func save() -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return false }
        let target = Self.fileURL
        let temp = target.deletingLastPathComponent().appendingPathComponent(".agent.json.\(getpid())")
        // Created 0600 from the start, then renamed over the old file.
        guard FileManager.default.createFile(atPath: temp.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else { return false }
        guard rename(temp.path, target.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
        return true
    }

    static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()   // arc4random: cryptographically secure
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }
}

/// How the stdio bridge checks that the program answering on agent.json's port is
/// the Kite that wrote agent.json, before it sends the token there: it sends a
/// random challenge (`GET /mcp` with `X-Kite-Challenge`), and only a holder of the
/// token can answer with this HMAC. A stale agent.json (Kite crashed, another
/// program took the port) then costs nothing: the bridge never sends the token.
enum AgentProof {
    static let challengeHeader = "x-kite-challenge"
    static let proofHeader = "X-Kite-Proof"

    static func isChallenge(_ text: String) -> Bool {
        (32...128).contains(text.utf8.count) && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func proof(token: String, challenge: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(("kite-agent-proof-v1:" + challenge).utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }
}

struct HTTPRequest {
    var method = ""
    var path = ""
    var headers: [String: String] = [:]   // lowercased names
    var body = Data()
    subscript(_ name: String) -> String? { headers[name] }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    static func json(_ object: Any, status: Int = 200, headers: [String: String] = [:]) -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "application/json"
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .fragmentsAllowed])) ?? Data()
        return HTTPResponse(status: status, headers: h, body: data)
    }

    static func text(_ status: Int, _ message: String, headers: [String: String] = [:]) -> HTTPResponse {
        var h = headers
        h["Content-Type"] = "text/plain; charset=utf-8"
        return HTTPResponse(status: status, headers: h, body: Data((message + "\n").utf8))
    }

    func serialized(keepAlive: Bool) -> Data {
        let reason = [200: "OK", 202: "Accepted", 204: "No Content", 400: "Bad Request", 401: "Unauthorized",
                      403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 406: "Not Acceptable",
                      408: "Request Timeout", 413: "Payload Too Large", 429: "Too Many Requests", 500: "Internal Server Error",
                      503: "Service Unavailable"][status] ?? "Status"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body.count)\r\nCache-Control: no-store\r\n"
        head += keepAlive ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

/// MCP Streamable HTTP endpoint on 127.0.0.1 (Network.framework, no dependencies).
/// While nobody connects it is a single listening socket: no timers, no threads
/// woken, nothing injected into pages.
final class AgentServer: @unchecked Sendable {
    static let shared = AgentServer()

    private let queue = DispatchQueue(label: "kite.agent.http")
    private var listener: NWListener?
    private var binding: NWListener?
    @MainActor private var generation = 0
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private static let maxConnections = 64
    /// Read on the server queue; written on start.
    private(set) var port: UInt16 = 0
    private(set) var token = ""
    private var observer: NSObjectProtocol?

    // MARK: Lifecycle (main thread)

    @MainActor
    func start() {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AgentServer.shared.preferencesChanged() }
            }
        }
        generation += 1
        let revision = generation
        let enabled = Preferences.shared.agentAPIEnabled
        let wanted = UInt16(clamping: Preferences.shared.agentPort)
        var config = AgentConfig.load() ?? AgentConfig(token: AgentConfig.newToken())
        if config.token.count < 32 { config.token = AgentConfig.newToken() }
        let token = config.token
        AgentAccess.shared.tokenDidLoad(token)   // a new token forgets the allow-list
        applied = (enabled, Preferences.shared.agentPort)
        guard enabled else {
            config.enabled = false
            config.url = nil
            config.pid = nil
            config.save()
            queue.async { self.stopListener() }
            return
        }
        queue.async {
            self.token = token
            self.stopListener()
            // wanted…wanted+9 (never past 65535), then any free port.
            let candidates = (0..<10).compactMap { UInt16(exactly: Int(wanted) + $0) }
            self.bind(candidates: candidates + [0], revision: revision) { port in
                DispatchQueue.main.async {
                    guard revision == self.generation else { return }
                    var config = config
                    config.enabled = true
                    config.port = port.map(Int.init)
                    config.url = port.map { "http://127.0.0.1:\($0)/mcp" }
                    config.pid = getpid()
                    config.app = Bundle.main.bundlePath
                    config.save()
                    MainActor.assumeIsolated { AgentGuide.refreshInBackground() }   // AGENTS.md, which the setup prompt names
                }
            }
        }
    }

    @MainActor private var applied: (enabled: Bool, port: Int)?

    @MainActor
    private func preferencesChanged() {
        let now = (enabled: Preferences.shared.agentAPIEnabled, port: Preferences.shared.agentPort)
        guard applied.map({ $0.enabled != now.enabled || $0.port != now.port }) ?? true else { return }
        start()
        if !now.enabled { AgentHub.shared.endAllSessions() }
    }

    /// Settings › AI agents › Reset access: a new token (clients holding the old one
    /// get 401 and must re-read agent.json), every session ends, and the allow-list
    /// and approval settings bound to the old token are forgotten.
    @MainActor
    func rotateToken() -> Bool {
        AgentHub.shared.stopAll()
        var config = AgentConfig.load() ?? AgentConfig(token: "")
        config.token = AgentConfig.newToken()
        guard config.save() else {
            // Never reopen the listener with the token the user just revoked.
            Preferences.shared.agentAPIEnabled = false
            return false
        }
        start()
        return true
    }

    /// The command that registers Kite with Claude Code (stdio bridge of this app).
    static var setupCommand: String {
        let path = Bundle.main.executablePath ?? "/Applications/Kite.app/Contents/MacOS/Kite"
        let quoted = path.contains(where: { " '\"\\$`!&;()<>|*?[]{}~#".contains($0) })
            ? "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" : path
        return "claude mcp add --scope user kite -- \(quoted) --mcp-stdio"
    }

    /// Current state for the settings page.
    var status: [String: Any] {
        queue.sync {
            ["running": listener != nil, "port": Int(port),
             "url": listener == nil ? "" : "http://127.0.0.1:\(port)/mcp",
             "configPath": AgentConfig.fileURL.path]
        }
    }

    // MARK: Listener (server queue)

    private func stopListener() {
        binding?.cancel()
        binding = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.close() }
        connections.removeAll()
        port = 0
    }

    private func bind(candidates: [UInt16], revision: Int, done: @escaping (UInt16?) -> Void) {
        guard let candidate = candidates.first else { done(nil); return }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: candidate) ?? .any)
        guard let listener = try? NWListener(using: parameters) else {
            bind(candidates: Array(candidates.dropFirst()), revision: revision, done: done); return
        }
        // Own a pending bind so disabling the API also cancels startup and retries.
        binding = listener
        var settled = false
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.binding === listener || self.listener === listener else { return }
            switch state {
            case .ready:
                guard !settled else { return }
                settled = true
                self.binding = nil
                self.listener = listener
                self.port = listener.port?.rawValue ?? candidate
                done(self.port)
            case .failed, .waiting:
                listener.cancel()
                guard !settled else {
                    if self.listener === listener { self.listener = nil; self.port = 0 }
                    return
                }
                settled = true
                self.binding = nil
                self.bind(candidates: Array(candidates.dropFirst()), revision: revision, done: done)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.listener === listener else { connection.cancel(); return }
            self.accept(connection, revision: revision)
        }
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection, revision: Int) {
        // Belt and braces: the listener is bound to 127.0.0.1 only.
        if case .hostPort(let host, _) = connection.endpoint {
            let local: Bool
            switch host {
            case .ipv4(let address): local = address.isLoopback
            case .ipv6(let address): local = address.isLoopback
            case .name(let name, _): local = name == "localhost" || name == "127.0.0.1"
            @unknown default: local = false
            }
            guard local else { connection.cancel(); return }
        }
        if connections.count >= Self.maxConnections {
            // Make room: first the oldest connection that never showed the token (so a
            // program without it can't keep agents out by holding every slot), then the
            // longest-idle keep-alive connection. Refused only when every slot is busy
            // with an authorized request.
            let values = connections.values
            guard let victim = values.filter({ !$0.authorized }).min(by: { $0.opened < $1.opened })
                    ?? values.filter(\.isIdle).min(by: { $0.lastActivity < $1.lastActivity }) else {
                connection.cancel(); return
            }
            victim.close()
        }
        let http = HTTPConnection(connection: connection, queue: queue, precheck: { [weak self] request in
            guard let self else { return .text(503, "Server stopped") }
            return self.precheck(request)
        }, handler: { [weak self] request, reply in
            self?.route(request, revision: revision, reply: reply)
        })
        let key = ObjectIdentifier(http)
        http.onClose = { [weak self] in self?.connections[key] = nil }
        connections[key] = http
        http.start()
    }

    // MARK: Routing (server queue)

    /// Everything that decides whether a request is let in, checked as soon as its
    /// headers have arrived: a request without the token is answered (and its
    /// connection closed) before any of its body is read or kept. nil: let it in.
    private func precheck(_ request: HTTPRequest) -> HTTPResponse? {
        // DNS-rebinding protection: only our own loopback authority, no web origins.
        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
        guard let host = request["host"]?.lowercased(), allowedHosts.contains(host) else {
            return .text(403, "Forbidden: invalid Host header")
        }
        if let origin = request["origin"]?.lowercased(),
           !["http://127.0.0.1:\(port)", "http://localhost:\(port)"].contains(origin) {
            return .text(403, "Forbidden: cross-origin requests are not allowed")
        }
        // Browsers label every request a page makes (also no-cors ones without Origin,
        // like <img> or <script>); agents never send this header.
        if let site = request["sec-fetch-site"]?.lowercased(), site != "none", site != "same-origin" {
            return .text(403, "Forbidden: requests from web pages are not allowed")
        }
        let path = request.path.split(separator: "?").first.map(String.init) ?? ""
        guard path == "/mcp" || path == "/mcp/" || path == "/" else {
            return .text(404, "Not found. The MCP endpoint is /mcp")
        }
        // The stdio bridge asks for proof that this is Kite before it sends the token.
        if request.method == "GET", let challenge = request[AgentProof.challengeHeader] {
            guard AgentProof.isChallenge(challenge), !token.isEmpty else { return .text(400, "Bad challenge") }
            return HTTPResponse(status: 204, headers: [AgentProof.proofHeader: AgentProof.proof(token: token, challenge: challenge)])
        }
        guard authorized(request["authorization"]) else {
            return .text(401, "Unauthorized: send Authorization: Bearer <token> from \(AgentConfig.fileURL.path)",
                         headers: ["WWW-Authenticate": "Bearer realm=\"kite\""])
        }
        return nil
    }

    private func route(_ request: HTTPRequest, revision: Int, reply: @escaping (HTTPResponse) -> Void) {
        switch request.method {
        case "POST":
            let session = request["mcp-session-id"]
            let agent = request["user-agent"] ?? ""
            let body = request.body
            let bridge = request["x-kite-bridge-pid"].flatMap { pid_t($0) }.flatMap { $0 > 1 ? $0 : nil }
            Task { @MainActor in
                guard revision == self.generation else { reply(.text(503, "Server stopped")); return }
                let response = await AgentHub.shared.handlePost(body: body, sessionID: session, userAgent: agent,
                                                                protocolVersion: request["mcp-protocol-version"],
                                                                bridgePID: bridge)
                reply(response)
            }
        case "DELETE":
            let session = request["mcp-session-id"]
            Task { @MainActor in
                guard revision == self.generation else { reply(.text(503, "Server stopped")); return }
                reply(AgentHub.shared.endSession(session) ? HTTPResponse(status: 204) : .text(404, "Unknown session"))
            }
        case "GET":
            // No server-initiated stream: every response comes back on its POST.
            reply(.text(405, "This server does not offer an SSE stream; POST JSON-RPC messages to /mcp",
                        headers: ["Allow": "POST, DELETE"]))
        default:
            reply(.text(405, "Method not allowed", headers: ["Allow": "POST, DELETE"]))
        }
    }

    private func authorized(_ header: String?) -> Bool {
        guard let header, header.count > 7, header.prefix(7).lowercased() == "bearer " else { return false }
        let given = Array(header.dropFirst(7).trimmingCharacters(in: .whitespaces).utf8)
        let expected = Array(token.utf8)
        guard given.count == expected.count, !expected.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<expected.count { diff |= given[i] ^ expected[i] }   // constant time
        return diff == 0
    }
}

private extension IPv4Address { var isLoopback: Bool { rawValue.first == 127 } }

/// One keep-alive HTTP/1.1 connection; requests are handled one at a time, all on
/// the server queue. Limits (checked before anything is allocated for them): 64 KB
/// of headers, a 16 MB body (413 beyond), 30 s to send a whole request once it has
/// started, 60 s idle between keep-alive requests. Nothing is read while a request
/// is being handled, so a client can't grow the buffer by pipelining.
/// `precheck` (Host, Origin, token) runs when the headers are complete: a request
/// it refuses is answered at once and its body never read, so a client without the
/// token can make Kite hold at most 64 KB, for at most 10 s.
final class HTTPConnection {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let precheck: (HTTPRequest) -> HTTPResponse?
    private let handler: (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void
    /// A request on this connection has passed `precheck` (it carried the token).
    private(set) var authorized = false
    let opened = Date()
    private var buffer = Data()
    private var busy = false
    private var closed = false
    /// The client half-closed (FIN): finish the current request, then close.
    private var peerClosed = false
    /// Parsed head of the request whose body is still arriving.
    private var head: (request: HTTPRequest, bodyStart: Int, length: Int?)?
    private var chunks: ChunkDecoder?
    /// Where the search for the end of the headers resumes.
    private var headerScan = 0
    private(set) var lastActivity = Date()
    private var requestStarted: Date?
    private var timer: DispatchSourceTimer?
    var onClose: (() -> Void)?

    static let maxHeader = 64 * 1024
    static let maxBody = 16 * 1024 * 1024
    static let readTimeout: TimeInterval = 30
    /// Time to send the headers of a connection's first request.
    static let firstHeaderTimeout: TimeInterval = 10
    static let idleTimeout: TimeInterval = 60

    /// Connected but neither sending a request nor waiting for a response.
    var isIdle: Bool { !busy && !closed && buffer.isEmpty && head == nil }

    init(connection: NWConnection, queue: DispatchQueue, precheck: @escaping (HTTPRequest) -> HTTPResponse?,
         handler: @escaping (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void) {
        self.connection = connection
        self.queue = queue
        self.precheck = precheck
        self.handler = handler
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.checkTimeout() }
        self.timer = timer
        timer.resume()
        scheduleTimeout()
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        timer = nil
        connection.cancel()
        buffer = Data()
        onClose?()
        onClose = nil
    }

    // MARK: Timeouts

    private var deadline: Date? {
        if busy { return nil }    // the handler may legitimately wait (approval prompt, long tool call)
        if !authorized { return opened.addingTimeInterval(Self.firstHeaderTimeout) }
        if let requestStarted { return requestStarted.addingTimeInterval(Self.readTimeout) }
        return lastActivity.addingTimeInterval(Self.idleTimeout)
    }

    private func scheduleTimeout() {
        guard let timer else { return }
        guard let deadline else { timer.schedule(deadline: .distantFuture); return }
        timer.schedule(deadline: .now() + max(0.05, deadline.timeIntervalSinceNow), leeway: .seconds(1))
    }

    private func checkTimeout() {
        guard !closed, let deadline else { scheduleTimeout(); return }
        guard Date() >= deadline else { scheduleTimeout(); return }
        if requestStarted != nil { respond(.text(408, "Request timeout"), keepAlive: false) } else { close() }
    }

    // MARK: Reading

    private func receive() {
        guard !closed, !busy, !peerClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if error != nil { self.close(); return }
            if let data, !data.isEmpty {
                if self.buffer.isEmpty && self.head == nil { self.requestStarted = Date() }
                self.buffer.append(data)
                self.lastActivity = Date()
            }
            if complete { self.peerClosed = true }
            self.process()
            if self.closed { return }
            if self.peerClosed {
                if !self.busy { self.close() }   // otherwise closed once the response is sent
                return
            }
            self.scheduleTimeout()
            self.receive()
        }
    }

    private func fail(_ status: Int, _ message: String) {
        head = nil
        chunks = nil
        respond(.text(status, message), keepAlive: false)
    }

    private func process() {
        guard !busy, !closed else { return }
        if head == nil {
            guard !buffer.isEmpty else { return }
            let separator = Data("\r\n\r\n".utf8)
            let from = max(0, headerScan - 3)
            guard let headerEnd = buffer.range(of: separator, in: from..<buffer.count) else {
                headerScan = buffer.count
                if buffer.count > Self.maxHeader { fail(413, "Header too large") }
                return
            }
            headerScan = 0
            guard headerEnd.lowerBound <= Self.maxHeader else { fail(413, "Header too large"); return }
            guard let parsed = Self.parseHead(buffer[0..<headerEnd.lowerBound]) else { fail(400, "Bad request"); return }
            // Refused requests end here: nothing after the headers is read or kept.
            if let refusal = precheck(parsed) {
                buffer = Data()
                respond(refusal, keepAlive: false)
                return
            }
            authorized = true
            var request = parsed
            let bodyStart = headerEnd.upperBound
            let te = request["transfer-encoding"]
            let cl = request["content-length"]
            if let te {
                guard te.lowercased() == "chunked", cl == nil else { fail(400, "Unsupported Transfer-Encoding"); return }
                head = (request, bodyStart, nil)
                chunks = ChunkDecoder(offset: bodyStart)
            } else if let cl {
                // Digits only: no sign, no spaces, no hex; at most 9 digits so it can't overflow.
                guard !cl.isEmpty, cl.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { fail(400, "Bad Content-Length"); return }
                guard cl.utf8.count <= 9, let length = Int(cl), length <= Self.maxBody else { fail(413, "Body too large"); return }
                head = (request, bodyStart, length)
            } else {
                request.body = Data()
                head = (request, bodyStart, 0)
            }
        }
        guard let (pendingRequest, bodyStart, length) = head else { return }
        var request = pendingRequest
        let consumed: Int
        if let length {
            guard buffer.count - bodyStart >= length else { return }   // both sides ≤ 16 MB + 64 KB
            request.body = buffer.subdata(in: bodyStart..<(bodyStart + length))
            consumed = bodyStart + length
        } else {
            guard var decoder = chunks else { return }
            switch decoder.decode(buffer, maxBody: Self.maxBody) {
            case .needMore:
                chunks = decoder
                // Chunk framing overhead is bounded too (size lines are ≤ 1 KB each).
                if decoder.offset - bodyStart > 2 * Self.maxBody + Self.maxHeader { fail(413, "Body too large") }
                return
            case .bad(let status, let message):
                fail(status, message); return
            case .done(let end):
                request.body = decoder.body
                consumed = end
            }
        }
        head = nil
        chunks = nil
        buffer = consumed >= buffer.count ? Data() : buffer.subdata(in: consumed..<buffer.count)
        requestStarted = buffer.isEmpty ? nil : Date()
        let keepAlive = request["connection"]?.lowercased() != "close"
        busy = true
        scheduleTimeout()
        handler(request) { [weak self] response in
            guard let self else { return }
            self.queue.async { self.respond(response, keepAlive: keepAlive) }
        }
    }

    private static func parseHead(_ bytes: Data) -> HTTPRequest? {
        guard let head = String(data: bytes, encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var request = HTTPRequest()
        request.method = String(requestLine[0]).uppercased()
        request.path = String(requestLine[1])
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if (name == "content-length" || name == "transfer-encoding"), let existing = request.headers[name], existing != value {
                return nil   // conflicting framing headers
            }
            if (name == "host" || name == "origin" || name == "sec-fetch-site" || name == "authorization"), request.headers[name] != nil {
                return nil   // duplicate security header
            }
            request.headers[name] = value
        }
        return request
    }

    private func respond(_ response: HTTPResponse, keepAlive: Bool) {
        guard !closed else { return }
        busy = true
        connection.send(content: response.serialized(keepAlive: keepAlive), completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            self.busy = false
            self.lastActivity = Date()
            guard error == nil, keepAlive else { self.close(); return }
            self.process()
            if self.closed || self.busy { return }
            if self.peerClosed { self.close(); return }
            self.scheduleTimeout()
            self.receive()
        })
    }
}

/// Incremental decoder of a chunked body: each call resumes where the previous one
/// stopped, so a body sent in many small pieces is parsed in linear time.
struct ChunkDecoder {
    enum Step { case needMore, done(end: Int), bad(Int, String) }
    /// Next unparsed byte (an index into the connection's buffer, which only grows
    /// while the request is incomplete).
    private(set) var offset: Int
    private(set) var body = Data()
    private var inTrailer = false

    init(offset: Int) { self.offset = offset }

    private static let maxLine = 1024

    private enum Line { case end(Int), incomplete, tooLong }

    /// The CRLF ending the line at `start`, looking at most `maxLine` bytes ahead.
    private static func line(_ data: Data, from start: Int) -> Line {
        let limit = Swift.min(data.count, start + maxLine + 2)
        var i = start
        while i + 1 < limit {
            if data[i] == 13 && data[i + 1] == 10 { return .end(i) }
            i += 1
        }
        return limit - start >= maxLine + 2 ? .tooLong : .incomplete
    }

    mutating func decode(_ data: Data, maxBody: Int) -> Step {
        while true {
            let lineEnd: Int
            switch Self.line(data, from: offset) {
            case .tooLong: return .bad(400, "Chunk line too long")
            case .incomplete: return .needMore
            case .end(let end): lineEnd = end
            }
            if inTrailer {
                if lineEnd == offset { return .done(end: lineEnd + 2) }
                offset = lineEnd + 2   // skip a trailer field
                continue
            }
            let line = data[offset..<lineEnd]
            let sizeBytes = line.prefix { $0 != UInt8(ascii: ";") }
                .drop { $0 == 32 || $0 == 9 }.reversed().drop { $0 == 32 || $0 == 9 }.reversed()
            let isHex = { (b: UInt8) in (48...57).contains(b) || (65...70).contains(b) || (97...102).contains(b) }
            guard (1...8).contains(sizeBytes.count), sizeBytes.allSatisfy(isHex),
                  let text = String(bytes: sizeBytes, encoding: .ascii), let size = Int(text, radix: 16), size >= 0
            else { return .bad(400, "Bad chunk size") }
            let dataStart = lineEnd + 2
            if size == 0 {
                inTrailer = true
                offset = dataStart
                continue
            }
            let (newTotal, overflow) = body.count.addingReportingOverflow(size)
            guard !overflow, newTotal <= maxBody else { return .bad(413, "Body too large") }
            let (dataEnd, o1) = dataStart.addingReportingOverflow(size)
            let (chunkEnd, o2) = dataEnd.addingReportingOverflow(2)
            guard !o1, !o2 else { return .bad(413, "Body too large") }
            guard data.count >= chunkEnd else { return .needMore }
            guard data[dataEnd] == 13, data[dataEnd + 1] == 10 else { return .bad(400, "Bad chunk framing") }
            body.append(data[dataStart..<dataEnd])
            offset = chunkEnd
        }
    }
}
