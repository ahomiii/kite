import Foundation

/// Each part of the app adds its `install()` here (one line each).
@MainActor
enum FeatureList {
    static let all: [() -> Void] = [
        BrowserData.install,
        GeneralSettings.install,
        PasswordManager.install,
        AutofillManager.install,
        PhoneUI.install,
        PrivacyFeature.install,
        PadFeature.install,
        WebFeatures.install,
        Bench.install,
        TabLifecycle.install,
        PageCover.install,
        TabSnapshots.install,
        Preconnect.install,
        LoginSync.install,
        PredictFeature.install,
        StartPageFeature.install,
        ImproveKite.install,
        TabsFeature.install,
    ]
}
