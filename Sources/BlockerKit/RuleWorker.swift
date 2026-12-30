import Foundation
import PublicSuffixList
import WebKit

/// BlockerKit's once-per-rule-set work in a short-lived child process: compiling the
/// WebKit lists (first launch, new rule sets), the hourly filter-list update (download,
/// conversion, compile) and building the engine caches and mapped tables.
///
/// Why: WebKit's compiler and the conversion free hundreds of MB of temporaries, and on
/// this macOS malloc keeps freed blocks over 64 KB in the process (~107 MB after a
/// first-launch compile, ~11 MB after an engine build, ~120 MB after an update), so the
/// app's own process carried them for the rest of the session. A worker returns all of it
/// to the system when it exits; the app then only looks up and maps what it wrote, the
/// same work as a warm launch. Everything the worker writes is what the in-process code
/// writes (same functions, same files). If a first-launch worker cannot start or fails,
/// the app compiles the missing lists and builds the missing indexes itself; a failed
/// update is not redone (the rules in use stay until the next check).
///
/// The filter-list conversion itself is never done in this binary, worker or not: it runs
/// in `kite-filter-tool` (`FilterTool`), a separate GPL program; if that fails, the
/// conversion fails and the previously built rules stay in use.
///
/// The app opts in with `ContentBlocker.Options.workerExecutable` (its own executable)
/// and calls `BlockerWorker.runIfRequested()` first thing in `main`.
public enum BlockerWorker {
    public static let argument = "--blockerkit-worker"

    /// If this process was started as BlockerKit's worker, does the job and exits (never
    /// returns). Otherwise returns at once. Call it first thing in `main`.
    public static func runIfRequested() {
        let arguments = CommandLine.arguments
        guard arguments.count >= 3, arguments[1] == argument else { return }
        guard let data = Data(base64Encoded: arguments[2]),
              let request = try? JSONDecoder.blocker.decode(WorkerRequest.self, from: data) else { exit(64) }
        // A worker whose app quit stops too (whatever it wrote so far is complete or unused).
        let parent = getppid()
        let watch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        watch.setEventHandler { exit(0) }
        watch.resume()
        // 1 is launchd: the app was gone before this process got here (it quit during a busy launch).
        if parent == 1 || getppid() != parent { exit(0) }
        setvbuf(stdout, nil, _IOLBF, 0)
        Task { @MainActor in
            let status = await WorkerJobs.run(request)
            withExtendedLifetime(watch) {}
            exit(status)
        }
        // A CFRunLoop, not dispatchMain(): WebKit delivers its callbacks through the main run loop.
        while true { RunLoop.main.run() }
    }
}

struct WorkerRequest: Codable, Sendable {
    enum Job: String, Codable, Sendable {
        /// Engine caches, generic hiding indexes and popup tables of `rules`.
        case advanced
        /// Compiles the native lists of `rules` named in `identifiers` into the store.
        case lists
        /// The filter-list update; for a changed rule set also `lists` + `advanced`.
        case update
    }
    var job: Job
    var resources: String
    var root: String
    var rules: ActiveRules?
    var identifiers: [String]?
    var extraRules: String?
    var force: Bool?
    /// Components whose lists an update leaves uncompiled (switched off: `FilterCatalog.cname`).
    var skipComponents: [String]?

    var paths: BlockerPaths {
        BlockerPaths(resources: URL(fileURLWithPath: resources, isDirectory: true),
                     root: URL(fileURLWithPath: root, isDirectory: true))
    }
}

