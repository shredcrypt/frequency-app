import Foundation

// Pure decision code (compiled into FrequencyTests): what the always-on "background task" pill says,
// and the small in-memory history behind it. No windows, no web views, no clock of its own.

struct AgentStep: Equatable, Sendable {
    var at: Date
    var text: String
}

struct AgentJobRecord: Equatable, Identifiable, Sendable {
    enum Outcome: Equatable, Sendable {
        case running
        case done
        /// A short plain reason that reads right after the label: "needs the VPN", "couldn't find "Statistics"".
        case failed(String)
    }

    var id: Int
    /// "Fansly 1", "Profile 2", "Instagram 2".
    var label: String
    var host: String
    var started: Date
    var ended: Date?
    var outcome: Outcome
    var steps: [AgentStep]
    /// One plain line about the result, e.g. "4,120 characters read".
    var note: String?
    /// You pressed Pause; it waits for Done.
    var paused = false

    var isRunning: Bool { outcome == .running }
}

/// The last few background tasks, in memory only. Small on purpose: 5 tasks, 30 steps each.
struct AgentHistory: Equatable, Sendable {
    static let maxSteps = 30
    static let maxJobs = 5

    private(set) var jobs: [AgentJobRecord] = []
    private var nextID = 1

    /// Every task running right now, oldest first.
    var running: [AgentJobRecord] { jobs.filter(\.isRunning) }

    /// The newest running task, if any.
    var current: AgentJobRecord? { jobs.last(where: \.isRunning) }

    /// The newest running task, or else the one that ended last.
    var latest: AgentJobRecord? { current ?? lastFinished }

    /// The task that ended last.
    var lastFinished: AgentJobRecord? {
        jobs.filter { !$0.isRunning }.max { ($0.ended ?? $0.started, $0.id) < ($1.ended ?? $1.started, $1.id) }
    }

    @discardableResult
    mutating func begin(label: String, host: String, at now: Date) -> Int {
        let id = nextID
        nextID += 1
        jobs.append(AgentJobRecord(id: id, label: label, host: host, started: now, ended: nil,
                                   outcome: .running, steps: [], note: nil))
        trimJobs()
        return id
    }

    /// The running task with this id (no id = the newest running one).
    private func index(_ id: Int?) -> Int? {
        jobs.lastIndex { $0.isRunning && (id == nil || $0.id == id) }
    }

    /// Adds a step to a running task. The same text twice in a row is one step.
    mutating func step(_ text: String, at now: Date, id: Int? = nil) {
        guard let i = index(id), jobs[i].steps.last?.text != text else { return }
        jobs[i].steps.append(AgentStep(at: now, text: text))
        if jobs[i].steps.count > Self.maxSteps {
            jobs[i].steps.removeFirst(jobs[i].steps.count - Self.maxSteps)
        }
    }

    mutating func setPaused(_ paused: Bool, id: Int) {
        guard let i = index(id) else { return }
        jobs[i].paused = paused
    }

    /// Ends a running task. Does nothing when it is not running, so calling it twice is safe.
    mutating func finish(failure: String?, note: String?, at now: Date, id: Int? = nil) {
        guard let i = index(id) else { return }
        jobs[i].ended = now
        jobs[i].outcome = failure.map { .failed($0) } ?? .done
        jobs[i].note = note
        jobs[i].paused = false
        trimJobs()
    }

    /// A task that was refused before anything opened (VPN off, no such account).
    mutating func refused(label: String, host: String, reason: String, at now: Date) {
        let id = begin(label: label, host: host, at: now)
        step("Not opened: \(label) \(reason)", at: now, id: id)
        finish(failure: reason, note: nil, at: now, id: id)
    }

    private mutating func trimJobs() {
        // A running task is never dropped, however many finished after it started.
        while jobs.count > Self.maxJobs, let i = jobs.firstIndex(where: { !$0.isRunning }) { jobs.remove(at: i) }
    }
}

enum AgentSummary {
    enum Tone: Equatable { case running, idle, done, failed }

    struct Pill: Equatable {
        var text: String
        var tone: Tone
    }

    static let idleText = "No background task"

    /// Exactly what the pill shows.
    ///   running → the current step ("Fansly 1 · Statistics")
    ///   several running → "3 AI tasks running", "3 AI tasks · 1 paused"
    ///   paused → "Paused · Instagram 1"
    ///   nothing yet → "No background task"
    ///   finished → "Last: Fansly 1 read · 3 min ago"
    ///   failed → "Last task failed — Fansly 1 needs the VPN"
    static func pill(_ history: AgentHistory, now: Date) -> Pill {
        let running = history.running
        if running.count > 1 {
            let paused = running.filter(\.paused).count
            return Pill(text: "\(running.count) AI tasks" + (paused > 0 ? " · \(paused) paused" : " running"), tone: .running)
        }
        if let job = running.first {
            if job.paused { return Pill(text: "Paused · \(job.label)", tone: .running) }
            return Pill(text: job.steps.last?.text ?? "Starting \(job.label)…", tone: .running)
        }
        guard let job = history.latest else { return Pill(text: idleText, tone: .idle) }
        switch job.outcome {
        case .failed(let reason):
            return Pill(text: "Last task failed — \(job.label) \(reason)", tone: .failed)
        default:
            return Pill(text: "Last: \(job.label) read · \(relative(from: job.ended ?? job.started, to: now))", tone: .done)
        }
    }

    /// The paragraph in the hover preview and at the top of the window.
    static func headline(_ job: AgentJobRecord?, now: Date) -> String {
        guard let job else { return "Nothing has run yet. When your AI reads a page in the background, it shows here." }
        switch job.outcome {
        case .running:
            if job.paused { return "\(job.label) is paused. Nothing happens there until you press Done." }
            return job.steps.last?.text ?? "Starting \(job.label)…"
        case .done:
            var text = "\(job.label) was read \(relative(from: job.ended ?? job.started, to: now))."
            if let note = job.note, !note.isEmpty { text += " \(note)." }
            return text
        case .failed(let reason):
            return "\(job.label) \(reason). \(relative(from: job.ended ?? job.started, to: now))."
        }
    }

    /// "just now", "3 min ago", "2 h ago", "yesterday", "4 d ago". Calm and coarse, so it can refresh every 30 s.
    static func relative(from then: Date, to now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(then))
        if seconds < 45 { return "just now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(max(1, minutes)) min ago" }
        let hours = Int(seconds / 3600)
        if hours < 24 { return "\(hours) h ago" }
        let days = Int(seconds / 86400)
        if days < 2 { return "yesterday" }
        return "\(days) d ago"
    }

    /// "14:03:07" style time for a step row (the caller supplies the formatter's output; this keeps the
    /// seconds-since-start fallback testable).
    static func elapsed(from start: Date, to at: Date) -> String {
        let s = max(0, Int(at.timeIntervalSince(start)))
        return s < 60 ? "+\(s)s" : "+\(s / 60)m \(s % 60)s"
    }
}
