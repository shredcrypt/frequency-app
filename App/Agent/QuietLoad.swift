import AppKit
import Darwin
import IOKit.ps
import WebKit

/// Loads an invisible page on the Mac's low-power cores. Loading is nearly all a background page costs: a YouTube
/// page takes about 8 joules on the fast cores and 2 on the slow ones, and a few of those in two minutes are enough
/// for macOS to list Frequency under "Using Significant Energy". Only the loading is slowed: as soon as the page has
/// drawn itself (or after `most` seconds, or when you look at it) it gets the fast cores back, so every read, click
/// and time limit after that works as always.
@MainActor
final class QuietLoad {
    /// Never longer than this. A slow page then goes on at full speed.
    static let most: TimeInterval = 8
    /// A page that is still drawing by then is read as it is. (Its last seconds are at full speed.)
    static let longestWait: TimeInterval = 12
    /// While the screen is locked macOS keeps a page nobody sees on the slow cores whatever it is asked. Such a page gets this long.
    static let longestSlowWait: TimeInterval = 25

    /// When pages loaded at full speed in the last two minutes. macOS's own score is up to a minute old, so a quick
    /// row of pages would be over before it shows. Tidied when the next page loads; no timer.
    private static var fastLoads: [Date] = []
    static func noteFastLoad() { fastLoads = fastLoads.filter { $0.timeIntervalSinceNow > -120 } + [Date()] }
    static var recentFastLoads: Int { fastLoads.filter { $0.timeIntervalSinceNow > -120 }.count }

    /// Checks only (the test app): always or never, to compare the two.
    static var checkForced: Bool? = CommandLine.arguments.contains("--gentle-loads=on") ? true
        : CommandLine.arguments.contains("--gentle-loads=off") ? false : nil

    private weak var web: FrequencyWebView?
    private var slowed: Set<pid_t> = []
    private let began = Date()
    private var limit: Task<Void, Never>?
    private(set) var over = false

