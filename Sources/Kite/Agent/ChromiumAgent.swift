import AppKit
import WebKit

/// Agents' access to Chromium tabs (docs/agent-api.md, "Chromium tabs").
///
/// Every Chromium tab an agent drives gets a DevTools session of its own that stays attached: the Kite bridge
/// extension's `chrome.debugger` (ChromiumBridge), attached when the tab first becomes controlled. The engine's
/// own DevTools calls (`ChromiumWebView.devTools`) detach as soon as they are idle, which drops everything that
/// has to outlive a call: JavaScript dialogs (`Page.javascriptDialogOpening` / `handleJavaScriptDialog`), the
/// agent's isolated world and its element refs, emulation overrides, the log binding and document-start
/// scripts. Through that session:
///
/// - the page library (AgentPageScript) runs in a DevTools isolated world named KiteAgent in each frame
///   (`Page.createIsolatedWorld`), separate from the page and from Kite's own scripts (the bridge extension's
///   world, where the password manager lives), as in WebKit;
/// - out-of-process (cross-site) iframes are child sessions (`Target.setAutoAttach`, flat), so refs like
///   "f2e5" work in them, and a frame's offset in the main viewport comes from its owner element's box;
/// - input is DevTools input (`Input.dispatchMouseEvent`/`dispatchKeyEvent`/`insertText`): NSEvents don't
///   reach a page in an off-screen window that isn't key;
/// - console and fetch/XHR logs come from AgentLogs' script, installed at document start, posting through a
///   `Runtime.addBinding` function;
/// - screenshots are `Page.captureScreenshot`, PDFs `Page.printToPDF`, cookies `Network.*`.
@MainActor
enum ChromiumAgent {
    /// Where code runs: a DevTools session ("" = the tab's own; else an out-of-process iframe's) and a frame
    /// of that session (nil: its root frame).
    struct FrameRef: Equatable {
        let session: String
        let frameId: String?
    }

    /// An out-of-process iframe attached to the tab's session (Target.attachedToTarget, flat).
    struct Child {
        let targetId: String
        /// The session it was attached in ("" = the tab's own).
        let parent: String
        var url: String
    }

    final class Session {
        let tabId: Int32
        weak var view: ChromiumWebView?
        var attached = false
        var attaching: Task<Bool, Never>?
        var children: [String: Child] = [:]
        var childOrder: [String] = []
        /// The main frame's id, from the frame tree (stable while the tab lives, refreshed on errors).
        var mainFrameId: String?
        /// Main-frame documents committed since the session attached (fill_saved_login checks the document
        /// it asked about is still there).
        var generation = 0
        /// `Page.addScriptToEvaluateOnNewDocument` identifiers of scripts added by name (geolocation …).
        var scripts: [String: String] = [:]
        var dialog: DialogState?
        init(tabId: Int32, view: ChromiumWebView) { self.tabId = tabId; self.view = view }
    }

    /// The open JavaScript dialog of a tab and whether it was answered (by the agent, Kite's sheet or the user).
    final class DialogState {
        let session: String
        var answered = false
        init(session: String) { self.session = session }
    }

    private static var sessions: [Int32: Session] = [:]

    /// The binding AgentLogs' script posts through (a global function of the page's world while the session is
    /// attached; the script keeps it and removes it from `window`).
    static let logBinding = "__kiteAgentLog"

    static func session(_ view: ChromiumWebView) -> Session? {
        guard let id = view.page.tabId else { return nil }
        if let session = sessions[id], session.view === view { return session }
        let session = Session(tabId: id, view: view)
        sessions[id] = session
        return session
    }

    // MARK: Attaching

    /// Starts the tab's session (no-op when it runs). AgentHooks.markControlled calls it, so the session is up
    /// before the page can open a dialog the agent must answer.
    static func attach(_ view: ChromiumWebView) {
        Task { _ = await ensureAttached(view) }
    }

    @discardableResult
    static func ensureAttached(_ view: ChromiumWebView) async -> Bool {
        sessions = sessions.filter { $0.value.view != nil }
        guard let session = session(view) else { return false }
        if session.attached { return true }
        if let running = session.attaching { return await running.value }
        let task = Task { @MainActor () -> Bool in
            defer { session.attaching = nil }
            do {
                do {
                    _ = try await ChromiumBridge.shared.debugger(["op": "attach", "tab": session.tabId])
                } catch let error where "\(error.localizedDescription)".lowercased().contains("already attached") {
                    // Ours, from before a bridge reload: detach and start clean.
                    _ = try? await ChromiumBridge.shared.debugger(["op": "detach", "tab": session.tabId])
                    _ = try await ChromiumBridge.shared.debugger(["op": "attach", "tab": session.tabId])
                }
                session.attached = true
                session.children.removeAll()
                session.childOrder.removeAll()
                session.scripts.removeAll()
                try await configure(session, sessionId: "")
                return true
            } catch {
                session.attached = false
                NSLog("Kite: no DevTools session for agent tab \(session.tabId): \(error.localizedDescription)")
                return false
            }
        }
        session.attaching = task
        return await task.value
    }

