import AppKit
import Darwin
import WebKit

/// Who asked for a page's process to run on the low-power cores. It gets full speed back once nobody does.
@MainActor
enum PageSpeed {
    enum Reason { case loading, budget }
    private static var slow: [pid_t: Set<Reason>] = [:]

    /// False when macOS refuses (errno says why).
    static func slowDown(_ pid: pid_t, for reason: Reason) -> Bool {
        guard setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG) == 0 else { return false }
        slow[pid, default: []].insert(reason)
        return true
    }

    static func fullSpeed(_ pid: pid_t, for reason: Reason) {
        guard slow[pid]?.remove(reason) != nil, slow[pid]?.isEmpty == true else { return }
        slow[pid] = nil
        // The page's process may have ended, and macOS gives its number to others.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).contains("WebKit.WebContent") else { return }
        setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0)
    }

    static func slowed(for reason: Reason) -> [pid_t] { slow.filter { $0.value.contains(reason) }.map(\.key) }
}

/// Keeps Frequency off the battery menu's "Using Significant Energy" list. Most of that energy is web pages working on the
/// fast cores; the low-power cores do the same work for less than half of it. So when the last minutes were heavy, the
/// pages of background tasks move there first, and new background reads wait their turn. If that isn't enough your own
/// tabs follow, and the page you click, type in or switch to gets a second at full speed while there is room. After a
/// calm spell all of them are back at full speed. Looks every two seconds, or every half second while pages are slowed.
/// What it can't slow (Frequency itself, drawing, downloads) is about a third, so minutes of non-stop heavy browsing can
/// still reach the list.
@MainActor
final class EnergyBudget {
    static let shared = EnergyBudget()
    /// Other checks in the test app time their pages, so those run without it.
    static let on: Bool = !AppHome.isTestApp(AppHome.bundleID) || CommandLine.arguments.contains("--energy-budget") || always
        || !CommandLine.arguments.contains { $0.hasPrefix("--check") }

    /// Checks only: pages are slow all the time.
    private static func flag(_ f: String) -> Bool { AppHome.isTestApp(AppHome.bundleID) && CommandLine.arguments.contains(f) }
    private static let always = AppHome.isTestApp(AppHome.bundleID) && CommandLine.arguments.contains("--energy-saving")

    static let hurryTime: TimeInterval = 1

    private let pages = NSHashTable<FrequencyWebView>.weakObjects()
    private var timer: Timer?
    private var forecast = EnergyForecast()
    private var saving = EnergyForecast.Saving.nothing
    private var everyHalfSecond = false
    private var savingSince: TimeInterval = 0
    /// A slowed page hardly got a turn, and the Mac is still full.
    private var crowded = false
    private var saidCrowded = false
    private var saidNo = false
    private var unknown = false
    private var cores: (idle: Double, all: Double) = (0, 0)
    private var work: [pid_t: (ran: Double, ready: Double, at: TimeInterval)] = [:]

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func add(_ page: FrequencyWebView) {
        guard Self.on else { return }
        pages.add(page)
        guard timer == nil, !unknown else { return }
        guard QuietLoad.canFindProcess(of: page) else {
            unknown = true
            AppLog.write("energy: this macOS doesn't say which process a page runs in, so pages always run at full speed")
            return
        }
        guard EnergyMeter.joules() != nil else {
            unknown = true
            AppLog.write("energy: macOS doesn't say how much Frequency uses, so pages always run at full speed")
            return
        }
        look()
        schedule()
    }

