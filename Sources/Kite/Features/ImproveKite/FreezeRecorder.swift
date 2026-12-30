import Foundation
import StackCapture

/// What the main thread was doing in a freeze of 2 s or more: its own stack (symbol names and
/// addresses; no page data, URLs or other user data), in `freeze-stacks.json` next to
/// telemetry-health.json. Stays on this Mac: nothing uploads it.
///
/// The watchdog (`HealthMonitor.startWatchdog`) only learns of a freeze when it is over, because it
/// never wakes anything. Freezes come in bunches, so the recorder looks at the main thread only for
/// two minutes after one of half a second or more was found, once a second. Without freezes there
/// is no timer and no thread: the main thread's observers store one number, that is all.
final class FreezeRecorder: @unchecked Sendable {
    static let shared = FreezeRecorder()

    struct Record: Codable, Equatable {
        let time: Int64          // Unix seconds
        let build: String
        let ms: Int              // how long the main thread had been stuck when its stack was read
        let cpuMs: Int?          // CPU time it used since the look before (about a second): starved or waiting if small
        let state: String        // running, waiting, disk
        let priority: Int
        let stack: [String]      // innermost first: "image+offset symbol+offset"
    }

    static let limit = 30
    private static let depth = 128
    private static let armAfterMs = 500
    private static let shortest: UInt64 = 2_000_000_000, watchTime: UInt64 = 120_000_000_000

    static var fileURL: URL { AppPaths.support.appendingPathComponent("freeze-stacks.json") }

    private let queue = DispatchQueue(label: "kite.freeze.recorder", qos: .userInitiated)
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    // On the queue only.
    private let addresses = UnsafeMutablePointer<UInt64>.allocate(capacity: depth)
    private var main: thread_act_t = 0
    private var watchUntil: UInt64 = 0
    private var watching = false
    /// The piece of work already recorded, and how long it must be stuck for its next record.
    private var recorded: UInt64 = 0
    private var nextLength: UInt64 = 0
    private var cpu: UInt64 = 0

    /// Main thread: the watchdog found a freeze.
    func freezeFound(ms: Int) {
        guard ms >= Self.armAfterMs else { return }
        let main = pthread_mach_thread_np(pthread_self())
        queue.async { [self] in
            self.main = main
            watchUntil = DispatchTime.now().uptimeNanoseconds + Self.watchTime
            guard !watching else { return }
            watching = true
            look()
        }
    }

    /// Until the stack is read nothing here allocates: the main thread may be stuck holding malloc's lock.
    private func look() {
        let since = kite_busy_since(), now = DispatchTime.now().uptimeNanoseconds
        let length = since != 0 && now > since ? now - since : 0
        var state = kite_thread_state()
        guard kite_get_thread_state(main, &state) != 0 else { watching = false; return }
        let used = cpu == 0 || state.cpu_ns < cpu ? nil : Int((state.cpu_ns - cpu) / 1_000_000)
        cpu = state.cpu_ns
        if since != recorded { nextLength = Self.shortest }
        if length >= nextLength, length >= Self.shortest, state.base_priority > 4 {
            let count = Int(kite_capture_stack(main, addresses, Int32(Self.depth)))
            recorded = since
            nextLength = length * 2   // a very long one a few times more, to see whether it moves
            if count > 0 { save(count, length, state, used) }
        }
        guard now < watchUntil || length >= Self.shortest else { watching = false; cpu = 0; return }
        queue.asyncAfter(deadline: .now() + 1) { [self] in look() }
    }

    private func save(_ count: Int, _ length: UInt64, _ state: kite_thread_state, _ used: Int?) {
        let run = state.run_state == TH_STATE_RUNNING ? "running" : state.run_state == TH_STATE_UNINTERRUPTIBLE ? "disk" : "waiting"
        let record = Record(time: Int64(Date().timeIntervalSince1970), build: build, ms: Int(length / 1_000_000), cpuMs: used,
                            state: run, priority: Int(state.base_priority), stack: (0..<count).map { Self.describe(addresses[$0]) })
        let records = (Self.read() + [record]).suffix(Self.limit)
        guard let data = try? JSONEncoder().encode(Array(records)), (try? data.write(to: Self.fileURL, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.fileURL.path)
    }

    static func read() -> [Record] {
        (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([Record].self, from: $0) } ?? []
    }

    private static func describe(_ address: UInt64) -> String {
        var info = Dl_info()
        guard let pointer = UnsafeRawPointer(bitPattern: UInt(address)), dladdr(pointer, &info) != 0, let path = info.dli_fname else {
            return String(format: "0x%llx", address)
        }
        let image = String(cString: path).split(separator: "/").last.map(String.init) ?? "?"
        var text = image + String(format: "+0x%llx", address - UInt64(UInt(bitPattern: info.dli_fbase)))
        if let name = info.dli_sname, let start = info.dli_saddr {
            text += " " + String(cString: name).prefix(200) + "+\(address - UInt64(UInt(bitPattern: start)))"
        }
        return text
    }
}
