import Foundation

/// Downloads, checks and installs the Chromium engine (docs/chromium-engine.md, "Install and updates").
///
///  1. finds the newest stable Ardia release with a zip for this Mac (EngineRelease),
///  2. downloads it into `Engine/staging/<version>/` (resumable: a cancelled or failed download continues
///     where it stopped), checks its SHA-256 against GitHub's,
///  3. unpacks only the framework and uBlock Origin, verifies the framework's signature (EngineVerifier:
///     Ardia's Developer ID, every nested helper),
///  4. probes it in a child process (EngineProbe), writes `engine.json`, moves it to `versions/<version>/`
///     and makes it active. Nothing is ever activated that failed a step; a failed install leaves the
///     previous engine as it was.
///
/// One install at a time, shared by Settings ▸ Browser engine and the background updater. `state` is what
/// the settings page shows, with real progress for every step that has one (the download's bytes from
/// URLSession, the bytes hashed for the checksum, the files unzip wrote); every change posts `didChange`.
@MainActor
final class EngineInstaller {
    static let shared = EngineInstaller()
    static let didChange = Notification.Name("KiteEngineInstallerDidChange")

    enum Phase: String, Sendable {
        /// `verifying`: the download's checksum; `signature`: Ardia's signature on the unpacked framework.
        case idle, checking, downloading, verifying, extracting, signature, probing, installing, installed, failed, cancelled
        var isBusy: Bool { ![.idle, .installed, .failed, .cancelled].contains(self) }
    }

    struct State: Sendable {
        var phase: Phase = .idle
        /// The version being (or last) installed.
        var version: String?
        var bytesReceived: Int64 = 0
        var bytesExpected: Int64 = 0
        /// The running step's own progress after the download: bytes hashed (`verifying`) or files
        /// unpacked (`extracting`) of `stepTotal`. 0 of 0: a step without a measure (signature, probe…).
        var stepDone: Int64 = 0
        var stepTotal: Int64 = 0
        /// What went wrong (phase `failed`), in words for the settings page.
        var error: String?
        /// Started by the updater, not the user.
        var background = false
    }

