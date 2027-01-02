import AppKit
import WebKit

/// Why a task ended before its last step.
enum AgentStop: Error {
    /// You paused it, wrote a note and pressed Done.
    case note(AgentNote)
    case callerGone
    /// An outbox item that was paused before anything was pressed: it goes back behind the Send button.
    case putBack
    /// The profile's isolated VPN tunnel stopped, changed IP, or collided mid-run.
    case tunnelBlocked(String)
    /// Switched off in Settings → AI on Websites while it was running.
    case switchedOff(String)
}

/// One "your turn" moment: the message shown, the note typed back, and the wait for Done.
@MainActor
@Observable
final class AgentHandoff {
    enum Outcome: String { case done, closed, timedOut }

    let id = UUID()
    let message: String
    var note = ""
    /// Screenshots pasted into the note box. They go back with the note.
    let pictures = AgentNotePictures()
    /// Profile 3: the real browser tab the person finishes the step in (nil = the "Your turn" window).
    var tabID: String?
    @ObservationIgnored private var waiter: CheckedContinuation<Outcome, Never>?
    @ObservationIgnored private var result: Outcome?

    init(message: String) { self.message = message }

    /// Only the first call counts.
    func finish(_ outcome: Outcome) {
        guard result == nil else { return }
        result = outcome
        waiter?.resume(returning: outcome)
        waiter = nil
    }

    func wait(seconds: Int) async -> Outcome {
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.finish(.timedOut) }
        }
        defer { timer.cancel() }
        if let result { return result }
        return await withCheckedContinuation { waiter = $0 }
    }
}

/// One background task from start to answer, with one invisible page of its own.
/// It never becomes the active window, never changes your tab, and never brings Frequency forward.
@MainActor
final class AgentRun: NSObject, WKNavigationDelegate, WKUIDelegate {
    let job: AgentJob.Request
    let target: AgentDesk.Target
    let task: AgentTask
    private(set) var page: AgentPage?
    private let legacy: Bool
    private let asked: Date
    /// Outbox: the press on Instagram has happened, or is happening. Until then a pause simply takes it back.
    var outboxPressed = false
    /// Set only around the presses that belong to the Send button, or to opening a chat to read it.
    var ownPress = false
    /// How long this task stood paused so far. Time limits leave it out.
    private(set) var heldFor: TimeInterval = 0
    private var resumed = false
    private var waitLoad: CheckedContinuation<Void, Error>?
    private var loadTimeout: Task<Void, Never>?
    private var tunnelBlockedReason: String?
    private var heldStore: WKWebsiteDataStore?
    /// The sign-in this task uses, held from its first use until the task ends.
    var store: WKWebsiteDataStore {
        if let heldStore { return heldStore }
        let made = target.makeStore()
        heldStore = made
        return made
    }
    /// Files the current ask allows the page to pick in a file chooser (once), e.g. a video for X.
    private var pendingFiles: [URL] = []

    func abortForTunnel(_ reason: String) {
        tunnelBlockedReason = reason
        page?.close()
        task.handoff?.finish(.closed)
        failLoad(AgentStop.tunnelBlocked(reason))
    }

    init(job: AgentJob.Request, target: AgentDesk.Target, legacy: Bool, asked: Date) {
        // The account may have got its own tunnel, or given it up, while this ask waited in line.
        var target = target
        if let id = target.profileID, let p = InstagramProfiles.shared.profiles.first(where: { $0.id == id }) {
            target.isolatedTunnel = p.usesDedicatedTunnel
        }
        self.job = job; self.target = target; self.legacy = legacy; self.asked = asked
        task = AgentActivity.shared.begin(label: target.label, host: target.url?.host ?? "", lane: target.lane)
        super.init()
        task.fromSendButton = job.op == "outbox-add"
    }

    func send(_ object: [String: Any]) {
        if job.op == "outbox-add" { return }   // answered long ago; the result goes into the outbox
        var object = object
        if object["youAreUsingFrequency"] == nil { object["youAreUsingFrequency"] = NSApp.isActive }
        AgentDesk.shared.answer(object, id: job.id, legacy: legacy)
    }

    private func setState(_ state: String) {
        if !legacy, job.op != "outbox-add" { AgentDesk.setState(state, id: job.id) }
    }

    // MARK: Pause

    /// True from the moment you press Pause. Checked again right before every click.
    var held: Bool { AgentActivity.shared.pauses[target.lane] != nil || task.pendingNote != nil || withdrawn }
    /// A pause took your press on Send back before Instagram's button was pressed. Done doesn't give it back.
    private var withdrawn: Bool {
        job.op == "outbox-add" && !outboxPressed && AgentOutbox.shared.items.first { $0.id == job.id }?.approved == nil
    }

