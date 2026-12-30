import Foundation

/// Settings ▸ Performance ▸ Performance mode (docs/predictive-preload.md).
///
/// - efficiency: nothing is predicted, no model is loaded, nothing is collected (what was
///   learned stays on disk), hidden tabs give memory back after a minute and sleep after an hour
///   unless the user picked a time.
/// - balanced: a plain browser. Nothing loads, wakes or connects ahead of time and no extra
///   memory is given back; the nets still collect what the user does and train on it (as in
///   Low Power Mode), so a switch to Performance finds them ready.
/// - performance: the small on-device nets choose once they have earned it (fixed rules until
///   then); the most likely target loads ahead of time, the next ones get their connection opened.
enum PerformanceMode: String, CaseIterable, Sendable {
    case efficiency, balanced, performance

    static let defaultsKey = "performanceMode"
    /// Set once Balanced was chosen in this Kite: a stored "balanced" without it is the retired
    /// preloading mode of before Dec 6 (see `Preferences.performanceMode`).
    static let balancedChosenKey = "performanceModeBalancedChosen"

    var title: String {
        switch self {
        case .efficiency: return "Efficiency"
        case .balanced: return "Balanced"
        case .performance: return "Performance"
        }
    }

    /// Something is loaded, woken or predicted ahead of time in this mode.
    var preloads: Bool { self == .performance }
    /// The nets may rank and act in this mode (on top of `Predict.allowed`).
    var usesModels: Bool { self == .performance }
    /// The nets are loaded, collect training data and train (they act only where `preloads`).
    var learns: Bool { self != .efficiency }
    /// Connections are opened for what the user will probably open (the address bar's top hit,
    /// a hovered link to another site, a sleeping tab the pointer rests on). Off in Balanced.
    var warmsConnections: Bool { self != .balanced }
    /// Hidden tabs give memory back on a timer and when the displays sleep (`TabLifecycle`).
    var releasesHiddenTabMemory: Bool { self == .efficiency }

    /// A stored value, including the retired "aggressive", which became Performance (nil: not a
    /// mode). "balanced" is today's Balanced here; `Preferences.performanceMode` tells the
    /// retired one apart.
    init?(stored raw: String) {
        switch raw {
        case "aggressive": self = .performance
        default: self.init(rawValue: raw)
        }
    }
}

extension Notification.Name {
    /// The performance mode changed (also posted: `.preferencesDidChange`).
    static let performanceModeDidChange = Notification.Name("KitePerformanceModeDidChange")
}

extension Preferences {
    /// A new install starts in Performance (`Onboarding.applyFirstRunDefaults`). Efficiency when
    /// nothing is stored: an install from before that, which never picked one. A value stored
    /// by an older Kite ("aggressive", and "balanced" from before Dec 6, both preloading modes)
    /// reads as Performance and is rewritten as such; today's Balanced is told apart by
    /// `PerformanceMode.balancedChosenKey` (or by coming from a launch argument).
    var performanceMode: PerformanceMode {
        get {
            let defaults = UserDefaults.standard
            guard let raw = defaults.string(forKey: PerformanceMode.defaultsKey),
                  var mode = PerformanceMode(stored: raw) else { return .efficiency }
            if mode == .balanced, !defaults.bool(forKey: PerformanceMode.balancedChosenKey),
               defaults.volatileDomain(forName: UserDefaults.argumentDomain)[PerformanceMode.defaultsKey] == nil {
                mode = .performance
            }
            if raw != mode.rawValue { defaults.set(mode.rawValue, forKey: PerformanceMode.defaultsKey) }
            return mode
        }
        set {
            if newValue == .balanced { UserDefaults.standard.set(true, forKey: PerformanceMode.balancedChosenKey) }
            guard newValue != performanceMode else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: PerformanceMode.defaultsKey)
            NotificationCenter.default.post(name: .performanceModeDidChange, object: nil)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }
}
