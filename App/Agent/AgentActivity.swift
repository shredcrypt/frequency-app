import AppKit
import WebKit

/// One background task while it runs: its invisible page, and the "your turn" wait if it has one.
@MainActor
@Observable
final class AgentTask: Identifiable {
    let id: Int
    /// "Instagram 1", "Profile 2".
    let label: String
    /// Which sign-in it uses. Pausing works on this: every task with the same lane stops together.
    let lane: String
    /// The page being read right now. The task window borrows its web view.
    fileprivate(set) var page: AgentPage?
    /// Changes when a page appears or goes away, so the window can re-attach.
    private(set) var pageVersion = 0
    /// Set while the task is stopped, waiting for the person to do something on the live page.
    private(set) var handoff: AgentHandoff?
    /// Your note, for a task that was running when you pressed Done. It ends there.
    @ObservationIgnored var pendingNote: AgentNote?
    /// One follow or message you pressed Send for. No AI waits for its answer, so a note is kept for the next ask.
    @ObservationIgnored var fromSendButton = false

    fileprivate init(id: Int, label: String, lane: String) {
        self.id = id; self.label = label; self.lane = lane
    }

    func setPage(_ page: AgentPage?) {
        self.page = page
        pageVersion += 1
    }

    func setHandoff(_ value: AgentHandoff?) { handoff = value }
    func update(_ line: String) { AgentActivity.shared.step(line, task: id) }
}

/// You pressed Pause for one sign-in. Nothing runs there until Done. The note goes to the AI.
@MainActor
@Observable
final class AgentPause: Identifiable {
    let lane: String
    let label: String
    var note = ""
    let pictures = AgentNotePictures()
    nonisolated var id: String { lane }
    init(lane: String, label: String) { self.lane = lane; self.label = label }
}

/// What the background task badge, pill, previews and window show.
/// `tasks` are running now; `history` keeps the last few, with one small picture each.
@MainActor
@Observable
final class AgentActivity {
    static let shared = AgentActivity()
    private(set) var tasks: [AgentTask] = []
    private(set) var history = AgentHistory()
    /// Sign-ins you paused, by lane. Kept across a restart, so a pause only ever ends with Done.
    private(set) var pauses: [String: AgentPause] = [:]
    /// Lanes a task used in the last two minutes: the Pause bar stays put between two quick tasks.
    private(set) var recentLanes: Set<String> = []
    /// The task picked in the window. Nil = the newest.
    var selectedID: Int?

    @ObservationIgnored private var notes: [String: AgentNote] = [:]
    @ObservationIgnored private var laneUses: [String: Int] = [:]
    @ObservationIgnored private var demo: AgentTask?
    /// Final page of each remembered task, as a small JPEG (about 40 KB, at most five).
    private var snapshots: [Int: Data] = [:]
    private static let savedKey = "agent.pauses"

    init() {
        for (lane, label) in UserDefaults.standard.dictionary(forKey: Self.savedKey) as? [String: String] ?? [:] {
            pauses[lane] = AgentPause(lane: lane, label: label)
        }
    }

    var isRunning: Bool { !tasks.isEmpty }
    /// The task the window and the pill's preview show.
    var shown: AgentTask? { tasks.first { $0.id == selectedID } ?? tasks.last }
    var livePage: AgentPage? { shown?.page }
    /// Any task waiting for the person (the first one asked).
    var handoff: AgentHandoff? { tasks.lazy.compactMap(\.handoff).first }
    func handoff(inTab id: String) -> AgentHandoff? { tasks.lazy.compactMap(\.handoff).first { $0.tabID == id } }
    func ownsPage(_ web: WKWebView) -> Bool { tasks.contains { $0.page?.web === web && $0.page?.adopted != true } }
    var lastSnapshot: Data? { history.latest.flatMap { snapshots[$0.id] } }

    func begin(label: String, host: String, lane: String) -> AgentTask {
        let id = history.begin(label: label, host: host, at: Date())
        let task = AgentTask(id: id, label: label, lane: lane)
        tasks.append(task)
        recentLanes.insert(lane)
        laneUses[lane, default: 0] += 1
        trimSnapshots()
        return task
    }

    fileprivate func step(_ line: String, task id: Int) { history.step(line, at: Date(), id: id) }
    func setPaused(_ paused: Bool, task: AgentTask) { history.setPaused(paused, id: task.id) }

    func finish(_ task: AgentTask, failure: String?, note: String?, snapshot: Data? = nil) {
        history.finish(failure: failure, note: note, at: Date(), id: task.id)
        snapshots[task.id] = snapshot
        tasks.removeAll { $0 === task }
        if selectedID == task.id { selectedID = nil }
        trimSnapshots()
        let lane = task.lane
        let use = laneUses[lane] ?? 0
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard let self, self.laneUses[lane] == use, !self.tasks.contains(where: { $0.lane == lane }) else { return }
            self.recentLanes.remove(lane)
        }
    }

    /// Refused before anything opened (VPN off, no such account). Still shows in the pill.
    func refused(label: String, host: String, reason: String) {
        history.refused(label: label, host: host, reason: reason, at: Date())
        trimSnapshots()
    }

    private func trimSnapshots() {
        let kept = Set(history.jobs.map(\.id))
        snapshots = snapshots.filter { kept.contains($0.key) }
    }

    // MARK: Pause

    func pause(lane: String, label: String) {
        guard pauses[lane] == nil else { return }
        pauses[lane] = AgentPause(lane: lane, label: label)
        savePauses()
        AgentOutbox.shared.withdraw(lane: lane)
        AppLog.write("agent: you paused \(label)")
    }

    /// The account was removed: no pause or note is left behind.
    func forget(lane: String) {
        notes[lane] = nil
        if pauses.removeValue(forKey: lane) != nil { savePauses() }
    }

    /// Done. With a note, the task that was stopped ends there and the AI gets the note first.
    func resume(lane: String) {
        guard let p = pauses.removeValue(forKey: lane) else { return }
        let note = AgentNote(text: p.note.trimmingCharacters(in: .whitespacesAndNewlines), pictures: p.pictures.files.map(\.path))
        let hasNote = note != AgentNote()
        if hasNote {
            let stopped = tasks.filter { $0.lane == lane && !$0.fromSendButton }
            if stopped.isEmpty { notes[lane] = note }   // nothing running: the next ask gets it
            for t in stopped { t.pendingNote = note }
        }
        savePauses()
        AppLog.write("agent: you pressed Done on \(p.label) note=\(hasNote) pictures=\(note.pictures.count)")
    }

    /// The note left for this lane, once.
    func takeNote(lane: String) -> AgentNote? { notes.removeValue(forKey: lane) }

    private func savePauses() {
        UserDefaults.standard.set(pauses.mapValues(\.label), forKey: Self.savedKey)
    }

    /// Checks only: shows a made-up running task without opening a page.
    func update(_ line: String?) {
        guard let line else {
            if let demo { finish(demo, failure: nil, note: nil) }
            demo = nil
            return
        }
        if demo == nil { demo = begin(label: "Background task", host: "", lane: "demo") }
        demo?.update(line)
    }
}
