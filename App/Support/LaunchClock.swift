import Darwin
import Foundation
import QuartzCore

/// Milliseconds since macOS started this process, for the launch times in app.log.
/// Each step is written once per launch.
@MainActor
enum LaunchClock {
    private static var written: Set<String> = []

    static func sinceProcessStart() -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_starttime
        return (Date().timeIntervalSince1970 - Double(t.tv_sec) - Double(t.tv_usec) / 1_000_000) * 1000
    }

    static func mark(_ step: String) {
        guard written.insert(step).inserted, let ms = sinceProcessStart() else { return }
        AppLog.write("launch: \(step) after \(Int(ms.rounded()))ms")
    }

    /// Marks the step once what is on screen now has really been drawn, not just asked for.
    static func markDrawn(_ step: String) {
        guard !written.contains(step) else { return }
        DispatchQueue.main.async {
            CATransaction.flush()
            mark(step)
        }
    }
}
