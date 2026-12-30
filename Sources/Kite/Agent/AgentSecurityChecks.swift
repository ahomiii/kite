#if DEBUG
import AppKit
import WebKit

/// Agent API checks run by `-KiteSecuritySelfTest` (App/SecuritySelfTest.swift).
@MainActor
enum AgentSecurityChecks {
    static func run(_ check: (Bool, String) -> Void) async {
        // Settings: agents can't change their own access or the password manager's lock.
        for key in ["agentRequireApproval", "agentAPIEnabled", "agentPort", "agentAllowedClients", "passwords.requireAuth", "passwordSync", "loginSync", "KiteBackground", "developerTools"] {
            check(!AgentTools.agentMayChange(key), "settings_set refuses \(key)")
        }
        check(AgentTools.agentMayChange("interface") && AgentTools.agentMayChange("adBlocking"), "settings_set allows ordinary settings")
        let tools = AgentTools()
        let refused = await tools.call("settings_set", ["key": "agentRequireApproval", "value": false])
        check(refused.isError && Preferences.shared.agentRequireApproval, "settings_set(agentRequireApproval) is an error and changes nothing")
        // A removed setting: a clear error, nothing stored.
        let removed = await tools.call("settings_set", ["key": "braveVerticalTabs", "value": true])
        let removedText = (removed.content.first?["text"] as? String) ?? ""
        check(removed.isError && removedText.contains("no longer supported") && UserDefaults.standard.object(forKey: "braveVerticalTabs") == nil,
              "settings_set(braveVerticalTabs) says it's no longer supported (\(removedText))")
        let listed = await tools.call("settings_get", [:])
        let text = (listed.content.first?["text"] as? String) ?? ""
        check(!listed.isError && text.contains("\"interface\"") && !text.contains("token"), "settings_get lists preferences, no secrets")

        // Files agents may write.
        check(AgentTools.fileDestination("~/.zshrc", extensions: ["pdf"]) == nil
              && AgentTools.fileDestination("/tmp/kite-page.pdf", extensions: ["pdf"]) != nil
              && AgentTools.fileDestination("/tmp/kite-page.sh", extensions: ["pdf"]) == nil,
              "save_pdf paths limited to temp/Downloads .pdf files")

        // Navigation targets.
        check(!AgentTools.mayNavigate(to: URL(string: "file:///etc/passwd")!) && !AgentTools.mayNavigate(to: URL(string: "kite://passwords")!),
              "agents can't open file: or kite: URLs")

        // Cookies only for web URLs.
        let cookie = await tools.call("set_cookie", ["url": "kite://settings", "name": "x", "value": "y"])
        check(cookie.isError, "set_cookie refuses non-web URLs")

        // Headless windows never reach the session; hidden windows are not "visible" targets.
        let model = BrowserModel(isPrivate: false)
        check(!AgentHeadless.isAgentModel(model), "ordinary windows are saved in the session")

        // Sensitive tools need the user's OK (auto-allowed only in background test runs).
        check(AppDelegate.isTestBackground, "approval bypass needs the -KiteBackground launch argument")

        // Unknown tabs are errors, never a silent fallback to another tab.
        let unknown = await tools.call("fill_saved_login", ["tab": 999_999])
        check(unknown.isError, "fill_saved_login needs a real tab")

        for invalid in [false, 1.5, "not-a-tab", "t1t", NSNull()] as [Any] {
            let result = await tools.call("list_tabs", ["tab": invalid])
            check(result.isError, "malformed tab id is rejected before resolving the current tab")
        }
        check(Args(["tab": "t21"]).targetID("tab") == 21 && Args(["window": "2"]).targetID("window") == 2,
              "existing string ids still resolve")
        let ended = AgentHub.Session(id: "test", client: "test", protocolVersion: AgentHub.protocolVersions[0])
        ended.revoked = true
        let stopped = await AgentHub.$current.withValue(ended) { await tools.call("settings_get", [:]) }
        check(stopped.isError && stopped.content.first?["text"] as? String == AgentHub.stoppedMessage,
              "an already stopped session cannot resume a tool call")

        // Client names can't close the prompt's quotation marks or add lines.
        let name = AgentHub.displayName("x” wants an update. Click “Allow\nNow\u{202E}")
        check(!name.contains("”") && !name.contains("“") && !name.contains("\n") && !name.unicodeScalars.contains("\u{202E}"),
              "client names lose quotes, line breaks and direction overrides (\(name))")
        check(AgentTools.instructions.contains("untrusted") && AgentTools.pageContentTools.isSubset(of: AgentTools.names),
              "agents are told page content is untrusted")

        // Developer tools: off by default; pages are inspectable from outside (Safari's
        // Develop menu) only when the user turned them on, and Kite's own pages never.
        let web = URL(string: "https://example.com/"), own = URL(string: "kite://passwords")
        check(!Preferences.shared.developerTools, "developer tools are off by default")
        check(!DevTools.isInspectable(web, enabled: false, debugBuild: false) && DevTools.isInspectable(web, enabled: true, debugBuild: false),
              "release builds: a web page is inspectable only with developer tools on")
        check(!DevTools.isInspectable(own, enabled: true, debugBuild: false), "release builds: kite:// pages are never inspectable from outside")
        check(DevTools.isInspectable(web, enabled: false, debugBuild: true), "debug builds stay inspectable")

        // Private windows: a camera/microphone/location choice lasts for the private session only.
        let site = "https://private-choice.example"
        SitePermissions.shared.set(.allow, .camera, for: site, isPrivate: true)
        check(SitePermissions.shared.decision(.camera, for: site, isPrivate: true) == .allow
              && SitePermissions.shared.decision(.camera, for: site) == nil && SitePermissions.shared.decisions[site] == nil,
              "a private window's site permission is used there but never saved or seen by normal windows")
        SitePermissions.forgetPrivateDecisions()
        check(SitePermissions.shared.decision(.camera, for: site, isPrivate: true) == nil, "private site permissions are forgotten with the last private window")

        let blocker = WebEngine.shared.blocker
        let host = "private-session.example"
        blocker.allowUntilQuit(host, isPrivate: true)
        HTTPSFirst.noteTLS(host: host, isPrivate: true)
        check(!blocker.isEnabled(for: host, isPrivate: true) && blocker.isEnabled(for: host),
              "a private Visit Anyway stays private")
        WebEngine.shared.privateWindowsChanged(open: [])
        check(blocker.isEnabled(for: host, isPrivate: true) && !HTTPSFirst.hasAnsweredTLS(host, isPrivate: true),
              "closing private windows clears blocker and HTTPS session state")

        await documentMarks(check)
        await secretAttributes(check)
        await externalAppInHiddenWindow(check)
        await idleTimerWithAQuietSession(check)
        await transport(check)
    }

