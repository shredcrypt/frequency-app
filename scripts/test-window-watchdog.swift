import AppKit
import CoreGraphics
// watchdog <seconds>: if the TEST app (never Frequency itself) puts any window where a display can
// show it, the test app is stopped at once and this prints what it saw. A fully see-through window
// (every background page is one) doesn't count. "watchdog 20 --see-through" counts those too and stops
// nothing: it proves that the watchdog really sees the test app. It goes by the program's path: the
// name macOS gives a window's owner has a space in it, so nothing was ever caught.
let seeThrough = CommandLine.arguments.contains("--see-through")
func isTestApp(_ pid: Int32) -> Bool {
    var path = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &path, 4096) > 0 && String(cString: path).hasSuffix("/FrequencyTest.app/Contents/MacOS/FrequencyTest")
}
let seconds = Double(CommandLine.arguments.dropFirst().first ?? "200") ?? 200
let end = Date().addingTimeInterval(seconds)
var displays = [CGDirectDisplayID](repeating: 0, count: 16); var n: UInt32 = 0
CGGetActiveDisplayList(16, &displays, &n)
let screens = displays.prefix(Int(n)).map { CGDisplayBounds($0) }
while Date() < end {
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
              (w[kCGWindowIsOnscreen as String] as? Bool) == true, r.width > 20, r.height > 20,
              seeThrough || (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              screens.contains(where: { $0.intersects(r) }), let pid = w[kCGWindowOwnerPID as String] as? Int32, isTestApp(pid) else { continue }
        if seeThrough { print("watchdog: sees the test app (\(w[kCGWindowOwnerName as String] ?? "?"))"); exit(0) }
        kill(pid, SIGKILL)
        print("WATCHDOG: stopped the test app, it showed a window at \(r) layer=\(w[kCGWindowLayer as String] ?? "?")")
        exit(3)
    }
    usleep(40_000)
}
print("watchdog: no test-app window was ever on a display")
