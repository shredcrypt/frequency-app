import AppKit
import WebKit

/// An AI tool asks Frequency for pages without touching the window you are using. Each ask becomes one
/// AgentRun with its own invisible page. Up to AgentJob.maxActive work at once; tasks on the same
/// sign-in run one after another. None of them takes the keyboard or changes your tab.
///
/// Asks arrive as files: agent/requests/<id>.json, answered in agent/replies/<id>.json, with
/// replies/<id>.state saying queued, running, paused or waiting. The older single request.json /
/// reply.json pair still works for copies of the script that have not been updated.
@MainActor
final class AgentDesk {
    static let shared = AgentDesk()

    struct Target {
        /// Only made when the task starts. An ask that waits in line must not hold the account's store: as long as
        /// somebody does, WebKit keeps its open connections, also after the account got a tunnel of its own.
        let makeStore: () -> WKWebsiteDataStore
        var who: String
        var label: String
        var lane: String
        var url: URL?
        var profileID: UUID?
        var isolatedTunnel: Bool

        init(store: @autoclosure @escaping () -> WKWebsiteDataStore, who: String, label: String, lane: String, url: URL?,
             profileID: UUID? = nil, isolatedTunnel: Bool = false) {
            makeStore = store
            self.who = who; self.label = label; self.lane = lane; self.url = url
            self.profileID = profileID; self.isolatedTunnel = isolatedTunnel
        }
    }

    private struct Ask {
        var job: AgentJob.Request
        var target: Target
        var legacy: Bool
        var at: Date
    }

    private struct Refusal: Error { var reply: String; var label: String; var reason: String }

    private var watchQueue = DispatchQueue(label: "frequency.agent.watch", qos: .utility)
    private var dirWatchers: [DispatchSourceFileSystemObject] = []
    private var fallbackTimer: Timer?
    private var legacyFlushTimer: Timer?
    private var scanScheduled = false
    private var queue: [Ask] = []
    /// Reads that wait until Frequency used less energy.
    private var held: Set<String> = []
    private var lookingAgain = false
    private var runs: [AgentRun] = []
    /// Test app only: runs a check started itself.
    var checkRuns: [AgentRun] = []
    /// Answers for the older script, which reads one shared file: each stays up a moment before the next.
    private var legacyOutbox: [Data] = []
    private var legacyWrote = Date.distantPast

    nonisolated static func folder() -> URL {
        AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("agent", isDirectory: true)
    }

    nonisolated static var requests: URL { folder().appendingPathComponent("requests", isDirectory: true) }
    nonisolated static var replies: URL { folder().appendingPathComponent("replies", isDirectory: true) }

    func start() {
        // Off the main thread: writing here once held up the whole launch for a second.
        Task { @MainActor [weak self] in
            let problem = await Task.detached { Self.prepareFolder() }.value
            if let problem {
                AppLog.write("agent: couldn't prepare the background ask folder: \(problem)")
                return
            }
            guard let self else { return }
            self.installWatchers()
            self.scanRequests()
            AppLog.write("agent: background asks are on")
        }
    }

