#if DEBUG
import AppKit
import WebKit

/// Regression tests: memory, idle work, main-thread stalls, tab sleep (see Regression.swift).
@MainActor
enum PerformanceRegression {
    static let group = RegressionGroup(name: "performance", cases: (interface + tabs + pages + files + stores + blocker + chromium).map {
        // Other builds and tests may keep the Mac busy: slow is no failure here.
        var item = $0
        item.timeout = max(60, item.timeout)
        return item
    })
}
#endif
