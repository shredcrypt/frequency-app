import AppKit
import CoreGraphics
// watchdog <seconds>: if the TEST app (never Frequency itself) puts any window where a display can
// show it, the test app is stopped at once and this prints what it saw.
let seconds = Double(CommandLine.arguments.dropFirst().first ?? "200") ?? 200
let end = Date().addingTimeInterval(seconds)
var displays = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
CGGetActiveDisplayList(16, &displays, &n)
let screens = displays.prefix(Int(n)).map { CGDisplayBounds($0) }
while Date() < end {
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list where (w[kCGWindowOwnerName as String] as? String) == "FrequencyTest" {
        guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
              (w[kCGWindowIsOnscreen as String] as? Bool) == true, r.width > 20, r.height > 20,
              screens.contains(where: { $0.intersects(r) }), let pid = w[kCGWindowOwnerPID as String] as? Int32 else { continue }
        kill(pid, SIGKILL)
        print("WATCHDOG: stopped the test app, it showed a window at \(r) layer=\(w[kCGWindowLayer as String] ?? "?")")
        exit(3)
    }
    usleep(40_000)
}
print("watchdog: no test-app window was ever on a display")