    private(set) var state = State() {
        didSet { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }

    var isBusy: Bool { state.phase.isBusy }

    private var task: Task<Bool, Never>?
    private var download: EngineDownload?
    private var runningProcess: Process?

    /// Mode to switch to once the running install succeeds (the user picked Automatic or Chromium
    /// before the engine was there).
    var modeAfterInstall: EngineMode?

    enum InstallError: LocalizedError {
        case busy, diskFull(Int64), checksum, unzip(String), probe(String), store(String), cancelled
        var errorDescription: String? {
            switch self {
            case .busy: return "The engine is already being installed."
            case .diskFull(let need):
                return "There isn’t enough free disk space. The engine needs about \(ByteCountFormatter.string(fromByteCount: need, countStyle: .file)). Free up some space and try again."
            case .checksum: return "The download was damaged (its checksum doesn’t match Ardia’s). Try again."
            case .unzip(let detail): return "Kite couldn’t unpack the download (\(detail)). Try again."
            case .probe(let detail): return "This engine doesn’t work with this version of Kite (\(detail)). Kite keeps using what it has."
            case .store(let detail): return "Kite couldn’t save the engine (\(detail))."
            case .cancelled: return "Cancelled."
            }
        }
    }

    // MARK: Install

    /// Installs the newest stable release (user: Settings; `background`: the updater). Returns true
    /// when an engine was installed and made active.
    @discardableResult
    func installLatest(background: Bool = false, allowExpensiveNetwork: Bool = true) async -> Bool {
        guard !isBusy else { return false }
        state = State(phase: .checking, background: background)
        let work = Task { @MainActor () -> Bool in
            let release: EngineRelease
            do { release = try await EngineRelease.latest() } catch {
                self.fail(error)
                return false
            }
            if Task.isCancelled { self.state.phase = .cancelled; return false }
            return await self.run(release, background: background, allowExpensiveNetwork: allowExpensiveNetwork)
        }
        task = work
        return await work.value
    }

    /// Installs `release`. `allowExpensiveNetwork` false (the updater): the download stops on a hotspot or
    /// in Low Data Mode instead of spending the user's data.
    @discardableResult
    func install(_ release: EngineRelease, background: Bool = false, allowExpensiveNetwork: Bool = true) async -> Bool {
        guard !isBusy else { return false }
        let work = Task { @MainActor in await self.run(release, background: background, allowExpensiveNetwork: allowExpensiveNetwork) }
        task = work
        return await work.value
    }

    /// Installs from a zip already on disk (self-tests, and a user who downloaded Ardia's zip themselves).
    @discardableResult
    func install(zip: URL, version: String) async -> Bool {
        await install(EngineRelease(version: version, zipURL: zip, size: 0, sha256: nil))
    }

    /// Stops the running install. A download keeps what it got and continues there next time.
    func cancel() {
        guard isBusy else { return }
        task?.cancel()
        download?.cancel()
        runningProcess?.terminate()
    }

    private func run(_ release: EngineRelease, background: Bool, allowExpensiveNetwork: Bool) async -> Bool {
        let version = release.version
        state = State(phase: .downloading, version: version, bytesExpected: release.size, background: background)
        let fm = FileManager.default
        let staging = EngineStore.stagingRoot.appendingPathComponent(version, isDirectory: true)
        do {
            guard EngineStore.isValidVersion(version) else { throw EngineRelease.LookupError.badVersion(version) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            // Leftovers of other versions' installs.
            for name in (try? fm.contentsOfDirectory(atPath: EngineStore.stagingRoot.path)) ?? [] where name != version {
                try? fm.removeItem(at: EngineStore.stagingRoot.appendingPathComponent(name))
            }
            try checkDiskSpace(zipSize: release.size, in: staging)
            // 1. The zip.
            let zip = staging.appendingPathComponent("download.zip")
            if release.zipURL.isFileURL {
                try? fm.removeItem(at: zip)
                try fm.copyItem(at: release.zipURL, to: zip)   // APFS: a clone
            } else if !fm.fileExists(atPath: zip.path) {
                try await fetch(release.zipURL, to: zip, resumeFile: staging.appendingPathComponent("download.resume"),
                                allowExpensiveNetwork: allowExpensiveNetwork)
            }
            try Task.checkCancellation()
            // 2. Its checksum.
            let zipSize = (try? zip.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            beginStep(.verifying, total: zipSize)
            let report = stepReporter()
            let sha = try await detached { try EngineVerifier.sha256(of: zip, progress: report) }
            advanceStep(.verifying, to: zipSize)
            if let expected = release.sha256, expected != sha {
                try? fm.removeItem(at: zip)   // damaged: download again next time
                throw InstallError.checksum
            }
            // 3. The framework and uBlock Origin out of it.
            beginStep(.extracting, total: 0)
            let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
            try? fm.removeItem(at: unpacked)
            let engine = staging.appendingPathComponent("engine", isDirectory: true)
            try? fm.removeItem(at: engine)
            try fm.createDirectory(at: engine, withIntermediateDirectories: true)
            let parts = try await unpack(zip, into: unpacked)
            let framework = engine.appendingPathComponent(EngineStore.frameworkName, isDirectory: true)
            try fm.moveItem(at: parts.framework, to: framework)
            if let ublock = parts.ublock {
                try fm.createDirectory(at: engine.appendingPathComponent("Extensions"), withIntermediateDirectories: true)
                try fm.moveItem(at: ublock, to: engine.appendingPathComponent("Extensions/ublock", isDirectory: true))
            }
            try? fm.removeItem(at: unpacked)
            try Task.checkCancellation()
            // 4. Ardia's signature.
            beginStep(.signature, total: 0)
            try await detached { try EngineVerifier.verifyFramework(at: framework) }
            try Task.checkCancellation()
            // 5. Does Kite's code find what it needs in it?
            beginStep(.probing, total: 0)
            let probe = await EngineProbe.probe(framework: framework)
            guard probe.usable else {
                throw InstallError.probe(probe.output.isEmpty ? "exit \(probe.status)" : probe.output.replacingOccurrences(of: "kite-engine-probe: ", with: ""))
            }
            try Task.checkCancellation()
            // 6. Into place, then active.
            beginStep(.installing, total: 0)
            let info = EngineStore.Info(version: version, source: release.zipURL.absoluteString, sha256: sha,
                                        chromiumVersion: EngineVerifier.chromiumVersion(of: framework), installed: Date())
            let destination = EngineStore.directory(for: version)
            try fm.createDirectory(at: EngineStore.versionsRoot, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path) {
                // Reinstalling a version: the old copy goes aside first (a running engine loads from the bundle clone).
                let aside = EngineStore.versionsRoot.appendingPathComponent(".old-\(UUID().uuidString)")
                try fm.moveItem(at: destination, to: aside)
                try? fm.removeItem(at: aside)
            }
            do {
                try fm.moveItem(at: engine, to: destination)
                try EngineStore.writeInfo(info)
                try EngineStore.setActive(EngineStore.Active(version: version, installed: info.installed))
            } catch { throw InstallError.store(error.localizedDescription) }
            try? fm.removeItem(at: staging)
            state = State(phase: .installed, version: version, bytesReceived: state.bytesReceived,
                          bytesExpected: state.bytesExpected, background: background)
            if let mode = modeAfterInstall { modeAfterInstall = nil; EngineMode.chosen = mode }
            return true
        } catch {
            // Keep the partial download (resume), drop what was unpacked.
            try? fm.removeItem(at: staging.appendingPathComponent("unpacked"))
            try? fm.removeItem(at: staging.appendingPathComponent("engine"))
            if error is CancellationError || (error as? InstallError).map({ if case .cancelled = $0 { return true } else { return false } }) == true
                || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                state.phase = .cancelled
                state.error = nil
            } else {
                // A zip that failed its checks is no use for a retry.
                if !(error is URLError) { try? fm.removeItem(at: staging.appendingPathComponent("download.zip")) }
                fail(error)
            }
            modeAfterInstall = nil
            return false
        }
    }

    /// A new step: its own progress starts at 0 of `total` (0: not measured).
    private func beginStep(_ phase: Phase, total: Int64) {
        var next = state
        next.phase = phase
        next.stepDone = 0
        next.stepTotal = total
        state = next
    }

    /// Progress of the running step from any thread: on the main actor, at most every 50 ms (and always
    /// the last value), only while the step it was made for is still running.
    private func stepReporter() -> @Sendable (Int64) -> Void {
        let phase = state.phase
        let throttle = Throttle()
        return { [weak self] done in
            guard throttle.allows() else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.advanceStep(phase, to: done) }
            }
        }
    }