    private func schedule() {
        timer?.invalidate()
        let t = Timer(timeInterval: everyHalfSecond ? 0.5 : 2, repeats: true) { _ in MainActor.assumeIsolated { EnergyBudget.shared.look() } }
        t.tolerance = everyHalfSecond ? 0.1 : 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// You clicked, typed in or switched to this page: full speed for a second, if there is room for it.
    func hurry(_ page: FrequencyWebView) {
        guard page.use == .yours else { return }
        page.hurryUntil = Self.now + Self.hurryTime
        if saving == .everything { setSpeeds() }
    }

    /// Who uses a page, or what for, changed.
    func pagesChanged() {
        if saving != .nothing { setSpeeds() }
    }

    /// Background pages are being slowed now, so a new one starts that way too.
    var savesOnTasks: Bool { saving != .nothing }

    /// Checks only: seconds spent saving, and of those at full speed because the Mac was busy.
    var summary: String { String(format: "saving %.0f s, of which a busy Mac %.0f s", savedFor, crowdedFor) }
    private var savedFor = 0.0, crowdedFor = 0.0, lastLook = 0.0

    private func look() {
        guard let joules = EnergyMeter.joules() else { return }
        let now = Self.now
        if saving == .everything { savedFor += now - lastLook; if crowded { crowdedFor += now - lastLook } }
        lastLook = now
        forecast.add(joules, at: now)
        let was = saving
        saving = Self.always ? .everything : forecast.saving(was: was)
        if saving == .everything, was != .everything {
            savingSince = now
            AppLog.write(String(format: "energy: pages go to the low-power cores (used %.0f J in two minutes, heading for %.0f; macOS lists an app at %.0f)",
                                forecast.used, forecast.worst, EnergyForecast.limit))
        } else if was == .everything, saving != .everything {
            AppLog.write(String(format: "energy: your pages are back at full speed after %.0f s (used %.0f J in two minutes)", now - savingSince, forecast.used))
        }
        if saving == .nothing { crowded = false }
        let slowed = !PageSpeed.slowed(for: .budget).isEmpty
        if slowed || crowded { noticeCrowd(now) } else { work = [:]; cores = (0, 0); saidCrowded = false }
        setSpeeds()
        // Also while the only slowed page has its second at full speed, or that second would last two.
        let often = crowded || !PageSpeed.slowed(for: .budget).isEmpty
            || saving == .everything && pages.allObjects.contains { $0.hurryUntil > now }
        if often != everyHalfSecond { everyHalfSecond = often; schedule() }
        if saving == .nothing, !often, pages.allObjects.isEmpty { timer?.invalidate(); timer = nil }
    }

    /// Whether a background read that has been in line this long should wait a bit more before it opens its page.
    func holds(waited: TimeInterval) -> Bool {
        if Self.flag("--energy-full") { return waited < EnergyForecast.longestHold }
        return timer != nil && !Self.always && forecast.holds(waited: waited)
    }

    /// A slowed page that waits for its turn instead of working.
    private func noticeCrowd(_ now: TimeInterval) {
        var seen: [pid_t: (ran: Double, ready: Double, at: TimeInterval)] = [:]
        let was = cores
        cores = Self.coreTime() ?? (0, 0)
        let idle = was.all > 0 && cores.all > was.all ? (cores.idle - was.idle) / (cores.all - was.all) : 1
        if idle > EnergyForecast.roomAgain { crowded = false }
        for pid in PageSpeed.slowed(for: .budget) {
            guard let t = QuietLoad.times(pid) else { continue }
            seen[pid] = (t.ran, t.ready, now)
            guard let was = work[pid] else { continue }
            let ran = t.ran - was.ran
            guard EnergyForecast.starved(waited: t.ready - was.ready - ran, worked: ran, passed: now - was.at, idle: idle) else { continue }
            crowded = !Self.flag("--no-crowd")
            if !saidCrowded { AppLog.write("energy: the Mac is busy and a slowed page hardly got a turn, so pages in use have full speed until it isn't") }
            saidCrowded = true
        }
        work = seen
    }

    /// What all processor cores did since the Mac started, in ticks.
    private static func coreTime() -> (idle: Double, all: Double)? {
        var load = host_cpu_load_info()
        var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &size) }
        }
        guard ok == KERN_SUCCESS else { return nil }
        let t = load.cpu_ticks // user, system, idle, nice
        return (Double(t.2), Double(t.0) + Double(t.1) + Double(t.2) + Double(t.3))
    }
    private static let host = mach_host_self()

    private func setSpeeds() {
        let now = Self.now, room = forecast.mayHurry
        // Pages can share a process: one that needs full speed is enough.
        var fast: [pid_t: Bool] = [:]
        for page in pages.allObjects {
            guard let pid = QuietLoad.process(of: page) else { continue }
            fast[pid] = fast[pid] == true || atFullSpeed(page, now, room)
        }
        // A page's old process, kept by WebKit for later.
        for pid in PageSpeed.slowed(for: .budget) where fast[pid] == nil { PageSpeed.fullSpeed(pid, for: .budget) }
        for (pid, fast) in fast {
            if fast { PageSpeed.fullSpeed(pid, for: .budget); continue }
            // ESRCH: that page's process just ended.
            if !PageSpeed.slowDown(pid, for: .budget), errno != ESRCH, !saidNo {
                saidNo = true
                AppLog.write("energy: a page stays at full speed (macOS said no: \(errno))")
            }
        }
    }

    private func atFullSpeed(_ page: FrequencyWebView, _ now: TimeInterval, _ room: Bool) -> Bool {
        if saving == .nothing || page.needsFullSpeed { return true }
        if page.use == .taskReads { return crowded }
        if saving != .everything { return true }
        // Sound from a page that isn't on screen must not stutter on a busy Mac either.
        if crowded, page.isOnScreen || page.playsSound { return true }
        return page.isOnScreen && room && page.hurryUntil > now && !Self.flag("--no-hurry")
    }
}
