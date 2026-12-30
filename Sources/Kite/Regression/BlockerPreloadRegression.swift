#if DEBUG
import AppKit

/// Bugs in ad blocking, preloading and dark mode. The cases are in `BlockerPreloadRules` (filter rules),
/// `BlockerPreloadLoads` (pages loaded ahead, what the predictors learn) and `BlockerPreloadDark` (forced dark mode).
@MainActor
enum BlockerPreloadRegression {
    static let group = RegressionGroup(name: "blocker", cases: BlockerPreloadRules.cases + BlockerPreloadLoads.cases + BlockerPreloadDark.cases)
}
#endif
