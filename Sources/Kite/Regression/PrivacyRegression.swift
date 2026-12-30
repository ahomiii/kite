#if DEBUG
import AppKit
import WebKit

/// Regression tests: private windows, permissions, what is stored or sent (see Regression.swift).
/// The cases are in PrivacyData… (what is kept, sent or readable by others), PrivacyPages… (what pages, agents and
/// other programs can reach) and PrivacyWindows… (what the windows show). PrivacySupport has their helpers.
@MainActor
enum PrivacyRegression {
    // Longer than usual before a case counts as hung: on a busy Mac a new process (WebKit's network process, another
    // Kite) can take over ten seconds to start.
    static let group = RegressionGroup(name: "privacy", cases: (dataCases + pageCases + windowCases + EngineDefectCases.cases).map { item in
        RegressionCase(item.id, item.bug, engine: item.engine, timeout: max(item.timeout, 40) + 40) { t in
            await PrivacySupport.engineStarts(t)
            await item.body(t)
        }
    })
}
#endif
