import Foundation

/// Keeps a net's file up to date without rewriting it at every online step. The pointer and link
/// nets learn from each movement and click; the step takes 0.1 ms of CPU, the atomic write of the
/// 7 KB file after it 0.8 ms and 30 KB of disk writes. The trained net is used at once either way:
/// only the file waits, until a minute has passed since the last write, a full fit, leaving
/// Performance or quitting. After a crash the file says how many rows it has seen, so the next
/// launch trains on the ones it missed.
///
/// Every call is made on the serial queue of the files it writes.
final class NetWriter: @unchecked Sendable {
    /// Self-tests that read the file after each training set 0.
    nonisolated(unsafe) static var interval: TimeInterval = 60
    private var lastWrite = -TimeInterval.infinity
    private var waiting: (() -> Void)?

    /// Runs `write` (false: it failed, or the samples were forgotten) now or later; replaces a write still waiting.
    func write(now: Bool, _ write: @escaping () -> Bool) -> Bool {
        let time = ProcessInfo.processInfo.systemUptime
        guard now || time - lastWrite >= Self.interval else {
            waiting = { _ = write() }
            return true
        }
        waiting = nil
        lastWrite = time
        return write()
    }

    func flush() {
        waiting?()
        waiting = nil
    }
}
