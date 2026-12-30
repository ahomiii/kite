import Foundation
import JavaScriptCore

/// `run_script`: one call that does many steps in many tabs. The agent sends JavaScript, Kite runs it in a
/// JavaScriptCore context of its own (no page, no files, no network) and hands it every other tool as a function.
///
/// - Each step goes through `AgentTools.call` with the caller's session and name: the same access rules, the same
///   entries in the activity list, and nothing more once the user stops the session.
/// - The context runs on its own queue, so a script never holds up the browser. The engine asks `Run.shouldStop`
///   every quarter of a second: an endless loop, or one that fills the memory, ends there.
/// - A context lives for one call. `store` (plain data) is what one call leaves for the session's next.
@MainActor
enum AgentScript {
    static let defaultTimeout: TimeInterval = 60, maxTimeout: TimeInterval = 600
    static let maxCalls = 2_000, maxOutput = 40_000, maxImages = 8, maxStore = 1_000_000

    static func run(_ code: String, timeout: TimeInterval, client: String, tools: AgentTools) async -> AgentTools.Output {
        let run = Run(code: code, deadline: Date().addingTimeInterval(timeout), timeout: timeout, client: client,
                      session: AgentHub.current, tools: tools)
        return await run.start()
    }

    /// What a script's context and the main actor share. The context is only touched on `queue`.
    @MainActor
    private final class Run {
        private let code: String, client: String, timeout: TimeInterval
        private let session: AgentHub.Session?
        private unowned let tools: AgentTools
        private let engine: Engine
        private var calls = 0
        private var finished = false
        private var continuation: CheckedContinuation<AgentTools.Output, Never>?
        private var watch: Timer?
        /// Tabs `withTab` opened: closed however the script ends.
        private var temporary: Set<Int> = []
        private var opened: Set<Int> = []
        private var images: [Int: [String: Any]] = [:]
        private var shown: [Int] = []
        private let deadline: Date

        init(code: String, deadline: Date, timeout: TimeInterval, client: String, session: AgentHub.Session?, tools: AgentTools) {
            self.code = code
            self.client = client
            self.timeout = timeout
            self.deadline = deadline
            self.session = session
            self.tools = tools
            engine = Engine(deadline: deadline)
        }

        func start() async -> AgentTools.Output {
            engine.onCall = { [weak self] id, name, arguments, temporary in
                Task { @MainActor in await self?.call(id, name, arguments, temporary: temporary) }
            }
            engine.onShow = { [weak self] image in Task { @MainActor in self?.shown.append(image) } }
            engine.onEnd = { [weak self] end in Task { @MainActor in self?.finish(end) } }
            let watch = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
            RunLoop.main.add(watch, forMode: .common)
            self.watch = watch
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                engine.start(code, tools: AgentTools.names.sorted(), store: session?.scriptStore ?? "{}")
            }
        }

        private func check() {
            if session?.revoked == true { return finish(Engine.End(error: AgentHub.stoppedMessage)) }
            guard Date() >= deadline else { return }
            finish(Engine.End(error: "The script ran out of time (\(Int(timeout)) s). Pass a longer `timeout` (up to \(Int(AgentScript.maxTimeout))), or do less per call and keep the results in `store`."))
        }

        private func call(_ id: Int, _ name: String, _ arguments: [String: Any], temporary isTemporary: Bool) async {
            guard !finished else { return }
            calls += 1
            guard calls <= AgentScript.maxCalls else {
                return engine.settle(id, error: "A script can make \(AgentScript.maxCalls) calls; this was one more.")
            }
            guard name != "run_script", AgentTools.names.contains(name) else {
                return engine.settle(id, error: name == "run_script" ? "run_script can't run inside a script." : "Unknown tool \(name).")
            }
            session?.lastSeen = Date()
            let output = await AgentHub.$current.withValue(session) { await tools.call(name, arguments, client: client) }
            AgentActivity.record(client: client, tool: name, arguments: arguments, failed: output.isError)
            let text = output.content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !output.isError, name == "new_tab" || name == "duplicate_tab", let tab = (output.value as? [String: Any])?["id"] as? Int {
                // It came after the script's end (out of time): nobody would close it.
                if finished, isTemporary { close(tab); return }
                if isTemporary { temporary.insert(tab) } else { opened.insert(tab) }
            }
            if name == "close_tab", let tab = Args(arguments).int("tab") { temporary.remove(tab); opened.remove(tab) }
            guard !finished else { return }
            if output.isError { return engine.settle(id, error: text) }
            if let image = output.content.first(where: { $0["type"] as? String == "image" }) {
                images[id] = image
                return engine.settle(id, value: ["image": id, "text": text])
            }
            engine.settle(id, value: output.value ?? text)
        }

