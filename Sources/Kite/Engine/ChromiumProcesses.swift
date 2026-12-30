import Foundation

/// Which processes show each Chromium tab. A `ChromiumWebView`'s own WebKit process is empty (the engine draws the
/// page), so `TaskManager.webProcessID` says nothing about it; the engine's task list knows the real ones.
@MainActor
enum ChromiumProcesses {
    /// By the engine's tab id: the page's own process first, then those of its cross-site frames. Empty when the
    /// engine isn't running. The engine keeps its task list up to date for 15 s after each call, then stops.
    static func current() async -> [Int32: [pid_t]] {
        guard ArdiaServices.has("ac_tasks_list"),
              let answer = try? await ArdiaServices.call("ac_tasks_list", profile: ""),
              let tasks = answer["tasks"] as? [[String: Any]] else { return [:] }
        return pids(in: tasks)
    }

    static func pids(in tasks: [[String: Any]]) -> [Int32: [pid_t]] {
        var pages: [Int32: [pid_t]] = [:], frames: [Int32: [pid_t]] = [:]
        for task in tasks where task["type"] as? String == "renderer" {
            guard let pid = (task["pid"] as? NSNumber)?.int32Value, pid > 0 else { continue }
            // Chromium names a frame's task "Subframe: https://…" and a kept page's "Back/forward-cached page: …".
            let title = task["title"] as? String ?? ""
            let isFrame = title.hasPrefix("Subframe: ") || title.hasPrefix("Back/forward")
            for tab in (task["tabIds"] as? [NSNumber] ?? []).map(\.int32Value) {
                if isFrame { frames[tab, default: []].append(pid) } else { pages[tab, default: []].append(pid) }
            }
        }
        return pages.merging(frames) { $0 + $1 }.mapValues { list in
            var seen = Set<pid_t>()
            return list.filter { seen.insert($0).inserted }
        }
    }
}