    /// Moves the running step's progress forward (never back: reports may arrive late), capped at its total.
    private func advanceStep(_ phase: Phase, to done: Int64) {
        guard state.phase == phase, done > state.stepDone else { return }
        state.stepDone = state.stepTotal > 0 ? min(done, state.stepTotal) : done
    }

    private final class Throttle: @unchecked Sendable {
        private let lock = NSLock()
        private var last = Date.distantPast
        func allows() -> Bool {
            lock.withLock {
                let now = Date()
                guard now.timeIntervalSince(last) >= 0.05 else { return false }
                last = now
                return true
            }
        }
    }

    private func fail(_ error: Error) {
        state.phase = .failed
        state.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// The zip, plus as much again unpacked, plus room to spare.
    private func checkDiskSpace(zipSize: Int64, in folder: URL) throws {
        let need = max(zipSize, 200_000_000) * 3
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, free < need { throw InstallError.diskFull(need) }
    }

    private func detached<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .utility) { try body() }.value
    }

    // MARK: Download

    private func fetch(_ url: URL, to destination: URL, resumeFile: URL, allowExpensiveNetwork: Bool) async throws {
        let saved = try? Data(contentsOf: resumeFile)
        do {
            try await fetchOnce(url, to: destination, resumeFile: resumeFile, resumeData: saved, allowExpensiveNetwork: allowExpensiveNetwork)
        } catch {
            // Resume data URLSession couldn't use (the file changed on the server): once more from the start.
            // A failure that left new resume data is a network failure: the next attempt continues from it.
            guard saved != nil, !Task.isCancelled, (error as? URLError)?.code != .cancelled,
                  !FileManager.default.fileExists(atPath: resumeFile.path) else { throw error }
            state.bytesReceived = 0
            try await fetchOnce(url, to: destination, resumeFile: resumeFile, resumeData: nil, allowExpensiveNetwork: allowExpensiveNetwork)
        }
    }

    private func fetchOnce(_ url: URL, to destination: URL, resumeFile: URL, resumeData: Data?, allowExpensiveNetwork: Bool) async throws {
        let download = EngineDownload(url: url, destination: destination, resumeData: resumeData,
                                      allowExpensiveNetwork: allowExpensiveNetwork) { [weak self] received, expected in
            MainActor.assumeIsolated {
                guard let self, self.state.phase == .downloading else { return }
                self.state.bytesReceived = received
                if expected > 0 { self.state.bytesExpected = expected }
            }
        }
        self.download = download
        defer { self.download = nil }
        do {
            try await withTaskCancellationHandler {
                try await download.run()
            } onCancel: {
                download.cancel()
            }
            try? FileManager.default.removeItem(at: resumeFile)
        } catch {
            if let data = download.resumeData { try? data.write(to: resumeFile, options: .atomic) }
            else { try? FileManager.default.removeItem(at: resumeFile) }
            throw error
        }
    }

    // MARK: Unpack

    struct Parts { var framework: URL; var ublock: URL? }

    /// Unpacks only `…/Contents/Frameworks/Chromium Framework.framework` and
    /// `…/Contents/Resources/Extensions/ublock` (unzip with path filters: the rest of Ardia.app never
    /// touches the disk).
    private func unpack(_ zip: URL, into folder: URL) async throws -> Parts {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let listing = try await runTool("/usr/bin/unzip", ["-Z1", zip.path])
        guard listing.status == 0 else { throw InstallError.unzip("not a zip archive") }
        let marker = "Contents/Frameworks/\(EngineStore.frameworkName)/"
        // The app folder inside the zip ("Ardia.app/"): the shortest prefix before the framework.
        let prefixes = listing.output.split(separator: "\n").compactMap { line -> Substring? in
            guard let range = line.range(of: marker) else { return nil }
            return line[..<range.lowerBound]
        }
        guard let prefix = prefixes.min(by: { $0.count < $1.count }).map(String.init) else { throw EngineVerifier.Failure.missing }
        guard !prefix.contains(".."), !prefix.hasPrefix("/"), !prefix.contains(where: { "*?[]\\".contains($0) }) else {
            throw InstallError.unzip("unexpected paths in the archive")
        }
        let frameworkPattern = prefix + marker + "*"
        let ublockPath = prefix + "Contents/Resources/Extensions/ublock/"
        // The step's measure: the entries unzip will write (it prints one line per entry it writes).
        let entries = listing.output.split(separator: "\n").filter { !$0.contains("/._") && !$0.hasPrefix("__MACOSX/") }
        let frameworkEntries = Int64(entries.filter { $0.hasPrefix(prefix + marker) }.count)
        let ublockEntries = Int64(entries.filter { $0.hasPrefix(ublockPath) }.count)
        state.stepTotal = frameworkEntries + ublockEntries
        let report = stepReporter()
        let unpackedFramework = try await runTool("/usr/bin/unzip", ["-o", zip.path, frameworkPattern, "-x"] + Self.metadataEntries + ["-d", folder.path],
                                                  lines: report)
        guard unpackedFramework.status <= 1 else { throw InstallError.unzip("unzip \(unpackedFramework.status)") }
        advanceStep(.extracting, to: frameworkEntries)
        let framework = folder.appendingPathComponent(prefix + "Contents/Frameworks/" + EngineStore.frameworkName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: framework.path) else { throw EngineVerifier.Failure.missing }
        var ublock: URL?
        if ublockEntries > 0 {
            let unpackedUBlock = try await runTool("/usr/bin/unzip", ["-o", zip.path, ublockPath + "*", "-x"] + Self.metadataEntries + ["-d", folder.path],
                                                   lines: { report(frameworkEntries + $0) })
            guard unpackedUBlock.status <= 1 else { throw InstallError.unzip("unzip \(unpackedUBlock.status)") }
            advanceStep(.extracting, to: frameworkEntries + ublockEntries)
            let url = folder.appendingPathComponent(ublockPath, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("manifest.json").path) { ublock = url }
        }
        return Parts(framework: framework, ublock: ublock)
    }

    /// The extended attributes a zip made with `ditto -c -k` carries as AppleDouble files (`._name`, also
    /// under `__MACOSX/`): unpacked as files they would break the framework's sealed resources.
    private static let metadataEntries = ["*/._*", "__MACOSX/*"]

    private struct ToolResult: Sendable { var status: Int32; var output: String }

    /// Runs a system tool off the main thread; `cancel()` terminates it. `lines`: called with the number
    /// of output lines so far as they arrive (then the output isn't kept).
    private func runTool(_ path: String, _ arguments: [String], lines: (@Sendable (Int64) -> Void)? = nil) async throws -> ToolResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        runningProcess = process
        defer { runningProcess = nil }
        let result: ToolResult = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try process.run()
                    var data = Data()
                    var count: Int64 = 0
                    let handle = pipe.fileHandleForReading
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        if let lines {
                            count += Int64(chunk.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 })
                            lines(count)
                        } else {
                            data.append(chunk)
                        }
                    }
                    process.waitUntilExit()
                    continuation.resume(returning: ToolResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self)))
                } catch { continuation.resume(throwing: error) }
            }
        }
        if process.terminationReason == .uncaughtSignal { throw CancellationError() }
        try Task.checkCancellation()
        return result
    }

    // MARK: Remove

    /// Removes the engine: every version, active.json, the clone in the bundle (now, or at the next launch
    /// when Chromium is running from it), and switches the mode back to WebKit.
    func uninstall() {
        cancel()
        modeAfterInstall = nil
        EngineMode.chosen = .webkit
        try? EngineStore.setActive(nil)
        let fm = FileManager.default
        try? fm.removeItem(at: EngineStore.versionsRoot)
        try? fm.removeItem(at: EngineStore.stagingRoot)
        // Chromium's helpers start from the bundle's copy: it stays until this run ends
        // (EngineBundle.cleanUpIfUninstalled at the next launch).
        if EngineMode.running == .webkit { EngineBundle.removeFromBundle() }
        state = State()
    }
}