    /// Every step, click and script goes through here first. While this sign-in is paused it waits,
    /// for as long as it takes. Returns how long it waited, so time limits can be moved by that much.
    @discardableResult
    func gate() async throws -> TimeInterval {
        var waited: TimeInterval = 0
        let outbox = job.op == "outbox-add"
        // After a network change the Mac's own address is looked up again. That takes a moment and is no reason to
        // fail, so it is waited for (first, so a pause meanwhile still counts). Not after the press: that one is out.
        if target.isolatedTunnel, !outboxPressed, tunnelBlockedReason == nil, !MacAddressWatch.shared.isConfirmed {
            let from = Date()
            let confirmed = await MacAddressWatch.shared.confirm(within: 25)
            waited = Date().timeIntervalSince(from)
            heldFor += waited
            if !confirmed, tunnelBlockedReason == nil {
                throw AgentStop.tunnelBlocked(AgentDesk.blocked(lane: target.lane) ?? "Your Mac's own address couldn't be checked, so nothing went out.")
            }
        }
        if outbox, !outboxPressed, held { throw AgentStop.putBack }
        if AgentActivity.shared.pauses[target.lane] != nil {
            let from = Date()
            setState("paused")
            AgentActivity.shared.setPaused(true, task: task)
            AppLog.write("agent: \(target.label) is holding still")
            defer { AgentActivity.shared.setPaused(false, task: task) }
            while AgentActivity.shared.pauses[target.lane] != nil { try await Task.sleep(for: .milliseconds(150)) }
            let paused = Date().timeIntervalSince(from)
            waited += paused
            heldFor += paused
            setState("running")
        }
        // A note left for this account is for the AI, so it stays there until the AI asks for something.
        if let note = task.pendingNote ?? (outbox ? nil : AgentActivity.shared.takeNote(lane: target.lane)) {
            task.pendingNote = nil
            throw AgentStop.note(note)
        }
        if let reason = tunnelBlockedReason { throw AgentStop.tunnelBlocked(reason) }
        if target.profileID != nil, let why = AgentDesk.blocked(lane: target.lane, pageOpen: true) { throw AgentStop.tunnelBlocked(why) }
        if Self.callerGone(job, legacy: legacy, since: asked) { throw AgentStop.callerGone }
        // What you send with the Send button is yours, so this doesn't stop it.
        if !outbox, !AgentRules.current.on { throw AgentStop.switchedOff(AgentRules.isOff) }
        return waited
    }

    /// Nobody is waiting for the answer: the script that asked has ended, or (the older script, which
    /// sends no process number) its waiting time is over. Going on could do something twice.
    static func callerGone(_ job: AgentJob.Request, legacy: Bool, since: Date) -> Bool {
        if job.pid > 0 { return kill(job.pid, 0) != 0 && errno == ESRCH }
        return legacy && Date().timeIntervalSince(since) > AgentJob.patience(job)
    }

    // MARK: Running

