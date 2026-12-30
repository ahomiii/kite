// Sync marker for the launch recordings. Shows a small black square in the bottom-left corner of
// the screen; after <delay> seconds it turns white and, in the same instant, runs /usr/bin/open
// with the remaining arguments. The recording is later cut on the first white frame, so the
// burned-in timer starts within one frame (1/60 s) of the launch.
//   marker <delay seconds> <hold seconds> <open arguments...>      prints: t0 <epoch seconds>
// Build: swiftc -O marker.swift -o marker
import AppKit

let args = CommandLine.arguments
guard args.count >= 4, let delay = Double(args[1]), let hold = Double(args[2]) else {
    FileHandle.standardError.write(Data("usage: marker <delay> <hold> <open arguments...>\n".utf8)); exit(2)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let size: CGFloat = 28
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size, height: size), styleMask: .borderless, backing: .buffered, defer: false)
window.level = .screenSaver
window.backgroundColor = .black
window.isOpaque = true
window.hasShadow = false
window.ignoresMouseEvents = true
window.collectionBehavior = [.canJoinAllSpaces, .stationary]
window.orderFrontRegardless()
DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
    window.backgroundColor = .white
    window.displayIfNeeded()
    CATransaction.flush()
    var tv = timeval(); gettimeofday(&tv, nil)
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = Array(args[3...])
    try? open.run()
    print(String(format: "t0 %.6f", Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6))
    fflush(stdout)
    DispatchQueue.main.asyncAfter(deadline: .now() + hold) { exit(0) }
}
app.run()
