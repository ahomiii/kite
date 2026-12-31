// Real pointer input for the link test (bench.mjs links):
//   mouse glide x0 y0 x1 y1 ms   moves the pointer like a hand would (eased, 120 steps a second)
//   mouse click x y              presses and releases there; prints the press time (Unix ms)
//   mouse wheel x y points       turns the wheel over that point (negative: towards the end of the page)
// Build: swiftc -O mouse.swift -o mouse
import CoreGraphics
import Foundation

let a = CommandLine.arguments
func post(_ type: CGEventType, _ p: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
}
if a.count >= 7, a[1] == "glide", let x0 = Double(a[2]), let y0 = Double(a[3]), let x1 = Double(a[4]), let y1 = Double(a[5]), let ms = Double(a[6]) {
    let steps = max(2, Int(ms / 1000 * 120))
    for i in 0...steps {
        let u = Double(i) / Double(steps), e = u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
        post(.mouseMoved, CGPoint(x: x0 + (x1 - x0) * e, y: y0 + (y1 - y0) * e))
        usleep(UInt32(1_000_000 / 120))
    }
} else if a.count >= 4, a[1] == "click", let x = Double(a[2]), let y = Double(a[3]) {
    let p = CGPoint(x: x, y: y)
    let t = Date().timeIntervalSince1970 * 1000
    post(.leftMouseDown, p)
    usleep(70_000)
    post(.leftMouseUp, p)
    print(Int(t))
} else if a.count >= 5, a[1] == "wheel", let x = Double(a[2]), let y = Double(a[3]), let points = Int32(a[4]) {
    post(.mouseMoved, CGPoint(x: x, y: y))
    usleep(20_000)
    CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: points, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
} else {
    FileHandle.standardError.write(Data("usage: mouse glide x0 y0 x1 y1 ms | mouse click x y | mouse wheel x y points\n".utf8))
    exit(2)
}
