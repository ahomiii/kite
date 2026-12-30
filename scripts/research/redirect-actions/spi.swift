import Foundation
import WebKit
import ObjectiveC
func methods(_ cls: AnyClass, _ filter: (String) -> Bool) -> [String] {
    var out: [String] = []
    var count: UInt32 = 0
    if let list = class_copyMethodList(cls, &count) { for i in 0..<Int(count) { let n = NSStringFromSelector(method_getName(list[i])); if filter(n) { out.append(n) } }; free(list) }
    if let meta = object_getClass(cls), let list = class_copyMethodList(meta, &count) { for i in 0..<Int(count) { let n = NSStringFromSelector(method_getName(list[i])); if filter(n) { out.append("+" + n) } }; free(list) }
    return out.sorted()
}
_ = WKWebView.self; _ = WKContentRuleListStore.default()
let re = try! NSRegularExpression(pattern: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : ".", options: [.caseInsensitive])
for name in CommandLine.arguments[1].split(separator: ",") {
    guard let cls = NSClassFromString(String(name)) else { print("no class \(name)"); continue }
    print("== \(name)")
    for m in methods(cls, { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) { print("  " + m) }
}