/// The worker's side. Its stdout is a line protocol read by `WorkerClient`:
/// `list <identifier> <dropped>` (a list is in the store), `advanced` (caches written),
/// `outcome <notDue|busy|unchanged|changed|failed> [message]`, `rules <base64 JSON>`.
@MainActor
enum WorkerJobs {
    static func run(_ request: WorkerRequest) async -> Int32 {
        let paths = request.paths
        NativeRuleLists.compilesOnMainThread = true
        PublicSuffixList.resourceDirectory = paths.resources.appendingPathComponent("psl", isDirectory: true)
        switch request.job {
        case .advanced:
            guard let rules = request.rules else { return 64 }
            return advanced(rules, extraRules: request.extraRules, paths: paths) ? 0 : 1
        case .lists:
            guard let rules = request.rules else { return 64 }
            return await lists(rules, identifiers: Set(request.identifiers ?? []), paths: paths) ? 0 : 1
        case .update:
            let outcome = await Task.detached(priority: .background) {
                await FilterUpdater(paths: paths, localRules: paths.resources.appendingPathComponent("local-rules.txt"),
                                    cloakedTrackers: !(request.skipComponents ?? []).contains(FilterCatalog.cname))
                    .update(force: request.force ?? false)
            }.value
            switch outcome {
            case .notDue: emit("outcome notDue")
            case .busy: emit("outcome busy")
            case .unchanged: emit("outcome unchanged")
            case .failed(let message): emit("outcome failed \(message.replacingOccurrences(of: "\n", with: " "))")
            case .changed(let rules):
                // Prepare everything the app will open, so applying the update there is a lookup.
                let skip = Set(request.skipComponents ?? [])
                _ = await lists(rules, identifiers: Set(rules.native.filter { !skip.contains($0.componentName) }.map(rules.nativeIdentifier)),
                                paths: paths)
                _ = advanced(rules, extraRules: request.extraRules, paths: paths)
                guard let data = try? JSONEncoder.blocker.encode(rules) else { emit("outcome failed encoding"); return 1 }
                emit("outcome changed")
                emit("rules \(data.base64EncodedString())")
            }
            return 0
        }
    }

    static func emit(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func advanced(_ rules: ActiveRules, extraRules: String?, paths: BlockerPaths) -> Bool {
        _ = ContentBlocker.loadGeneric(rules, paths: paths)
        for source in rules.native.filter({ $0.componentName == FilterCatalog.ads }).compactMap(\.popup) {
            _ = try? PopupRuleTable.open(source, paths: paths)
        }
        guard ContentBlocker.openEngines(rules, extraRules: extraRules, paths: paths) != nil else { return false }
        emit("advanced")
        return true
    }

    static func lists(_ rules: ActiveRules, identifiers: Set<String>, paths: BlockerPaths) async -> Bool {
        let store = NativeRuleLists(storeURL: paths.ruleListStore)
        for group in rules.native where identifiers.contains(rules.nativeIdentifier(group)) {
            let identifier = rules.nativeIdentifier(group)
            if await store.lookUp(identifier) != nil {
                emit("list \(identifier) 0")
                continue
            }
            do {
                let (_, dropped, _) = try await store.compile(group, identifier: identifier, paths: paths)
                emit("list \(identifier) \(dropped)")
            } catch {
                blockerLog.error("Worker could not compile \(identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return false
            }
        }
        return true
    }
}

/// The app's side: starts a worker and streams its lines.
struct WorkerClient: Sendable {
    let executable: URL

    /// Runs the worker for `request`; `line` gets each line of its output (on the main actor,
    /// in order). Returns whether it exited normally with status 0.
    @MainActor
    func run(_ request: WorkerRequest, qos: QualityOfService, line: (String) async -> Void) async -> Bool {
        #if os(macOS)
        guard let payload = try? JSONEncoder.blocker.encode(request) else { return false }
        let process = Process()
        process.executableURL = executable
        process.arguments = [BlockerWorker.argument, payload.base64EncodedString()]
        process.qualityOfService = qos
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let exited = AsyncStream<Int32> { continuation in
            process.terminationHandler = { process in
                continuation.yield(process.terminationReason == .exit ? process.terminationStatus : -1)
                continuation.finish()
            }
        }
        do { try process.run() } catch {
            blockerLog.error("BlockerKit worker did not start: \(error.localizedDescription, privacy: .public)")
            return false
        }
        let reader = output.fileHandleForReading
        let lines = AsyncStream<String> { continuation in
            Thread.detachNewThread {
                var buffer = Data()
                while true {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        continuation.yield(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
                        buffer.removeSubrange(buffer.startIndex...newline)
                    }
                }
                continuation.finish()
            }
        }
        for await text in lines { await line(text) }
        var status: Int32 = -1
        for await code in exited { status = code }
        if status != 0 { blockerLog.error("BlockerKit worker (\(request.job.rawValue, privacy: .public)) ended with \(status)") }
        return status == 0
        #else
        // iOS apps cannot start processes: the caller does the same work in this process.
        return false
        #endif
    }
}
