// Reads the page in front of an app from outside, through macOS accessibility, for a browser whose pages
// can't be scripted (Safari without "Allow JavaScript from Apple Events", which asks for a password).
//   axpage info <pid>                    {url, loaded, frame} of the front page
//   axpage link <pid> <url ending>       the middle of the first visible link to it, on screen
//   axpage button <pid> <regex> [press]  the middle of the first visible button or link whose text matches; press it
//   axpage wait <pid> <url part> <sec>   waits until the front page has that address and is loaded; prints when (Unix ms)
//   axpage bar <pid> <sec>              watches Safari's toolbar only (the page is not touched, so not slowed): prints when its
//                                       button went from "Stop loading" back to "Reload" (Unix ms). Start it before the click.
//   axpage text <pid>                    the page's texts, one per line
//   axpage labels <pid> <regex>         every text that matches, with its place (for "Ad" marks on in-feed ads)
//   axpage frames <pid>                  every frame in the page: address, title, position and size
// Build: swiftc -O axpage.swift -o axpage
import ApplicationServices
import Foundation

let a = CommandLine.arguments
guard a.count >= 3, let pid = pid_t(a[2]) else { FileHandle.standardError.write(Data("usage: axpage info|link|button|wait|text|frames <pid> ...\n".utf8)); exit(2) }
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 5)

func get(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ name: String) -> String {
    guard let v = get(e, name) else { return "" }
    if let s = v as? String { return s }
    if let u = v as? URL { return u.absoluteString }
    return ""
}
func kids(_ e: AXUIElement) -> [AXUIElement] { get(e, "AXChildren") as? [AXUIElement] ?? [] }
func frame(_ e: AXUIElement) -> CGRect {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = get(e, "AXPosition") { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = get(e, "AXSize") { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
/// The front window's page: the first (outermost) web area, breadth first.
func page() -> AXUIElement? {
    var queue: [AXUIElement] = []
    if let w = get(app, "AXFocusedWindow") ?? get(app, "AXMainWindow") { queue = [w as! AXUIElement] } else { queue = get(app, "AXWindows") as? [AXUIElement] ?? [] }
    var i = 0
    while i < queue.count, i < 4000 {
        let e = queue[i]; i += 1
        if str(e, "AXRole") == "AXWebArea" { return e }
        queue += kids(e)
    }
    return nil
}
func walk(_ e: AXUIElement, _ depth: Int = 0, _ visit: (AXUIElement, String) -> Bool) {
    if depth > 120 { return }
    for k in kids(e) where visit(k, str(k, "AXRole")) { walk(k, depth + 1, visit) }
}
func out(_ v: Any) { print(String(data: try! JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]), encoding: .utf8)!) }
func rect(_ r: CGRect) -> [Int] { [r.minX, r.minY, r.width, r.height].map { Int($0.rounded()) } }
func label(_ e: AXUIElement) -> String {
    for n in ["AXTitle", "AXDescription", "AXValue"] { let s = str(e, n).trimmingCharacters(in: .whitespacesAndNewlines); if !s.isEmpty { return s } }
    var t = ""
    walk(e) { k, role in if role == "AXStaticText" { t += str(k, "AXValue") + " " }; return true }
    return t.trimmingCharacters(in: .whitespacesAndNewlines)
}

if a[1] == "wait", a.count >= 5, let seconds = Double(a[4]) {
    let end = Date().addingTimeInterval(seconds)
    var area = page()
    while Date() < end {
        if area == nil || get(area!, "AXRole") == nil { area = page() }
        if let p = area {
            let u = str(p, "AXURL")
            if u.contains(a[3]) {
                if (get(p, "AXLoaded") as? Bool) == true { out(["at": Int(Date().timeIntervalSince1970 * 1000), "url": u]); exit(0) }
            } else { area = page() }
        }
        usleep(8_000)
    }
    exit(1)
}
if a[1] == "bar", a.count >= 4, let seconds = Double(a[3]) {
    var button: AXUIElement?
    func find(_ e: AXUIElement, _ d: Int) {
        for k in kids(e) where button == nil {
            let r = str(k, "AXRole")
            if str(k, "AXIdentifier") == "ReloadButton" { button = k; return }
            if d < 8, r != "AXWebArea", r != "AXScrollArea" { find(k, d + 1) }
        }
    }
    let end = Date().addingTimeInterval(seconds)
    while button == nil, Date() < end { for w in get(app, "AXWindows") as? [AXUIElement] ?? [] { find(w, 0) } }
    guard let b = button else { exit(1) }
    print("ready"); fflush(stdout)
    var started = 0
    while Date() < end {
        let stop = str(b, "AXDescription").hasPrefix("Stop"), now = Int(Date().timeIntervalSince1970 * 1000)
        if stop, started == 0 { started = now } else if !stop, started > 0 { out(["started": started, "at": now]); exit(0) }
        usleep(3_000)
    }
    exit(1)
}
guard let area = page() else { out(["error": "no page"]); exit(1) }
let port = frame(area)
switch a[1] {
case "info": out(["url": str(area, "AXURL"), "loaded": (get(area, "AXLoaded") as? Bool) ?? false, "frame": rect(port), "title": str(area, "AXTitle").isEmpty ? str(area, "AXDescription") : str(area, "AXTitle")])
case "link", "button":
    let wanted = a[3], re = try? NSRegularExpression(pattern: wanted, options: .caseInsensitive)
    var hit: AXUIElement?
    walk(area) { e, role in
        if hit != nil { return false }
        if a[1] == "link" { if role == "AXLink", str(e, "AXURL").hasSuffix(wanted), frame(e).width > 0 { hit = e; return false } }
        else if role == "AXButton" || role == "AXLink" {
            let l = label(e)
            if l.count < 60, re?.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) != nil, frame(e).width > 0 { hit = e; return false }
        }
        return true
    }
    guard let h = hit else { out(["error": "not found"]); exit(1) }
    let f = frame(h)
    if a.count > 4, a[4] == "press" { AXUIElementPerformAction(h, "AXPress" as CFString) }
    out(["spot": [Int(f.minX + min(f.width / 2, 40)), Int(f.midY)], "frame": rect(f), "text": label(h)])
case "text":
    walk(area) { e, role in if role == "AXStaticText" { print(str(e, "AXValue")) }; return true }
case "labels":
    let re = try! NSRegularExpression(pattern: a[3], options: .caseInsensitive)
    var hits: [[Any]] = []
    walk(area) { e, role in
        if role == "AXStaticText" { let t = str(e, "AXValue").trimmingCharacters(in: .whitespacesAndNewlines); if t.count < 40, re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil { hits.append([t, rect(frame(e))]) } }
        return true
    }
    out(hits)
case "frames":
    var all: [[String: Any]] = []
    walk(area) { e, role in
        if role == "AXWebArea" { all.append(["url": String(str(e, "AXURL").prefix(200)), "title": str(e, "AXTitle") + str(e, "AXDescription"), "frame": rect(frame(e))]) }
        return true
    }
    out(["url": str(area, "AXURL"), "frame": rect(port), "frames": all])
default: exit(2)
}
