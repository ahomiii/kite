import AppKit
import CryptoKit

/// Who may use the agent API without asking: the "always allow" list and the
/// "require approval" switch. Kept in `agent-access.json` (mode 0600) next to
/// agent.json rather than in UserDefaults, and bound to the token: when the token
/// changes (Settings › AI agents › Reset access, or a lost agent.json) the list is
/// emptied and approval is required again.
@MainActor
final class AgentAccess {
    static let shared = AgentAccess()

    private struct Stored: Codable {
        var token = ""                 // SHA-256 prefix of the token this applies to
        var allowed: [String] = []
        var requireApproval = true
    }

    static var fileURL: URL { AppPaths.support.appendingPathComponent("agent-access.json") }
    private var stored = Stored()
    private var tokenID = ""

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL), let decoded = try? JSONDecoder().decode(Stored.self, from: data) {
            stored = decoded
        }
        // Older builds kept these in (world-writable by the user's processes) defaults.
        UserDefaults.standard.removeObject(forKey: "agentAllowedClients")
        UserDefaults.standard.removeObject(forKey: "agentRequireApproval")
    }

    /// AgentServer.start, with the token in agent.json.
    func tokenDidLoad(_ token: String) {
        let id = SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        tokenID = id
        guard stored.token != id else { return }
        stored = Stored(token: id)
        save()
    }

    private var valid: Bool { !tokenID.isEmpty && stored.token == tokenID }

    var allowedClients: [String] {
        get { valid ? stored.allowed : [] }
        set {
            guard valid else { return }
            stored.allowed = Array(newValue.prefix(50))
            save()
        }
    }

    var requireApproval: Bool {
        get { valid ? stored.requireApproval : true }
        set {
            guard valid else { return }
            stored.requireApproval = newValue
            save()
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(stored) else { return }
        let target = Self.fileURL
        let temp = target.deletingLastPathComponent().appendingPathComponent(".agent-access.json.\(getpid())")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(temp.path, target.path) != 0 { try? FileManager.default.removeItem(at: temp) }
    }
}

/// MCP sessions and JSON-RPC dispatch. Everything here runs on the main actor and
/// exists only once a client has sent its first request.
@MainActor
final class AgentHub {
    static let shared = AgentHub()

    /// Newest first. A client asking for a version we don't know gets the newest.
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    /// The indicator hides after this much inactivity (the session itself stays valid).
    static let idleTimeout: TimeInterval = 10 * 60

    final class Session {
        let id: String
        var client: String
        var clientVersion: String
        var protocolVersion: String
        var approved = false
        var approving = false
        var lastSeen = Date()
        /// The stdio bridge process behind this session (`X-Kite-Bridge-PID`): while it
        /// runs, an agent is connected (a headless Kite stays up).
        var bridgePID: pid_t?
        /// Set when the session ends (Stop, DELETE): requests already accepted for it,
        /// such as the rest of a batch, hold a reference and must not act any more.
        var revoked = false
        /// What the session's scripts keep between run_script calls (`store`, as JSON).
        var scriptStore: String?
        init(id: String, client: String, clientVersion: String = "", protocolVersion: String) {
            self.id = id
            self.client = client
            self.clientVersion = clientVersion
            self.protocolVersion = protocolVersion
        }
    }

    private(set) var sessions: [String: Session] = [:]
    private var deniedUntil: [String: Date] = [:]
    private var prompting = false
    // Stop, disable and token rotation also invalidate uncompleted handshakes.
    private var accessGeneration = 0
    /// When approval prompts were shown (global rate limit: a client can't flood the
    /// user with prompts by changing its name).
    private var promptTimes: [Date] = []
    private static let maxPromptsPerMinute = 3
    /// Set by the indicator's Stop button: the next connection must be approved again.
    private var forcePrompt = false

    enum Approval { case allowed, denied, busy }
    private var idleTimer: Timer?
    private lazy var tools = AgentTools()

