// Compiles a WebKit content rule list (JSON file) with WKContentRuleListStore into a folder and
// prints the compiled file's path, so dfabench can measure it.
//   swiftc -O compile.swift -o rulecompile && ./rulecompile <rules.json> <store dir> [identifier]
import Foundation
import WebKit

let args = CommandLine.arguments
guard args.count >= 3 else { FileHandle.standardError.write(Data("usage: rulecompile <rules.json> <store dir> [identifier]\n".utf8)); exit(2) }
let json = try String(contentsOfFile: args[1], encoding: .utf8)
let directory = URL(fileURLWithPath: args[2], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let identifier = args.count > 3 ? args[3] : URL(fileURLWithPath: args[1]).deletingPathExtension().lastPathComponent
let store = WKContentRuleListStore(url: directory)!
let start = Date()
store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
    if let error { FileHandle.standardError.write(Data("compile failed: \(error)\n".utf8)); exit(1) }
    print("\(directory.path)/ContentRuleList-\(identifier)\t\(String(format: "%.1f", Date().timeIntervalSince(start))) s")
    exit(0)
}
RunLoop.main.run()
