import AppKit
import Security

/// The Chrome that runs passkey requests for Kite's pages (docs/passkey-relay.md). Chrome holds Apple's browser
/// passkey entitlement, Kite does not yet. It is a separate instance with its own profile in the Kite profile's
/// Application Support folder (0700), driven over the DevTools protocol on a pair of pipes
/// (--remote-debugging-pipe), so no port is open and no other process can reach it.
///
/// It starts at the first sign that a page may use passkeys, without a window of its own and without taking the
/// front: hidden, with one window parked behind Kite's, and every process of it stopped (SIGSTOP) between uses,
/// so it costs no CPU. Its tabs hold the documents of the sites the user is on, loaded ahead, so a request only
/// brings Chrome forward and runs the call.
///
/// It is the same Google Chrome app as the user's own, and macOS cannot tell the two apart by name:
/// LaunchServices sends a Dock click, `open`, Spotlight and every link for Chrome to the instance that started
/// first. Measured on a test Mac: with the helper running alone, opening Chrome brought the stopped helper forward
/// (Chrome's menu bar, no window, "not responding" in Force Quit) and a link opened in the helper's profile and
/// showed its window. Chrome refuses to run under another app identity (its GPU and network processes quit), and
/// LaunchServices ignores a change to a running app's identity from outside. So with `yieldsToUsersChrome` (the
/// relay sets it) the helper keeps to the user's Chrome: it stays between requests only while a Chrome of the
/// user's that started before it runs, or while Google Chrome is not the default browser (no link can land in it
/// then); it quits when the user's Chrome starts after it, when that Chrome quits while Chrome is the default
/// browser, after five idle minutes, and at logout or shutdown; and when anything outside Kite brings it forward between requests (the
/// Dock, the app switcher, `open`, a link) it quits at once and Google Chrome is opened the way the user asked.
@MainActor final class PasskeyHelper {
    struct Failure: Error { let message: String }
    /// A tab of the helper's window with the document of one origin (https://host[:port]), ready for a call.
    struct Tab { let target: String; let session: String; let origin: String }

    private(set) var pid: pid_t = 0
    private var input: Int32 = -1, output: Int32 = -1
    private var reader: DispatchSourceRead?
    private var exitWatch: DispatchSourceProcess?
    private var nextID = 0
    private var calls: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var loaded: Set<String> = []
    private var loadWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    /// Per attached session, the one origin whose documents it may load (https://host[:port]).
    private var documents: [String: String] = [:]
    /// Sessions whose document is loaded and checked: no other document may replace it (a site's
    /// `<meta http-equiv="refresh">` still navigates with scripts off).
    private var settled: Set<String> = []
    /// When the running Chrome was spawned (system uptime), until its window is ready; for the log.
    private var launchedAt: TimeInterval?
    private var quitObserver: NSObjectProtocol?
    /// The helper's one window (Chrome's window id) and where it is (screen points, top left origin).
    private var windowID: Int?
    private var windowFrame = CGRect.zero
    /// Tabs with a document, most recently used last, and attached tabs without one.
    private var tabs: [Tab] = []
    private var spare: [(target: String, session: String)] = []
    /// The session of the tab a request runs in, which no preparation may take.
    var inUse: String?
    /// How many sites keep a document ready at once.
    static let tabLimit = 3
    private var starting: Task<Void, Error>?
    private var loading: [String: Task<Tab, Error>] = [:]
    /// Requests and preparations under way; Chrome is stopped only while there are none.
    private var holds = 0
    private(set) var frozen = false
    private var freezeWork: DispatchWorkItem?

    /// The helper keeps to the user's own Chrome (see the type's comment). Off in the standalone check.
    var yieldsToUsersChrome = false { didSet { if yieldsToUsersChrome { watchWorkspace() } } }
    static let chromeID = "com.google.Chrome"
    /// How long a speculatively prepared helper stays without a request before quitting.
    static let idleLimit: TimeInterval = 30
    private var workspaceObservers: [NSObjectProtocol] = []
    private var idleWork: DispatchWorkItem?
    /// Until when (system uptime) an activation of Chrome may still be Kite's own.
    private var quietUntil: TimeInterval = 0
    /// The Chrome app the helper runs from.
    private var appURL: URL?
    /// The helper that was brought forward from outside and is being ended, and the app to open once macOS has let
    /// it go.
    private var handingOff: (pid: pid_t, app: URL)?
    /// A helper told to quit and not gone yet; a start waits for it.
    private var ending = false
    private var endWaiters: [CheckedContinuation<Void, Never>] = []