    var isActive: Bool {
        #if DEBUG
        if Self.activeForTesting { return true }
        #endif
        let now = Date()
        return sessions.values.contains { $0.approved && now.timeIntervalSince($0.lastSeen) < Self.idleTimeout }
    }

    #if DEBUG
    /// Self-tests that drive AgentTools in process: an agent counts as connected (dialogs go to it).
    static var activeForTesting = false
    #endif

    var activeClients: [String] {
        Array(Set(sessions.values.filter { $0.approved && Date().timeIntervalSince($0.lastSeen) < Self.idleTimeout }.map(\.client))).sorted()
    }

    /// Requests being handled right now (an approval prompt or a long tool call).
    private var inFlight = 0

    /// A headless Kite must stay up: a request is running, or a stdio bridge that
    /// opened a session is still alive (the agent is connected, merely quiet).
    var keepsHeadlessAlive: Bool {
        inFlight > 0 || sessions.values.contains { $0.bridgePID.map { kill($0, 0) == 0 } ?? false }
    }

    // MARK: Allow-list

    private static let sessionsKey = "agentRecentSessions"

    static var allowedClients: [String] {
        get { AgentAccess.shared.allowedClients }
        set { AgentAccess.shared.allowedClients = newValue }
    }

    // MARK: HTTP entry points

    func handlePost(body: Data, sessionID: String?, userAgent: String, protocolVersion: String?,
                    bridgePID: pid_t? = nil) async -> HTTPResponse {
        inFlight += 1
        rested = false
        AgentHeadless.noteActivity()
        keepAwake()
        defer {
            inFlight -= 1
            AgentHeadless.noteActivity()
            keepAwake()
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: body) else {
            return .json(Self.error(nil, -32700, "Parse error: body must be a JSON-RPC 2.0 message"), status: 400)
        }
        let isBatch = parsed is [Any]
        let messages = (parsed as? [Any] ?? [parsed]).compactMap { $0 as? [String: Any] }
        guard !messages.isEmpty else { return .json(Self.error(nil, -32600, "Invalid request"), status: 400) }

        // initialize creates the session; it must come alone.
        if let initialize = messages.first(where: { $0["method"] as? String == "initialize" }) {
            let (session, reply) = await self.initialize(initialize, userAgent: userAgent)
            session?.bridgePID = bridgePID
            var headers: [String: String] = [:]
            if let session { headers["Mcp-Session-Id"] = session.id }
            return .json(isBatch ? [reply] : reply, headers: headers)
        }

        let requests = messages.filter { $0["method"] is String && $0["id"] != nil && !($0["id"] is NSNull) }
        // Notifications (initialized, cancelled) and responses need no reply.
        guard !requests.isEmpty else { return HTTPResponse(status: 202) }

        let session: Session
        if let sessionID, let known = sessions[sessionID] {
            session = known
        } else if let sessionID, Self.isSessionID(sessionID) {
            // Unknown id (e.g. Kite restarted): adopt it rather than break the client.
            // It is a new session all the same: it must be approved like one.
            let name = (UserDefaults.standard.dictionary(forKey: Self.sessionsKey)?[sessionID] as? String) ?? "MCP client"
            // Bounded like initialize: a client inventing session ids can't grow the table.
            makeRoomForSession()
            session = Session(id: sessionID, client: name, protocolVersion: protocolVersion ?? Self.protocolVersions[0])
            session.bridgePID = bridgePID
            sessions[sessionID] = session
        } else {
            // Every client must initialize: there is no shared implicit session that
            // one approval would open to every later caller.
            let message = sessionID == nil ? "Missing Mcp-Session-Id header: send initialize first and pass the Mcp-Session-Id it returns."
                                           : "Unknown Mcp-Session-Id: send initialize again."
            return .json(isBatch ? requests.map { Self.error($0["id"], -32600, message) } : Self.error(requests[0]["id"], -32600, message),
                         status: sessionID == nil ? 400 : 404)
        }
        if !session.approved {
            // A second request for the same reconnect must not remove the first
            // request's session while it waits for the user's answer.
            if session.approving { return .json(Self.error(requests[0]["id"], -32001, Self.busyMessage), status: 429) }
            session.approving = true
            let result = await approve(session.client, session: session)
            session.approving = false
            session.approved = result == .allowed && !session.revoked
            if !session.approved {
                if sessions[session.id] === session { sessions[session.id] = nil }
                let message = result == .busy ? Self.busyMessage : Self.deniedMessage
                return .json(isBatch ? requests.map { Self.error($0["id"], -32001, message) }
                                     : Self.error(requests[0]["id"], -32001, message), status: result == .busy ? 429 : 403)
            }
            activityChanged()
        }
        let wasActive = isActive
        session.lastSeen = Date()
        if !wasActive { activityChanged() }

        var replies: [[String: Any]] = []
        for request in requests {
            replies.append(session.revoked ? Self.error(request["id"], -32001, Self.stoppedMessage)
                                           : await dispatch(request, session: session))
        }
        session.lastSeen = Date()
        return .json(isBatch ? replies : replies[0])
    }

