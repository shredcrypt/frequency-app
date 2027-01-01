import Darwin
import Foundation

/// How much energy Frequency and all its web pages have used so far, straight from macOS's own counters. The battery
/// menu's "Using Significant Energy" list averages the same numbers, but tells them up to a minute late; this is now.
enum EnergyMeter {
    private typealias Info = @convention(c) (UInt64, UnsafeMutableRawPointer, Int) -> Int32
    private static let info: Info? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "coalition_info_resource_usage")
        .map { unsafeBitCast($0, to: Info.self) }
    private static let group: UInt64? = {
        var ids = [UInt64](repeating: 0, count: 8)
        return proc_pidinfo(getpid(), 20, 0, &ids, 40) >= 8 && ids[0] > 0 ? ids[0] : nil // PROC_PIDCOALITIONINFO
    }()

    /// Joules since the app was opened: processor and graphics. Nil when macOS doesn't tell (the call isn't an official one).
    static func joules() -> Double? {
        guard let info, let group else { return nil }
        var v = [UInt64](repeating: 0, count: 128)
        guard info(group, &v, 1024) == 0, v[11] > 0 else { return nil }
        return Double(v[11] &+ v[41]) / 1e9
    }

    /// Processor joules one process has used since it began.
    static func joules(of pid: pid_t) -> Double {
        var info = rusage_info_v6()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        return ok == 0 ? Double(info.ri_energy_nj) / 1e9 : 0
    }
}
