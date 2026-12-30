import AppKit
import WebKit

/// Logins on Chromium tabs (docs/chromium-engine.md, "Logins"): Kite's password manager, autofill, LoginSync and
/// the passkey relay serve Chromium tabs through their PageMessageReceiver handlers, so the user only ever sees
/// Kite's. This turns the engine's own password manager and autofill off in every profile it gives Kite, dismisses
/// a prompt of theirs should one still come, and starts EngineLoginMigration (the WebKit cookie jar ⇄ Chromium's).
@MainActor
enum ChromiumLogins {
    /// ChromiumEngineDelegate.engineDidStart, after the runtime has its profiles.
    static func start(_ runtime: ChromiumRuntime) {
        configure(runtime.defaultProfile)
        EngineLoginMigration.shared.start(runtime)
    }

    /// Chromium's password manager (save bubbles, its own fill, `navigator.credentials` passwords), address and
    /// card autofill: off. They are profile preferences, kept in the profile; set at every start anyway, so a
    /// profile some other build of the engine used comes back to Kite's settings. The off-the-record profile reads
    /// its parent's, and gets them set too.
    static func configure(_ profile: ACProfile?) {
        guard let object = profile as? NSObject else { return }
        for key in ["passwordsOffered", "addressesAutofilled", "cardsAutofilled"] {
            ArdiaCore.set(object, key, false)
        }
    }

    /// Whether the engine's own password manager and autofill are off in `profile` (ChromiumLoginSelfTest).
    static func enginesOwnAreOff(_ profile: ACProfile?) -> Bool {
        guard let profile else { return false }
        return profile.passwordsOffered == false && profile.addressesAutofilled == false && profile.cardsAutofilled == false
    }

    /// A save-password prompt of the engine's own (none should come while it is off): dismissed, never shown.
    static func dismissPasswordPrompt(_ prompt: [String: Any], tab: AnyObject) {
        guard let page: ACTab = ArdiaCore.cast(tab) else { return }
        NSLog("Kite: dismissed a Chromium password prompt (the engine's password manager should be off)")
        page.resolvePasswordPrompt?("dismiss", username: nil, password: nil)
    }

    /// A save-address or save-card prompt of the engine's own: dismissed.
    static func dismissAutofillPrompt(_ prompt: [String: Any], tab: AnyObject) {
        guard let page: ACTab = ArdiaCore.cast(tab), let id = (prompt["id"] as? NSNumber)?.intValue,
              prompt["closed"] as? Bool != true else { return }
        NSLog("Kite: dismissed a Chromium autofill prompt (the engine's autofill should be off)")
        page.resolveAutofillPrompt?(id, action: "dismiss")
    }
}

extension ChromiumWebView {
    /// Where the viewport of the frame showing `documentURL` starts in the page's viewport (CSS px), for a dropdown
    /// under a field in a frame (WebKit: AgentFrames.toMain). Through DevTools: the page's frame tree, the frame's
    /// owner element and its content box. nil when the frame can't be told apart from another with the same address.
    func frameOriginInPage(documentURL: URL?) async -> CGPoint? {
        guard let documentURL, let tree = try? await devTools("Page.getFrameTree", [:], timeout: 5)["frameTree"] as? [String: Any] else { return nil }
        let wanted = documentURL.absoluteString
        var matches: [String] = []
        var local: Set<String> = []   // frames this page's renderer has (another site's frame is a target of its own)
        func walk(_ node: [String: Any], top: Bool) {
            guard let frame = node["frame"] as? [String: Any], let id = frame["id"] as? String else { return }
            local.insert(id)
            if !top, let url = frame["url"] as? String, url + (frame["urlFragment"] as? String ?? "") == wanted || url == wanted {
                matches.append(id)
            }
            for child in node["childFrames"] as? [[String: Any]] ?? [] { walk(child, top: false) }
        }
        walk(tree, top: true)
        // A frame of another site (its own renderer): a target whose parent frame is one of this page's.
        if let targets = try? await devTools("Target.getTargets", [:], timeout: 5)["targetInfos"] as? [[String: Any]] {
            for target in targets where target["type"] as? String == "iframe" {
                guard let id = target["targetId"] as? String, let parent = target["parentFrameId"] as? String, local.contains(parent),
                      target["url"] as? String == wanted, !matches.contains(id) else { continue }
                matches.append(id)
            }
        }
        guard matches.count == 1,
              let owner = try? await devTools("DOM.getFrameOwner", ["frameId": matches[0]], timeout: 5),
              let node = owner["backendNodeId"] as? NSNumber,
              let box = try? await devTools("DOM.getBoxModel", ["backendNodeId": node], timeout: 5)["model"] as? [String: Any],
              let content = box["content"] as? [NSNumber], content.count >= 2 else { return nil }
        return CGPoint(x: content[0].doubleValue, y: content[1].doubleValue)
    }
}