    @discardableResult
    func endSession(_ id: String?) -> Bool {
        guard let id, let session = sessions.removeValue(forKey: id) else { return false }
        session.revoked = true
        activityChanged()
        return true
    }

    private func makeRoomForSession() {
        if sessions.count >= 32, let oldest = sessions.values.min(by: { $0.lastSeen < $1.lastSeen }) {
            oldest.revoked = true
            sessions.removeValue(forKey: oldest.id)
        }
    }

    func endAllSessions() {
        accessGeneration += 1
        sessions.values.forEach { $0.revoked = true }
        sessions.removeAll()
        activityChanged()
    }

    /// The infobar's Stop button.
    func stopAll() {
        forcePrompt = true
        endAllSessions()
    }

    // MARK: JSON-RPC

    /// The session whose tool call is running (AgentTools checks `revoked` before each page operation).
    @TaskLocal static var current: Session?
    static let stoppedMessage = "The user stopped this agent session; nothing further was done. Send initialize again to reconnect."
    private static let deniedMessage = "The user did not allow this client to control Kite (or approval timed out). Ask the user to allow it, then reconnect."
    private static let busyMessage = "Another client is waiting for the user's approval, or too many approval requests were made in the last minute. Try again in a minute."

    private func initialize(_ message: [String: Any], userAgent: String) async -> (Session?, [String: Any]) {
        let id = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]
        let info = params["clientInfo"] as? [String: Any] ?? [:]
        let name = ((info["title"] as? String) ?? (info["name"] as? String)).map(Self.displayName).flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.clientName(fromUserAgent: userAgent)
        let requested = params["protocolVersion"] as? String ?? ""
        let version = Self.protocolVersions.contains(requested) ? requested : Self.protocolVersions[0]

        let generation = accessGeneration
        let resultOfApproval = await approve(name)
        guard generation == accessGeneration else { return (nil, Self.error(id, -32001, Self.stoppedMessage)) }
        switch resultOfApproval {
        case .allowed: break
        case .denied: return (nil, Self.error(id, -32001, Self.deniedMessage))
        case .busy: return (nil, Self.error(id, -32001, Self.busyMessage))
        }
        makeRoomForSession()

        let session = Session(id: Self.newSessionID(), client: name, clientVersion: info["version"] as? String ?? "",
                              protocolVersion: version)
        session.approved = true
        sessions[session.id] = session
        var recent = UserDefaults.standard.dictionary(forKey: Self.sessionsKey) as? [String: String] ?? [:]
        if recent.count > 15 { recent.removeAll() }
        recent[session.id] = name
        UserDefaults.standard.set(recent, forKey: Self.sessionsKey)
        activityChanged()

