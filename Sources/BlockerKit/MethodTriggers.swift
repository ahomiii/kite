import Foundation

/// WebKit bug (seen on macOS 27.2, fixed on WebKit trunk in 40954e2bf1): a rule whose trigger
/// has `request-method` together with a page condition (`if-domain`, `if-top-url`,
/// `if-frame-url` and their `unless-` forms) never applies. For an exception
/// (`ignore-previous-rules`) that means the request it should let through stays blocked.
/// Until the fix ships, such exceptions lose their `request-method`: they then allow the
/// same address for every method, which is broader but never blocks more. Block rules of
/// that shape are left as they are (without the method they would block too much).
/// Remove this, and its call in `NativeRuleLists`, once the system WebKit has the fix.
public enum MethodTriggers {
    private static let methodKey = Data("\"request-method\"".utf8)
    private static let exceptionKey = Data("\"ignore-previous-rules\"".utf8)
    private static let conditions = ["if-domain", "unless-domain", "if-top-url", "unless-top-url", "if-frame-url", "unless-frame-url"]

    /// The list with `request-method` taken out of the affected exceptions; the other
    /// rules keep their exact bytes. Returns the input when there is nothing to change.
    public static func rewrite(_ json: Data) throws -> (json: Data, rewritten: Int) {
        let fixed = try RuleBuilder.replacingEntries(json, containing: methodKey) { entry in
            entry.range(of: exceptionKey) == nil ? nil : withoutMethod(entry)
        }
        return (fixed.json, fixed.replaced)
    }

    private static func withoutMethod(_ entry: Data) -> Data? {
        guard var rule = (try? JSONSerialization.jsonObject(with: entry)) as? [String: Any],
              var trigger = rule["trigger"] as? [String: Any],
              (rule["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules",
              trigger["request-method"] != nil,
              conditions.contains(where: { trigger[$0] != nil }) else { return nil }
        trigger["request-method"] = nil
        rule["trigger"] = trigger
        return try? JSONSerialization.data(withJSONObject: rule, options: [.withoutEscapingSlashes])
    }
}
