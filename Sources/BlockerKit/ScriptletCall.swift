import Foundation

/// A scriptlet call as filter lists write it: `site#%#//scriptlet('name', 'arg', …)`
/// (AdGuard's documented syntax: the name and each argument a string in single or double
/// quotes, separated by commas; a backslash escapes the quote character and itself).
/// Kite's own reader, for the checks BlockerKit makes on rule text: which scriptlet a rule
/// runs (trusted or not) and whether a downloaded call is clean. The arguments that reach
/// pages come from the converter's export (`AdvancedIndex`), which keeps only calls whose
/// name this reader reads the same way.
enum ScriptletCall {
    static let prefix = "//scriptlet("

    /// Whether a rule body is a scriptlet call (rather than raw JS).
    static func isCall(_ body: some StringProtocol) -> Bool { body.hasPrefix(prefix) }

    /// The name and arguments of `//scriptlet(…)`, or nil unless the whole body is a clean
    /// call: quoted strings with only spaces and commas between them (any number, also before
    /// the name: `//scriptlet(,'trusted-…')` runs `trusted-…`), and `)` last.
    static func parse(_ body: some StringProtocol) -> (name: String, args: [String])? {
        guard body.hasPrefix(prefix) else { return nil }
        let text = Substring(body).dropFirst(prefix.count)
        guard text.last == ")" else { return nil }
        let inner = Array(text.dropLast().unicodeScalars)
        var strings: [String] = []
        var index = 0
        while index < inner.count {
            let scalar = inner[index]
            if scalar == " " || scalar == "," { index += 1; continue }
            guard scalar == "'" || scalar == "\"" else { return nil }
            let quote = scalar
            var value = String.UnicodeScalarView()
            index += 1
            var closed = false
            while index < inner.count {
                let character = inner[index]
                if character == "\\", index + 1 < inner.count, inner[index + 1] == quote || inner[index + 1] == "\\" {
                    value.append(inner[index + 1])
                    index += 2
                    continue
                }
                if character == quote { closed = true; index += 1; break }
                value.append(character)
                index += 1
            }
            guard closed else { return nil }
            strings.append(String(value))
        }
        guard let name = strings.first, !name.isEmpty else { return nil }
        return (name, Array(strings.dropFirst()))
    }
}
