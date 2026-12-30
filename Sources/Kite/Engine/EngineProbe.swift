import ChromiumShims
import Foundation

/// The ABI probe (docs/chromium-engine.md, "Install and updates", step 3): before an engine is activated,
/// a child Kite (`Kite --kite-engine-probe <framework>`) loads it and checks that it has every method
/// Kite can't run Chromium tabs without (`ArdiaCore.missingRequirements`). Loading happens in a child so a
/// framework that crashes at load, or can't be loaded at all, never takes the running Kite down.
enum EngineProbe {
    static let flag = "--kite-engine-probe"

    /// Exit codes of the probe process.
    static let usable: Int32 = 0, loadFailed: Int32 = 2, missingMethods: Int32 = 3, badArguments: Int32 = 64

    /// The first line of main.swift: `Kite --kite-engine-probe <framework dir>` probes and exits;
    /// any other launch returns at once.
    static func runIfRequested() {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2, arguments[1] == flag else { return }
        // Arguments after the path are the isolation fallback below (ignored here).
        guard arguments.count >= 3 else { finish(badArguments, "usage: Kite \(flag) <Chromium Framework.framework>") }
        let framework = URL(fileURLWithPath: arguments[2], isDirectory: true)
        guard let binary = binary(in: framework) else { finish(loadFailed, "no engine binary in \(framework.path)") }
        if let error = KiteLoadEngine(binary.path) { finish(loadFailed, "dlopen: " + String(cString: error)) }
        let missing = ArdiaCore.missingRequirements()
        guard missing.isEmpty else { finish(missingMethods, "missing: " + missing.joined(separator: " ")) }
        finish(usable, "ok")
    }

    /// The framework's Mach-O: `Versions/Current/Chromium Framework` (or the top-level link to it).
    static func binary(in framework: URL) -> URL? {
        let name = framework.deletingPathExtension().lastPathComponent
        for candidate in ["Versions/Current/\(name)", name] {
            let url = framework.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// Prints one line and leaves without running anything else: no atexit handlers or C++ destructors of
    /// the loaded engine, which expect Chromium to have started.
    private static func finish(_ code: Int32, _ line: String) -> Never {
        let stream = code == usable ? stdout : stderr
        fputs("kite-engine-probe: \(line)\n", stream)
        fflush(stream)
        _exit(code)
    }

    struct Result: Sendable {
        var status: Int32
        var output: String
        var usable: Bool { status == EngineProbe.usable }
    }

    /// Runs the probe in a child process of this executable and waits (at most `timeout` seconds).
    static func probe(framework: URL, timeout: TimeInterval = 60) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: probeSync(framework: framework, timeout: timeout))
            }
        }
    }

    private static func probeSync(framework: URL, timeout: TimeInterval) -> Result {
        guard let executable = Bundle.main.executableURL else { return Result(status: -1, output: "no executable") }
        let process = Process()
        process.executableURL = executable
        // Should main.swift ever miss `EngineProbe.runIfRequested()`, the child must not become a second Kite
        // on the user's profile: these make it an invisible Kite on an empty throwaway profile, which the
        // timeout below then stops (the install fails instead of probing).
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kite-engine-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        process.arguments = [flag, framework.path, "-KiteBackground", "YES", "-KiteDataDir", scratch.path, "-restoreSession", "NO",
                             "-agentAPIEnabled", "NO", "-KiteMuteAll", "YES"]
        // A clean environment for the child: nothing of a test's DYLD_* or Kite's own variables.
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return Result(status: -1, output: error.localizedDescription) }
        // Read while it runs, so a chatty engine can't fill the pipe and block the child.
        let reader = DispatchGroup()
        nonisolated(unsafe) var data = Data()
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
            reader.leave()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL); _ = done.wait(timeout: .now() + 2) }
            return Result(status: -1, output: "the probe didn’t finish within \(Int(timeout)) seconds")
        }
        _ = reader.wait(timeout: .now() + 5)
        let output = String(decoding: data.prefix(4096), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return Result(status: process.terminationStatus, output: output)
    }
}
