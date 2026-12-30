#if DEBUG
import AppKit
import Network
import WebKit

/// What the agent regression cases share: tools called in process, connected MCP clients, held approval prompts.
@MainActor
final class AgentRegressionKit {
    struct Answer {
        var text = "", last = "", error = false
        /// The JSON-RPC error's code (calls through the hub).
        var code: Int?
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:] }
        var rows: [[String: Any]] { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [[String: Any]] ?? [] }
    }

    let t: RegressionTest
    let tools = AgentTools()
    let client = "Regression \(UUID().uuidString.prefix(6))"

    init(_ t: RegressionTest) { self.t = t }

    // MARK: Tools

    func call(_ name: String, _ args: [String: Any] = [:]) async -> Answer {
        let output = await tools.call(name, args, client: client)
        let texts = output.content.compactMap { $0["text"] as? String }
        return Answer(text: texts.joined(), last: texts.last ?? "", error: output.isError)
    }

    /// Pages by path; the server's address.
    func serve(_ html: @escaping @Sendable (String) -> String) async -> String? {
        await t.server { path, _ in .init(body: Data(html(path).utf8)) }.map { "http://127.0.0.1:\($0.1)" }
    }

    /// The agent's own tab (new_tab), loaded.
    func open(_ html: String) async -> Tab? {
        guard let base = await serve({ _ in html }) else { return nil }
        return await open(url: base + "/")
    }

    func open(url: String, timeout: Double = 30) async -> Tab? {
        closeAfterwards(client: client)
        let answer = await call("new_tab", ["url": url, "timeout": timeout])
        let tab = (answer.json["id"] as? Int).flatMap { tools.tabUUIDs[$0] }.flatMap { id in tools.allTabs.first { $0.id == id } }
        t.check(tab?.webView != nil, "the agent's tab opens", answer.text)
        return tab
    }

    /// Closes the agent's off-screen window when the case ends.
    func closeAfterwards(client: String) {
        t.afterwards { AgentWorkspace.shared.hiddenWindow(for: client, create: false)?.close() }
    }

    func removeDownloadsAfterwards() {
        let before = Set(DownloadManager.shared.items.map(ObjectIdentifier.init))
        t.afterwards {
            for item in DownloadManager.shared.items where !before.contains(ObjectIdentifier(item)) { DownloadManager.shared.remove(item) }
        }
    }

    // MARK: MCP clients

    /// One MCP session of `hub`.
    @MainActor final class Agent {
        let hub: AgentHub, id: String
        init(hub: AgentHub, id: String) { (self.hub, self.id) = (hub, id) }

        static func request(_ name: String, _ args: [String: Any], id: Int = 1) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": name, "arguments": args] as [String: Any]]
        }

        func call(_ name: String, _ args: [String: Any] = [:]) async -> Answer {
            Self.answer(await post(hub, Self.request(name, args), session: id).json as? [String: Any] ?? [:])
        }

        func batch(_ calls: [(String, [String: Any])]) async -> [Answer] {
            let requests = calls.enumerated().map { Self.request($1.0, $1.1, id: $0 + 1) }
            return (await post(hub, requests, session: id).json as? [[String: Any]] ?? []).map(Self.answer)
        }

        static func answer(_ reply: [String: Any]) -> Answer {
            if let error = reply["error"] as? [String: Any] {
                return Answer(text: error["message"] as? String ?? "", error: true, code: error["code"] as? Int)
            }
            let result = reply["result"] as? [String: Any] ?? [:]
            let texts = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            return Answer(text: texts.first ?? "", last: texts.last ?? "", error: result["isError"] as? Bool ?? true)
        }
    }

    static func post(_ hub: AgentHub, _ message: Any, session: String? = nil) async -> (json: Any?, session: String?, status: Int) {
        let body = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        let response = await hub.handlePost(body: body, sessionID: session, userAgent: "test", protocolVersion: nil)
        return (try? JSONSerialization.jsonObject(with: response.body), response.headers["Mcp-Session-Id"], response.status)
    }

    static func hello(_ hub: AgentHub, _ name: String) async -> (session: String?, answer: Answer) {
        let reply = await post(hub, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["clientInfo": ["name": name]]] as [String: Any])
        return (reply.session, Agent.answer(reply.json as? [String: Any] ?? [:]))
    }

    /// A connected client; `hub`: a new one unless given.
    func connect(_ name: String, to hub: AgentHub? = nil) async -> Agent? {
        let hub = hub ?? AgentHub()
        guard let id = await Self.hello(hub, name).session else { t.check(false, "\(name) connects"); return nil }
        t.afterwards { hub.endAllSessions() }
        return Agent(hub: hub, id: id)
    }

    // MARK: Approval prompts

    /// The alerts Kite builds, as they get their buttons.
    @MainActor final class Prompts {
        fileprivate(set) var alerts: [NSAlert] = []
    }

    /// Notes every NSAlert that gets a button until the case ends (a background run shows none and answers each at once).
    func recordPrompts() -> Prompts {
        let prompts = Prompts(), selector = #selector(NSAlert.addButton(withTitle:))
        guard let method = class_getInstanceMethod(NSAlert.self, selector) else { t.check(false, "NSAlert.addButton"); return prompts }
        let original = method_getImplementation(method)
        typealias Add = @convention(c) (NSAlert, Selector, NSString) -> NSButton
        let add: @convention(block) (NSAlert, NSString) -> NSButton = { alert, title in
            MainActor.assumeIsolated { if !prompts.alerts.contains(where: { $0 === alert }) { prompts.alerts.append(alert) } }
            return unsafeBitCast(original, to: Add.self)(alert, selector, title)
        }
        method_setImplementation(method, imp_implementationWithBlock(add))
        t.afterwards { method_setImplementation(method, original) }
        return prompts
    }

    /// A saved login for the site at `base` (the run's passwords are in memory).
    func saveLogin(_ base: String) async -> Bool {
        guard let origin = SiteOrigin(url: URL(string: base)) else { return t.check(false, "an origin") }
        let saved = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            PasswordStore.shared.save([(Login(origin: origin, username: "agent"), "regression-pw")]) { done.resume(returning: $0) }
        }
        return t.check(saved, "a saved login")
    }

    // MARK: The HTTP server

    /// The agent server may run in this case (`-agentAPIEnabled NO` holds for the others). Its port is off the usual range.
    func allowServer(port: Int) {
        let defaults = UserDefaults.standard, arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments.filter { !["agentAPIEnabled", "agentPort"].contains($0.key) }, forName: UserDefaults.argumentDomain)
        defaults.set(port, forKey: "agentPort")
        t.afterwards {
            Preferences.shared.agentAPIEnabled = false
            AgentServer.shared.start()
            for key in ["agentAPIEnabled", "agentPort"] { defaults.removeObject(forKey: key) }
            defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
    }

    /// An `initialize` request over HTTP, as an agent's program sends it; the reply isn't waited for.
    func sendHello(_ name: String, port: Int) {
        let body = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"\#(name)"}}}"#
        let request = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(AgentConfig.load()?.token ?? "")\r\n"
            + "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port)) ?? .any, using: .tcp)
        connection.start(queue: .global())
        connection.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
        t.afterwards { connection.cancel() }
    }

    /// Other programs' listeners on these ports.
    func occupyPorts(_ ports: ClosedRange<UInt16>) {
        let sockets = ports.map { port -> Int32 in
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            listen(fd, 1)
            return fd
        }
        t.afterwards { for fd in sockets { close(fd) } }
    }

    static var serverPort: Int { AgentServer.shared.status["running"] as? Bool == true ? AgentServer.shared.status["port"] as? Int ?? 0 : 0 }

    // MARK: Measuring

    /// The longest time the main thread didn't answer while `body` ran.
    func longestStall(_ body: () async -> Void) async -> Double {
        var last = ProcessInfo.processInfo.systemUptime, worst = 0.0
        func tick() { let now = ProcessInfo.processInfo.systemUptime; worst = max(worst, now - last); last = now }
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in MainActor.assumeIsolated { tick() } }
        RunLoop.main.add(timer, forMode: .common)
        await body()
        tick()
        timer.invalidate()
        return worst
    }

    /// The most memory this process has used so far, in bytes.
    static func peakMemory() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? info.ledger_phys_footprint_peak : 0
    }
}
#endif