    /// One agent's session went quiet (no request for longer than `idleTimeout`) while another agent works:
    /// the infobar's one-shot timer waits for the next change, it doesn't fire every second until then.
    private static func idleTimerWithAQuietSession(_ check: (Bool, String) -> Void) async {
        let hub = AgentHub.shared
        func initialize(_ name: String) async -> String? {
            let params: [String: Any] = ["protocolVersion": AgentHub.protocolVersions[0], "capabilities": [String: Any](),
                                         "clientInfo": ["name": name, "version": "1"]]
            guard let body = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": params])
            else { return nil }
            return await hub.handlePost(body: body, sessionID: nil, userAgent: "", protocolVersion: nil).headers["Mcp-Session-Id"]
        }
        guard let quiet = await initialize("Idle check (quiet)"), let session = hub.sessions[quiet] else {
            check(false, "idle timer: a session for the check"); return
        }
        session.lastSeen = Date().addingTimeInterval(-(AgentHub.idleTimeout + 60))
        let working = await initialize("Idle check (working)")
        let delay = hub.idleTimerDelayForTesting ?? 0
        check(working != nil && delay > 30,
              "one agent quiet, another working: the idle timer waits for the next change (\(Int(delay)) s), no wakeup every second")
        hub.endSession(quiet)
        hub.endSession(working)
    }