    init(_ web: FrequencyWebView) {
        self.web = web
        slowDown()
        limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.most))
            if !Task.isCancelled { self?.end("the time was up") }
        }
    }

    /// A page can get a new process when it moves to a site, so this runs again when the site answers.
    func slowDown() {
        if AgentJob.isInstagram(web?.url?.absoluteString ?? "") { return end("it went to Instagram") }
        guard !over, let pid = Self.process(of: web), !slowed.contains(pid) else { return }
        if PageSpeed.slowDown(pid, for: .loading) { slowed.insert(pid) }
        else { AppLog.write("energy: this page loads at full speed (macOS said no: \(errno))") }
    }

    /// Waits until the page has stopped working: under a fifth of the time busy, twice in a row. Many sites (YouTube) say
    /// "finished" first and draw their content after it, so what is read next must wait for that. Waiting for a turn is
    /// busy too: on a busy Mac (a build, a render) the slow cores hardly get to a page that still has everything to do.
    /// It only asks macOS about the page's process; nothing runs inside the page. Getting full speed back (time up, or you look at it) doesn't
    /// end this wait: the answer must be the same. `here`: the page is still this task's own.
    func settle(while here: () -> Bool) async {
        var calm = 0
        while here(), !Task.isCancelled, calm < 2, let pid = Self.process(of: web),
              Date().timeIntervalSince(began) < (Self.isSlow(pid) ? Self.longestSlowWait : Self.longestWait), let before = Self.busySeconds(pid) {
            let from = ContinuousClock.now
            try? await Task.sleep(for: .milliseconds(200))
            guard Self.process(of: web) == pid, let after = Self.busySeconds(pid) else { calm = 0; continue }
            let passed = Double((ContinuousClock.now - from) / .milliseconds(1)) / 1000
            // macOS counts the time a thread waits for its turn only once it gets one, so also ask whether one is waiting now.
            calm = (after - before) / passed < 0.2 && !Self.hasWork(pid) ? calm + 1 : 0
        }
        end("the page was ready", ready: true)
    }

    /// How long a process has had something to do so far: running, or waiting for a processor to be free.
    private static func busySeconds(_ pid: pid_t) -> Double? { times(pid).map { max($0.ready, $0.ran) } }

    /// Whether any of its threads runs or waits for its turn right now.
    private static func hasWork(_ pid: pid_t) -> Bool { taskInfo(pid).map { $0.pti_numrunning > 0 } ?? false }

    /// Whether macOS runs it on the low-power cores now, for us or for its own reasons: priority 4, and 31 otherwise.
    private static func isSlow(_ pid: pid_t) -> Bool { taskInfo(pid).map { $0.pti_priority <= 4 } ?? false }

    private static func taskInfo(_ pid: pid_t) -> proc_taskinfo? {
        var info = proc_taskinfo()
        return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size)) > 0 ? info : nil
    }

    /// `ran`: seconds of work so far. `ready`: the same plus the seconds it waited for a processor.
    static func times(_ pid: pid_t) -> (ran: Double, ready: Double)? {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard ok == 0 else { return nil }
        return (Double(info.ri_user_time + info.ri_system_time) * tick, Double(info.ri_runnable_time) * tick)
    }
    private static let tick: Double = {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        return Double(base.numer) / Double(base.denom) / 1e9
    }()

    /// Full speed again. Always called before the page goes away: macOS can keep its process for another page.
    func end(_ why: String, ready: Bool = false) {
        guard !over else { return }
        over = true
        limit?.cancel()
        // Not drawn yet: EnergyBudget must not keep it slow either, or it would be read before it is whole.
        if !ready { web?.loadsAtFullSpeed = true }
        for pid in slowed { PageSpeed.fullSpeed(pid, for: .loading) }
        AppLog.write("energy: gentle load ended after \(String(format: "%.1f", Date().timeIntervalSince(began))) s, \(why)")
    }

    /// WebKit's own name for it, so a new macOS may not have it.
    static func canFindProcess(of web: WKWebView) -> Bool { web.responds(to: NSSelectorFromString("_webProcessIdentifier")) }

    static func process(of web: WKWebView?) -> pid_t? {
        guard let web, canFindProcess(of: web),
              let pid = (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 else { return nil }
        return pid
    }

    /// Whether to load gently now. On the charger with little going on, speed wins.
    static func wanted() async -> Bool {
        if let forced = checkForced, AppHome.isTestApp(AppHome.bundleID) { return forced }
        let battery = IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())?.takeUnretainedValue() as String? == kIOPMBatteryPowerKey
        // Checks only: the hardest case, on the charger with macOS's score still at zero.
        if AppHome.isTestApp(AppHome.bundleID), CommandLine.arguments.contains("--as-if-charging") {
            let gentle = AgentJob.gentle(battery: false, lowPower: false, score: 0, fastLoads: recentFastLoads)
            AppLog.write("energy: as if charging, fastLoads=\(recentFastLoads) gentle=\(gentle)")
            return gentle
        }
        if EnergyBudget.shared.savesOnTasks { AppLog.write("energy: saving already, so this page loads gently"); return true }
        let low = ProcessInfo.processInfo.isLowPowerModeEnabled
        let bundle = AppHome.bundleID
        let score = await Task.detached(priority: .utility) { EnergyScore.now(bundle) }.value
        let gentle = AgentJob.gentle(battery: battery, lowPower: low, score: score, fastLoads: recentFastLoads)
        AppLog.write("energy: score=\(score.map { "\(Int($0))" } ?? "unknown") (macOS lists an app at \(Int(AgentJob.energyLabel))) fastLoads=\(recentFastLoads) battery=\(battery) lowPower=\(low) gentle=\(gentle)")
        return gentle
    }
}

/// The number behind "Using Significant Energy" in macOS's battery menu: the average of the last two minutes, asked
/// with the same call the menu itself makes. Nil when macOS doesn't answer (the call isn't an official one).
enum EnergyScore {
    private typealias Top = @convention(c) (Int32, Int32, Double) -> NSDictionary?
    private static let top: Top? = {
        guard let lib = dlopen("/usr/lib/libsystemstats.dylib", RTLD_LAZY), let f = dlsym(lib, "systemstats_get_top_coalitions") else { return nil }
        return unsafeBitCast(f, to: Top.self)
    }()

    static func now(_ bundleID: String) -> Double? {
        guard let r = top?(120, 60, 0), let ids = r["bundle_identifiers"] as? [String],
              let sums = r["energy_impacts"] as? [NSNumber], let secs = (r["report_duration"] as? NSNumber)?.doubleValue,
              ids.count == sums.count, secs > 0 else { return nil }
        return ids.firstIndex(of: bundleID).map { sums[$0].doubleValue / secs } ?? 0
    }
}