    /// For the log: the started Chrome's version, and whether its profile was made for this start.
    private(set) var version: String?
    private(set) var profileWasNew = false

    var running: Bool { pid > 0 }
    /// Running and not told to quit.
    var available: Bool { running && !ending }
    var application: NSRunningApplication? { running ? NSRunningApplication(processIdentifier: pid) : nil }

    /// Debug builds only, as a launch argument (`-KitePasskeyTest mock,nofreeze,nospace,virtual`): any value gives
    /// Chrome a mock keychain (without it Chrome adds a "Chrome Safe Storage" item to the login keychain), "virtual"
    /// a virtual authenticator, "nofreeze" no SIGSTOP, "nospace" the full screen cover's fallback.
    #if DEBUG
    static let test = LaunchArguments.string("KitePasskeyTest") ?? ""
    #else
    static let test = ""
    #endif

    /// A step in passkey.log (PasskeyLog).
    static func trace(_ line: @autoclosure () -> String) { PasskeyLog.add(line()) }

    /// Google's Chrome, signed by Google, or nil. Debug test runs may name another Chrome build
    /// (`-KitePasskeyChrome <path>`, Chrome for Testing), which skips the signature check.
    static let executable: String? = {
        #if DEBUG
        if !test.isEmpty, let path = LaunchArguments.string("KitePasskeyChrome") {
            return FileManager.default.isExecutableFile(atPath: path) ? path : nil
        }
        #endif
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeID),
              let path = Bundle(url: app)?.executablePath, isSignedByGoogle(path) else { return nil }
        return path
    }()

    /// Whether the program at `path` carries a valid signature by Google's developer team (EQHXZ8M8AV), so the
    /// relay never drives a Chrome someone replaced.
    static func isSignedByGoogle(_ path: String) -> Bool {
        var code: SecStaticCode?, requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\"" as CFString,
                                             [], &requirement) == errSecSuccess,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), requirement) == errSecSuccess
        else { return false }
        return true
    }

    /// The helper's own profile in the Kite profile's support folder (`<KiteDataDir>/Support` in test runs), created
    /// 0700 and owned by this user, or nil. One per Kite profile: every Kite profile is a process of its own.
    static var profileFolder: URL { AppPaths.support.appendingPathComponent("PasskeyHelper", isDirectory: true) }

    private static func profile() -> String? {
        let dir = profileFolder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(dir.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else { return nil }
        if info.st_mode & 0o077 != 0 { chmod(dir.path, 0o700) }
        return dir.path
    }

    // MARK: Process

    /// Starts Chrome if it is not running, with its one window at `frame` (screen points, top left origin), hidden.
    /// Concurrent callers share one start.
    func ensureRunning(_ executable: String, frame: CGRect) async throws {
        if ending { await withCheckedContinuation { endWaiters.append($0) } }
        // A start under way first: its window exists before its tabs are attached.
        if let starting { return try await starting.value }
        if running, windowID != nil { return }
        let task = Task { @MainActor in
            defer { self.starting = nil }
            if !self.running { try self.start(executable) }
            try await self.makeWindow(frame: frame)
        }
        starting = task
        try await task.value
    }

    private func start(_ executable: String) throws {
        guard !running else { return }
        guard let profile = Self.profile() else { throw Failure(message: "No profile") }
        Self.endStale(profile: profile, executable: executable)
        profileWasNew = !FileManager.default.fileExists(atPath: profile + "/Local State")
        let app = URL(fileURLWithPath: executable).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        appURL = app
        version = Bundle(url: app)?.infoDictionary?["CFBundleShortVersionString"] as? String
        var toChrome: [Int32] = [-1, -1], fromChrome: [Int32] = [-1, -1]
        guard pipe(&toChrome) == 0 else { throw Failure(message: "pipe") }
        guard pipe(&fromChrome) == 0 else { close(toChrome[0]); close(toChrome[1]); throw Failure(message: "pipe") }
        // Above 4, so moving them to 3 and 4 in the child is a real dup2 that clears close-on-exec. A pipe end that
        // already sat at 3 or 4 would keep the flag and Chrome would start without its pipe and quit at once.
        for i in 0..<2 {
            let moved = (fcntl(toChrome[i], F_DUPFD_CLOEXEC, 5), fcntl(fromChrome[i], F_DUPFD_CLOEXEC, 5))
            close(toChrome[i]); close(fromChrome[i])
            toChrome[i] = moved.0; fromChrome[i] = moved.1
        }
        guard (toChrome + fromChrome).allSatisfy({ $0 > 4 }) else {
            (toChrome + fromChrome).filter { $0 >= 0 }.forEach { close($0) }
            throw Failure(message: "pipe")
        }
        // No window at launch: Chrome then neither takes the front nor shows anything; makeWindow opens one behind.
        // Background networking (component and variations updates, safe browsing lists) has nothing to do for a
        // profile that only ever holds one plain document.
        var arguments = [executable, "--remote-debugging-pipe", "--user-data-dir=\(profile)", "--no-first-run",
                         "--no-default-browser-check", "--disable-default-apps", "--hide-crash-restore-bubble",
                         "--no-startup-window", "--disable-background-networking", "--disable-component-update"]
        if !Self.test.isEmpty { arguments.append("--use-mock-keychain") }
        // Only the two pipe ends reach Chrome (fd 3 it reads, fd 4 it writes); every other descriptor of Kite's
        // closes at exec. Kite's own variables (KITE_*) stay behind.
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, toChrome[0], 3)
        posix_spawn_file_actions_adddup2(&actions, fromChrome[1], 4)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own process group, which holds all its helper processes too: one signal stops or resumes them all.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)
        // Chrome answers for its own privacy prompts, as when the user opens it, instead of Kite.
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") {
            typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
            _ = unsafeBitCast(symbol, to: Disclaim.self)(&attributes, 1)
        }
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("KITE_") && !$0.key.hasPrefix("DYLD_") }
            .map { "\($0.key)=\($0.value)" }
        var child: pid_t = 0
        let argv = arguments.map { strdup($0) } + [nil], envp = environment.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        let status = posix_spawn(&child, executable, &actions, &attributes, argv, envp)
        close(toChrome[0]); close(fromChrome[1])
        guard status == 0 else { close(toChrome[1]); close(fromChrome[0]); throw Failure(message: "spawn \(status)") }
        pid = child
        launchedAt = ProcessInfo.processInfo.systemUptime
        input = toChrome[1]
        output = fromChrome[0]
        frozen = false
        listen(on: output)
        let watch = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: .main)
        watch.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.exited(child) } }
        watch.resume()
        exitWatch = watch
        quitObserver = quitObserver ?? NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // A stopped Chrome would only see the signal once resumed.
                if let pid = self?.pid, pid > 0 { killpg(pid, SIGTERM); killpg(pid, SIGCONT) }
            }
        }
    }

    /// A helper Chrome left by a Kite that crashed (perhaps stopped, so it never noticed its pipe close) holds
    /// the profile: it is ended. Chrome names its process in the profile's SingletonLock ("host-pid").
    private static func endStale(profile: String, executable: String) {
        guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: profile + "/SingletonLock"),
              let last = link.split(separator: "-").last, let stale = pid_t(last), stale > 1 else { return }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(stale, &path, UInt32(path.count)) > 0,
              String(cString: path) == URL(fileURLWithPath: executable).resolvingSymlinksInPath().path else { return }
        trace("ended a helper Chrome left from before")
        killpg(stale, SIGKILL)
        Darwin.kill(stale, SIGKILL)
        // Chrome takes a stale lock over once its owner is gone; give the kill a moment.
        usleep(100_000)
    }

    private func listen(on fd: Int32) {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        source.setEventHandler { [weak self] in
            let n = read(fd, &chunk, chunk.count)
            guard n > 0 else { source.cancel(); return }
            buffer.append(contentsOf: chunk[0..<n])
            while let end = buffer.firstIndex(of: 0) {
                let message = buffer[buffer.startIndex..<end]
                buffer.removeSubrange(buffer.startIndex...end)
                guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any] else { continue }
                nonisolated(unsafe) let item = object
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(item) } }
            }
            // A protocol message is never this large; a runaway stream ends the helper.
            if buffer.count > 32 << 20 {
                source.cancel()
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.stop("Chrome sent too much: the helper quits") } }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        reader = source
    }

    private func exited(_ child: pid_t) {
        var status: Int32 = 0
        waitpid(child, &status, WNOHANG)
        guard child == pid else { return }
        Self.trace("Chrome exited")
        pid = 0
        frozen = false
        freezeWork?.cancel(); freezeWork = nil
        idleWork?.cancel(); idleWork = nil
        ending = false
        let waiters = endWaiters
        endWaiters = []
        waiters.forEach { $0.resume() }
        exitWatch?.cancel(); exitWatch = nil
        reader?.cancel(); reader = nil
        if input >= 0 { close(input); input = -1 }
        output = -1
        let failed = calls
        calls = [:]
        failed.values.forEach { $0.resume(throwing: Failure(message: "Chrome quit")) }
        loadWaiters.values.forEach { $0.resume() }
        loadWaiters = [:]
        loaded = []
        documents = [:]
        settled = []
        launchedAt = nil
        windowID = nil
        tabs = []
        spare = []
    }

    /// Quits Chrome (SIGTERM: it closes its profile itself); one that is still there after three seconds is killed.
    /// Its tabs are dropped at once, and the next start waits until it is gone.
    func stop(_ why: String) {
        guard running, !ending else { return }
        Self.trace(why)
        let child = pid
        ending = true
        tabs = []; spare = []; windowID = nil; documents = [:]; settled = []
        freezeWork?.cancel(); freezeWork = nil
        idleWork?.cancel(); idleWork = nil
        killpg(child, SIGTERM)
        killpg(child, SIGCONT)
        frozen = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if self?.pid == child { killpg(child, SIGKILL) }
        }
    }

    /// Ends Chrome now, for a request that went wrong or ran out of time. The next request starts it again.
    func kill() { if running { killpg(pid, SIGKILL); killpg(pid, SIGCONT) } }

    // MARK: Stopping between uses

    /// Marks the start of something that needs Chrome running (a request, a preparation); Chrome runs on until
    /// the matching `release()`.
    func hold() {
        holds += 1
        quietUntil = ProcessInfo.processInfo.systemUptime + 2
        idleWork?.cancel(); idleWork = nil
        thaw()
    }

    func release() {
        holds = max(0, holds - 1)
        quietUntil = ProcessInfo.processInfo.systemUptime + 2
        if yieldsToUsersChrome, holds == 0, running {
            guard usersChromeOpen() || Self.mayRunAlone else {
                return stop("no Google Chrome of the user's open and Chrome is the default browser: the helper quits")
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.holds == 0 else { return }
                self.stop("unused for \(Int(Self.idleLimit)) seconds: the helper quits")
            }
            idleWork?.cancel()
            idleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleLimit, execute: work)
        }
        freezeSoon()
    }

    /// Quits the helper immediately when no passkey request or preparation is active,
    /// so the Chrome instance Kite opened does not linger in the Dock after sign-in.
    func stopIfIdle(_ why: String) {
        guard yieldsToUsersChrome, holds == 0, running, !ending else { return }
        stop(why)
    }

    // MARK: Beside the user's Chrome

    /// Whether the helper may stay between requests with no Chrome of the user's open. LaunchServices sends Chrome's
    /// Dock tile, Spotlight and `open -a` to it then, which `handOff` answers (it quits and opens Google Chrome),
    /// but a link from another app would be lost in it, so only while Google Chrome is not the default browser.
    static var mayRunAlone: Bool {
        guard let probe = URL(string: "https://example.com"),
              let app = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return true }
        return Bundle(url: app)?.bundleIdentifier != chromeID
    }

    /// Whether a Google Chrome other than the helper runs: the user's own.
    func usersChromeOpen() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == Self.chromeID && $0.processIdentifier != pid && !$0.isTerminated
        }
    }

    private func watchWorkspace() {
        guard workspaceObservers.isEmpty else { return }
        func observe(_ name: Notification.Name, _ handle: @escaping @MainActor (NSRunningApplication?) -> Void) {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated { handle(app) }
            })
        }
        observe(NSWorkspace.didActivateApplicationNotification) { [weak self] app in
            // Kite brings Chrome forward only while it holds it, and Chrome may still take the front for a
            // moment after a request; anything else is the user reaching for Chrome.
            guard let self, let app, self.running, !self.ending, app.processIdentifier == self.pid, self.holds == 0,
                  ProcessInfo.processInfo.systemUptime > self.quietUntil else { return }
            self.handOff()
        }
        observe(NSWorkspace.didLaunchApplicationNotification) { [weak self] app in
            // A Chrome of the user's that starts after the helper comes second for LaunchServices.
            guard let self, let app, self.running, app.bundleIdentifier == Self.chromeID, app.processIdentifier != self.pid,
                  self.holds == 0 else { return }
            self.stop("Google Chrome opened after the helper: the helper quits")
        }
        observe(NSWorkspace.didTerminateApplicationNotification) { [weak self] app in
            guard let self, let app else { return }
            if let handingOff = self.handingOff, app.processIdentifier == handingOff.pid { return self.openUsersChrome() }
            guard self.running, app.bundleIdentifier == Self.chromeID, app.processIdentifier != self.pid, self.holds == 0,
                  !self.usersChromeOpen(), !Self.mayRunAlone else { return }
            self.stop("Google Chrome quit: the helper quits too")
        }
        // A stopped helper would not answer the logout's quit request.
        observe(NSWorkspace.willPowerOffNotification) { [weak self] _ in self?.kill() }
    }

    /// The helper was brought forward from outside Kite: it is ended at once (stopped, it has done nothing with
    /// what it was sent), and once macOS no longer lists it, Google Chrome is opened, which brings the user's
    /// forward or starts it.
    private func handOff() {
        guard let app = appURL else { return kill() }
        Self.trace("Chrome brought forward from outside Kite: the helper quits, Google Chrome opens")
        let child = pid
        handingOff = (child, app)
        kill()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if self?.handingOff?.pid == child { self?.openUsersChrome() }
        }
    }

    private func openUsersChrome() {
        guard let app = handingOff?.app else { return }
        handingOff = nil
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        #if DEBUG
        // Test runs only (`-KitePasskeyUserProfile <dir>`): a Chrome that has to start then gets a scratch profile,
        // not the user's.
        if !Self.test.isEmpty, let profile = LaunchArguments.string("KitePasskeyUserProfile") {
            configuration.arguments = ["--user-data-dir=\(profile)", "--use-mock-keychain", "--no-first-run", "--no-default-browser-check"]
        }
        #endif
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            if let error { Task { @MainActor in Self.trace("opening Google Chrome failed: \(error.localizedDescription)") } }
        }
    }

    /// Stops every Chrome process a few seconds after the last use. Hidden and parked it still wakes often enough
    /// to use about 0.2 % of a core; stopped it uses none, and resumes within milliseconds.
    private func freezeSoon() {
        freezeWork?.cancel()
        guard running, holds == 0, !frozen, !Self.test.contains("nofreeze") else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.holds == 0, !self.frozen, self.calls.isEmpty, self.starting == nil, self.loading.isEmpty
            else { return }
            killpg(self.pid, SIGSTOP)
            self.frozen = true
        }
        freezeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func thaw() {
        freezeWork?.cancel()
        freezeWork = nil
        guard frozen, running else { return }
        killpg(pid, SIGCONT)
        frozen = false
    }

    // MARK: Protocol

    @discardableResult
    func call(_ method: String, _ params: [String: Any] = [:], session: String? = nil) async throws -> [String: Any] {
        guard running, input >= 0 else { throw Failure(message: "Chrome is not running") }
        if frozen { thaw(); if holds == 0 { freezeSoon() } }
        nextID += 1
        let id = nextID
        var message: [String: Any] = ["id": id, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0)
        return try await withCheckedThrowingContinuation { continuation in
            calls[id] = continuation
            let fd = input
            let written = data.withUnsafeBytes { raw -> Bool in
                var sent = 0
                while sent < raw.count {
                    let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
                    if n <= 0 { return false }
                    sent += n
                }
                return true
            }
            if !written { calls.removeValue(forKey: id)?.resume(throwing: Failure(message: "write")) }
        }
    }

    private func receive(_ message: [String: Any]) {
        if let id = message["id"] as? Int {
            guard let continuation = calls.removeValue(forKey: id) else { return }
            if let error = message["error"] as? [String: Any] {
                continuation.resume(throwing: Failure(message: error["message"] as? String ?? "error"))
            } else {
                continuation.resume(returning: message["result"] as? [String: Any] ?? [:])
            }
            if calls.isEmpty, holds == 0 { freezeSoon() }
            return
        }
        let session = message["sessionId"] as? String ?? ""
        let params = message["params"] as? [String: Any] ?? [:]
        switch message["method"] as? String {
        case "Fetch.requestPaused":
            guard let request = params["requestId"] as? String else { return }
            let url = (params["request"] as? [String: Any])?["url"] as? String
            let decision = Self.decide(url: url, isDocument: params["resourceType"] as? String == "Document",
                                       origin: documents[session], settled: settled.contains(session))
            if let reason = decision {
                Task { try? await call("Fetch.failRequest", ["requestId": request, "errorReason": reason], session: session) }
            } else {
                Task { try? await call("Fetch.continueRequest", ["requestId": request], session: session) }
            }
        case "Page.loadEventFired":
            loaded.insert(session)
            loadWaiters.removeValue(forKey: session)?.resume()
        case "Target.detachedFromTarget":
            // A tab Chrome closed by itself (it never should) is forgotten.
            guard let gone = params["sessionId"] as? String else { return }
            tabs.removeAll { $0.session == gone }
            spare.removeAll { $0.session == gone }
            documents[gone] = nil
            settled.remove(gone)
        default: break
        }
    }

    /// What happens to a request of a helper tab: nil lets it through, otherwise the reason it fails with. Only the
    /// tab's document loads from the site (and a redirect of it within the same origin), until it is loaded and
    /// checked. Another document (a redirect elsewhere, a `<meta http-equiv="refresh">`, which runs with scripts
    /// off: idmsa.apple.com's /robots.txt and home page both have one) is aborted, so the loaded document stays:
    /// Chrome commits no error page for an aborted navigation, but does for a blocked one, and the tab would lose
    /// its origin just before the call. Everything else is blocked.
    nonisolated static func decide(url: String?, isDocument: Bool, origin: String?, settled: Bool) -> String? {
        guard isDocument else { return "BlockedByClient" }
        if !settled, let url, let origin, Self.origin(of: url) == origin { return nil }
        return "Aborted"
    }

    /// "https://host[:port]" of an https address, or nil.
    nonisolated static func origin(of address: String) -> String? {
        guard let url = URL(string: address), url.scheme == "https", let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "https://\(host)" + (url.port.map { $0 == 443 ? "" : ":\($0)" } ?? "")
    }

    // MARK: Window and tabs

    /// Chrome's one window, opened behind the active app at `frame` (screen points, top left origin) with its
    /// tabs, and then hidden with the rest of Chrome. Every tab exists from here on: opening a tab later would
    /// show Chrome again.
    private func makeWindow(frame: CGRect) async throws {
        guard windowID == nil else { return }
        let created = try await call("Target.createTarget", ["url": "about:blank", "newWindow": true, "background": true,
                                                            "left": Int(frame.minX), "top": Int(frame.minY),
                                                            "width": Int(frame.width), "height": Int(frame.height)])
        guard let first = created["targetId"] as? String else { throw Failure(message: "No window") }
        if let launchedAt { Self.trace("Chrome answered after \(Self.since(launchedAt))") }
        var targets = [first]
        for _ in 1..<Self.tabLimit {
            if let more = try? await call("Target.createTarget", ["url": "about:blank", "background": true])["targetId"] as? String {
                targets.append(more)
            }
        }
        application?.hide()
        let window = try await call("Browser.getWindowForTarget", ["targetId": first])
        guard let id = window["windowId"] as? Int else { throw Failure(message: "No window") }
        windowID = id
        windowFrame = frame
        for target in targets { spare.append((target, try await attach(target))) }
        if let launchedAt { Self.trace("Chrome's window and tabs ready after \(Self.since(launchedAt))") }
        launchedAt = nil
    }

    /// Seconds since `start` (system uptime), for the log.
    static func since(_ start: TimeInterval) -> String { String(format: "%.2fs", ProcessInfo.processInfo.systemUptime - start) }

    /// Attaches to a tab with the site's scripts off and every request but the document blocked.
    private func attach(_ target: String) async throws -> String {
        let attached = try await call("Target.attachToTarget", ["targetId": target, "flatten": true])
        guard let session = attached["sessionId"] as? String else { throw Failure(message: "No session") }
        try await call("Emulation.setScriptExecutionDisabled", ["value": true], session: session)
        try await call("Fetch.enable", ["patterns": [["urlPattern": "*", "requestStage": "Request"]]], session: session)
        try await call("Page.enable", [:], session: session)
        return session
    }

    /// A tab with `origin`'s document, loaded now if no tab has it (into a spare tab, or the one used longest
    /// ago). `pagePath` is the path of the user's page there, the last document to try. Concurrent callers for
    /// one origin share one load.
    func tab(for origin: String, pagePath: String? = nil) async throws -> Tab {
        if let index = tabs.firstIndex(where: { $0.origin == origin }) {
            let tab = tabs.remove(at: index)
            tabs.append(tab)
            return tab
        }
        if let loading = loading[origin] { return try await loading.value }
        let task = Task { @MainActor () throws -> Tab in
            defer { self.loading[origin] = nil }
            let slot: (target: String, session: String)
            if !self.spare.isEmpty {
                slot = self.spare.removeFirst()
            } else if let index = self.tabs.firstIndex(where: { $0.session != self.inUse }) {
                let old = self.tabs.remove(at: index)
                slot = (old.target, old.session)
            } else {
                throw Failure(message: "No tab")
            }
            do {
                try await self.load(origin, session: slot.session, pagePath: pagePath)
            } catch {
                if self.running { self.spare.append(slot) }
                throw error
            }
            let tab = Tab(target: slot.target, session: slot.session, origin: origin)
            self.tabs.append(tab)
            return tab
        }
        loading[origin] = task
        return try await task.value
    }

    /// Whether a tab holds `origin`'s document now.
    func hasTab(for origin: String) -> Bool { tabs.contains { $0.origin == origin } }

    /// Opens a document of `origin` in the tab, emptied.
    ///
    /// The document comes from the site itself over the network: Chrome refuses WebAuthn on a page without a valid
    /// certificate ("WebAuthn is not supported on sites with TLS certificate errors"), and a document that Kite
    /// supplied through the protocol has none. It is the site's /robots.txt (or the page the site answers with
    /// there): small, usually plain text, and with the site's scripts switched off and every other request
    /// blocked, none of the site's code runs and nothing else is fetched. The site sees one request for it, and
    /// the cookies or storage it may set are cleared at once.
    private func load(_ origin: String, session: String, pagePath: String?) async throws {
        documents[session] = origin
        settled.remove(session)
        var failure = "unreachable"
        // A robots.txt that redirects to another origin is blocked, and one the site answers with an empty error
        // leaves no document; the site's home page is the second choice and the user's page there (its path, no
        // query) the last: login.microsoftonline.com answers both of the others with an empty 404 or a redirect to
        // office.com, its sign-in page with a page.
        var paths = ["/robots.txt", "/"]
        if let pagePath, pagePath.hasPrefix("/"), !paths.contains(pagePath) { paths.append(pagePath) }
        for path in paths {
            loaded.remove(session)
            // The log names the two fixed paths only, never the user's.
            let label = path == "/robots.txt" || path == "/" ? path : "the page's path"
            let began = ProcessInfo.processInfo.systemUptime
            let navigated = try await call("Page.navigate", ["url": origin + path], session: session)
            if let error = navigated["errorText"] as? String, !error.isEmpty {
                failure = "unreachable \(error)"
                Self.trace("document \(label): \(error) after \(Self.since(began))")
                // A redirect to another origin is aborted (decide); an empty error page leaves no document.
                if error.contains("ABORTED") || error.contains("BLOCKED") || error.contains("HTTP_RESPONSE_CODE_FAILURE") { continue } else { break }
            }
            if !loaded.contains(session) {
                // A site that never finishes the document ends the wait after 15 seconds.
                let stall = DispatchWorkItem { [weak self] in self?.loadWaiters.removeValue(forKey: session)?.resume() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: stall)
                await withCheckedContinuation { continuation in
                    if loaded.contains(session) || !running { continuation.resume() } else { loadWaiters[session] = continuation }
                }
                stall.cancel()
            }
            guard running else { throw Failure(message: "Chrome quit") }
            // Same origin as asked (anything else is Chrome's error page), and nothing of the site's left on screen.
            let check = "(() => { const o = location.origin; document.documentElement.replaceChildren(); document.title = ''; return o; })()"
            let result = try await call("Runtime.evaluate", ["expression": check, "returnByValue": true], session: session)
            let shown = (result["result"] as? [String: Any])?["value"] as? String
            if shown.flatMap({ Self.origin(of: $0 + "/") }) == origin {
                settled.insert(session)
                Self.trace("document \(label): loaded after \(Self.since(began))")
                await clearSiteData(origin)
                return
            }
            failure = "unreachable \(shown ?? "no page")"
            Self.trace("document \(label): \(failure) after \(Self.since(began))")
        }
        documents[session] = nil
        throw Failure(message: failure)
    }

    /// Brings the tab forward for a request: Chrome's window to `frame` (screen points, top left origin), Chrome
    /// shown and made the active app, the tab selected. Chrome runs WebAuthn only for a page with focus, which a
    /// page of a Chrome that is not active may have lost, so this waits until the page has it (Chrome gives it a
    /// few milliseconds after activation). Returns whether it does.
    func present(_ tab: Tab, frame: CGRect, fullScreen: Bool = false) async throws -> Bool {
        if let windowID, frame != windowFrame {
            try await call("Browser.setWindowBounds", ["windowId": windowID, "bounds": [
                "left": Int(frame.minX), "top": Int(frame.minY), "width": Int(frame.width), "height": Int(frame.height),
                "windowState": "normal"]])
            windowFrame = frame
        }
        func activateChrome() {
            guard let app = application else { return }
            app.unhide()
            if #available(macOS 14, *) {
                NSApp.yieldActivation(to: app)
                app.activate()
            } else {
                // Ventura has no cooperative activation (App/Ventura.swift).
                app.activate(options: [.activateIgnoringOtherApps])
            }
        }
        activateChrome()
        try await call("Target.activateTarget", ["targetId": tab.target])
        let started = ProcessInfo.processInfo.systemUptime
        let budget: TimeInterval = fullScreen ? 2.5 : 1.2
        var retried = false
        while ProcessInfo.processInfo.systemUptime - started < budget {
            let result = try await call("Runtime.evaluate", ["expression": "[document.hasFocus(), location.origin]", "returnByValue": true],
                                        session: tab.session)
            let value = (result["result"] as? [String: Any])?["value"] as? [Any] ?? []
            guard (value.last as? String).flatMap({ Self.origin(of: $0 + "/") }) == tab.origin else {
                throw Failure(message: "unreachable the document changed")
            }
            if value.first as? Bool == true { return true }
            if !retried, ProcessInfo.processInfo.systemUptime - started >= 0.55 {
                retried = true
                activateChrome()
                _ = try? await call("Target.activateTarget", ["targetId": tab.target])
            }
            try await Task.sleep(nanoseconds: 8_000_000)
        }
        return false
    }

    /// Hides Chrome again. macOS refuses to hide the active app, so the caller makes itself active first and this
    /// asks again every 20 ms for up to a second, until Chrome is no longer in front.
    func park() {
        guard let app = application, !app.isHidden else { return }
        if app.hide() { return }
        let child = pid
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                tries += 1
                guard let self, self.pid == child, let app = self.application, !app.isHidden, tries <= 50 else { return timer.invalidate() }
                if app.hide() { timer.invalidate() }
            }
        }
    }

    /// Ends a call still running in the tab (Kite's request ended first), which closes what Chrome shows for it.
    func abort(_ tab: Tab) async {
        _ = try? await call("Runtime.evaluate", ["expression": "globalThis.__kiteAbort && globalThis.__kiteAbort.abort()"],
                            session: tab.session)
    }

    /// Forgets the tab's document (after a failure, or a request from a private tab, whose site is not kept ready):
    /// the tab goes blank and is loaded again next time.
    func forget(_ tab: Tab) {
        guard let index = tabs.firstIndex(where: { $0.session == tab.session }) else { return }
        tabs.remove(at: index)
        documents[tab.session] = nil
        settled.remove(tab.session)
        spare.append((tab.target, tab.session))
        Task { _ = try? await call("Page.navigate", ["url": "about:blank"], session: tab.session) }
    }

    /// Forgets the site's cookies and storage the document may have left in the helper's profile.
    func clearSiteData(_ origin: String) async {
        _ = try? await call("Storage.clearDataForOrigin", ["origin": origin, "storageTypes": "all"])
    }
}