        private func close(_ tab: Int) {
            Task { @MainActor [session, tools, client] in
                _ = await AgentHub.$current.withValue(session) { await tools.call("close_tab", ["tab": tab], client: client) }
            }
        }

        private func finish(_ end: Engine.End) {
            guard !finished else { return }
            finished = true
            watch?.invalidate()
            engine.stop()
            temporary.forEach(close)
            if let store = end.store {
                if store.utf8.count <= AgentScript.maxStore { session?.scriptStore = store }
            }
            var parts = engine.takeLog()
            if let error = end.error { parts.append("Error: " + error) }
            if let result = end.result { parts.append(result) }
            if end.error == nil, parts.isEmpty { parts.append("The script finished and returned nothing (use `return` or log()).") }
            if let store = end.store, store.utf8.count > AgentScript.maxStore {
                parts.append("[Kite: `store` was not saved: it is larger than \(AgentScript.maxStore / 1_000_000) MB.]")
            }
            var text = parts.joined(separator: "\n")
            if text.count > AgentScript.maxOutput {
                text = String(text.prefix(AgentScript.maxOutput)) + "\n… (cut at \(AgentScript.maxOutput) characters: keep the rest in `store` and return it in parts)"
            }
            // An error mid-way: what is still open, so the next call can go on or tidy up.
            let left = opened.sorted()
            if end.error != nil, !left.isEmpty { text += "\n[Kite: \(calls) calls were made. Tabs it left open: \(left.map(String.init).joined(separator: ", ")).]" }
            var content = shown.prefix(AgentScript.maxImages).compactMap { images[$0] }
            if shown.count > content.count { text += "\n[Kite: showing \(content.count) of \(shown.count) images.]" }
            content.append(["type": "text", "text": text])
            continuation?.resume(returning: AgentTools.Output(content: content, isError: end.error != nil))
            continuation = nil
        }
    }

    /// The JavaScript side, on its own queue.
    private final class Engine: @unchecked Sendable {
        struct End: Sendable {
            var error: String?
            var result: String?
            var store: String?
        }

        var onCall: (@Sendable (Int, String, [String: Any], Bool) -> Void)?
        var onShow: (@Sendable (Int) -> Void)?
        var onEnd: (@Sendable (End) -> Void)?

        private let queue = DispatchQueue(label: "com.arturberkovics.kite.agentscript", qos: .userInitiated)
        private var context: JSContext?
        /// Calls and timers the script waits for.
        private var pending = 0
        private var ended = false

        // Read by the engine's watchdog while a script runs, written from the main actor.
        private let lock = NSLock()
        private var stopped = false
        private var log: [String] = []
        private var logged = 0
        private let deadline: Date
        private let memoryAtStart = TaskManager.usage(of: getpid())?.footprint ?? 0
        private static let memoryLimit: UInt64 = 1_000_000_000

        init(deadline: Date) { self.deadline = deadline }

        func start(_ code: String, tools: [String], store: String) {
            queue.async { self.begin(code, tools: tools, store: store) }
        }

        func stop() {
            lock.withLock { stopped = true }
            queue.async {
                self.ended = true
                self.context = nil
            }
        }

        func takeLog() -> [String] { lock.withLock { log } }

        func settle(_ id: Int, value: Any) {
            let json = Self.json(value)
            queue.async { self.settle(id, ok: true, json) }
        }

        func settle(_ id: Int, error: String) { queue.async { self.settle(id, ok: false, error) } }

        private func settle(_ id: Int, ok: Bool, _ payload: String) {
            guard !ended, let context else { return }
            pending -= 1
            context.objectForKeyedSubscript("__settle")?.call(withArguments: [id, ok, payload])
            afterTurn()
        }

        private static func json(_ value: Any) -> String {
            let list = [value]
            guard JSONSerialization.isValidJSONObject(list),
                  let data = try? JSONSerialization.data(withJSONObject: list, options: [.withoutEscapingSlashes]),
                  let text = String(data: data, encoding: .utf8) else {
                // Dates, NaN…: as the tools write them.
                return json(AgentTools.jsonText(value))
            }
            return text
        }

        private func begin(_ code: String, tools: [String], store: String) {
            guard let context = JSContext() else { return end(End(error: "Couldn't start JavaScript.")) }
            self.context = context
            context.name = "Kite agent script"
            watch(context)
            var thrown: String?
            context.exceptionHandler = { _, error in thrown = error.map(Self.describe) }

            let call: @convention(block) (Int, String, String, Bool) -> Void = { [weak self] id, name, arguments, temporary in
                guard let self else { return }
                self.pending += 1
                let object = arguments.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                self.onCall?(id, name, object ?? [:], temporary)
            }
            let timer: @convention(block) (Int, Double) -> Void = { [weak self] id, ms in
                guard let self else { return }
                self.pending += 1
                self.queue.asyncAfter(deadline: .now() + min(max(ms.isFinite ? ms : 0, 0), 600_000) / 1000) { [weak self] in
                    self?.settle(id, ok: true, "[null]")
                }
            }
            let log: @convention(block) (String) -> Void = { [weak self] text in self?.add(text) }
            let show: @convention(block) (Int) -> Void = { [weak self] image in self?.onShow?(image) }
            let done: @convention(block) (Bool, String, String) -> Void = { [weak self] ok, text, store in
                self?.end(ok ? End(result: text.isEmpty ? nil : text, store: store) : End(error: text, store: store))
            }
            for (name, block) in [("__call", call as Any), ("__timer", timer), ("__log", log), ("__show", show), ("__done", done)] {
                context.setObject(block, forKeyedSubscript: name as NSString)
            }
            context.evaluateScript(Self.prelude)
            context.objectForKeyedSubscript("__setup")?.call(withArguments: [tools, store])
            if let thrown { return end(End(error: thrown)) }

            // One expression, or statements with `return`. The code starts on line 1 either way.
            var main = context.evaluateScript("(async () => (\(code)\n))", withSourceURL: URL(string: "script"))
            if thrown != nil {
                thrown = nil
                main = context.evaluateScript("(async () => {\(code)\n})", withSourceURL: URL(string: "script"))
            }
            if let thrown { return end(End(error: thrown)) }
            guard let main else { return end(End(error: "Couldn't read the script.")) }
            context.objectForKeyedSubscript("__run")?.call(withArguments: [main])
            afterTurn()
        }

        /// The script's turn is over: is anything left that could wake it again?
        private func afterTurn() {
            guard !ended else { return }
            if let reason = stopReason { return end(End(error: reason)) }
            if lock.withLock({ stopped }) || Date() >= deadline { return }   // out of time: `Run` says so
            guard pending <= 0 else { return }
            end(End(error: "The script waits for something that can never happen (a promise nothing resolves)."))
        }

        private func end(_ result: End) {
            guard !ended else { return }
            ended = true
            onEnd?(result)
        }

        private func add(_ text: String) {
            lock.withLock {
                guard logged <= AgentScript.logLimit else { return }
                logged += text.count + 1
                log.append(text)
            }
        }

        private static func describe(_ error: JSValue) -> String {
            let text = error.toString() ?? "error"
            guard let line = error.objectForKeyedSubscript("line"), line.isNumber,
                  error.objectForKeyedSubscript("sourceURL")?.toString() == "script" else { return text }
            return "\(text) (line \(line.toInt32()))"
        }

        // MARK: Stopping

        private var tooBig = false
        private var stopReason: String? {
            lock.withLock { tooBig ? "The script used too much memory (over \(Self.memoryLimit / 1_000_000_000) GB) and was stopped." : nil }
        }

        /// JavaScriptCore calls this while a script keeps running (every quarter of a second). True ends the script.
        private var shouldStop: Bool {
            let used = TaskManager.usage(of: getpid())?.footprint ?? 0
            return lock.withLock {
                if used > memoryAtStart + Self.memoryLimit { tooBig = true }
                return stopped || tooBig || Date() >= deadline
            }
        }

        private typealias StopCallback = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Bool
        private typealias SetTimeLimit = @convention(c) (OpaquePointer?, Double, StopCallback?, UnsafeMutableRawPointer?) -> Void
        private static let setTimeLimit: SetTimeLimit? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit")
            .map { unsafeBitCast($0, to: SetTimeLimit.self) }

        /// `self` outlives the context: both go only on `queue`, the context first (`stop`).
        private func watch(_ context: JSContext) {
            guard let global = context.jsGlobalContextRef else { return }
            arm(JSContextGetGroup(global))
        }

        /// One limit is good for one call of the callback: a script that may go on gets the next.
        private func arm(_ group: OpaquePointer?) {
            self.group = group
            Self.setTimeLimit?(group, 0.25, { _, info in
                guard let info else { return true }
                let engine = Unmanaged<Engine>.fromOpaque(info).takeUnretainedValue()
                if engine.shouldStop { return true }
                engine.arm(engine.group)
                return false
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        private var group: OpaquePointer?

        // MARK: The script's world

        private static let prelude = #"""
        (() => {
          const waiting = new Map();
          let next = 1;
          const call = __call, timer = __timer, write = __log, image = __show, done = __done;
          for (const name of ['__call', '__timer', '__log', '__show', '__done']) delete globalThis[name];

          const tool = (name, args, temporary) => new Promise((resolve, reject) => {
            const id = next++;
            waiting.set(id, [resolve, reject]);
            call(id, name, JSON.stringify(args || {}), !!temporary);
          });
          const sleep = (ms) => new Promise((resolve, reject) => {
            const id = next++;
            waiting.set(id, [resolve, reject]);
            timer(id, Number(ms) || 0);
          });
          globalThis.__settle = (id, ok, payload) => {
            const entry = waiting.get(id);
            if (!entry) return;
            waiting.delete(id);
            if (ok) entry[0](JSON.parse(payload)[0]); else entry[1](new Error(payload));
          };

          const show = (value) => {
            if (typeof value === 'string') return value;
            if (value instanceof Error) return String(value);
            try { const text = JSON.stringify(value, null, 1); return text === undefined ? String(value) : text; } catch (e) { return String(value); }
          };
          const log = (...values) => write(values.map(show).join(' '));

          // 'e12' or 'f2e5': a snapshot's ref. 'text=Sign in': visible text. Anything else: a CSS selector.
          const at = (target) => {
            if (target === undefined || target === null) return {};
            if (typeof target === 'object') return target;
            const text = String(target);
            if (/^(f\d+)?e\d+$/.test(text)) return { ref: text };
            if (text.startsWith('text=')) return { text: text.slice(5) };
            return { selector: text };
          };

          class Tab {
            constructor(info) { this.id = typeof info === 'object' ? info.id : Number(info); this.url = info.url; this.title = info.title; }
            call(name, args) { return tool(name, { ...args, tab: this.id }); }
            goto(url, options) { return this.call('navigate', { ...options, url }); }
            back(options) { return this.call('back', options); }
            forward(options) { return this.call('forward', options); }
            reload(options) { return this.call('reload', options); }
            waitFor(target, options) { return this.call('wait_for', { ...at(target), ...options }); }
            waitForLoad(options) { return this.call('wait_for_load', options); }
            snapshot(options) { return this.call('snapshot', options); }
            text(options) { return this.call('get_text', typeof options === 'string' ? { selector: options } : options); }
            html(options) { return this.call('get_html', typeof options === 'string' ? { selector: options } : options); }
            links(options) { return this.call('get_links', options); }
            find(text, options) { return this.call('find', { ...options, text }); }
            click(target, options) { return this.call('click', { ...at(target), ...options }); }
            hover(target, options) { return this.call('hover', { ...at(target), ...options }); }
            type(target, text, options) { return this.call('type', { ...at(target), ...options, text: String(text) }); }
            press(key, options) { return this.call('press_key', { ...options, key }); }
            select(target, values, options) { return this.call('select_option', { ...at(target), ...options, values: [].concat(values) }); }
            scroll(options) { return this.call('scroll', typeof options === 'string' ? at(options) : options); }
            // { '#name': 'Ada', e14: true }, or a list of {ref | selector, value}.
            fill(fields, options) {
              const list = Array.isArray(fields) ? fields : Object.entries(fields).map(([target, value]) => ({ ...at(target), value }));
              return this.call('fill_form', { ...options, fields: list });
            }
            evaluate(code, ...args) {
              if (typeof code !== 'function') return this.call('evaluate_js', { ...args[0], script: String(code) });
              return this.call('evaluate_js', { script: 'return await (' + code + ')(...' + JSON.stringify(args) + ')' });
            }
            screenshot(options) { return this.call('screenshot', options); }
            network(options) { return this.call('network_log', options); }
            console(options) { return this.call('console_log', options); }
            close() { return tool('close_tab', { tab: this.id }); }
          }

          const open = async (url, options) => new Tab(await tool('new_tab', { ...options, url }));
          const withTab = async (url, work, options) => {
            const tab = new Tab(await tool('new_tab', { ...options, url }, true));
            try { return await work(tab); } finally { await tab.close().catch(() => {}); }
          };
          // `work` over a list, a few at a time. An item that fails gives { error } and the rest go on.
          const each = async (list, work, limit = 5) => {
            const items = [...list], results = new Array(items.length);
            let index = 0;
            const worker = async () => {
              while (index < items.length) {
                const i = index++;
                try { results[i] = await work(items[i], i); } catch (e) { results[i] = { error: String((e && e.message) || e) }; }
              }
            };
            await Promise.all(Array.from({ length: Math.min(items.length, Math.max(1, Math.min(limit, 12))) }, worker));
            return results;
          };

          globalThis.__setup = (names, stored) => {
            delete globalThis.__setup;
            const kite = {};
            for (const name of names) kite[name] = (args) => tool(name, args);
            let store = {};
            try { store = JSON.parse(stored) || {}; } catch (e) {}
            Object.assign(globalThis, {
              kite: Object.freeze(kite), open, withTab, each, sleep, log, store,
              tab: (id) => new Tab(id),
              tabs: async () => (await tool('list_tabs')).map((info) => Object.assign(new Tab(info), info)),
              show: (shot) => { if (shot && shot.image) image(shot.image); else log(shot); },
              setTimeout: (f, ms, ...args) => { sleep(ms).then(() => f(...args)); },
            });
            globalThis.console = { log, info: log, warn: log, error: log, debug: log };
          };
          globalThis.__run = (main) => {
            const kept = () => { try { return JSON.stringify(globalThis.store) || '{}'; } catch (e) { return '{}'; } };
            main().then(
              (value) => {
                if (value && value.image && Object.keys(value).length === 2) { image(value.image); value = value.text; }
                done(true, value === undefined ? '' : value === '' ? '""' : show(value), kept());
              },
              (error) => {
                const line = error && error.sourceURL === 'script' && error.line ? ' (line ' + error.line + ')' : '';
                done(false, String((error && error.message) || error) + line, kept());
              });
          };
        })();
        """#
    }

    fileprivate nonisolated static let logLimit = 200_000
}