    /// What every session (the tab's and each iframe's) gets: dialogs, crashes, iframes as child sessions, focus.
    private static func configure(_ session: Session, sessionId: String) async throws {
        let tab = session.tabId
        func send(_ method: String, _ params: [String: Any] = [:]) async throws {
            _ = try await raw(tab: tab, method, params, session: sessionId)
        }
        try await send("Page.enable")
        _ = try? await raw(tab: tab, "Inspector.enable", [:], session: sessionId)
        try await send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true])
        // A hidden agent tab behaves like the focused page of a focused window (focus events, :focus-visible,
        // document.hasFocus()): what a page expects while someone types into it.
        _ = try? await raw(tab: tab, "Emulation.setFocusEmulationEnabled", ["enabled": true], session: sessionId)
        guard sessionId.isEmpty else { return }
        // Bindings reach new documents only with Runtime on (the bridge forwards none of its other events).
        try await send("Runtime.enable")
        try await send("Runtime.addBinding", ["name": logBinding])
        let added = try await raw(tab: tab, "Page.addScriptToEvaluateOnNewDocument",
                                  ["source": AgentLogs.chromiumSource, "runImmediately": true], session: "")
        if let id = added["identifier"] as? String { session.scripts["logs"] = id }
        if (added["identifier"] as? String) == nil {
            // An engine without runImmediately: the document on screen now still gets it.
            _ = try? await raw(tab: tab, "Runtime.evaluate", ["expression": AgentLogs.chromiumSource], session: "")
        }
    }

    /// Ends the sessions of tabs that aren't agents' own (the agents went away); their emulation ends with them.
    static func detachUserTabs() {
        for (id, session) in sessions where session.attached {
            guard let view = session.view else { sessions[id] = nil; continue }
            if let tab = view.kiteTab, AgentWorkspace.isAgentOwned(tab) { continue }
            session.attached = false
            sessions[id] = nil
            Task { _ = try? await ChromiumBridge.shared.debugger(["op": "detach", "tab": id]) }
        }
    }

    // MARK: Commands

    private static func raw(tab: Int32, _ method: String, _ params: [String: Any], session: String) async throws -> [String: Any] {
        #if DEBUG
        let started = Date()
        defer {
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if ms > 700 { NSLog("Kite: slow DevTools call \(method) \(ms) ms (Chromium \(ChromiumBridge.shared.lastDebuggerMilliseconds) ms)\(session.isEmpty ? "" : " (iframe)")") }
        }
        #endif
        return try await ChromiumBridge.shared.debugger(command(tab: tab, method, params, session: session))
    }

    private static func command(tab: Int32, _ method: String, _ params: [String: Any], session: String) -> [String: Any] {
        var command: [String: Any] = ["op": "send", "tab": tab, "method": method, "params": params]
        if !session.isEmpty { command["session"] = session }
        return command
    }

    /// Sends input commands in order without waiting for the page to handle each one: DevTools answers an input
    /// event once the page has handled it, and a handler that opens a dialog (alert in a click handler) holds
    /// that answer until the dialog is closed. Waits at most `wait` for the last one, less when a dialog opens.
    static func sendInput(_ view: ChromiumWebView, _ commands: [(String, [String: Any])], wait: Double = 3) async {
        guard !commands.isEmpty, await ensureAttached(view), let session = session(view) else { return }
        let finished = Flag()
        for (index, (method, params)) in commands.enumerated() {
            let last = index == commands.count - 1
            ChromiumBridge.shared.run("kiteDebug(\(ChromiumScripts.json(command(tab: session.tabId, method, params, session: ""))))") { _ in
                if last { finished.value = true }
            }
        }
        let end = Date().addingTimeInterval(wait)
        while !finished.value, session.dialog == nil, Date() < end {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private final class Flag { var value = false }

    /// One DevTools command in the tab's agent session (attached first; re-attached once if it went away).
    static func send(_ view: ChromiumWebView, _ method: String, _ params: [String: Any] = [:], session sessionId: String = "") async throws -> [String: Any] {
        guard await ensureAttached(view), let session = session(view) else {
            throw PageScriptError.failed("Kite couldn't attach to this Chromium tab")
        }
        do {
            return try await raw(tab: session.tabId, method, params, session: sessionId)
        } catch let error where isDetached(error) && sessionId.isEmpty {
            session.attached = false
            guard await ensureAttached(view) else { throw error }
            return try await raw(tab: session.tabId, method, params, session: sessionId)
        }
    }

    private static func isDetached(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("not attached") || text.contains("detached") || text.contains("no tab with given id")
    }

    // MARK: Events (from ChromiumBridge's queue)

    static func debuggerEvent(_ item: [String: Any]) {
        guard let tab = (item["tab"] as? NSNumber)?.int32Value, let session = sessions[tab] else { return }
        if item["debugger"] as? String == "detach" {
            session.attached = false
            session.children.removeAll()
            session.childOrder.removeAll()
            return
        }
        let sessionId = item["session"] as? String ?? ""
        let params = item["params"] as? [String: Any] ?? [:]
        switch item["method"] as? String ?? "" {
        case "Page.javascriptDialogOpening":
            dialogOpened(session, sessionId: sessionId, params)
        case "Page.javascriptDialogClosed":
            dialogClosed(session)
        case "Runtime.bindingCalled":
            guard sessionId.isEmpty, params["name"] as? String == logBinding, let view = session.view,
                  let data = (params["payload"] as? String)?.data(using: .utf8),
                  let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            AgentLogs.shared.receive(body, from: view, origin: view.url.flatMap { PageOrigin(string: $0.absoluteString) })
        case "Page.frameNavigated":
            guard sessionId.isEmpty, let frame = params["frame"] as? [String: Any], frame["parentId"] == nil else { return }
            session.mainFrameId = frame["id"] as? String
            session.generation += 1
        case "Target.attachedToTarget":
            guard let child = params["sessionId"] as? String, let info = params["targetInfo"] as? [String: Any],
                  let target = info["targetId"] as? String else { return }
            guard info["type"] as? String == "iframe" else {
                // Workers and the like: nothing for agents there.
                Task { _ = try? await raw(tab: tab, "Target.detachFromTarget", ["sessionId": child], session: sessionId) }
                return
            }
            session.children[child] = Child(targetId: target, parent: sessionId, url: info["url"] as? String ?? "")
            session.childOrder.append(child)
            Task { try? await configure(session, sessionId: child) }
        case "Target.detachedFromTarget":
            guard let child = params["sessionId"] as? String else { return }
            var gone = [child]
            while let next = gone.popLast() {
                session.children[next] = nil
                session.childOrder.removeAll { $0 == next }
                gone += session.children.filter { $0.value.parent == next }.map(\.key)
            }
        case "Target.targetInfoChanged":
            guard let info = params["targetInfo"] as? [String: Any], let target = info["targetId"] as? String,
                  let entry = session.children.first(where: { $0.value.targetId == target }) else { return }
            session.children[entry.key]?.url = info["url"] as? String ?? entry.value.url
        case "Inspector.targetCrashed":
            guard sessionId.isEmpty, let tab = session.view?.kiteTab else { return }
            AgentHooks.contentProcessEnded?(tab)
        default:
            break
        }
    }

    // MARK: JavaScript dialogs

    private static func dialogOpened(_ session: Session, sessionId: String, _ params: [String: Any]) {
        guard let view = session.view, let tab = view.kiteTab else { return }
        let type = params["type"] as? String ?? "alert"
        let state = DialogState(session: sessionId)
        session.dialog = state
        let answer: (Bool, String?) -> Void = { accept, text in
            guard !state.answered else { return }
            state.answered = true
            if session.dialog === state { session.dialog = nil }
            var reply: [String: Any] = ["accept": accept]
            if let text { reply["promptText"] = text }
            Task { _ = try? await send(view, "Page.handleJavaScriptDialog", reply, session: sessionId) }
        }
        let kind: AgentDialog.Kind = type == "prompt" ? .prompt : (type == "confirm" || type == "beforeunload") ? .confirm : .alert
        var message = params["message"] as? String ?? ""
        if type == "beforeunload" {
            message = "Leave this page? Changes you made may not be saved." + (message.isEmpty ? "" : " (\(message))")
        }
        let host = URL(string: params["url"] as? String ?? "")?.host ?? view.url?.host ?? ""
        if AgentHooks.runDialog(kind, message: message, defaultText: params["defaultPrompt"] as? String, host: host,
                                tab: tab, webView: view, completion: answer) { return }
        // Not the agent's to answer: Chromium's own dialog stays. In an agent's own tab nobody may see it, so it
        // can't block the page forever (as AgentDialog does in a background tab).
        if AgentWorkspace.isAgentOwned(tab) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { answer(false, nil) }
        }
    }

    /// Chromium closed the dialog (answered there, or the page navigated): an agent's dialog for it is gone too.
    private static func dialogClosed(_ session: Session) {
        guard let state = session.dialog else { return }
        session.dialog = nil
        let wasAnswered = state.answered
        state.answered = true
        guard !wasAnswered, let tab = session.view?.kiteTab, let dialog = AgentHooks.dialog(for: tab) else { return }
        dialog.answer(accept: false, text: nil)   // its completion is `answer` above, now a no-op
    }

    // MARK: The page library

    /// Runs `body` (an async function body with `arguments` as parameters) in the KiteAgent isolated world of
    /// `frame` (nil: the main frame), or in the page's world. Returns the JSON value it resolves to.
    static func call(_ view: ChromiumWebView, _ body: String, arguments: [String: Any], frame: FrameRef?, pageWorld: Bool = false,
                     exact: Bool = false) async throws -> Any? {
        let names = arguments.keys.sorted()
        let values = names.map { ChromiumBridge.jsonSafe(arguments[$0]) }
        let expression = "(async function (\(names.joined(separator: ", "))) {\n\(body)\n}).apply(null, \(ChromiumScripts.json(values)))"
        return try await evaluate(view, expression, frame: frame, pageWorld: pageWorld, awaitPromise: true, exact: exact)
    }

    /// `Runtime.evaluate` of `expression` (its completion value) in the KiteAgent world of `frame`, or the
    /// page's world. Values that can't be returned as JSON (nodes, functions, windows) throw
    /// `AgentTools.unsupportedResult`.
    /// `exact`: the result is looked at before it is copied (evaluate_js: a DOM node, window or function is
    /// refused instead of coming back as `{}`); the page library's results are plain JSON and come back at once.
    static func evaluate(_ view: ChromiumWebView, _ expression: String, frame: FrameRef?, pageWorld: Bool, awaitPromise: Bool,
                         exact: Bool = false) async throws -> Any? {
        let sessionId = frame?.session ?? ""
        for attempt in 0..<2 {
            var params: [String: Any] = ["expression": expression, "returnByValue": !exact, "awaitPromise": awaitPromise,
                                         "userGesture": true, "allowUnsafeEvalBlockedByCSP": true]
            if !pageWorld {
                params["contextId"] = try await isolatedContext(view, sessionId: sessionId, frameId: frame?.frameId, refresh: attempt > 0)
            }   // the page's world: the session root's main world (evaluate_js has no `frame` argument)
            let result: [String: Any]
            do {
                result = try await send(view, "Runtime.evaluate", params, session: sessionId)
            } catch let error where attempt == 0 && isStaleContext(error) {
                continue
            }
            if let exception = result["exceptionDetails"] as? [String: Any] {
                let thrown = exception["exception"] as? [String: Any]
                var text = (thrown?["description"] as? String) ?? (thrown?["value"] as? String) ?? (exception["text"] as? String) ?? "JavaScript exception"
                if let line = text.split(separator: "\n").first { text = String(line) }
                for prefix in ["Uncaught Error: ", "Error: ", "Uncaught "] where text.hasPrefix(prefix) { text = String(text.dropFirst(prefix.count)) }
                if attempt == 0, text.contains("Cannot find context") || text.contains("Execution context was destroyed") { continue }
                throw AgentTools.Failure(text)
            }
            let value = result["result"] as? [String: Any] ?? [:]
            if ["node", "promise", "proxy", "generator", "iterator"].contains(value["subtype"] as? String ?? "")
                || ["Window", "Document"].contains(value["className"] as? String ?? "") {
                throw AgentTools.Failure(AgentTools.unsupportedResult)
            }
            if let v = value["value"] { return v is NSNull ? nil : v }
            if exact, value["type"] as? String == "object", let object = value["objectId"] as? String {
                defer { Task { _ = try? await send(view, "Runtime.releaseObject", ["objectId": object], session: sessionId) } }
                let copy = try await send(view, "Runtime.callFunctionOn", ["functionDeclaration": "function () { return this; }",
                                                                          "objectId": object, "returnByValue": true], session: sessionId)
                if copy["exceptionDetails"] != nil { throw AgentTools.Failure(AgentTools.unsupportedResult) }
                let copied = (copy["result"] as? [String: Any])?["value"]
                return copied is NSNull ? nil : copied
            }
            switch value["type"] as? String {
            case "undefined"?: return nil
            case "function"?, "symbol"?: throw AgentTools.Failure(AgentTools.unsupportedResult)
            case "object"?:
                if value["subtype"] as? String == "null" { return nil }
                throw AgentTools.Failure(AgentTools.unsupportedResult)
            default:
                if let text = value["unserializableValue"] as? String { return text }
                return nil
            }
        }
        throw AgentTools.Failure("The page changed while the script was starting; try again.")
    }

    private static func isStaleContext(_ error: Error) -> Bool {
        let text = error.localizedDescription
        return text.contains("Cannot find context") || text.contains("No frame") || text.contains("Execution context")
            || text.contains("Cannot find default execution context")
    }

    /// The KiteAgent world's context in a frame (created on first use; the same one while the document lives).
    private static func isolatedContext(_ view: ChromiumWebView, sessionId: String, frameId: String?, refresh: Bool) async throws -> Int {
        let frame: String
        if let frameId { frame = frameId } else { frame = try await rootFrameId(view, sessionId: sessionId, refresh: refresh) }
        let created = try await send(view, "Page.createIsolatedWorld",
                                     ["frameId": frame, "worldName": "KiteAgent", "grantUniveralAccess": false], session: sessionId)
        guard let id = created["executionContextId"] as? Int else { throw PageScriptError.failed("No isolated world in the frame") }
        return id
    }

    /// The root frame of a session: the tab's main frame, or an out-of-process iframe (its target id).
    private static func rootFrameId(_ view: ChromiumWebView, sessionId: String, refresh: Bool) async throws -> String {
        guard let session = session(view) else { throw PageScriptError.failed("The tab is gone") }
        if !sessionId.isEmpty, let child = session.children[sessionId] { return child.targetId }
        if !refresh, let id = session.mainFrameId { return id }
        let tree = try await send(view, "Page.getFrameTree", [:], session: sessionId)
        guard let id = ((tree["frameTree"] as? [String: Any])?["frame"] as? [String: Any])?["id"] as? String else {
            throw PageScriptError.failed("No frame tree")
        }
        if sessionId.isEmpty { session.mainFrameId = id }
        return id
    }

    /// Main-frame documents since the session attached: changes with every real navigation.
    static func documentGeneration(_ view: ChromiumWebView) -> Int { session(view)?.generation ?? 0 }

    // MARK: Frames

    /// Every frame below the main frame (same-process frames from the tab's frame tree, then out-of-process
    /// iframes and theirs), at most `limit`.
    static func subframes(_ view: ChromiumWebView, limit: Int, ids: (String) -> String) async -> [AgentFrames.Frame] {
        guard await ensureAttached(view), let session = session(view) else { return [] }
        var out: [AgentFrames.Frame] = []
        func walk(_ node: [String: Any], sessionId: String, parentOrigin: String?, isRoot: Bool, rootSeparate: Bool) {
            guard out.count < limit, let frame = node["frame"] as? [String: Any], let id = frame["id"] as? String else { return }
            let origin = frame["securityOrigin"] as? String ?? ""
            if !isRoot || !sessionId.isEmpty {
                let separate = isRoot ? rootSeparate : parentOrigin.map { $0 != origin || origin.isEmpty || origin == "null" } ?? true
                let url = (frame["url"] as? String ?? "") + (frame["urlFragment"] as? String ?? "")
                out.append(AgentFrames.Frame(info: nil, chromium: FrameRef(session: sessionId, frameId: isRoot ? nil : id),
                                             id: ids(sessionId + "|" + id), url: url, separate: separate))
            }
            for child in node["childFrames"] as? [[String: Any]] ?? [] {
                walk(child, sessionId: sessionId, parentOrigin: origin, isRoot: false, rootSeparate: false)
            }
        }
        if let tree = try? await send(view, "Page.getFrameTree", [:], session: "")["frameTree"] as? [String: Any] {
            if let id = (tree["frame"] as? [String: Any])?["id"] as? String { session.mainFrameId = id }
            walk(tree, sessionId: "", parentOrigin: nil, isRoot: true, rootSeparate: false)
        }
        for child in session.childOrder where out.count < limit {
            guard session.children[child] != nil,
                  let tree = try? await send(view, "Page.getFrameTree", [:], session: child)["frameTree"] as? [String: Any] else { continue }
            walk(tree, sessionId: child, parentOrigin: nil, isRoot: true, rootSeparate: true)
        }
        return out
    }

    /// A point in `frame`'s viewport (CSS px) in the main frame's viewport: the frame's owner element's content
    /// box, in each enclosing session's root, added up.
    static func toMain(_ point: CGPoint, from frame: FrameRef, in view: ChromiumWebView) async -> CGPoint? {
        guard let offset = await offset(of: frame, in: view) else { return nil }
        return CGPoint(x: point.x + offset.x, y: point.y + offset.y)
    }

    private static func offset(of frame: FrameRef, in view: ChromiumWebView, depth: Int = 0) async -> CGPoint? {
        guard depth < 8, let session = session(view) else { return nil }
        if let frameId = frame.frameId {
            // A same-process frame of the session: its owner's box in the session root's viewport.
            guard let own = await ownerOrigin(view, frameId: frameId, sessionId: frame.session),
                  let root = await offset(of: FrameRef(session: frame.session, frameId: nil), in: view, depth: depth + 1) else { return nil }
            return CGPoint(x: own.x + root.x, y: own.y + root.y)
        }
        guard !frame.session.isEmpty else { return .zero }   // the main frame
        guard let child = session.children[frame.session],
              let own = await ownerOrigin(view, frameId: child.targetId, sessionId: child.parent),
              let parent = await offset(of: FrameRef(session: child.parent, frameId: nil), in: view, depth: depth + 1) else { return nil }
        return CGPoint(x: own.x + parent.x, y: own.y + parent.y)
    }

    /// The content-box origin of the element showing `frameId`, in its session root's viewport (CSS px).
    private static func ownerOrigin(_ view: ChromiumWebView, frameId: String, sessionId: String) async -> CGPoint? {
        guard let owner = try? await send(view, "DOM.getFrameOwner", ["frameId": frameId], session: sessionId),
              let node = owner["backendNodeId"] as? Int,
              let box = try? await send(view, "DOM.getBoxModel", ["backendNodeId": node], session: sessionId),
              let content = (box["model"] as? [String: Any])?["content"] as? [Double], content.count >= 2 else { return nil }
        return CGPoint(x: content[0], y: content[1])
    }

    // MARK: Input (DevTools: reaches the page in an off-screen window that isn't key)

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        (flags.contains(.option) ? 1 : 0) | (flags.contains(.control) ? 2 : 0) | (flags.contains(.command) ? 4 : 0) | (flags.contains(.shift) ? 8 : 0)
    }

    private static func moveEvent(_ point: CGPoint, _ flags: NSEvent.ModifierFlags) -> (String, [String: Any]) {
        ("Input.dispatchMouseEvent", ["type": "mouseMoved", "x": point.x, "y": point.y, "button": "none", "modifiers": modifiers(flags)])
    }

    static func move(_ view: ChromiumWebView, to point: CGPoint, flags: NSEvent.ModifierFlags = []) async {
        await sendInput(view, [moveEvent(point, flags)])
    }

    static func click(_ view: ChromiumWebView, at point: CGPoint, flags: NSEvent.ModifierFlags = [], count: Int = 1) async {
        var events = [moveEvent(point, flags)]
        for click in 1...max(1, min(count, 3)) {
            for type in ["mousePressed", "mouseReleased"] {
                events.append(("Input.dispatchMouseEvent", [
                    "type": type, "x": point.x, "y": point.y, "button": "left", "buttons": type == "mousePressed" ? 1 : 0,
                    "clickCount": click, "modifiers": modifiers(flags),
                ]))
            }
        }
        await sendInput(view, events)
    }

    private static let virtualKeys: [String: Int] = [
        "Enter": 13, "Tab": 9, " ": 32, "Backspace": 8, "Escape": 27, "Delete": 46, "ArrowLeft": 37, "ArrowUp": 38,
        "ArrowRight": 39, "ArrowDown": 40, "Home": 36, "End": 35, "PageUp": 33, "PageDown": 34,
    ]

    /// macOS editing shortcuts: on a Mac, Chromium runs them as editing commands, not as key events.
    private static func commands(_ key: AgentInput.Key) -> [String] {
        let f = key.flags
        if f.contains(.command), !f.contains(.control), !f.contains(.option) {
            switch key.unmodified {
            case "a": return ["selectAll"]
            case "c": return ["copy"]
            case "x": return ["cut"]
            case "v": return ["paste"]
            case "z": return [f.contains(.shift) ? "redo" : "undo"]
            default: break
            }
            switch key.name {
            case "ArrowLeft": return [f.contains(.shift) ? "moveToBeginningOfLineAndModifySelection" : "moveToBeginningOfLine"]
            case "ArrowRight": return [f.contains(.shift) ? "moveToEndOfLineAndModifySelection" : "moveToEndOfLine"]
            case "ArrowUp": return [f.contains(.shift) ? "moveToBeginningOfDocumentAndModifySelection" : "moveToBeginningOfDocument"]
            case "ArrowDown": return [f.contains(.shift) ? "moveToEndOfDocumentAndModifySelection" : "moveToEndOfDocument"]
            case "Backspace": return ["deleteToBeginningOfLine"]
            default: return []
            }
        }
        if f.contains(.option), !f.contains(.command), !f.contains(.control) {
            switch key.name {
            case "ArrowLeft": return [f.contains(.shift) ? "moveWordLeftAndModifySelection" : "moveWordLeft"]
            case "ArrowRight": return [f.contains(.shift) ? "moveWordRightAndModifySelection" : "moveWordRight"]
            case "Backspace": return ["deleteWordBackward"]
            default: return []
            }
        }
        return []
    }

    static func press(_ view: ChromiumWebView, _ key: AgentInput.Key) async {
        var code = virtualKeys[key.name] ?? 0
        if key.name.hasPrefix("F"), key.name.count > 1, let n = Int(key.name.dropFirst()) { code = 111 + n }
        if code == 0, let scalar = key.name.uppercased().unicodeScalars.first, key.name.count == 1, scalar.isASCII,
           CharacterSet.alphanumerics.contains(scalar) { code = Int(scalar.value) }
        let printable = key.name.count == 1 || key.name == "Enter"
        let text = key.flags.intersection([.command, .control]).isEmpty && printable ? (key.name == "Enter" ? "\r" : key.characters) : ""
        var down: [String: Any] = ["type": text.isEmpty ? "rawKeyDown" : "keyDown", "key": key.name, "code": key.domCode,
                                   "windowsVirtualKeyCode": code, "nativeVirtualKeyCode": Int(key.code),
                                   "modifiers": modifiers(key.flags)]
        if !text.isEmpty { down["text"] = text; down["unmodifiedText"] = key.name == "Enter" ? "\r" : key.unmodified }
        let commands = commands(key)
        if !commands.isEmpty { down["commands"] = commands }
        await sendInput(view, [("Input.dispatchKeyEvent", down),
                               ("Input.dispatchKeyEvent", ["type": "keyUp", "key": key.name, "code": key.domCode,
                                                           "windowsVirtualKeyCode": code, "nativeVirtualKeyCode": Int(key.code),
                                                           "modifiers": modifiers(key.flags)])])
    }

    /// Types text into the focused element: `Input.insertText` (trusted beforeinput/input, like an IME commit);
    /// newlines and tabs are key presses.
    static func type(_ view: ChromiumWebView, _ text: String) async {
        var run = ""
        func flush() async {
            guard !run.isEmpty else { return }
            let chunk = run
            run = ""
            await sendInput(view, [("Input.insertText", ["text": chunk])])
        }
        for char in text {
            if char == "\n" || char == "\r" { await flush(); if let enter = AgentInput.named["enter"] { await press(view, enter) } }
            else if char == "\t" { await flush(); if let tab = AgentInput.named["tab"] { await press(view, tab) } }
            else { run.append(char) }
        }
        await flush()
    }

    // MARK: Pictures

    /// A screenshot of the page: the viewport, `clip` (CSS px of the viewport), or the page from its top down to
    /// `fullPageHeight` (CSS px). DevTools draws it even when the tab's window is off-screen; an attempt that
    /// comes back empty is retried through the path that draws a fresh frame (`captureBeyondViewport`), and
    /// the compositor's last frame is the last resort for the viewport.
    static func screenshot(_ view: ChromiumWebView, clip: CGRect?, fullPageHeight: Double?) async throws -> CGImage {
        var lastError: Error = AgentTools.Failure("Kite couldn't take a screenshot of the page.")
        for attempt in 0..<3 {
            let metrics = await viewport(view)
            var params: [String: Any] = ["format": "png", "fromSurface": true]
            if fullPageHeight != nil || attempt > 0 { params["captureBeyondViewport"] = true }
            if let height = fullPageHeight {
                params["clip"] = ["x": 0, "y": 0, "width": metrics?.width ?? Double(view.bounds.width), "height": height, "scale": 1] as [String: Any]
            } else if let clip {
                // DevTools' clip is in page coordinates: the viewport's scroll position plus the rect.
                let scroll = metrics?.scroll ?? .zero
                params["clip"] = ["x": clip.minX + scroll.x, "y": clip.minY + scroll.y, "width": clip.width, "height": clip.height, "scale": 1]
            } else if attempt > 0, let metrics {
                params["clip"] = ["x": metrics.scroll.x, "y": metrics.scroll.y, "width": metrics.width, "height": metrics.height, "scale": 1]
            }
            do {
                let result = try await send(view, "Page.captureScreenshot", params)
                if let base64 = result["data"] as? String, let data = Data(base64Encoded: base64),
                   let source = CGImageSourceCreateWithData(data as CFData, nil),
                   let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 1, image.height > 1 {
                    return image
                }
                lastError = AgentTools.Failure("The screenshot came back empty.")
            } catch {
                lastError = error
            }
            if attempt == 1, clip == nil, fullPageHeight == nil, let picture = await compositorPicture(view) { return picture }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        throw lastError
    }

    /// The compositor's last frame, when the page has one.
    private static func compositorPicture(_ view: ChromiumWebView) async -> CGImage? {
        guard let copy = view.page.copyPicture else { return nil }
        return await withCheckedContinuation { continuation in
            copy(3) { image in continuation.resume(returning: image) }
        }
    }

    /// The visual viewport in CSS px and its scroll position in the page.
    private static func viewport(_ view: ChromiumWebView) async -> (width: Double, height: Double, scroll: CGPoint)? {
        guard let metrics = try? await send(view, "Page.getLayoutMetrics"),
              let visual = (metrics["cssVisualViewport"] ?? metrics["visualViewport"]) as? [String: Any],
              let width = Self.number(visual["clientWidth"]), let height = Self.number(visual["clientHeight"]) else { return nil }
        return (width, height, CGPoint(x: Self.number(visual["pageX"]) ?? 0, y: Self.number(visual["pageY"]) ?? 0))
    }

    static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

    // MARK: Cookies and site data (the Chromium profile's: the tab's, or the private profile's)

    /// A DevTools call for cookies and site data: on `view`, or on a blank hidden tab of the normal profile.
    static func profileCall(_ view: ChromiumWebView?, _ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        if let view { return try await view.devTools(method, params, timeout: 15) }
        guard let tab = ChromiumRuntime.shared.openHiddenTab("about:blank"), let call = tab.devToolsCall else {
            throw AgentTools.Failure("The Chromium engine isn't running.")
        }
        defer { tab.close?() }
        return try await withCheckedThrowingContinuation { continuation in
            call(method, params, 15) { result, error in
                if let error { continuation.resume(throwing: PageScriptError.failed(error)) }
                else { continuation.resume(returning: result ?? [:]) }
            }
        }
    }

    static func cookies(_ view: ChromiumWebView?) async throws -> [HTTPCookie] {
        let result: [String: Any]
        do { result = try await profileCall(view, "Network.getAllCookies") }
        catch { result = try await profileCall(view, "Storage.getCookies") }
        return (result["cookies"] as? [[String: Any]] ?? []).compactMap { c in
            guard let name = c["name"] as? String, let domain = c["domain"] as? String else { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: c["value"] as? String ?? "", .domain: domain,
                                                            .path: c["path"] as? String ?? "/"]
            if let expires = c["expires"] as? Double, expires > 0, c["session"] as? Bool != true {
                properties[.expires] = Date(timeIntervalSince1970: expires)
            }
            if c["secure"] as? Bool == true { properties[.secure] = "TRUE" }
            if c["httpOnly"] as? Bool == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            switch (c["sameSite"] as? String)?.lowercased() {
            case "strict"?: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict
            case "lax"?: properties[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax
            default: break
            }
            return HTTPCookie(properties: properties)
        }
    }

    static func setCookie(_ cookie: HTTPCookie, url: URL, view: ChromiumWebView?) async throws {
        var params: [String: Any] = ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path,
                                     "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly]
        if let expires = cookie.expiresDate { params["expires"] = expires.timeIntervalSince1970 }
        if let policy = cookie.sameSitePolicy { params["sameSite"] = policy == .sameSiteStrict ? "Strict" : "Lax" }
        let result = try await profileCall(view, "Network.setCookie", params)
        if result["success"] as? Bool == false { throw AgentTools.Failure("Chromium refused the cookie.") }
    }

    static func deleteCookie(_ cookie: HTTPCookie, view: ChromiumWebView?) async throws {
        _ = try await profileCall(view, "Network.deleteCookies", ["name": cookie.name, "domain": cookie.domain, "path": cookie.path])
    }

    /// Clears an origin's storage and/or cache (`Storage.clearDataForOrigin`).
    static func clearOrigin(_ origin: String, types: [String], view: ChromiumWebView?) async throws {
        _ = try await profileCall(view, "Storage.clearDataForOrigin", ["origin": origin, "storageTypes": types.joined(separator: ",")])
    }

    // MARK: Emulation (lasts while the session does: the tab is agents' own, or until the agents go)

    static func setUserAgent(_ view: ChromiumWebView, _ agent: String?) async throws {
        _ = try await send(view, "Emulation.setUserAgentOverride", ["userAgent": agent ?? ""])
    }

    static func setColorScheme(_ view: ChromiumWebView, _ scheme: String?) async throws {
        _ = try await send(view, "Emulation.setEmulatedMedia", ["features": [["name": "prefers-color-scheme", "value": scheme ?? ""]]])
    }

    /// Every request fails while offline (the Network domain is on only then: its events aren't forwarded, but
    /// Chromium still sends them to the bridge).
    static func setOffline(_ view: ChromiumWebView, _ offline: Bool) async throws {
        if offline { _ = try await send(view, "Network.enable", ["maxTotalBufferSize": 0, "maxResourceBufferSize": 0]) }
        _ = try await send(view, "Network.emulateNetworkConditions", ["offline": offline, "latency": 0,
                                                                     "downloadThroughput": -1, "uploadThroughput": -1])
        if !offline { _ = try? await send(view, "Network.disable") }
    }

    /// A page-world script at document start of every new document (and the current one), by name (replaced).
    static func setScript(_ view: ChromiumWebView, name: String, source: String?) async throws {
        guard let session = session(view) else { return }
        if let old = session.scripts.removeValue(forKey: name) {
            _ = try? await send(view, "Page.removeScriptToEvaluateOnNewDocument", ["identifier": old])
        }
        guard let source else { return }
        let added = try await send(view, "Page.addScriptToEvaluateOnNewDocument", ["source": source, "runImmediately": true])
        if let id = added["identifier"] as? String { session.scripts[name] = id }
    }

    // MARK: Find, picture in picture, file chooser

    /// Chromium's find (selects and scrolls to the match); the number of matches, nil when the engine didn't say.
    static func find(_ view: ChromiumWebView, _ text: String, forward: Bool) async -> Int? {
        let previous = view.onFindResult
        defer { view.onFindResult = previous }
        return await withCheckedContinuation { continuation in
            var done = false
            let finish = { (count: Int?) in
                guard !done else { return }
                done = true
                continuation.resume(returning: count)
            }
            view.onFindResult = { count, active, final in
                previous?(count, active, final)
                if final { finish(count) }
            }
            view.find(text, forward: forward)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { finish(nil) } }
        }
    }

    /// Picture in picture for the page's playing (else largest) video: the standard API, with a user gesture.
    static func togglePictureInPicture(_ view: ChromiumWebView) async throws -> String {
        let script = """
        (async () => {
          if (document.pictureInPictureElement) { await document.exitPictureInPicture(); return 'inline'; }
          const vids = [...document.querySelectorAll('video')];
          if (!vids.length) return 'none';
          const v = vids.find(x => !x.paused && x.readyState > 1) || vids.sort((a, b) => b.clientWidth * b.clientHeight - a.clientWidth * a.clientHeight)[0];
          if (!document.pictureInPictureEnabled || v.disablePictureInPicture) return 'unsupported';
          await v.requestPictureInPicture();
          return 'pip';
        })()
        """
        return try await evaluate(view, script, frame: nil, pageWorld: true, awaitPromise: true) as? String ?? ""
    }

    /// The engine asks for the files of a file chooser the page opened (`tab:answerFileChooser:`): an agent's
    /// queued upload_file files, or none (cancelled) in an off-screen agent window. nil: the usual chooser.
    static func answerFileChooser(_ view: ChromiumWebView, _ chooser: [String: Any]) -> [String]? {
        guard AgentHooks.isControlled(view), let tab = view.kiteTab else { return nil }
        if let urls = AgentHooks.takeUpload(for: tab) { return urls.map(\.path) }
        return AgentHooks.fileChooserOffscreen(tab, webView: view) ? [] : nil
    }

    // MARK: History and downloads

    /// The address `offset` entries back (negative) or forward in the tab's history.
    static func historyNeighbour(_ view: ChromiumWebView, offset: Int) -> URL? {
        let entries = view.navigationEntries
        guard let current = entries.firstIndex(where: { $0.current }), entries.indices.contains(current + offset) else { return nil }
        return entries[current + offset].url
    }

    /// Web views of downloads started for Chromium tabs, kept until their download ends.
    private static var downloadViews: [(view: WKWebView, started: Date)] = []

    /// A WebKit view to download `url` with (Kite's downloads list tracks WKDownloads): its own throwaway data
    /// store holding the Chromium profile's cookies for that address, so the download is signed in like the tab.
    static func downloadView(for url: URL, from view: ChromiumWebView) async throws -> WKWebView {
        downloadViews.removeAll { entry in
            Date().timeIntervalSince(entry.started) > 6 * 3600
                || (Date().timeIntervalSince(entry.started) > 60 && !DownloadManager.shared.agentItems.contains { $0.download?.webView === entry.view && !$0.finished && !$0.failed })
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let host = url.host?.lowercased() ?? ""
        for cookie in (try? await cookies(view)) ?? [] {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard host == domain || host.hasSuffix("." + domain) else { continue }
            await configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
        }
        let downloader = WKWebView(frame: .zero, configuration: configuration)
        if let agent = view.customUserAgent { downloader.customUserAgent = agent }
        downloadViews.append((downloader, Date()))
        return downloader
    }

    // MARK: A stuck page

    /// Restarts a page whose main thread a script keeps busy. `Runtime.terminateExecution` would stop the script,
    /// but only trusted clients may send it (not chrome.debugger) and the engine's own caller can't attach to a
    /// busy page; so the renderer is ended with `Page.crash` (handled off the main thread, through the session
    /// that is already attached), as WebKit's restart ends the web content process, and the page loads again.
    /// True when it answers again.
    static func restartStuckPage(_ view: ChromiumWebView) async -> Bool {
        let crashed = await withTimeout(3) { () -> String in
            do { _ = try await send(view, "Page.crash"); return "ok" } catch { return error.localizedDescription }
        }
        debugLog("stuck page: Page.crash \(crashed ?? "sent")")
        try? await Task.sleep(nanoseconds: 300_000_000)
        _ = view.reload()
        if await answers(view, within: 8) { return true }
        debugLog("stuck page: still stuck after the restart")
        return false
    }

    private static func answers(_ view: ChromiumWebView, within seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            let ok = await withTimeout(1.5) { (try? await evaluate(view, "1", frame: nil, pageWorld: true, awaitPromise: false)) != nil } ?? false
            if ok, !view.isLoading { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    static func debugLog(_ text: @autoclosure () -> String) {
        #if DEBUG
        NSLog("Kite: ChromiumAgent: \(text())")
        #endif
    }

    /// `body`'s result, or nil after `seconds` (the call itself goes on and its result is dropped).
    static func withTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @MainActor () async -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let done = Flag()
            Task { @MainActor in
                let value = await body()
                if !done.value { done.value = true; continuation.resume(returning: value) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated { if !done.value { done.value = true; continuation.resume(returning: nil) } }
            }
        }
    }
}

// MARK: - AgentTools on Chromium tabs

extension AgentTools {
    /// Trusted input reaches the page: WebKit needs the view in a window; Chromium tabs take DevTools input.
    func inputAvailable(_ webView: WKWebView) -> Bool { webView is ChromiumWebView || AgentInput.available(webView) }

    func pointerClick(_ webView: WKWebView, css: CGPoint, viewportWidth: Double, flags: NSEvent.ModifierFlags = [], count: Int = 1) async {
        if let chromium = webView as? ChromiumWebView { await ChromiumAgent.click(chromium, at: css, flags: flags, count: count); return }
        AgentInput.click(webView, at: AgentInput.windowPoint(webView, css: css, viewportWidth: viewportWidth), flags: flags, count: count)
    }

    func pointerMove(_ webView: WKWebView, css: CGPoint, viewportWidth: Double, flags: NSEvent.ModifierFlags = []) async {
        if let chromium = webView as? ChromiumWebView { await ChromiumAgent.move(chromium, to: css, flags: flags); return }
        AgentInput.move(webView, to: AgentInput.windowPoint(webView, css: css, viewportWidth: viewportWidth), flags: flags)
    }

    func keyPress(_ webView: WKWebView, _ key: AgentInput.Key) async {
        if let chromium = webView as? ChromiumWebView { await ChromiumAgent.press(chromium, key); return }
        AgentInput.press(webView, key)
    }

    func typeText(_ webView: WKWebView, _ text: String) async {
        if let chromium = webView as? ChromiumWebView { await ChromiumAgent.type(chromium, text); return }
        AgentInput.type(webView, text)
    }

    /// The screenshot tool's picture of a Chromium tab: `rect` in view points (an element), else the viewport,
    /// or the page from its top (at most 2.5 × its width tall, as in WebKit).
    func chromiumScreenshot(_ view: ChromiumWebView, viewport: [String: Any], rect: CGRect?, cssScale: CGFloat,
                            fullPage: Bool) async throws -> (image: CGImage, note: String) {
        if fullPage {
            let width = viewport["vw"] as? Double ?? Double(view.bounds.width)
            let height = Double(viewport["sh"] as? Int ?? 0)
            let limit = width * 2.5
            let note = height > limit ? " Captured the top \(Int(limit)) of \(Int(height)) CSS px (a longer page would be unreadable at this size); scroll and take more screenshots, or use get_text." : ""
            return (try await ChromiumAgent.screenshot(view, clip: nil, fullPageHeight: max(1, min(height, limit))), note)
        }
        let clip = rect.map { CGRect(x: $0.minX / cssScale, y: $0.minY / cssScale, width: $0.width / cssScale, height: $0.height / cssScale) }
        return (try await ChromiumAgent.screenshot(view, clip: clip, fullPageHeight: nil), "")
    }

    /// The Chromium profile that holds a tab's (or, without a tab, an address's) cookies and site data: the
    /// tab's own when it is a Chromium tab, nil when they live in WebKit. `view` nil: the normal profile.
    func chromiumProfile(for tab: Tab?, url: URL?) -> (view: ChromiumWebView?, isPrivate: Bool)? {
        if let tab {
            if let view = tab.webView as? ChromiumWebView { return (view, tab.isPrivate) }
            if tab.webView != nil || tab.isPrivate { return nil }
        }
        guard ChromiumRuntime.shared.isStarted, EngineMode.engine(for: url ?? tab?.url) == .chromium else { return nil }
        return (nil, false)
    }
}
