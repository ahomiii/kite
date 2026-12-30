import BackgroundTasks
import UIKit

/// Filter lists update in the background about once a day: a `BGAppRefreshTask`
/// (`local.kite.browser.blocker-update`, in Info.plist) runs
/// `checkForUpdates(force: false)` (conditional GETs; when a list changed, conversion and
/// compile in this process, then the freed memory goes back). BlockerKit's in-app timers
/// cover the time the app is open and stop while it is in the background.
///
/// If iOS ends the task early (it gets ~30 s), the downloaded lists are kept and the
/// next check converts and applies them.
@MainActor
enum BlockerBackgroundUpdates {
    static let identifier = "local.kite.browser.blocker-update"
    /// Ask iOS for a refresh this long after the last check.
    static let interval: TimeInterval = 24 * 3600
    private static var registered = false
    /// The last request submitted (tests, diagnostics).
    private(set) static var lastRequestDate: Date?
    private(set) static var lastSubmitError: Error?

    /// Must run before `application(_:didFinishLaunchingWithOptions:)` returns (it does:
    /// `Features.installAll()`).
    static func register() {
        guard !registered else { return }
        registered = true
        let accepted = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated { handle(task) }
        }
        guard accepted else { return }
        AppLifecycle.shared.onDidEnterBackground { schedule() }
    }

    /// The next refresh: a day after the last check (at least an hour from now).
    static func nextDate(lastCheck: Date?, now: Date = Date()) -> Date {
        let due = (lastCheck ?? .distantPast).addingTimeInterval(interval)
        return max(due, now.addingTimeInterval(3600))
    }

    static func schedule() {
        guard Preferences.shared.adBlocking else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = nextDate(lastCheck: WebEngine.shared.blocker.lastUpdateCheck)
        lastRequestDate = request.earliestBeginDate
        do {
            try BGTaskScheduler.shared.submit(request)
            lastSubmitError = nil
        } catch {
            // The simulator and devices with Background App Refresh off refuse it;
            // the in-app check then runs on the next launch.
            lastSubmitError = error
        }
    }

    private static func handle(_ task: BGTask) {
        schedule()   // the next one, whatever happens to this one
        final class Completion {
            var done = false
        }
        let completion = Completion()
        let finish: @MainActor (Bool) -> Void = { success in
            guard !completion.done else { return }
            completion.done = true
            task.setTaskCompleted(success: success)
        }
        let work = Task { @MainActor in
            WebEngine.shared.start()   // a launch in the background for this refresh shows no window
            let outcome = await WebEngine.shared.blocker.checkForUpdates(force: false)
            switch outcome {
            case .failed: finish(false)
            default: finish(true)
            }
        }
        task.expirationHandler = {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    work.cancel()
                    finish(false)
                }
            }
        }
    }
}
