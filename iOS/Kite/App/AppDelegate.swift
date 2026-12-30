import UIKit
import WebKit

/// Kite for iPhone and iPad. Launch does as little as possible before the first frame:
/// the window and the chrome (plain UIKit views), the restored tabs as records (no web
/// views). WebKit's set-up and the ad blocker's start (it looks up the compiled lists off
/// the main thread) come right after the session is read when the selected tab has a page
/// (its web view is made before the first frame: measured faster than after it), else
/// after the first frame (`WebEngine.start`).
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Launch.mark("willFinishLaunching")
        return true
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Launch.mark("didFinishLaunching")
        Launch.watchForStalls()
        Features.installAll()
        Launch.mark("featuresInstalled")
        // WebKit and the blocker start when the first window knows what it shows (WebEngine.start).
        AppLifecycle.shared.start()
        Launch.mark("engineStarted")
        // A password export an earlier run left in tmp (it ended before the share sheet closed).
        let launched = Date()
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 5) { PasswordCSV.removeLeftoverExports(madeBefore: launched) }
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
    }

    func application(_ application: UIApplication, didDiscardSceneSessions sceneSessions: Set<UISceneSession>) {
        for session in sceneSessions { SessionStore.shared.discard(sceneIdentifier: session.persistentIdentifier) }
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await LoginSync.didReceiveRemoteNotification(userInfo)
        return .newData
    }

    func applicationDidReceiveMemoryWarning(_ application: UIApplication) {
        TabLifecycle.shared.handleMemoryWarning()
    }

    override func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        KeyCommands.buildMenu(with: builder)
    }
}

/// App-wide lifecycle hooks other parts register with (feature code adds itself here
/// instead of editing the app delegate).
@MainActor
final class AppLifecycle {
    static let shared = AppLifecycle()

    private var didEnterBackground: [() -> Void] = []
    private var willEnterForeground: [() -> Void] = []

    func start() {
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didEnterBackground.forEach { $0() } }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willEnterForeground.forEach { $0() } }
        }
    }

    func onDidEnterBackground(_ body: @escaping () -> Void) { didEnterBackground.append(body) }
    func onWillEnterForeground(_ body: @escaping () -> Void) { willEnterForeground.append(body) }
}

/// Launch milestones (os_signpost-free: a monotonic clock and a log line), for
/// `scripts/ios-bench-launch.sh`, which reads `KITE_LAUNCH <name> <ms>` lines.
enum Launch {
    /// Process start, from the kernel (so time before `main` is included).
    static let processStart: TimeInterval = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let start = info.kp_proc.p_un.__p_starttime
        return TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000
    }()

    #if DEBUG || KITE_BENCH
    static let enabled = ProcessInfo.processInfo.environment["KITE_LAUNCH_LOG"] == "1"
        || UserDefaults.standard.bool(forKey: "KiteLaunchLog") || ProcessInfo.processInfo.environment["KITE_BENCH"] == "1"
    #else
    static let enabled = false
    #endif
    private static var marked: Set<String> = []

    /// Debug builds with the launch log (not bench runs: it would wake the app every second):
    /// for the first 60 s a background thread asks
    /// the main thread for an answer every second and logs `KITE_LAUNCH stall <ms>` when one
    /// took longer than 2 s, so a script can `sample` the process while it hangs.
    static func watchForStalls() {
        #if DEBUG
        guard enabled, ProcessInfo.processInfo.environment["KITE_BENCH"] != "1" else { return }
        Thread.detachNewThread {
            let end = Date().addingTimeInterval(60)
            var reported = false
            while Date() < end {
                let answered = DispatchSemaphore(value: 0)
                let asked = Date()
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + 2) == .timedOut {
                    if !reported { print("KITE_LAUNCH stallStart \(Int((Date().timeIntervalSince1970 - processStart) * 1000))"); fflush(stdout) }
                    reported = true
                    answered.wait()
                    print("KITE_LAUNCH stall \(Int(Date().timeIntervalSince(asked) * 1000))")
                    fflush(stdout)
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
        #endif
    }

    static func mark(_ name: String) {
        guard enabled, !marked.contains(name) else { return }
        marked.insert(name)
        let ms = (Date().timeIntervalSince1970 - processStart) * 1000
        print("KITE_LAUNCH \(name) \(Int(ms.rounded()))")
        fflush(stdout)   // a script reading the console sees it now
        Bench.write("mark\t\(name)\t\(String(format: "%.2f", ms))")
    }
}