    /// Watches `agent/` (legacy `request.json`) and `agent/requests/` via kqueue so idle MainActor
    /// wakeups drop to zero and incoming asks are picked up immediately instead of polling every 400ms.
    private func installWatchers() {
        for w in dirWatchers { w.cancel() }
        dirWatchers.removeAll()
        fallbackTimer?.invalidate()
        fallbackTimer = nil

        var ok = true
        for dir in [Self.folder(), Self.requests] {
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else {
                ok = false
                AppLog.write("agent: couldn't watch \(dir.lastPathComponent) via kqueue; falling back to timer")
                continue
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend],
                queue: watchQueue
            )
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in self?.scheduleScan() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            dirWatchers.append(source)
        }
        if !ok {
            fallbackTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.scanRequests() }
            }
        }
    }

    private func scheduleScan() {
        guard !scanScheduled else { return }
        scanScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.scanScheduled = false
            self.scanRequests()
        }
    }

    /// Returns what went wrong, or nil.
    private nonisolated static func prepareFolder() -> String? {
        do {
            for d in [folder(), requests, replies] {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }
            // Asks left over from before a quit must not run now; nobody is waiting for them.
            removeOld(in: requests, olderThan: 120)
            removeOld(in: replies, olderThan: 3600)
            AgentNotePictures.removeOld()
            // "2" tells the script that several asks may be in flight at once.
            try Data("2".utf8).write(to: folder().appendingPathComponent("ready"), options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private nonisolated static func removeOld(in folder: URL, olderThan seconds: TimeInterval) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files {
            let made = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(made) > seconds { try? FileManager.default.removeItem(at: f) }
        }
    }

    private func scanRequests() {
        let old = Self.folder().appendingPathComponent("request.json")
        if let data = try? Data(contentsOf: old) {
            try? FileManager.default.removeItem(at: old)
            take(data, legacy: true)
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: Self.requests.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        for name in names {
            let url = Self.requests.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { continue }
            try? FileManager.default.removeItem(at: url)
            take(data, legacy: false)
        }
        startWaiting()
        flushLegacy()
    }

    private func take(_ data: Data, legacy: Bool) {
        switch AgentJob.parse(data) {
        case .failure(let error):
            let id = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["id"] as? String ?? ""
            if !id.isEmpty { answer(["ok": false, "error": AgentJob.plainError(error)], id: id, legacy: legacy) }
            AppLog.write("agent: refused an ask: \(AgentJob.plainError(error))")
        case .success(let job):
            if job.op == "ping" {
                var reply: [String: Any] = ["ok": true, "op": "ping", "running": runs.count, "queued": queue.count,
                                            "youAreUsingFrequency": NSApp.isActive]
                if AgentActivity.shared.handoff != nil { reply["waitingForYou"] = true }
                return answer(reply, id: job.id, legacy: legacy)
            }
            if job.op == "outbox" {
                if AgentOutbox.shared.unreadable { return answer(["ok": false, "error": AgentOutbox.unreadableNote], id: job.id, legacy: legacy) }
                return answer(["ok": true, "op": "outbox", "items": AgentOutbox.shared.report()], id: job.id, legacy: legacy)
            }
            if job.op == "outbox-remove" {
                let ok = AgentOutbox.shared.remove(job.to)
                return answer(ok ? ["ok": true] : ["ok": false, "error": "Nothing waiting has that id."], id: job.id, legacy: legacy)
            }
            if job.op == "outbox-settle" {
                let ok = AgentOutbox.shared.settle(job.to, went: job.action == "sent")
                return answer(ok ? ["ok": true] : ["ok": false, "error": "Nothing unsure has that id."], id: job.id, legacy: legacy)
            }
            if job.op.hasPrefix("self-") {
                Task { answer(await SelfSend.run(job), id: job.id, legacy: legacy) }
                return
            }
            if job.op == "accounts" { return answer(accountsReply(id: job.id), id: job.id, legacy: legacy) }
            if let why = AgentRules.current.refusal(job) {
                answer(["ok": false, "error": why], id: job.id, legacy: legacy)
                AgentActivity.shared.refused(label: "The AI", host: URL(string: job.url)?.host ?? "", reason: "was stopped by your settings (AI on Websites)")
                AppLog.write("agent: refused op=\(job.op) site=\(job.site): switched off in Settings")
                return
            }
            if job.op == "mail" {
                Task { @MainActor in
                    let reply = await Self.mailReply(job)
                    self.answer(reply, id: job.id, legacy: legacy)
                }
                return
            }
            switch target(for: job) {
            case .failure(let no):
                answer(["ok": false, "error": no.reply], id: job.id, legacy: legacy)
                AgentActivity.shared.refused(label: no.label, host: URL(string: job.url)?.host ?? "", reason: no.reason)
                AppLog.write("agent: refused site=\(job.site): \(no.reason)")
            case .success(let target):
                if job.op == "outbox-add" {
                    switch AgentOutbox.shared.add(job, label: target.label, account: target.who, lane: target.lane) {
                    case .success(let item):
                        return answer(["ok": true, "op": "outbox-add", "item": item, "note": "Waiting for the person to press Send."], id: job.id, legacy: legacy)
                    case .failure(let no):
                        return answer(["ok": false, "error": no.why], id: job.id, legacy: legacy)
                    }
                }
                // A task on this sign-in is stopped until the person presses Done, which can take half
                // an hour. Say so now instead of keeping the caller in a queue behind it.
                if AgentJob.runsAlone(job.site), runs.contains(where: { $0.target.lane == target.lane && $0.task.handoff != nil }) {
                    return answer(["ok": false, "waitingForYou": true,
                                   "error": "Frequency is waiting for the person to finish something in \(target.label). Ask again after they press Done."],
                                  id: job.id, legacy: legacy)
                }
                queue.append(Ask(job: job, target: target, legacy: legacy, at: Date()))
                if !legacy { Self.setState("queued", id: job.id) }
            }
        }
    }

    /// The person pressed Send for one outbox item. Returns why it can't start, or nil.
    func start(_ item: OutboxItem) -> String? {
        var job = AgentJob.Request(id: item.id, op: "outbox-add", site: "instagram", account: item.account,
                                   url: "https://www.instagram.com/\(item.to)/", steps: [], script: "", seconds: 60)
        job.message = item.text; job.action = item.action; job.to = item.to
        // By the account itself, never by its name or number: those can move to a different account.
        let all = InstagramProfiles.shared.profiles(site: "instagram")
        guard let n = all.firstIndex(where: { InstagramProfiles.lane($0.id) == item.lane }), let url = URL(string: job.url) else {
            return "That Instagram account is no longer in Frequency."
        }
        let profile = all[n]
        if profile.usesDedicatedTunnel {
            guard TunnelManager.shared.tunnelsLoaded else { return "Frequency is still starting. Press Send again in a moment." }
            guard let tid = profile.tunnelID, !tid.isEmpty,
                  TunnelManager.shared.tunnels.contains(where: { $0.id == tid }) else {
                return "Pick a VPN tunnel for \(profile.name) in Frequency first, so nothing opens on a shared address."
            }
            if TunnelPolicy.assignedOwner(of: tid, excluding: profile.id, profiles: InstagramProfiles.shared.profileRefs()) != nil {
                return "Another account is already using \(profile.name)'s VPN tunnel."
            }
        } else if let why = Self.blocked(lane: item.lane ?? "") {
            return why
        }
        queue.append(Ask(job: job, target: Target(store: WKWebsiteDataStore(forIdentifier: profile.id), who: profile.name,
                                                  label: "Instagram \(n + 1)", lane: item.lane ?? "", url: url,
                                                  profileID: profile.id, isolatedTunnel: profile.usesDedicatedTunnel),
                         legacy: false, at: Date()))
        startWaiting()
        return nil
    }

    /// Why an Instagram or Fansly account may not be used right now, or nil. Asked at the press, before the page opens, and at every look at it.
    /// pageOpen: the page is already there. Then a new look at the Mac's own address doesn't stop it, only a clash does.
    static func blocked(lane: String, pageOpen: Bool = false) -> String? {
        guard let p = InstagramProfiles.shared.profiles.first(where: { InstagramProfiles.lane($0.id) == lane }) else {
            return "That account is no longer in Frequency."
        }
        if p.usesDedicatedTunnel {
            switch InstagramProfiles.shared.accessState(for: p, pageOpen: pageOpen) {
            case .ready: return nil
            case .confirmingAddress(let name, _):
                return "Your Mac's own address couldn't be checked, so it isn't certain that \(name) is a different one. Nothing went out. Try again in a moment."
            case .duplicateIP(_, let ip, let other, _):
                return "\(p.name)'s VPN tunnel shares IP \(ip) with \(other), so nothing went out."
            case .connecting(let name):
                return "\(name) isn't connected yet."
            case .reconnecting(let name):
                return "\(name) is reconnecting."
            case .stopped(let name):
                return "\(name) isn't connected yet."
            case .tunnelError(let name, let msg, _):
                return "\(name) disconnected (\(msg))."
            case .needsTunnelSelection, .tunnelMissing:
                return "Pick a VPN tunnel for \(p.name) in Frequency first, so nothing opens on a shared address."
            case .needsSystemVPN:
                return "That account stays offline until the VPN is on."
            }
        }
        return p.requireVPN && !VPNWatch.shared.up ? "That account stays offline until the VPN is on." : nil
    }

    /// Aborts any in-flight background read / outbox send of an account whose connection changed or dropped.
    func abortIsolatedRuns(forProfileID id: UUID, reason: String) {
        for run in runs + checkRuns where run.target.profileID == id {
            run.abortForTunnel(reason)
        }
    }

    private func lookAgainSoon() {
        guard !lookingAgain else { return }
        lookingAgain = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            self.lookingAgain = false
            self.startWaiting()
        }
    }

    /// Starts whatever may start now, in the order it was asked.
    private func startWaiting() {
        var i = 0
        while i < queue.count {
            let ask = queue[i]
            if AgentRun.callerGone(ask.job, legacy: ask.legacy, since: ask.at) {
                queue.remove(at: i)
                held.remove(ask.job.id)
                try? FileManager.default.removeItem(at: Self.stateFile(ask.job.id))
                AppLog.write("agent: dropped an ask nobody is waiting for any more")
                continue
            }
            // Paused while it stood in line: the press is taken back, and Done alone doesn't send it.
            if ask.job.op == "outbox-add", AgentOutbox.shared.items.first(where: { $0.id == ask.job.id })?.approved == nil {
                queue.remove(at: i)
                AgentOutbox.shared.putBack(ask.job.id)
                continue
            }
            // A paused task, or one waiting for you, does no work, so it doesn't hold up the others.
            let active = runs.filter { $0.task.handoff == nil && AgentActivity.shared.pauses[$0.target.lane] == nil }.count
            let laneBusy = AgentJob.runsAlone(ask.job.site) && runs.contains { $0.target.lane == ask.target.lane }
            let room = active < AgentRules.current.pages || AgentActivity.shared.pauses[ask.target.lane] != nil
            guard room, !laneBusy else { i += 1; continue }
            // Reads that only look wait while Frequency is close to macOS's "Using Significant Energy" list (EnergyBudget).
            if !ask.legacy, AgentJob.onlyLooks(ask.job), EnergyBudget.shared.holds(waited: Date().timeIntervalSince(ask.at)) {
                if held.insert(ask.job.id).inserted { AppLog.write("energy: a background read waits its turn, \(Int(EnergyForecast.longestHold)) s at most") }
                lookAgainSoon()
                i += 1
                continue
            }
            queue.remove(at: i)
            held.remove(ask.job.id)
            let run = AgentRun(job: ask.job, target: ask.target, legacy: ask.legacy, asked: ask.at)
            runs.append(run)
            Task { @MainActor in
                await run.go()
                self.runs.removeAll { $0 === run }
                self.startWaiting()
            }
        }
    }

    /// Which sign-in an ask uses, or why it can't be opened.
    private func target(for job: AgentJob.Request) -> Result<Target, Refusal> {
        func profile(_ id: UUID, _ name: String, _ lane: String, _ url: URL?) -> Result<Target, Refusal> {
            .success(Target(store: WKWebsiteDataStore(forIdentifier: id), who: name, label: name, lane: lane, url: url))
        }
        let siteName = job.site.prefix(1).uppercased() + job.site.dropFirst()
        guard let url = AgentJob.allowedURL(job.url, site: job.site) else {
            return .failure(Refusal(reply: AgentJob.plainError(.badURL), label: siteName.isEmpty ? "Page" : siteName, reason: "address isn't allowed"))
        }
        switch job.site {
        case "profile3": return profile(BrowserSitePolicy.profile3StoreID, "Profile 3", "profile3", url)
        case "profile4": return profile(BrowserSitePolicy.profile4StoreID, "Profile 4", "profile4", url)
        case "profile2": return profile(BrowserSitePolicy.profile2StoreID, "Profile 2", "profile2", url)
        case "web": return .success(Target(store: .default(), who: "Web", label: "Web", lane: "web", url: url))
        case "fansly", "instagram":
            let rows = InstagramProfiles.shared.profiles(site: job.site).enumerated().map {
                AgentJob.AccountRow(site: job.site, index: $0.offset + 1, name: $0.element.name, id: $0.element.id.uuidString)
            }
            switch AgentJob.match(account: job.account, site: job.site, rows: rows) {
            case .one(let row):
                let label = "\(siteName) \(row.index)"
                guard let id = UUID(uuidString: row.id),
                      let found = InstagramProfiles.shared.profiles.first(where: { $0.id == id }) else {
                    return .failure(Refusal(reply: "That account isn't in Frequency.", label: label, reason: "isn't in Frequency"))
                }
                if found.usesDedicatedTunnel {
                    guard let tid = found.tunnelID, !tid.isEmpty,
                          TunnelManager.shared.tunnels.contains(where: { $0.id == tid }) else {
                        return .failure(Refusal(reply: "Pick a VPN tunnel for \(found.name) in Frequency first, so nothing opens on a shared address.",
                                                label: label, reason: "needs a VPN tunnel"))
                    }
                    if TunnelPolicy.assignedOwner(of: tid, excluding: id, profiles: InstagramProfiles.shared.profileRefs()) != nil {
                        return .failure(Refusal(reply: "Another account is already using \(found.name)'s VPN tunnel.",
                                                label: label, reason: "tunnel shared"))
                    }
                } else if found.requireVPN && !VPNWatch.shared.up {
                    return .failure(Refusal(reply: "That \(siteName) account stays offline until the VPN is on, so nothing was opened.",
                                            label: label, reason: "needs the VPN"))
                }
                return .success(Target(store: WKWebsiteDataStore(forIdentifier: id), who: row.name, label: label,
                                       lane: InstagramProfiles.lane(id), url: url,
                                       profileID: id, isolatedTunnel: found.usesDedicatedTunnel))
            case .none:
                return .failure(Refusal(reply: "No \(job.site) account matched \"\(job.account)\".", label: siteName,
                                        reason: "has no account called \"\(job.account)\""))
            case .many(let found):
                let names = found.map(\.name).joined(separator: ", ")
                return .failure(Refusal(reply: "More than one account matches. Use the number or the full name: \(names).", label: siteName,
                                        reason: "has more than one account like \"\(job.account)\""))
            }
        default:
            return .failure(Refusal(reply: AgentJob.plainError(.badURL), label: "Page", reason: "address isn't allowed"))
        }
    }

    // MARK: Answers

    private static func safe(_ id: String) -> String { id.filter { $0.isLetter || $0.isNumber || $0 == "-" } }
    private static func stateFile(_ id: String) -> URL { replies.appendingPathComponent("\(safe(id)).state") }

    /// The script reads this: time spent queued or paused does not count against its patience.
    static func setState(_ state: String, id: String) {
        try? Data(state.utf8).write(to: stateFile(id), options: .atomic)
    }

    func answer(_ object: [String: Any], id: String, legacy: Bool) {
        var object = object
        object["id"] = id
        let data = AgentJob.encode(object)
        if legacy {
            legacyOutbox.append(data)
            return flushLegacy()
        }
        do {
            try data.write(to: Self.replies.appendingPathComponent("\(Self.safe(id)).json"), options: .atomic)
        } catch {
            AppLog.write("agent: couldn't write the answer: \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: Self.stateFile(id))
    }

    private func flushLegacy() {
        legacyFlushTimer?.invalidate()
        legacyFlushTimer = nil
        guard !legacyOutbox.isEmpty else { return }
        let elapsed = Date().timeIntervalSince(legacyWrote)
        guard elapsed > 1.2 else {
            let delay = max(0.05, 1.25 - elapsed)
            legacyFlushTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.flushLegacy() }
            }
            return
        }
        do {
            try legacyOutbox.removeFirst().write(to: Self.folder().appendingPathComponent("reply.json"), options: .atomic)
            legacyWrote = Date()
        } catch {
            AppLog.write("agent: couldn't write the answer: \(error.localizedDescription)")
        }
        if !legacyOutbox.isEmpty {
            legacyFlushTimer = Timer.scheduledTimer(withTimeInterval: 1.25, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.flushLegacy() }
            }
        }
    }

    private func accountsReply(id: String) -> [String: Any] {
        var rows: [[String: Any]] = []
        for site in ["fansly", "instagram"] {
            for (n, p) in InstagramProfiles.shared.profiles(site: site).enumerated() {
                let tunnel = p.tunnelID.flatMap { tid in TunnelManager.shared.tunnels.first { $0.id == tid } }
                let vpnOn = p.usesDedicatedTunnel ? (tunnel?.state == .connected) : VPNWatch.shared.up
                var row: [String: Any] = [
                    "site": site, "index": n + 1, "name": p.name, "id": p.id.uuidString,
                    "needsVPN": p.requireVPN, "vpnOn": vpnOn, "vpnMode": p.vpnMode.rawValue
                ]
                if let tunnel {
                    row["tunnelName"] = tunnel.name
                    row["tunnelState"] = tunnel.state.rawValue
                    if !tunnel.exitIP.isEmpty { row["exitIP"] = tunnel.exitIP }
                    if !tunnel.country.isEmpty { row["country"] = tunnel.country }
                }
                rows.append(row)
            }
        }
        let browser = BrowserModel.shared
        let tabs: [[String: Any]] = browser.tabs.map {
            ["title": $0.title, "url": $0.address, "profile2": $0.profile2, "profile3": $0.profile3,
             "profile4": $0.profile4,
             "onScreen": $0.id == browser.activeID]
        }
        return ["id": id, "ok": true, "op": "accounts", "youAreUsingFrequency": NSApp.isActive,
                "accounts": rows, "tabs": tabs]
    }

    /// Read-only search across Frequency's synced email accounts. Never sends, modifies, or switches tabs.
    private static func mailReply(_ job: AgentJob.Request) async -> [String: Any] {
        guard let db = AppModel.shared.db else {
            return ["ok": false, "op": "mail", "error": "Frequency's mail database isn't open yet."]
        }
        let account = job.account
        let query = job.query
        let sinceMS = job.sinceMS
        let untilMS = job.untilMS
        let limit = job.limit
        let messageID = job.messageID
        let includeBody = job.includeBody
        let (accounts, rawMessages) = await db.read { d -> ([AgentMailAccount], [AgentMailMessage]) in
            let accts = d.agentMailAccounts()
            let msgs = d.agentMailMessages(
                account: account,
                query: query,
                sinceMS: sinceMS,
                untilMS: untilMS,
                limit: limit,
                messageID: messageID,
                includeBody: includeBody
            )
            return (accts, msgs)
        }

        var hydrationAttempts = 0
        let clock = ContinuousClock()
        let hydrationDeadline = clock.now.advanced(by: .seconds(10))
        var hydrated = 0
        var unhydrated = 0
        var items: [[String: Any]] = []
        items.reserveCapacity(rawMessages.count)
        for m in rawMessages {
            if Task.isCancelled {
                return ["ok": false, "op": "mail", "error": "Mail search was cancelled."]
            }
            var bodyText = m.body
            var bodyHydrated = m.hasBody
            let needsBody = includeBody && !m.hasBody
            if needsBody {
                let remainingDuration = clock.now.duration(to: hydrationDeadline)
                let remaining = Double(remainingDuration.components.seconds) + Double(remainingDuration.components.attoseconds) / 1e18
                if hydrationAttempts < 8 && remaining > 0.05 {
                    hydrationAttempts += 1
                    let msgID = m.id
                    // Cap each individual fetch at 3s so one stalled IMAP/Gmail message cannot starve the remaining budget.
                    let perMessageTimeout = min(remaining, 3.0)
                    let fetched = await Self.fetchMailBodyWithTimeout(messageID: msgID, timeout: perMessageTimeout)
                    if let fetched {
                        if !fetched.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            bodyText = fetched.text
                        } else if !fetched.html.isEmpty {
                            let rawHTML = fetched.html
                            bodyText = await Task.detached(priority: .utility) {
                                AgentMailText.stripHTML(rawHTML)
                            }.value
                        } else {
                            bodyText = ""
                        }
                        bodyHydrated = true
                        hydrated += 1
                    } else {
                        unhydrated += 1
                    }
                } else {
                    unhydrated += 1
                }
            }
            var row: [String: Any] = [
                "id": m.id,
                "chatID": m.chatID,
                "account": m.accountEmail,
                "network": m.network,
                "from": m.from,
                "subject": m.subject,
                "tsMS": m.tsMS,
                "isFromMe": m.isFromMe
            ]
            if includeBody {
                // Match SQLite SUBSTR(..., 1, 6001) scalar budget without splitting grapheme clusters.
                let truncated = bodyText.unicodeScalars.count > 6000
                if truncated {
                    var trimmed = String()
                    trimmed.reserveCapacity(6000)
                    var scalarBudget = 0
                    for ch in bodyText {
                        let n = ch.unicodeScalars.count
                        if scalarBudget + n > 6000 { break }
                        trimmed.append(ch)
                        scalarBudget += n
                    }
                    bodyText = trimmed
                }
                row["body"] = bodyText
                row["bodyHydrated"] = bodyHydrated
                row["bodyTruncated"] = truncated
            }
            items.append(row)
        }

        let acctRows: [[String: Any]] = accounts.map {
            ["id": $0.id, "email": $0.email, "displayName": $0.displayName, "network": $0.network, "state": $0.state]
        }
        AppLog.write("agent: mail account=\(account.isEmpty ? "*" : account) results=\(items.count) hydrated=\(hydrated) unhydrated=\(unhydrated)")
        return [
            "ok": true,
            "op": "mail",
            "youAreUsingFrequency": NSApp.isActive,
            "accounts": acctRows,
            "count": items.count,
            "unhydratedCount": unhydrated,
            "messages": items
        ]
    }

    private struct FetchedMailBody: Sendable {
        let text: String
        let html: String
    }

    /// Races a single `mail.body` RPC against a hard deadline so one stalled or non-cancellable
    /// IMAP/Gmail fetch cannot hang the agent mail reply beyond the remaining budget.
    private static func fetchMailBodyWithTimeout(messageID: Int64, timeout: TimeInterval) async -> FetchedMailBody? {
        let clamped = max(0.05, timeout)
        let box = OneShotBox<FetchedMailBody?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.install(continuation)
                let rpcTask = Task { @MainActor in
                    guard !Task.isCancelled,
                          let res = try? await AppModel.shared.core.call("mail.body", ["message_id": messageID]) else {
                        box.finish(nil)
                        return
                    }
                    let b = MailBodyData(res)
                    box.finish(FetchedMailBody(text: b.text, html: b.html))
                }
                let timeoutTask = Task.detached(priority: .utility) {
                    try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                    box.finish(nil)
                }
                box.setTasks(rpc: rpcTask, timeout: timeoutTask)
            }
        } onCancel: {
            box.finish(nil)
        }
    }

    /// Brings the tab a task is waiting in to the front of the main window, in its own space.
    /// Does not take the keyboard from the app you are in.
    static func showHandoffTab(_ id: String) {
        let browser = BrowserModel.shared
        guard let tab = browser.tabs.first(where: { $0.id == id }) else { return }
        let space: StudioSpace = tab.profile4 ? .profile4 : .profile3
        if ![.all, .web, space].contains(StudioMode.shared.activeSpace) { StudioMode.shared.activeSpace = space }
        browser.focus(id)
        AppModel.shared.filter = .webPage(id)
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.windows.first(where: { PageLayerRepair.isMainBrowserWindow($0) && $0.isVisible })?.orderFrontRegardless()
        AppLog.write("agent: showed the tab that is waiting for you (\(tab.profile4 ? "Profile 4" : "Profile 3"))")
    }

    /// The browser closed a tab's page or put it to sleep. If a task was using that page, it has
    /// nothing left to read, and a wait for Done on it ends as "closed".
    func tabPageGone(_ view: WKWebView, tabID: String) {
        for run in runs {
            guard let page = run.page, page.adopted, page.web === view else { continue }
            page.tabPageGone()
            if let h = run.task.handoff, h.tabID == tabID { h.finish(.closed) }
            AppLog.write("agent: the tab a task was reading was closed")
        }
    }
}
