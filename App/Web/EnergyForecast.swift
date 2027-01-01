import Foundation

/// Tells ahead of time whether macOS is about to list Frequency under "Using Significant Energy". It lists an app that
/// uses more than 0.5 watts on average over two minutes: 60 joules. What counts is every two minutes that are still to
/// end, so this looks ahead: what has been used already, plus what calm pages will go on using until then.
struct EnergyForecast {
    static let window: TimeInterval = 120
    /// 500 milliwatts for two minutes.
    static let limit = 60.0
    /// Watts Frequency uses while someone browses hard with every page on the low-power cores (measured 1 Jan 2027).
    static let savingWatts = 0.28

    /// What saves energy. Background tasks come first: nobody is looking at those.
    enum Saving: Int { case nothing, tasks, everything }
    /// From here on the pages of background tasks stay on the low-power cores, and back to full speed below the second.
    static let tasksFrom = 36.0, tasksBelow = 35.0
    /// The same for every page, yours too. The first is about 12 joules in one go, like opening one or two heavy pages.
    static let allFrom = 46.0, allBelow = 42.0
    /// From here on a background read waits in line before it opens its page, but never longer than `longestHold`.
    static let holdFrom = 46.0
    static let longestHold: TimeInterval = 60
    /// Up to here the page you click, type in or switch to still gets a second at full speed.
    static let hurryBelow = 54.0

    /// How long a page you gave files of this size keeps full speed: long enough to send them on a slow connection. A screenshot
    /// in a chat must not keep that chat at full speed for the rest of the day.
    static func fileTime(bytes: Int) -> TimeInterval { bytes < bigFile ? 20 * 60 : 3 * 3600 }
    static let bigFile = 20_000_000

    /// A busy Mac has cores to spare again when this part of them does nothing.
    static let roomAgain = 0.2

    private var samples: [(at: TimeInterval, joules: Double)] = []

    /// `joules`: all used since the app was opened.
    mutating func add(_ joules: Double, at now: TimeInterval) {
        if let last = samples.last, joules < last.joules || now < last.at { samples = [] } // counter or clock started over
        samples.append((now, joules))
        // One sample from before the two minutes stays, or the first seconds of them would be missing.
        while samples.count > 1, samples[1].at <= now - Self.window { samples.removeFirst() }
    }

    /// Joules used in the last two minutes.
    var used: Double {
        guard samples.count > 1, let last = samples.last else { return 0 }
        // The first sample can be hours old (no page was open): only its part within the two minutes counts.
        let a = samples[0], b = samples[1], before = max(0, last.at - Self.window - a.at)
        return last.joules - a.joules - (b.at > a.at ? (b.joules - a.joules) * before / (b.at - a.at) : 0)
    }

    /// The most that any two minutes ending between now and two minutes from now will add up to, with pages saving energy.
    var worst: Double {
        guard let last = samples.last else { return 0 }
        return samples.reduce(0) { most, from in
            max(most, last.joules - from.joules + Self.savingWatts * min(Self.window, from.at + Self.window - last.at))
        }
    }

    /// What should save energy now. `was`: what does already.
    func saving(was: Saving) -> Saving {
        if worst >= (was == .everything ? Self.allBelow : Self.allFrom) { return .everything }
        return worst >= (was == .nothing ? Self.tasksFrom : Self.tasksBelow) ? .tasks : .nothing
    }
    /// Whether a background read that has waited this long should wait a bit more.
    func holds(waited: TimeInterval) -> Bool { worst >= Self.holdFrom && waited < Self.longestHold }
    var mayHurry: Bool { worst < Self.hurryBelow }

    /// A low-power page on a busy Mac (a build, a render) hardly gets a turn: it waits more than it works. At full speed it
    /// shares the fast cores with the rest then, and costs little. On a Mac with cores to spare (`idle`: the part of them
    /// doing nothing) waiting only means many slowed pages at once, and full speed would be dear. Seconds within `passed`.
    static func starved(waited: Double, worked: Double, passed: Double, idle: Double) -> Bool {
        passed > 0 && idle < 0.15 && waited > passed / 4 && waited > worked
    }
}