    func go() async {
        setState("running")
        // App Nap slows a hidden app's pages and timers to a crawl, so stay awake until this task ends.
        let awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                          reason: "Reading a page in the background")
        defer { ProcessInfo.processInfo.endActivity(awake); heldStore = nil }
        let label = target.label
        // It can have been switched off while this stood in line.
        if job.op != "outbox-add", let why = AgentRules.current.refusal(job) {
            send(["ok": false, "error": why])
            AgentActivity.shared.finish(task, failure: "switched off in Settings", note: nil)
            AppLog.write("agent: not started site=\(job.site): switched off in Settings")
            return
        }
        guard let url = target.url else {
            send(["ok": false, "error": "That ask had no page to open."])
            AgentActivity.shared.finish(task, failure: "had no page to open", note: nil)
            return
        }
        var tunnelLeaseID: String?, sharedAccount: UUID?
        defer {
            if let sharedAccount { InstagramProfiles.shared.sharedRunEnded(sharedAccount) }
            if let tid = tunnelLeaseID {
                TunnelManager.shared.release(tunnelID: tid, lease: "agent:\(job.id)")
            }
        }
        func failBeforePage(_ reason: String) {
            if job.op == "outbox-add" {
                AgentOutbox.shared.finish(job.id, .failed, reason)
            } else {
                send(["ok": false, "error": reason])
            }
            AgentActivity.shared.finish(task, failure: reason, note: nil)
            AppLog.write("agent: connection unavailable site=\(job.site) account=\(label): \(reason)")
        }
        if target.isolatedTunnel {
            guard let pid = target.profileID,
                  let profile = InstagramProfiles.shared.profiles.first(where: { $0.id == pid }),
                  let tid = profile.tunnelID, !tid.isEmpty else {
                failBeforePage("Pick a VPN tunnel for \(target.who) in Frequency first, so nothing opens on a shared address.")
                return
            }
            task.update("Connecting VPN for \(label)…")
            let acquired = await TunnelManager.shared.acquire(tunnelID: tid, lease: "agent:\(job.id)")
            tunnelLeaseID = tid
            if case .failure(let err) = acquired {
                failBeforePage(err.message)
                return
            }
            _ = await MacAddressWatch.shared.confirm(within: 25)
            if let why = AgentDesk.blocked(lane: target.lane) {
                failBeforePage(why)
                return
            }
            await InstagramProfiles.shared.letThrough(pid)
            if let why = AgentDesk.blocked(lane: target.lane, pageOpen: true) {
                failBeforePage(why)
                return
            }
            guard tunnelBlockedReason == nil, let current = InstagramProfiles.shared.profiles.first(where: { $0.id == pid }),
                  current.usesDedicatedTunnel, current.tunnelID == tid else {
                failBeforePage(tunnelBlockedReason ?? "The VPN tunnel of \(target.who) was changed meanwhile, so nothing was opened. Try again.")
                return
            }
            guard TunnelManager.shared.applyProxy(for: current, to: store) else {
                failBeforePage("Couldn't attach the VPN tunnel to \(target.who).")
                return
            }
            InstagramProfiles.shared.noteAddress(pid)
        } else if let pid = target.profileID, let profile = InstagramProfiles.shared.profiles.first(where: { $0.id == pid }) {
            // It was asked a while ago, and the Mac's VPN may have gone off since.
            if let why = tunnelBlockedReason ?? AgentDesk.blocked(lane: target.lane) {
                failBeforePage(why)
                return
            }
            // Clears the proxy of a tunnel this account had before.
            _ = TunnelManager.shared.applyProxy(for: profile, to: store)
            InstagramProfiles.shared.sharedRunStarted(pid)
            sharedAccount = pid
        }
        AppLog.write("agent: read site=\(job.site) account=\(target.who) host=\(url.host ?? "") steps=\(job.steps.count)")
        let hidden = AgentPage()
        page = hidden
        task.update("Opening \(label)…")
        let result = job.op == "outbox-add" ? await performApproved(url: url, hidden: hidden)
            : await perform(job, url: url, who: target.who, label: label, hidden: hidden, store: store)
        // One last look at the page for the window and the hover preview, then close it.
        let shot = await hidden.snapshotJPEG(width: 400)
        hidden.close()
        page = nil
        AgentActivity.shared.finish(task, failure: result.failure, note: result.note, snapshot: shot)
        AppLog.write("agent: task ended site=\(job.site) account=\(label) \(result.failure.map { "failed: \($0)" } ?? "done")")
    }

    /// Runs the steps. Returns nil failure on success, or a short plain reason that reads right after the label.
    private func perform(_ job: AgentJob.Request, url: URL, who: String, label: String,
                         hidden: AgentPage, store: WKWebsiteDataStore) async -> (failure: String?, note: String?) {
        // Added to every answer after the person has been asked to step in.
        var fromPerson: [String: Any] = [:]
        // What has been done so far, so a pause with a note can say exactly where it stopped.
        var stepped: [String] = []
        var clicked: [String] = []
        var results: [String] = []
        var chat: [[String: Any]]?
        /// Web, Profile 2, Fansly and Instagram: a page that is only an "are you human" check goes to the person, once.
        /// Nil when there is no check, or it is passed. Otherwise the answer has been sent and this is the reason.
        /// It must never go back as if it were the page that was asked for.
        func stoppedByCheck() async throws -> String? {
            guard !AgentJob.hasOwnTabs(job.site), AgentJob.humanCheck(await hidden.signs()) else { return nil }
            var outcome = AgentHandoff.Outcome.done
            if fromPerson.isEmpty {
                let host = hidden.web?.url?.host ?? url.host ?? "This site"
                AppLog.write("agent: \"are you human\" check on \(host); asking the person")
                let message = "\(host) wants to know you are human. Tick the box or do the small test here. It goes on by itself when the real page shows. If it doesn't, press Done."
                let answer = await handOff(hidden, message: message, seconds: job.wait, label: label, site: job.site, url: url) {
                    let signs = await hidden.signs()
                    return !signs.text.isEmpty && !AgentJob.humanCheck(signs)
                }
                fromPerson = answer.note.reply.merging(["handedOff": true]) { _, new in new }
                outcome = answer.outcome
                try await gate()
                if outcome == .done {
                    // After Done the site can need a moment to open the real page.
                    for _ in 0..<8 where AgentJob.humanCheck(await hidden.signs()) { try await Task.sleep(for: .seconds(1)) }
                    // Some checks end on another page (X: its home page). Nothing was pressed yet, so open the one that was asked for.
                    if !AgentJob.humanCheck(await hidden.signs()), stepped.isEmpty, clicked.isEmpty,
                       let now = hidden.web?.url, now.host != url.host || now.path != url.path {
                        do { try await hidden.navigate(url, timeout: TimeInterval(job.seconds)) } catch AgentPageError.timedOut {
                            AppLog.write("agent: the page didn't finish loading; carrying on with what it shows")
                        }
                    }
                    if !AgentJob.humanCheck(await hidden.signs()) {
                        AppLog.write("agent: \"are you human\" check passed")
                        return nil
                    }
                }
            }
            var reply = await pageReply(job, hidden: hidden, url: url)
            reply["ok"] = false
            reply["stillBlocked"] = "an \"are you human\" check"
            reply["error"] = (outcome == .done ? "" : notDone(outcome) + " ") + "The site still shows its \"are you human\" check, so the page that was asked for was not read."
            reply["stepsDone"] = stepped
            reply["clicked"] = clicked
            reply["results"] = results
            send(reply.merging(fromPerson) { _, new in new })
            AppLog.write("agent: \"are you human\" check not passed")
            return outcome == .done ? "still shows its \"are you human\" check" : shortNotDone(outcome)
        }
        do {
            let gently = AgentJob.mayLoadGently(job) ? await QuietLoad.wanted() : false
            try await gate()
            do {
                try await hidden.load(url, for: self, store: store, timeout: TimeInterval(job.seconds), likeATab: AgentJob.hasOwnTabs(job.site), isolatedTunnel: target.isolatedTunnel, gently: gently, mayBeSlow: AgentJob.mayLoadGently(job))
            } catch AgentPageError.timedOut where AgentJob.hasOwnTabs(job.site) || job.op == "handoff" {
                // Some sign-in pages never report "finished". What has been drawn is still usable.
                AppLog.write("agent: the page didn't finish loading; carrying on with what it shows")
            } catch AgentPageError.timedOut {
                // A check that never reports "finished" is still one the person can do.
                guard AgentJob.humanCheck(await hidden.signs()) else { throw AgentPageError.timedOut }
            }
            try await gate()
            // Sites behind Cloudflare first show "Just a moment..." and then reload into the real page. Most do within
            // a few seconds; one that hasn't after 12 wants a click. A handoff shows the page to the person right away.
            let challengeEnd = Date().addingTimeInterval(TimeInterval(min(job.seconds, 12)))
            var waited = false
            // The site's check works in the page meanwhile, and may judge it by how fast it answers: full speed until it is over.
            let checked = hidden.web as? FrequencyWebView
            defer { if waited { checked?.loadsAtFullSpeed = false } }
            while job.op != "handoff", Date() < challengeEnd, AgentJob.isBotCheck(title: (try? await hidden.title()) ?? "") {
                if !waited { task.update("\(label) · waiting for the site's bot check…") }
                waited = true
                checked?.loadsAtFullSpeed = true
                try await Task.sleep(for: .seconds(1))
            }
            if waited {
                let still = AgentJob.isBotCheck(title: (try? await hidden.title()) ?? "")
                AppLog.write("agent: site bot check \(still ? "still showing" : "passed") host=\(url.host ?? "")")
                if !still { try await Task.sleep(for: .seconds(2)) }
                checked?.loadsAtFullSpeed = false
            }
            if job.op == "handoff" {
                let message = job.message.isEmpty ? "Finish this step on \(url.host ?? "this page"), then press Done." : job.message
                let answer = await handOff(hidden, message: message, seconds: job.wait, label: label, inTab: AgentJob.hasOwnTabs(job.site), site: job.site, url: url)
                var reply = await pageReply(job, hidden: hidden, url: url)
                reply.merge(answer.note.reply) { _, new in new }
                reply["handedOff"] = true
                if answer.outcome != .done {
                    reply["ok"] = false
                    reply["error"] = notDone(answer.outcome)
                }
                send(reply)
                return answer.outcome == .done ? (nil, "You pressed Done") : (shortNotDone(answer.outcome), nil)
            }
            if AgentJob.hasOwnTabs(job.site), let wall = try await pageWall(hidden) {
                let message = "\(who) hit \(wall) on \(hidden.web?.url?.host ?? url.host ?? "this site"). Finish it here, then press Done."
                let answer = await handOff(hidden, message: message, seconds: job.wait, label: label, inTab: AgentJob.hasOwnTabs(job.site), site: job.site, url: url)
                fromPerson = answer.note.reply.merging(["handedOff": true]) { _, new in new }
                if answer.outcome != .done {
                    var reply = await pageReply(job, hidden: hidden, url: url)
                    reply["ok"] = false
                    reply["error"] = notDone(answer.outcome)
                    send(reply.merging(fromPerson) { _, new in new })
                    return (shortNotDone(answer.outcome), nil)
                }
                // Signing in usually lands somewhere else, so go back to the page that was asked for.
                // The page you signed in on is your tab now and stays as you left it; the rest of
                // the task runs on a new invisible page with the same sign-in.
                do {
                    if hidden.adopted {
                        hidden.letGo()
                        try await hidden.load(url, for: self, store: store, timeout: TimeInterval(job.seconds), likeATab: true)
                    } else {
                        try await hidden.navigate(url, timeout: TimeInterval(job.seconds))
                    }
                } catch AgentPageError.timedOut {
                    AppLog.write("agent: the page didn't finish loading; carrying on with what it shows")
                }
                if let still = try await pageWall(hidden) { fromPerson["stillBlocked"] = still }
            }
            if let why = try await stoppedByCheck() { return (why, nil) }
            if !job.chat.isEmpty {
                task.update("Opening the chat with @\(job.chat)…")
                try await openChat(hidden, user: job.chat)
                chat = try await readChat(hidden, user: job.chat)
            }
            if job.steps.isEmpty {
                task.update("Reading \(label)…")
            }
            for step in job.steps {
                try mayPress(hidden)
                hidden.acts()
                task.update("\(label) · \(step)")
                if let reason = try await hidden.click(step, until: Date().addingTimeInterval(12)) {
                    if let why = try await stoppedByCheck() { return (why, nil) }
                    let missing = reason == AgentPage.notThere
                    let message = (missing ? "Couldn't find \"\(step)\" on the page." : "Couldn't press \"\(step)\" (\(reason)).") + " The window you are using was left as it is."
                    let reply: [String: Any] = ["id": job.id, "ok": false, "error": message, "youAreUsingFrequency": NSApp.isActive]
                    send(reply.merging(fromPerson) { _, new in new })
                    AppLog.write("agent: read failed: \(message)")
                    return (missing ? "couldn't find \"\(step)\"" : "couldn't press \"\(step)\" (\(reason))", nil)
                }
                stepped.append(step)
                try await rest(700)
            }
            pendingFiles = job.files.map { URL(fileURLWithPath: $0) }
            defer { pendingFiles = [] }
            for target in job.clicks {
                if AgentJob.presses(target) { hidden.acts() }
                // Steps between clicks: "wait:TEXT" (page text appears), "until:JS" (expression turns true,
                // e.g. an upload finishing; both up to AgentJob.stepLimit), "js:JS" (run once, result returned).
                if let step = AgentJob.pseudoStep(target) {
                    task.update("\(label) · \(step.kind)")
                    if step.kind != "wait" { try mayPress(hidden) }
                    if step.kind == "js" {
                        try await gate()
                        try mayPress(hidden)   // the page can have moved while this was paused
                        results.append((try? await hidden.script(step.body)) ?? "")
                        clicked.append(target)
                        try await rest(600)
                        continue
                    }
                    if step.kind == "type" {
                        let (selector, text) = AgentJob.typeTarget(step.body) ?? ("", "")
                        let typed = try await hidden.type(text, into: selector, until: Date().addingTimeInterval(12))
                        if let reason = typed.problem {
                            if let why = try await stoppedByCheck() { return (why, nil) }
                            let message = "Couldn't type into \"\(selector)\" (\(reason)). The window you are using was left as it is."
                            var reply: [String: Any] = ["id": job.id, "ok": false, "error": message, "clicked": clicked, "results": results,
                                                        "youAreUsingFrequency": NSApp.isActive]
                            if !typed.shown.isEmpty { reply["boxShows"] = typed.shown }
                            send(reply.merging(fromPerson) { _, new in new })
                            AppLog.write("agent: typing failed: \(reason)")
                            return ("couldn't type (\(reason))", nil)
                        }
                        results.append(typed.shown)
                        clicked.append(target)
                        AppLog.write("agent: typed into one box site=\(job.site)")
                        try await rest(600)
                        continue
                    }
                    let limit = AgentJob.stepLimit(job), began = Date()
                    var until = began.addingTimeInterval(TimeInterval(limit))
                    var ok = false, scriptError = "", pausedFor: TimeInterval = 0
                    while Date() < until {
                        let paused = try await gate()
                        until += paused
                        pausedFor += paused
                        if step.kind != "wait" { try mayPress(hidden) }
                        if step.kind == "wait" {
                            if (try? await hidden.text())?.localizedCaseInsensitiveContains(step.body) == true { ok = true; break }
                        } else {
                            do {
                                let v = try await hidden.script("(() => !!(\(step.body)))()")
                                if v == "true" || v == "1" { ok = true; break }
                                scriptError = AgentJob.scriptError(v)
                            } catch let error as NSError {
                                scriptError = error.userInfo["WKJavaScriptExceptionMessage"] as? String ?? ""
                                // It can never turn true, so don't wait for it. Other errors can pass while a page loads.
                                if scriptError.contains("SyntaxError") { break }
                            }
                        }
                        try await Task.sleep(for: .milliseconds(500))
                    }
                    if !ok {
                        if let why = try await stoppedByCheck() { return (why, nil) }
                        let seconds = max(Int((Date().timeIntervalSince(began) - pausedFor).rounded()), 0)
                        let message = AgentJob.gaveUp(step.body, seconds: seconds, limit: limit, scriptError: scriptError)
                        // What the page shows instead, so nobody has to ask a second time just to look.
                        var reply = await pageReply(job, hidden: hidden, url: url)
                        reply["ok"] = false
                        reply["error"] = message + " The window you are using was left as it is."
                        reply["text"] = String((reply["text"] as? String ?? "").prefix(1500))
                        reply["clicked"] = clicked
                        reply["results"] = results
                        send(reply.merging(fromPerson) { _, new in new })
                        AppLog.write("agent: \(step.kind) step gave up after \(seconds) s of \(limit)")
                        return (scriptError.contains("SyntaxError") ? "a step was not valid" : "a wait step timed out", nil)
                    }
                    clicked.append(target)
                    continue
                }
                try mayPress(hidden)
                task.update("\(label) · click")
                let hit = try await hidden.nativeClick(target, until: Date().addingTimeInterval(12))
                if let reason = hit {
                    if let why = try await stoppedByCheck() { return (why, nil) }
                    let message = "Couldn't click \"\(target)\" (\(reason)). The window you are using was left as it is."
                    let reply: [String: Any] = ["id": job.id, "ok": false, "error": message, "clicked": clicked, "results": results,
                                                "youAreUsingFrequency": NSApp.isActive]
                    send(reply.merging(fromPerson) { _, new in new })
                    AppLog.write("agent: click failed: \(reason)")
                    return ("couldn't click (\(reason))", nil)
                }
                clicked.append(target)
                AppLog.write("agent: clicked one target site=\(job.site)")
                try await rest(900)
            }
            var waitSeen: Bool?
            if !job.waitText.isEmpty {
                var until = Date().addingTimeInterval(TimeInterval(max(job.hold, 15)))
                var seen = false
                while Date() < until {
                    until += try await gate()
                    if (try? await hidden.text())?.localizedCaseInsensitiveContains(job.waitText) == true { seen = true; break }
                    try await Task.sleep(for: .milliseconds(300))
                }
                waitSeen = seen
                AppLog.write("agent: wait text \(seen ? "seen" : "not seen")")
            }
            if job.hold > 0 && !job.clicks.isEmpty {
                let end = Date().addingTimeInterval(TimeInterval(min(job.hold, 30)))
                while Date() < end, tunnelBlockedReason == nil { try await Task.sleep(for: .milliseconds(200)) }
            }
            // A check can also appear after a click (a captcha on Post). The clicks are not repeated.
            if AgentJob.hasOwnTabs(job.site), !job.clicks.isEmpty, let wall = try await pageWall(hidden) {
                let message = "\(who) hit \(wall) on \(hidden.web?.url?.host ?? url.host ?? "this site"). Finish it here, then press Done."
                let answer = await handOff(hidden, message: message, seconds: job.wait, label: label, inTab: AgentJob.hasOwnTabs(job.site), site: job.site, url: url)
                fromPerson = answer.note.reply.merging(["handedOff": true]) { _, new in new }
                if answer.outcome != .done {
                    var reply = await pageReply(job, hidden: hidden, url: url)
                    reply["ok"] = false
                    reply["clicked"] = clicked
                    reply["error"] = notDone(answer.outcome)
                    send(reply.merging(fromPerson) { _, new in new })
                    return (shortNotDone(answer.outcome), nil)
                }
            }
            if let why = try await stoppedByCheck() { return (why, nil) }
            task.update("Reading the page text…")
            try await gate()
            let text: String
            if job.script.isEmpty {
                text = try await hidden.text()
            } else {
                try mayPress(hidden)
                if AgentJob.scriptMaySend(job.script) { hidden.acts() }
                text = try await hidden.script(job.script)
            }
            let title = (try? await hidden.title()) ?? ""
            let final = hidden.web?.url?.absoluteString ?? url.absoluteString
            var reply: [String: Any] = ["id": job.id, "ok": true, "op": "read", "title": title, "url": final, "text": text,
                                        "youAreUsingFrequency": NSApp.isActive]
            if !job.clicks.isEmpty { reply["clicked"] = clicked }
            if !results.isEmpty { reply["results"] = results }
            if let waitSeen { reply["waitTextSeen"] = waitSeen }
            if let chat {
                reply["chat"] = chat
                if chat.isEmpty { reply["chatNote"] = "Instagram showed no messages. That is not proof that there are none." }
            }
            if job.shot {
                if let path = await saveShot(hidden, id: job.id) {
                    reply["shot"] = path
                } else {
                    reply["shotError"] = "The page gave no picture this time."
                }
            }
            send(reply.merging(fromPerson) { _, new in new })
            AppLog.write("agent: read finished site=\(job.site) account=\(who) chars=\(text.count)")
            return (nil, "\(text.count.formatted()) characters read")
        } catch AgentStop.note(let note) {
            send(note.reply.merging(["ok": false, "interrupted": true, "stepsDone": stepped, "clicked": clicked, "results": results,
                                     "error": "The person paused this and left a note. Nothing after stepsDone and clicked was done. Follow the note before doing anything else here: \(note.said)"]) { _, new in new })
            AppLog.write("agent: stopped for a note after \(stepped.count) steps and \(clicked.count) clicks")
            return ("stopped for your note", nil)
        } catch AgentStop.callerGone {
            send(["ok": false, "stepsDone": stepped, "clicked": clicked, "error": "Stopped, because whoever asked had given up waiting."])
            AppLog.write("agent: stopped, nobody was waiting for it any more")
            return ("stopped, nobody was waiting for it", nil)
        } catch AgentStop.switchedOff(let why) {
            send(["ok": false, "error": why, "stepsDone": stepped, "clicked": clicked, "results": results])
            AppLog.write("agent: stopped after \(stepped.count) steps and \(clicked.count) clicks: switched off in Settings")
            return ("switched off in Settings", nil)
        } catch AgentStop.tunnelBlocked(let reason) {
            send(["ok": false, "error": reason, "stepsDone": stepped, "clicked": clicked, "youAreUsingFrequency": NSApp.isActive])
            AppLog.write("agent: stopped for isolated tunnel guard: \(reason)")
            return (reason, nil)
        } catch {
            let message = "Couldn't read that page (\(error.localizedDescription)). The window you are using was left as it is."
            let reply: [String: Any] = ["id": job.id, "ok": false, "error": message, "stepsDone": stepped, "clicked": clicked,
                                        "youAreUsingFrequency": NSApp.isActive]
            send(reply.merging(fromPerson) { _, new in new })
            AppLog.write("agent: read failed: \(error.localizedDescription)")
            return ("couldn't be read (\(error.localizedDescription))", nil)
        }
    }

    /// Whatever sign-in is used and however the page got there: on Instagram only the Send button presses,
    /// and no script runs that could.
    func mayPress(_ hidden: AgentPage) throws {
        if !ownPress, AgentJob.isInstagram(hidden.web?.url?.absoluteString ?? "") { throw Failed(why: AgentJob.plainError(.needsSendButton)) }
        if !ownPress, job.op != "outbox-add", !AgentRules.current.press { throw AgentStop.switchedOff(AgentRules.pressOff) }
    }

    /// The pause after a press: what the page needs, a short one of its own with "Short pauses", and 2 seconds
    /// more when "Take it slow" is on.
    private func rest(_ milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds + (AgentRules.current.pauses ? Int.random(in: 100...900) : 0)))
        if AgentRules.current.slow { try await Task.sleep(for: .seconds(AgentRules.slowSeconds)) }
    }

    /// What the page looks like right now, in the shape every answer uses.
    private func pageReply(_ job: AgentJob.Request, hidden: AgentPage, url: URL) async -> [String: Any] {
        var reply: [String: Any] = ["id": job.id, "ok": true, "op": job.op,
                                    "title": (try? await hidden.title()) ?? "",
                                    "url": hidden.web?.url?.absoluteString ?? url.absoluteString,
                                    "text": (try? await hidden.text()) ?? "",
                                    "youAreUsingFrequency": NSApp.isActive]
        if job.shot {
            if let path = await saveShot(hidden, id: job.id) { reply["shot"] = path }
            else { reply["shotError"] = "The page gave no picture this time." }
        }
        return reply
    }

    /// A login page, captcha or code check that only the person can get past.
    private func pageWall(_ hidden: AgentPage) async throws -> String? {
        // These sites draw the page after it has "loaded": wait for some text, then a moment more.
        for _ in 0..<20 {
            if !(await hidden.signs()).text.isEmpty { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        try await Task.sleep(for: .seconds(2))
        let found = AgentJob.wall(await hidden.signs())
        if found != nil { AppLog.write("agent: the page needs the person") }
        return found
    }

    /// Shows the live page and waits for Done.
    /// Profile 3 and Profile 4: the task's own page becomes a real tab of that profile in the main
    /// window (one page, never a second copy), so sign-ins, Google pop-ups and typing work like any
    /// normal page, and what the task reads afterwards is exactly what you left on screen.
    /// Other accounts, or no main window to put a tab in: the "Your turn" window.
    /// `passed`: looked at while waiting. Once it says yes twice in a row, that counts as Done (not while a note is being written).
    private func handOff(_ hidden: AgentPage, message: String, seconds: Int, label: String,
                         inTab: Bool = false, site: String = "profile3", url: URL,
                         passed: (@MainActor () async -> Bool)? = nil) async -> (outcome: AgentHandoff.Outcome, note: AgentNote) {
        let handoff = AgentHandoff(message: message)
        hidden.acts()
        let wasOpen = AgentWindowController.shared.isOpen
        let mainWindowUp = NSApp.windows.contains { PageLayerRepair.isMainBrowserWindow($0) && $0.isVisible && !$0.isMiniaturized && $0.canBecomeMain }
        var tab = ""
        if inTab, mainWindowUp, !AppLock.shared.locked, let view = hidden.handToTab() {
            tab = BrowserModel.shared.adoptAgentPage(view, profile3: site == "profile3", profile4: site == "profile4")
            handoff.tabID = tab
        } else if inTab {
            AppLog.write("agent: no main window to put a tab in (closed, minimised or locked); using the Your turn window")
        }
        task.setHandoff(handoff)
        setState("waiting")
        task.update("\(label) · waiting for you")
        if !tab.isEmpty {
            AgentDesk.showHandoffTab(tab)
        } else {
            AgentActivity.shared.selectedID = task.id
            AgentWindowController.shared.presentForHandoff()
        }
        Notifier.shared.agentNeedsYou(message)
        AppLog.write("agent: waiting for you\(tab.isEmpty ? "" : " in a \(label) tab"), up to \(seconds) s")
        let watch = passed.map { passed in
            Task { @MainActor in
                var clear = 0
                while clear < 2 {
                    try? await Task.sleep(for: .seconds(1))
                    if Task.isCancelled { return }
                    clear = await passed() && handoff.note.isEmpty && handoff.pictures.isEmpty ? clear + 1 : 0
                }
                handoff.finish(.done)
            }
        }
        let outcome = await handoff.wait(seconds: seconds)
        watch?.cancel()
        AppLog.write("agent: stopped waiting for you: \(outcome.rawValue)")
        task.setHandoff(nil)
        setState("running")
        if AgentActivity.shared.handoff == nil { Notifier.shared.clearAgentNeedsYou() }
        if tab.isEmpty {
            AgentWindowController.shared.handoffEnded(closeWindow: !wasOpen && !AgentActivity.shared.tasks.contains { $0.handoff != nil && $0.handoff?.tabID == nil })
            // Let the page go back to its hidden 1100×800 home before the job carries on.
            try? await Task.sleep(for: .milliseconds(500))
        } else {
            // The tab stays open, and it is the page the task reads next: nothing is reloaded.
            AgentWindowController.shared.handoffEnded(closeWindow: false)
        }
        return (outcome, AgentNote(text: handoff.note, pictures: handoff.pictures.files.map(\.path)))
    }

    private func notDone(_ outcome: AgentHandoff.Outcome) -> String {
        tunnelBlockedReason ?? (outcome == .timedOut ? "Nobody pressed Done in time." : "It was closed without pressing Done.")
    }

    private func shortNotDone(_ outcome: AgentHandoff.Outcome) -> String {
        tunnelBlockedReason != nil ? "stopped because its connection changed" : outcome == .timedOut ? "waited for you and gave up" : "was closed before Done"
    }

    /// A full-width picture of the page as it is now, saved next to the reply. The newest six are kept.
    func saveShot(_ hidden: AgentPage, id: String) async -> String? {
        guard let data = await hidden.snapshotJPEG(width: 1100) else { return nil }
        let folder = AgentDesk.folder()
        // Several tasks can save a picture at once: keep the newest few, so none loses its own.
        let old = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("shot-") && $0.pathExtension == "jpg" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (file, _) in old.dropFirst(5) { try? FileManager.default.removeItem(at: file) }
        let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let file = folder.appendingPathComponent("shot-\(safe).jpg")
        do {
            try data.write(to: file, options: .atomic)
            AppLog.write("agent: saved a picture of the page bytes=\(data.count)")
            return file.path
        } catch {
            AppLog.write("agent: couldn't save the picture of the page: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: The page's own callbacks

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { page?.quiet?.slowDown() }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { succeedLoad() }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failUnlessReplaced(error) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failUnlessReplaced(error) }

    /// "Cancelled" only means another load took this one's place; wait for that one.
    private func failUnlessReplaced(_ error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        failLoad(error)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let http = navigationResponse.response as? HTTPURLResponse
        let choice = BrowserSitePolicy.responseChoice(
            mainFrame: navigationResponse.isForMainFrame, statusCode: http?.statusCode,
            contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
            canShowMIMEType: navigationResponse.canShowMIMEType)
        decisionHandler(choice == .download ? (savesFiles(webView) ? .download : .cancel) : .allow)
    }

    /// A Download button: saved while the person is using the page, otherwise left alone. Without this WebKit opened
    /// the file in place of the page, so nothing was saved and the file's text (a new key, say) went back in the answer.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard action.shouldPerformDownload else { return decisionHandler(.allow) }
        if savesFiles(webView) { return decisionHandler(.download) }
        AppLog.write("agent: left a file the page offered unsaved")
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { BrowserDownloads.shared.take(download) }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { BrowserDownloads.shared.take(download) }

    /// A background read never saves a file. Accounts with their own VPN tunnel don't either, like their pop-ups.
    private func savesFiles(_ webView: WKWebView) -> Bool {
        task.handoff != nil && webView.configuration.websiteDataStore.proxyConfigurations.isEmpty
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // While the person is using the page, "Sign in with Google/Apple" needs its real pop-up window.
        if task.handoff != nil {
            return PopupWindows.shared.webView(webView, createWebViewWith: configuration,
                                               for: navigationAction, windowFeatures: windowFeatures)
        }
        if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        guard task.handoff != nil else { return completionHandler() }
        Task { await WebDialogs.alert(message, from: webView, frame: frame, log: "agent"); completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard task.handoff != nil else { return completionHandler(false) }
        Task { completionHandler(await WebDialogs.confirm(message, from: webView, frame: frame, log: "agent")) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        guard task.handoff != nil else { return completionHandler(nil) }
        Task { completionHandler(await WebDialogs.prompt(prompt, defaultText: defaultText, from: webView, frame: frame, log: "agent")) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable ([URL]?) -> Void) {
        // An ask that brought files: the page gets exactly those, once, with no window shown.
        if !pendingFiles.isEmpty {
            let files = parameters.allowsMultipleSelection ? pendingFiles : [pendingFiles[0]]
            pendingFiles = []
            AppLog.write("agent: gave the page \(files.count) file(s)")
            return completionHandler(files)
        }
        guard task.handoff != nil else { return completionHandler(nil) }
        BrowserFilePicker.choose(from: webView, host: frame.securityOrigin.host, parameters: parameters, completion: completionHandler)
    }

    func succeedLoad() {
        guard !resumed else { return }
        resumed = true
        loadTimeout?.cancel()
        waitLoad?.resume()
        waitLoad = nil
    }

    func failLoad(_ error: Error) {
        guard !resumed else { return }
        resumed = true
        loadTimeout?.cancel()
        waitLoad?.resume(throwing: error)
        waitLoad = nil
    }

    func beginLoad(_ cont: CheckedContinuation<Void, Error>, timeout: TimeInterval) {
        resumed = false
        waitLoad = cont
        loadTimeout?.cancel()
        loadTimeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(timeout))
            if !Task.isCancelled { self.failLoad(AgentPageError.timedOut) }
        }
    }
}