/// One resumable download with progress (URLSession's download task and its delegate).
final class EngineDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let url: URL
    private let destination: URL
    private let progress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var session: URLSession!
    private var downloadTask: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<Void, Error>?
    private var startResumeData: Data?
    private var moveError: Error?
    private var lastReport = Date.distantPast
    /// What a cancelled or failed download can continue from.
    private(set) var resumeData: Data?

    init(url: URL, destination: URL, resumeData: Data?, allowExpensiveNetwork: Bool,
         progress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.url = url
        self.destination = destination
        self.startResumeData = resumeData
        self.progress = progress
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsExpensiveNetworkAccess = allowExpensiveNetwork
        configuration.allowsConstrainedNetworkAccess = allowExpensiveNetwork
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.httpAdditionalHeaders = ["User-Agent": "Kite"]
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func run() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            self.continuation = continuation
            let task: URLSessionDownloadTask
            if let data = startResumeData { task = session.downloadTask(withResumeData: data) } else { task = session.downloadTask(with: url) }
            downloadTask = task
            lock.unlock()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        let task = downloadTask
        lock.unlock()
        task?.cancel { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            if let data { self.resumeData = data }
            self.lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = Date()
        guard now.timeIntervalSince(lastReport) > 0.1 || totalBytesWritten == totalBytesExpectedToWrite else { return }
        lastReport = now
        let expected = totalBytesExpectedToWrite
        DispatchQueue.main.async { self.progress(totalBytesWritten, expected) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            moveError = URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "The download failed (HTTP \(status)). Try again later."])
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch { moveError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        if let data = (error as? NSError)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data { resumeData = data }
        lock.unlock()
        session.finishTasksAndInvalidate()
        if let error {
            continuation?.resume(throwing: error)
        } else if let moveError {
            continuation?.resume(throwing: moveError)
        } else {
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            DispatchQueue.main.async { self.progress(size, size) }
            continuation?.resume()
        }
    }
}