        let result: [String: Any] = [
            "protocolVersion": version,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": "kite", "title": "Kite Browser",
                           "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"],
            "instructions": AgentTools.instructions,
        ]
        return (session, ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result])
    }

    private func dispatch(_ request: [String: Any], session: Session) async -> [String: Any] {
        let id = request["id"]
        let method = request["method"] as? String ?? ""
        let params = request["params"] as? [String: Any] ?? [:]
        func ok(_ result: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result] }
        switch method {
        case "ping", "logging/setLevel":
            return ok([String: Any]())
        case "tools/list":
            return ok(["tools": AgentTools.definitions])
        case "tools/call":
            guard let name = params["name"] as? String, AgentTools.names.contains(name) else {
                return Self.error(id, -32602, "Unknown tool \(params["name"] ?? ""). Call tools/list.")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            guard !session.revoked else { return Self.error(id, -32001, Self.stoppedMessage) }
            var output = await Self.$current.withValue(session) { await tools.call(name, arguments, client: session.client) }
            guard !session.revoked else { return Self.error(id, -32001, Self.stoppedMessage) }
            session.lastSeen = Date()
            AgentActivity.record(client: session.client, tool: name, arguments: arguments, failed: output.isError)
            // What these tools return was written by a web page, not by the user or Kite.
            if !output.isError, AgentTools.pageContentTools.contains(name) {
                output.content.append(["type": "text", "text": AgentTools.untrustedNote])
            }
            return ok(output.json)
        case "resources/list": return ok(["resources": [Any]()])
        case "resources/templates/list": return ok(["resourceTemplates": [Any]()])
        case "prompts/list": return ok(["prompts": [Any]()])
        default:
            return Self.error(id, -32601, "Method not found: \(method)")
        }
    }

    static func error(_ id: Any?, _ code: Int, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
    }

    private static func newSessionID() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    private static func clientName(fromUserAgent agent: String) -> String {
        let product = displayName(agent.split(separator: " ").first.map(String.init) ?? "")
        return product.isEmpty ? "HTTP client" : String(product.prefix(40))
    }

    // MARK: Approval

    /// Client names as shown in the prompt and the infobar: one line, printable, short,
    /// and without quotation marks: the prompt shows the name in quotes, and a name
    /// must not be able to close them and continue as if it were Kite's own text.
    static func displayName(_ name: String) -> String {
        let quotes = CharacterSet(charactersIn: "\"'`“”„‟‘’‚‛«»‹›")
        let clean = name.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : (quotes.contains($0) ? "" : String($0))
        }.joined()
        return String(clean.trimmingCharacters(in: .whitespaces).prefix(60))
    }

    private static func isSessionID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Asks the user whether `client` may connect. "Allow" approves only the session
    /// asking; "Always allow" also remembers the name (AgentAccess, bound to the
    /// token). At most one prompt at a time and three a minute: other requests get
    /// `.busy` without a prompt, so a client can't flood the user with dialogs.
    private func approve(_ client: String, session: Session? = nil) async -> Approval {
        if !forcePrompt {
            // Test runs of a debug build only (a launch argument): headless Kite and
            // release builds ask like the normal app.
            if !Preferences.shared.agentRequireApproval || AppDelegate.testSkipsPrompts { return .allowed }
            if Self.allowedClients.contains(client) { return .allowed }
        }
        if let until = deniedUntil[client], until > Date() { return .denied }
        guard !prompting else { return .busy }
        let now = Date()
        promptTimes = promptTimes.filter { now.timeIntervalSince($0) < 60 }
        guard promptTimes.count < Self.maxPromptsPerMinute else { return .busy }
        promptTimes.append(now)
        let generation = accessGeneration
        prompting = true
        defer { prompting = false }
        let (allowed, always) = await withCheckedContinuation { continuation in
            AgentApproval.ask(client: client) { continuation.resume(returning: ($0, $1)) }
        }
        guard generation == accessGeneration, session?.revoked != true else { return .denied }
        guard allowed else {
            deniedUntil[client] = Date().addingTimeInterval(30)
            return .denied
        }
        forcePrompt = false
        if always, !Self.allowedClients.contains(client) { Self.allowedClients.append(client) }
        return .allowed
    }

    // MARK: Activity

    private var awake: NSObjectProtocol?
    var isKeptAwake: Bool { awake != nil }

    /// While agents use Kite (a request running, or one in the last `idleTimeout`), macOS must not
    /// throttle it: covered by other windows it would get the lowest CPU and disk priority (App Nap),
    /// and on a busy Mac each step of a tool call then takes seconds (docs/performance.md, "Freezes").
    /// The Mac may still sleep. Ends with the last session, or on the minute timer.
    private func keepAwake() {
        let wanted = inFlight > 0 || isActive
        guard wanted != isKeptAwake else { return }
        if wanted {
            awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "An AI agent is using Kite")
        } else if let awake {
            ProcessInfo.processInfo.endActivity(awake)
            self.awake = nil
        }
    }

    private func activityChanged() {
        keepAwake()
        let active = isActive
        AgentIndicator.update(active: active, clients: activeClients)
        idleTimer?.invalidate()
        idleTimer = nil
        if sessions.isEmpty {
            tools.sessionsEnded()
        } else if !AgentHeadless.isHidden {
            // Schedule a single one-shot timer for the next state transition (idle timeout or 24h expiry)
            // instead of waking every 60 s for 24 hours (2 wakeups instead of 1,440).
            let now = Date()
            var nextDelay: TimeInterval = 24 * 3600
            for session in sessions.values {
                let age = now.timeIntervalSince(session.lastSeen)
                if age < Self.idleTimeout {
                    nextDelay = min(nextDelay, max(1, Self.idleTimeout - age + 1))
                } else if !rested && !active {
                    // All quiet: rest the pages now. While another session is active, restIfQuiet
                    // can't set `rested`, so this would fire every second until that one goes quiet.
                    nextDelay = min(nextDelay, 1)
                }
                nextDelay = min(nextDelay, max(1, 24 * 3600 - age + 1))
            }
            let timer = Timer(timeInterval: nextDelay, repeats: false) { _ in
                MainActor.assumeIsolated { AgentHub.shared.tick() }
            }
            timer.tolerance = min(30, nextDelay * 0.1)
            RunLoop.main.add(timer, forMode: .common)
            idleTimer = timer
        }
    }

    /// Agents' pages rested since the last request (restIfQuiet).
    private var rested = false

    #if DEBUG
    /// Seconds until the idle timer fires, nil without one (AgentSecurityChecks).
    var idleTimerDelayForTesting: TimeInterval? { idleTimer.map { $0.fireDate.timeIntervalSinceNow } }
    #endif

    /// Pages no agent used for `idleTimeout` rest like the user's hidden tabs, also while
    /// other agents work; once no agent is active any more (no request for that long, none
    /// running), all of them do. Checked by the minute timers that already run while
    /// sessions exist; the next request wakes each page it uses.
    func restIfQuiet() {
        keepAwake()
        guard !rested else { return }
        guard inFlight == 0, !isActive else { tools.restUnusedPages(); return }
        rested = true
        tools.restPages()
    }

    private func tick() {
        restIfQuiet()
        let now = Date()
        for (id, session) in sessions where now.timeIntervalSince(session.lastSeen) >= 24 * 3600 {
            session.revoked = true
            sessions[id] = nil
        }
        activityChanged()
    }

    /// A headless Kite became the normal app: infobar (and its timer) for the user's windows.
    func headlessEnded() { activityChanged() }

    /// Called by tools that open windows, so new windows get the infobar too.
    func refreshIndicator() { AgentIndicator.update(active: isActive, clients: activeClients) }
}