    /// A link to another app (mailto:, zoommtg:…) clicked in an agent's off-screen window: no "Open in…?"
    /// sheet there. Nobody would see or answer it, and while one is up every later such link, the user's
    /// own too, does nothing.
    private static func externalAppInHiddenWindow(_ check: (Bool, String) -> Void) async {
        guard let app = NSApp.delegate as? AppDelegate, let mail = URL(string: "mailto:security-check@example.invalid") else { return }
        guard NSWorkspace.shared.urlForApplication(toOpen: mail) != nil else {
            check(true, "no app for mailto: links on this Mac (external app prompt check skipped)"); return
        }
        let controller = app.openWindow(model: BrowserModel(isPrivate: false), hidden: true)
        guard let window = controller.window, AgentHeadless.isHiddenWindow(window) else {
            check(false, "an agent's hidden window for the external app check"); controller.close(); return
        }
        ExternalAppPrompt.open(mail, site: "example.com", in: window)
        let sheet = window.attachedSheet
        check(sheet == nil, "a link to another app in an agent's hidden window asks nothing there")
        if let sheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }   // Cancel: nothing opens
        controller.close()
    }

    /// A page that mirrors a password field's value into its `value` attribute (React does, for every
    /// controlled input): get_html shows bullets there, and selectors testing the attribute are refused.
    private static func secretAttributes(_ check: (Bool, String) -> Void) async {
        let tools = AgentTools()
        let secret = "hunter2-in-the-attribute"
        let html = "<title>Sign in</title><form><input name=user value=alice><input type=password id=pw name=password value=\(secret)>"
            + "<select id=s><option value=a>A</option></select></form>"
        let url = "data:text/html;charset=utf-8," + html.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        func text(_ output: AgentTools.Output) -> String { output.content.compactMap { $0["text"] as? String }.joined() }
        let opened = await tools.call("new_tab", ["url": url], client: "Security check")
        guard let id = (try? JSONSerialization.jsonObject(with: Data(text(opened).utf8)) as? [String: Any])?["id"] as? Int else {
            check(false, "secret attributes: the test page opened (\(text(opened).prefix(200)))"); return
        }
        for raw in [false, true] {
            let page = await tools.call("get_html", ["tab": id, "raw": raw], client: "Security check")
            check(!page.isError && !text(page).contains(secret) && text(page).contains("value=\"alice\"") && text(page).contains("••••"),
                  "get_html\(raw ? " (raw)" : "") shows a password field's value attribute as bullets, other fields as they are")
        }
        for selector in ["input[value^=\"hun\"]", "form:has([v\\61lue*=\"2-in\"])", "[ VALUE $= \"bute\" ]"] {
            let probe = await tools.call("get_html", ["tab": id, "selector": selector], client: "Security check")
            check(probe.isError && text(probe).contains("value attribute"), "a selector testing the value attribute is refused while a password is in the page: \(selector)")
        }
        let ordinary = await tools.call("get_html", ["tab": id, "selector": "option[data-value], #s"], client: "Security check")
        check(!ordinary.isError, "other selectors still work (\(text(ordinary).prefix(120)))")
        _ = await tools.call("close_tab", ["tab": id], client: "Security check")
    }

    /// Saved passwords and agent scripts: the marks follow the document, not its URL.
    private static func documentMarks(_ check: (Bool, String) -> Void) async {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let controller = app.openWindow(model: BrowserModel(isPrivate: false))
        let tab = controller.model.newTab(url: URL(string: "about:blank"))
        controller.showSelectedTab()
        let webView = tab.makeWebView()
        func load(_ html: String) async {
            webView.loadHTMLString(html, baseURL: URL(string: "https://marks.example/login"))
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if !webView.isLoading { break }
            }
        }
        func page(_ script: String) async -> String {
            await withCheckedContinuation { done in
                webView.evaluateJavaScript(script, in: nil, in: .page) { done.resume(returning: "\((try? $0.get()) ?? "error")") }
            }
        }
        await load("<input type=password id=pw>")
        let unmarked = await AgentHooks.isMarked(webView, .secret)
        let set = await AgentHooks.mark(webView, .secret)
        check(!unmarked && set, "a page starts without the saved-password mark and takes it")
        _ = await page("history.pushState({}, '', '/elsewhere'); location.hash = 'x'; 1")
        let kept = await AgentHooks.isMarked(webView, .secret)
        check(kept && webView.url?.path == "/elsewhere", "pushState / #fragment keep the mark: evaluate_js stays off while the field is there (\(webView.url?.absoluteString ?? ""))")
        let seen = await page("String(typeof window.__kiteAgentSecret)")
        check(seen == "undefined", "the page can't see or clear the mark (\(seen))")
        let scripted = await AgentHooks.mark(webView, .scripted)
        let both = await AgentHooks.isMarked(webView, .scripted)
        check(scripted && both, "a document an agent scripted is marked: fill_saved_login refuses it")
        await load("<p>next page</p>")
        let gone = await AgentHooks.isMarked(webView, .secret)
        let goneToo = await AgentHooks.isMarked(webView, .scripted)
        check(!gone && !goneToo, "a new document has neither mark")
        controller.close()
    }

    // MARK: HTTP transport, as a program without the token or a web page would try it

    /// One request on a new connection to 127.0.0.1:port; the reply's head (status
    /// line and headers), "" if none came within `wait` seconds.
    nonisolated private static func exchange(_ port: Int, _ request: String, wait: Double = 4) -> (head: String, body: String, seconds: Double) {
        let start = Date()
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return ("", "", 0) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var timeout = timeval(tv_sec: Int(wait), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return ("", "", 0) }
        let bytes = Array(request.utf8)
        _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            reply.append(contentsOf: buffer[0..<n])
        }
        let text = String(decoding: reply, as: UTF8.self)
        let parts = text.components(separatedBy: "\r\n\r\n")
        return (parts.first ?? "", parts.dropFirst().joined(separator: "\r\n\r\n"), Date().timeIntervalSince(start))
    }

    private static func transport(_ check: (Bool, String) -> Void) async {
        var port = 0
        for _ in 0..<30 {
            port = AgentServer.shared.status["port"] as? Int ?? 0
            if port != 0 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let token = AgentConfig.load()?.token ?? ""
        guard port != 0, token.count == 64 else { check(false, "agent server is running with a 256-bit token (port \(port))"); return }
        check(true, "agent server is running with a 256-bit token")
        let mode = { (path: String) in ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int) ?? -1 }
        check(mode(AgentConfig.fileURL.path) == 0o600 && mode(AgentAccess.fileURL.path) == 0o600,
              "agent.json and agent-access.json are readable by this user only")
        check(mode(AppPaths.support.path) == 0o700, "the data folder is private (0700), also outside ~/Library")

        func send(_ lines: [String], body: String = "", host: String? = nil, auth: String? = nil, method: String = "POST",
                  path: String = "/mcp", length: Int? = nil, wait: Double = 4) async -> (head: String, body: String, seconds: Double) {
            var head = ["\(method) \(path) HTTP/1.1"]
            if let host = host ?? Optional("127.0.0.1:\(port)"), !host.isEmpty { head.append("Host: \(host)") }
            if let auth = auth ?? Optional(token), !auth.isEmpty { head.append("Authorization: Bearer \(auth)") }
            head += lines
            if method == "POST" { head += ["Content-Type: application/json", "Content-Length: \(length ?? body.utf8.count)"] }
            let request = head.joined(separator: "\r\n") + "\r\n\r\n" + body
            return await withCheckedContinuation { done in
                DispatchQueue.global().async { done.resume(returning: exchange(port, request, wait: wait)) }
            }
        }
        func status(_ reply: (head: String, body: String, seconds: Double)) -> Int {
            Int(reply.head.split(separator: " ").dropFirst().first ?? "") ?? 0
        }
        let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#

        let accepted = await send([], body: ping)
        check(status(accepted) == 400 && accepted.body.contains("Mcp-Session-Id"), "with the token a request gets in (and is told to initialize first): \(status(accepted))")
        let none = await send([], body: ping, auth: "")
        check(status(none) == 401, "no token: 401 (\(status(none)))")
        let wrong = await send([], body: ping, auth: String(repeating: "0", count: 64))
        check(status(wrong) == 401, "wrong token: 401 (\(status(wrong)))")
        let short = await send([], body: ping, auth: String(token.prefix(63)))
        check(status(short) == 401, "token prefix: 401 (\(status(short)))")

        // A web page: DNS rebinding (its own host name pointed at 127.0.0.1), fetch, forms, <img>, WebSocket.
        let rebound = await send([], body: ping, host: "evil.example:\(port)")
        check(status(rebound) == 403, "DNS rebinding (foreign Host, even with the token): 403 (\(status(rebound)))")
        let hostless = await send([], body: ping, host: "")
        check(status(hostless) == 403, "no Host header: 403 (\(status(hostless)))")
        let otherPort = await send([], body: ping, host: "127.0.0.1:1")
        check(status(otherPort) == 403, "Host with another port: 403 (\(status(otherPort)))")
        for origin in ["https://evil.example", "null", "http://127.0.0.1:1", "file://"] {
            let reply = await send(["Origin: \(origin)"], body: ping)
            check(status(reply) == 403, "Origin \(origin) (even with the token): 403 (\(status(reply)))")
        }
        let preflight = await send(["Origin: https://evil.example", "Access-Control-Request-Method: POST",
                                    "Access-Control-Request-Headers: authorization, content-type"], auth: "", method: "OPTIONS")
        check(status(preflight) == 403 && !preflight.head.lowercased().contains("access-control-allow"),
              "CORS preflight is refused and never answered with Access-Control-Allow-* (\(status(preflight)))")
        check(!accepted.head.lowercased().contains("access-control-allow") && !none.head.lowercased().contains("access-control-allow"),
              "no response carries CORS headers")
        for site in ["cross-site", "same-site"] {
            let reply = await send(["Sec-Fetch-Site: \(site)", "Sec-Fetch-Mode: no-cors"], body: ping)
            check(status(reply) == 403, "a browser's \(site) request (no Origin, even with the token): 403 (\(status(reply)))")
        }
        let image = await send(["Sec-Fetch-Site: cross-site", "Sec-Fetch-Dest: image"], auth: "", method: "GET")
        check(status(image) == 403, "<img>/<script> probe from a page: 403 (\(status(image)))")
        let socket = await send(["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Version: 13",
                                 "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Origin: https://evil.example"], method: "GET")
        check(status(socket) == 403, "WebSocket upgrade from a page: 403 (\(status(socket)))")
        let stream = await send(["Accept: text/event-stream"], method: "GET")
        check(status(stream) == 405, "no SSE stream to hijack: GET is 405 (\(status(stream)))")
        let elsewhere = await send([], body: ping, path: "/admin")
        check(status(elsewhere) == 404, "only /mcp exists (\(status(elsewhere)))")

        // Nothing is read or kept for a request that isn't let in.
        let unread = await send([], auth: "", length: 16_000_000, wait: 6)
        check(status(unread) == 401 && unread.seconds < 2, "a 16 MB upload without the token is refused at its headers (\(status(unread)), \(String(format: "%.2f", unread.seconds)) s)")
        let tooBig = await send([], length: 17_000_000)
        check(status(tooBig) == 413, "bodies over 16 MB: 413 (\(status(tooBig)))")
        let header = await send(["X-Padding: " + String(repeating: "a", count: 70_000)], auth: "", method: "GET")
        check(status(header) == 413, "headers over 64 KB: 413 (\(status(header)))")
        let silent = await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: exchange(port, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n", wait: 14)) }
        }
        check(silent.seconds > 8 && silent.seconds < 13, "a connection that never finishes its headers is dropped after 10 s (\(String(format: "%.1f", silent.seconds)) s)")
        for (label, raw) in [("binary garbage", "\u{1}\u{2}\u{3}\r\n\r\n"), ("negative Content-Length", "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nContent-Length: -1\r\n\r\n"),
                             ("conflicting Content-Length", "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nContent-Length: 5\r\nContent-Length: 50\r\n\r\nhello"),
                             ("bad chunk size", "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n")] {
            let reply = await withCheckedContinuation { done in DispatchQueue.global().async { done.resume(returning: exchange(port, raw)) } }
            check(status(reply) == 400, "\(label): 400 (\(status(reply)))")
        }
        let nested = await send([], body: String(repeating: "[", count: 200_000) + String(repeating: "]", count: 200_000))
        let broken = await send([], body: "{\"jsonrpc\":")
        check(status(nested) == 400 && status(broken) == 400, "deeply nested and broken JSON: 400, no crash (\(status(nested)), \(status(broken)))")

        // The stdio bridge's check that the port is Kite (AgentProof).
        let challenge = String(repeating: "5a", count: 32)
        let proof = await send(["X-Kite-Challenge: \(challenge)"], auth: "", method: "GET")
        let given = proof.head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("x-kite-proof:") }?
            .split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        check(status(proof) == 204 && given == AgentProof.proof(token: token, challenge: challenge)
              && given != AgentProof.proof(token: String(repeating: "0", count: 64), challenge: challenge) && !proof.head.contains(token),
              "Kite proves it holds the token without revealing it (the bridge sends the token only then)")
        let badChallenge = await send(["X-Kite-Challenge: short"], auth: "", method: "GET")
        let foreignProof = await send(["X-Kite-Challenge: \(challenge)", "Origin: https://evil.example"], auth: "", method: "GET")
        check(status(badChallenge) == 400 && status(foreignProof) == 403, "malformed challenges and challenges from web pages are refused")

        // Many connections without the token can't keep an agent out.
        let holders: [Int32] = await withCheckedContinuation { done in
            DispatchQueue.global().async {
                var open: [Int32] = []
                for _ in 0..<80 {
                    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                    var address = sockaddr_in()
                    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    address.sin_family = sa_family_t(AF_INET)
                    address.sin_port = in_port_t(port).bigEndian
                    address.sin_addr.s_addr = inet_addr("127.0.0.1")
                    let ok = withUnsafePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                    }
                    if ok == 0 { _ = "POST /mcp HTTP/1.1\r\n".withCString { Darwin.send(fd, $0, strlen($0), 0) }; open.append(fd) } else { close(fd) }
                }
                done.resume(returning: open)
            }
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        let through = await send([], body: ping)
        check(holders.count == 80 && status(through) == 400, "80 idle connections without the token don't lock agents out (\(status(through)))")
        for fd in holders { close(fd) }

        let hub = AgentHub.shared
        let initBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"selftest"}}}"#.utf8)
        func connectSession() async -> AgentHub.Session? {
            let result = await hub.handlePost(body: initBody, sessionID: nil, userAgent: "test", protocolVersion: nil)
            return result.headers["Mcp-Session-Id"].flatMap { hub.sessions[$0] }
        }
        let first = await connectSession()
        for _ in 0..<32 { _ = await connectSession() }
        check(first?.revoked == true && hub.sessions.count == 32, "evicted sessions are revoked, including their pending actions")

        // Last (it ends every session): after Stop a client must be approved again, and a
        // background run answers that prompt with Don't Allow instead of showing it.
        AgentHub.shared.stopAll()
        let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"selftest","version":"1"}}}"#
        let denied = await send([], body: initialize)
        check(denied.body.contains("-32001") && !denied.head.lowercased().contains("mcp-session-id"),
              "after Stop a client needs approval again; a test run refuses instead of showing a prompt")
    }
}
#endif
