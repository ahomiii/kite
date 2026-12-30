import AppKit
import WebKit

/// Permission requests from Chromium pages (camera, microphone, location, notifications …), decided by Kite's site
/// permissions (Features/SitePermissions) with the same prompt as in WebKit tabs.
///
/// Kite's list is the one that counts. The engine keeps a copy, so a page finds its permission already given or
/// denied: every change in Kite's list is passed on, and at each start the engine's list is made the same again.
@MainActor
enum ChromiumPermissions {
    /// The engine's answers (`resolvePermission:result:remember:`): it grants on "accept" only, and takes any word it
    /// doesn't know as the user closing the prompt.
    static let accept = "accept", deny = "deny", dismiss = "dismiss"

    static func request(_ request: [String: Any], tab: AnyObject) {
        guard let id = request["id"] as? String ?? request["requestId"] as? String else { return }
        let names = (request["permissions"] as? [String]) ?? []
        let kinds = names.map { SitePermissions.Kind(engineRequest: $0) }
        guard let view = ChromiumWebView.find(page: tab), view.window != nil,
              let origin = SiteOrigin(string: request["origin"] as? String ?? "")?.string else {
            resolve(id, dismiss, remember: false)
            return
        }
        SitePermissions.shared.request(kinds.isEmpty ? [.other] : kinds, origin: origin, webView: view, id: id) { answer in
            // Private windows remember nothing, in the engine neither.
            let remember = answer.remembered && !view.isPrivatePage
            switch answer.decision {
            case .allow: resolve(id, accept, remember: remember)
            case .block: resolve(id, remember ? deny : dismiss, remember: remember)
            }
        }
    }

    /// The page left or closed before the user answered.
    static func dismissed(_ id: String) { PermissionPrompt.withdraw(id) }

    private static func resolve(_ id: String, _ result: String, remember: Bool) {
        ArdiaCore.engineStatics?.resolvePermission?(id, result: result, remember: remember)
    }

    // MARK: The engine's copy

    private static var path: String? {
        guard ChromiumRuntime.shared.isStarted else { return nil }
        return ChromiumRuntime.shared.defaultProfile?.path
    }

    /// Kite's list changed for `origin` (nil: asks again).
    static func changed(_ decision: SitePermissions.Decision?, _ kind: SitePermissions.Kind, for origin: String) {
        guard let path, let type = kind.engineSetting else { return }
        Task { await set(decision, type, for: origin, path) }
    }

    /// All permissions were reset: also those the engine keeps that Kite doesn't list.
    static func clearedAll() { ChromiumData.clear([.siteSettings]) }

    private static func set(_ decision: SitePermissions.Decision?, _ type: String, for origin: String, _ path: String) async {
        let value = switch decision { case .allow: "allow"; case .block: "block"; case nil: "default" }
        do { _ = try await ArdiaServices.call("ac_site_settings_set", profile: path, ["origin": origin, "type": type, "value": value]) }
        catch { NSLog("Kite: a site permission couldn't be passed to Chromium: \(error.localizedDescription)") }
    }

    /// Next to the engine's profile: its earlier answers were taken over into Kite's list.
    private static var importedMark: URL { EngineStore.userDataDirectory.appendingPathComponent("Kite Permissions") }

    /// Chromium started. The first time, what users answered before Kite listed these moves into Kite's list; from then
    /// on the engine's list follows Kite's (changed while Chromium didn't run, or allowed "this time" only).
    static func start() { Task { await synchronize() } }

    static func synchronize() async {
        guard let path else { return }
        guard let listed = try? await ArdiaServices.call("ac_site_settings_origins", profile: path) else { return }
        let importing = !FileManager.default.fileExists(atPath: importedMark.path)
        let store = SitePermissions.shared
        var known: [String: [String: String]] = [:]
        for origin in listed["origins"] as? [String] ?? [] {
            guard let answer = try? await ArdiaServices.call("ac_site_settings_get", profile: path, ["origin": origin]),
                  let settings = answer["settings"] as? [String: [String: Any]] else { continue }
            for kind in SitePermissions.Kind.allCases {
                guard let type = kind.engineSetting, let setting = settings[type], setting["isDefault"] as? Bool == false,
                      let value = setting["value"] as? String else { continue }
                if importing, store.decision(kind, for: origin) == nil, let decision = SitePermissions.Decision(rawValue: value) {
                    store.set(decision, kind, for: origin)
                }
                known[origin, default: [:]][type] = value
                if store.decision(kind, for: origin) == nil { await set(nil, type, for: origin, path) }
            }
        }
        for (origin, site) in store.decisions {
            for (name, decision) in site {
                guard let type = SitePermissions.Kind(rawValue: name)?.engineSetting, known[origin]?[type] != decision.rawValue else { continue }
                await set(decision, type, for: origin, path)
            }
        }
        if importing { try? Data().write(to: importedMark) }
    }
}
