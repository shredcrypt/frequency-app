import AppKit
import SwiftUI
import WebKit

/// One follow or message the AI prepared for an Instagram account. Nothing happens on Instagram until
/// the person presses Send. One press does exactly this one thing.
struct OutboxItem: Codable, Identifiable, Equatable {
    /// `unsure`: it was pressed, but Instagram never showed that it worked. It may have gone out.
    /// `already`: that person was followed (or asked) before, so nothing was pressed.
    enum Status: String, Codable { case waiting, doing, sent, already, unsure, failed, skipped, expired }
    var id: String
    /// The account's name in Frequency, and its short label ("Instagram 1"), for showing only.
    var account: String
    var label: String
    /// The account itself. Names and numbers can move to another account; this can't.
    var lane: String?
    var action: String
    var to: String
    var text: String
    var added: Date
    var status: Status = .waiting
    var detail = ""
    var done: Date?
    /// When the person pressed Send, and whether Instagram's own button was pressed (saved just before it is).
    var approved: Date?
    var pressed: Bool?
    /// A picture of the page when it didn't work, to find out why.
    var shot: String?
    /// It was unsure, and the AI looked on Instagram and said what happened.
    var settled: Bool?
    /// The person has seen that this one didn't go out.
    var seen = false

    var title: String { action == "follow" ? "Follow @\(to)" : "Send to @\(to)" }
    func same(_ user: String) -> Bool { to.caseInsensitiveCompare(user) == .orderedSame }
    /// It went out, or it may have.
    var counts: Bool { [.doing, .sent, .unsure].contains(status) }
}

@MainActor
@Observable
final class AgentOutbox {
    static let shared = AgentOutbox()
    struct Refused: Error { let why: String }

    private(set) var items: [OutboxItem] = []
    /// Moves every half minute while something waits, so old messages and the next day's follow show up by themselves.
    private(set) var now = Date()
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private static let encoder = JSONEncoder()
    @ObservationIgnored private static let decoder = JSONDecoder()
    @ObservationIgnored private static let reportFormatter = ISO8601DateFormatter()

    /// A reply written yesterday may no longer fit the conversation.
    static let messageLife: TimeInterval = 24 * 3600
    /// One follow a day for each account. The rest of the list waits for the next days.
    static let followsPerDay = 1

    init(file: URL? = nil) {
        self.file = file ?? AgentDesk.folder().appendingPathComponent("outbox.json")
        load()
        scheduleNextTick()
    }

    /// The saved list is there but can't be read. Without it nobody knows what already went out, so nothing is
    /// added, pressed or saved until it can be read again.
    private(set) var unreadable = false
    static let unreadableNote = "Frequency can't read its list of what already went out, so nothing more goes out. Ask your AI to look at outbox.json in Frequency's agent folder."

    private func load() {
        let was = unreadable
        unreadable = false
        if FileManager.default.fileExists(atPath: file.path) {
            do { items = try Self.decoder.decode([OutboxItem].self, from: Data(contentsOf: file)) } catch {
                unreadable = true
                if !was { AppLog.write("outbox: the saved list couldn't be read; nothing goes out until it can: \(error)") }
                return
            }
        }
        // Frequency was closed in the middle of one. If Instagram's button was already pressed it may have gone
        // out, so it is never tried again. If not, it waits for a new press.
        let cut = items.indices.filter { items[$0].status == .doing }
        for i in cut where items[i].pressed == true {
            items[i].status = .unsure
            items[i].done = items[i].approved ?? Date()   // the day it was pressed, not the day Frequency opened again
            items[i].detail = "Frequency closed while this was being done. Check it on Instagram."
        }
        for i in cut where items[i].pressed != true { items[i].status = .waiting; items[i].approved = nil }
        // Pictures of what went wrong are kept 30 days.
        let dated = items.indices.filter { items[$0].shot != nil && Date().timeIntervalSince(items[$0].done ?? .distantPast) > 30 * 86400 }
        for i in dated {
            if let shot = items[i].shot { try? FileManager.default.removeItem(atPath: shot) }
            items[i].shot = nil
        }
        if !cut.isEmpty || !dated.isEmpty { save() }
    }

    /// What the button may offer now, oldest first: no old messages, one follow a day for each account, and
    /// nothing for an account you paused (or Instagram limited).
    var ready: [OutboxItem] { offer.filter { !Self.paused($0) } }
    /// Something is waiting, but only for accounts that are paused.
    var onHold: Bool { ready.isEmpty && !offer.isEmpty }
    private static func paused(_ i: OutboxItem) -> Bool { AgentActivity.shared.pauses[i.lane ?? ""] != nil }

    private var offer: [OutboxItem] {
        var follows: [String: Int] = [:]
        for i in items where i.action == "follow" && (i.counts || i.pressed == true) && Calendar.current.isDate(i.done ?? now, inSameDayAs: now) {
            follows[i.lane ?? "", default: 0] += 1
        }
        return items.filter { i in
            guard i.status == .waiting, !old(i) else { return false }
            guard i.action == "follow" else { return true }
            follows[i.lane ?? "", default: 0] += 1
            return follows[i.lane ?? "", default: 0] <= Self.followsPerDay
        }
    }

    /// The next one the button is about. One account does one thing at a time.
    var next: OutboxItem? {
        let busy = Set(items.filter { $0.status == .doing }.map(\.lane))
        return ready.first { !busy.contains($0.lane) }
    }
    var doing: OutboxItem? { items.first { $0.status == .doing } }
    var problems: [OutboxItem] { items.filter { ($0.status == .failed || $0.status == .unsure) && !$0.seen } }

    private func old(_ i: OutboxItem) -> Bool { i.action == "message" && Date().timeIntervalSince(i.added) > Self.messageLife }

    /// Schedules a lightweight wake only while something is waiting or unreadable; idle outboxes run zero timers.
    private func scheduleNextTick() {
        tickTask?.cancel()
        tickTask = nil
        let delay: Duration
        if unreadable {
            delay = .seconds(10)
        } else if items.contains(where: { $0.status == .waiting }) {
            delay = .seconds(30)
        } else {
            return
        }
        tickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.tick()
        }
    }

    func tick() {
        defer { scheduleNextTick() }
        if unreadable, abs(Date().timeIntervalSince(now)) >= 10 { now = Date(); load() }
        guard items.contains(where: { $0.status == .waiting }), abs(Date().timeIntervalSince(now)) >= 30 else { return }
        now = Date()
        let stale = items.indices.filter { items[$0].status == .waiting && old(items[$0]) }
        guard !stale.isEmpty else { return }
        for i in stale {
            items[i].status = .expired
            items[i].done = now
            items[i].detail = "Not sent within a day, so it was dropped. Read the chat again before writing a new one."
        }
        save()
    }

    func add(_ job: AgentJob.Request, label: String, account: String, lane: String) -> Result<String, Refused> {
        func no(_ why: String) -> Result<String, Refused> { .failure(Refused(why: why)) }
        if unreadable { return no(Self.unreadableNote) }
        let theirs = items.filter { $0.same(job.to) && $0.action == job.action }
        let here = theirs.filter { $0.lane == lane }
        func same(_ i: OutboxItem) -> Bool { InstagramSight.plain(i.text) == InstagramSight.plain(job.message) }
        if let w = here.first(where: { $0.status == .waiting && !old($0) }) {
            if same(w) { return .success(w.id) }   // the same thing twice is one thing
            return no("A message to @\(job.to) is already waiting for the person (item \(w.id)). Remove that one first, or wait until it is sent.")
        }
        if here.contains(where: { $0.status == .doing }) { return no("One for @\(job.to) is being done right now. Look at the outbox again in a minute.") }
        if !job.again {
            if here.last(where: { $0.counts })?.status == .unsure {
                return no("The last one for @\(job.to) may have gone out. Check it on Instagram first, then use --again.")
            }
            if job.action == "message", here.contains(where: { $0.counts && same($0) }) {
                return no("@\(job.to) already got exactly that message. Use --again only if the person wants it sent twice.")
            }
            if job.action == "follow", let f = theirs.first(where: { $0.status == .waiting || $0.status == .already || $0.counts }) {
                return no("@\(job.to) was already followed, or is in line, on \(f.label).")
            }
        }
        items.append(OutboxItem(id: UUID().uuidString, account: account, label: label, lane: lane, action: job.action, to: job.to,
                                text: job.message, added: Date()))
        now = Date()
        guard save() else {
            items.removeLast()
            return no("Frequency couldn't save the outbox, so nothing was added.")
        }
        scheduleNextTick()
        AppLog.write("outbox: \(job.action) added for \(label), waiting for your click")
        return .success(items[items.count - 1].id)
    }

    func remove(_ id: String) -> Bool {
        guard items.contains(where: { $0.id == id && $0.status == .waiting }) else { return false }
        items.removeAll { $0.id == id }
        save()
        scheduleNextTick()
        return true
    }

    /// An unsure one, after someone looked at it on Instagram.
    func settle(_ id: String, went: Bool) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id && $0.status == .unsure }) else { return false }
        items[i].status = went ? .sent : .failed
        items[i].detail = went ? "The AI looked on Instagram: it went out." : "The AI looked on Instagram: it didn't go out."
        items[i].settled = true
        items[i].seen = true
        save()
        return true
    }

    /// Frequency sent something in this chat before, so it can't be empty.
    func hasWritten(_ i: String) -> Bool {
        guard let me = items.first(where: { $0.id == i }) else { return false }
        return items.contains { $0.id != i && $0.lane == me.lane && $0.same(me.to) && $0.action == "message" && $0.status == .sent }
    }

    /// What the person should know before pressing: this one, or something like it, was done before.
    func before(_ i: OutboxItem) -> String? {
        let theirs = items.filter { $0.id != i.id && $0.same(i.to) && $0.action == i.action }
        // Pressed before, and only the AI's look says that it didn't arrive.
        func same(_ o: OutboxItem) -> Bool { InstagramSight.plain(o.text) == InstagramSight.plain(i.text) }
        func tried(_ o: OutboxItem) -> Bool { o.status == .failed && o.settled == true }
        func second(_ o: OutboxItem) -> String { "Second try. The first was \(day(o)), and the AI saw on Instagram that it didn't go out." }
        func day(_ o: OutboxItem) -> String { (o.done ?? o.added).formatted(date: .abbreviated, time: .shortened) }
        if i.action == "follow" {
            guard let o = theirs.last(where: { $0.counts || $0.status == .already }) else { return theirs.last(where: tried).map(second) }
            return "Already \(o.status == .unsure ? "tried (it may have worked)" : "followed") from \(accountName(o)), \(day(o))."
        }
        let here = theirs.filter { $0.lane == i.lane && $0.counts }
        if let o = here.last(where: same) { return "They \(o.status == .unsure ? "may already have got" : "already got") exactly this, \(day(o))." }
        if let o = theirs.last(where: { $0.lane == i.lane && same($0) && tried($0) }) { return second(o) }
        return here.last.flatMap { $0.status == .unsure ? "The last message to them, \(day($0)), may have gone out: \($0.text)" : nil }
    }

    /// The person pressed Send on this item.
    func approve(_ id: String) {
        guard !unreadable, !AppLock.shared.locked, next?.id == id, let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].status = .doing
        items[i].approved = Date()
        items[i].pressed = false
        // Saved first: after a crash it must not look as if it was never pressed.
        guard save() else { return finish(id, .failed, "Frequency couldn't save the outbox, so nothing was done.") }
        AppLog.write("outbox: you pressed Send for one \(items[i].action) on \(items[i].label)")
        if let reason = AgentDesk.shared.start(items[i]) { finish(id, .failed, reason) }
    }

    /// Called right before Instagram's own button is pressed, and again if that press turned out not to happen.
    func setPressed(_ id: String, _ value: Bool) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return false }
        items[i].pressed = value
        return save()
    }

    /// Nothing was pressed, so the Send button offers it again.
    func putBack(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].status = .waiting
        items[i].approved = nil
        items[i].pressed = false
        now = Date()
        save()
        scheduleNextTick()
        AppLog.write("outbox: one \(items[i].action) on \(items[i].label) went back behind the button")
    }

    /// A pause takes the press back, even if Done comes a moment later. What was already pressed on Instagram
    /// is only checked after that, so it isn't touched.
    func withdraw(lane: String) {
        for i in items.indices where items[i].status == .doing && items[i].lane == lane && items[i].pressed != true { items[i].approved = nil }
    }

    /// The account was removed: what still waited for it can never go out. What already went out stays on record.
    func drop(lane: String) {
        for i in items where i.lane == lane && i.status == .waiting { finish(i.id, .skipped, "Its account was removed from Frequency.") }
    }

    func skip(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), item.status == .waiting else { return }
        finish(id, .skipped, "The person skipped it.")
    }

    func finish(_ id: String, _ status: OutboxItem.Status, _ detail: String, shot: String? = nil) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].status = status
        items[i].detail = detail
        items[i].shot = shot
        items[i].done = Date()
        now = Date()
        save()
        scheduleNextTick()
        AppLog.write("outbox: one \(items[i].action) on \(items[i].label) \(status.rawValue)")
    }

    /// Only the ones that were on the card. The rest come up next.
    func saw(_ shown: [OutboxItem]) {
        for i in items.indices where shown.contains(where: { $0.id == items[i].id }) { items[i].seen = true }
        save()
    }

    /// The test app's check starts and ends with an empty list.
    func emptyForCheck() {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        items = []
        unreadable = false
        save()
        scheduleNextTick()
    }

    func report() -> [[String: Any]] {
        let f = Self.reportFormatter
        f.timeZone = .current
        let names = Dictionary(InstagramProfiles.shared.profiles(site: "instagram").map { (InstagramProfiles.lane($0.id), $0.name) }) { a, _ in a }
        return items.map { i in
            var d: [String: Any] = ["item": i.id, "account": names[i.lane ?? ""] ?? i.account, "label": i.label, "action": i.action, "to": i.to, "text": i.text,
                                    "status": (i.status == .waiting && old(i) ? .expired : i.status).rawValue,
                                    "detail": i.detail, "added": f.string(from: i.added)]
            if let done = i.done { d["done"] = f.string(from: done) }
            if let shot = i.shot { d["shot"] = shot }
            if i.settled == true { d["settledByAI"] = true }
            return d
        }
    }

    /// The account's name as it is now, with its place in the sidebar.
    func accountName(_ i: OutboxItem) -> String {
        let all = InstagramProfiles.shared.profiles(site: "instagram")
        guard let n = all.firstIndex(where: { InstagramProfiles.lane($0.id) == i.lane }) else { return i.account }
        let place = "Instagram \(n + 1)"
        return all[n].name == place ? place : "\(all[n].name) (\(place))"
    }

    /// Finished ones stay: they are what stops a second follow or the same message twice.
    @discardableResult
    private func save() -> Bool {
        if unreadable { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(items).write(to: file, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            AppLog.write("outbox: couldn't save: \(error.localizedDescription)")
            return false
        }
    }
}

// MARK: - On the page

extension AgentRun {
    struct Failed: LocalizedError {
        let why: String
        var errorDescription: String? { why }
    }

    private var signIn: String { "\(target.label) needs you on Instagram first: it is signed out, or Instagram wants a check." }

    /// The VPN can go off, or the account can be removed, at any moment.
    private func online() throws {
        if AgentJob.isInstagram("https://\(target.url?.host ?? "")"), let why = AgentDesk.blocked(lane: target.lane, pageOpen: true) { throw Failed(why: why) }
    }

    /// Now, without the time this task stood paused.
    private var clock: Date { Date().addingTimeInterval(-heldFor) }

    /// One look at the page. Signed out and Instagram's warnings stop everything, wherever they show up.
    private func look(_ hidden: AgentPage, _ user: String) async throws -> InstagramSight {
        try online()
        let raw = try await hidden.script(InstagramSight.script(user: user))
        guard let sight = try? JSONDecoder().decode(InstagramSight.self, from: Data(raw.utf8)) else { throw AgentPageError.timedOut }
        if let warning = sight.warning {
            AgentActivity.shared.pause(lane: target.lane, label: target.label)
            throw Failed(why: "Instagram put up a warning: \"\(warning.prefix(90))\". \(target.label) is paused now, so nothing else goes out there until you press Done. Give it a few days.")
        }
        if sight.place == .signedOut { throw Failed(why: signIn) }
        return sight
    }

    /// Waits for the profile of `user` with one of these buttons. They don't all show up in the same moment.
    private func openProfile(_ hidden: AgentPage, user: String, _ needs: [String]) async throws -> InstagramSight {
        guard await store.httpCookieStore.allCookies().contains(where: {
            $0.name == "sessionid" && !$0.value.isEmpty && ($0.domain == "instagram.com" || $0.domain.hasSuffix(".instagram.com"))
        }) else { throw Failed(why: signIn) }
        var buttons: [String] = []
        do {
            return try await waitFor(25, "") {
                let sight = try await self.look(hidden, user)
                if sight.place == .missing { throw Failed(why: "There is no Instagram account called @\(user), or it can't be seen from here.") }
                buttons = sight.place == .profile ? sight.buttons : []
                return needs.contains(where: buttons.contains) ? sight : nil
            }
        } catch let f as Failed where f.why.isEmpty {
            throw Failed(why: buttons.isEmpty ? "@\(user)'s profile didn't open the way Frequency knows it. Instagram has to be in English."
                         : "Instagram doesn't offer \(needs[0]) on @\(user)'s profile.")
        }
    }

    /// A press that belongs to the Send button, or that only opens a chat.
    private func press(_ hidden: AgentPage, _ target: String, _ seconds: TimeInterval, about: (() -> Bool)? = nil) async throws -> String? {
        ownPress = true
        defer { ownPress = false }
        return try await hidden.nativeClick(target, until: Date().addingTimeInterval(seconds), about: about)
    }

    /// The one press that follows or sends. Written down in the moment before it happens, so a crash can't hide
    /// it, and anything that stops it earlier (a pause, a missing button) leaves it as not pressed.
    private func pressForReal(_ hidden: AgentPage, _ target: String, _ what: String) async throws {
        try await gate()
        try online()
        let why = try await press(hidden, target, 8) {
            self.outboxPressed = AgentOutbox.shared.setPressed(self.job.id, true)
            return self.outboxPressed
        }
        if let why {
            outboxPressed = false
            _ = AgentOutbox.shared.setPressed(job.id, false)
            throw Failed(why: "Couldn't press \(what) (\(why)), so nothing went out.")
        }
    }

    private static let button = #"[data-fq-top] button, [data-fq-top] [role="button"]"#

    /// From the profile to the chat, with the right person checked. Types and sends nothing.
    func openChat(_ hidden: AgentPage, user: String) async throws {
        _ = try await openProfile(hidden, user: user, ["Message"])
        if let why = try await press(hidden, "\(Self.button)|Message", 10) { throw Failed(why: "Couldn't open the chat (\(why)).") }
        _ = try await waitFor(25, "The chat with @\(user) didn't open, or Frequency couldn't be sure it was theirs, so nothing was typed.") { () -> Bool? in
            let sight = try await self.look(hidden, user)
            if sight.asksNotNow { _ = try await self.press(hidden, #"[role="dialog"] button|Not Now"#, 2); return nil }
            return sight.chat == nil ? nil : true
        }
    }

    /// The chat once it stands still: older messages are drawn after the box, so it is looked at until nothing
    /// changes any more, and an empty one a little longer.
    private func steadyChat(_ hidden: AgentPage, user: String) async throws -> (sight: InstagramSight, chat: InstagramSight.Chat) {
        var last: [InstagramSight.Line]?, since = Date()
        return try await waitFor(20, "The chat with @\(user) kept loading or changing, so it wasn't read and nothing was sent.") {
            let sight = try await self.look(hidden, user)
            guard let chat = sight.chat else { last = nil; return nil }
            if last != chat.lines { last = chat.lines; since = Date(); return nil }
            if chat.lines.isEmpty && chat.loading { return nil }
            return Date().timeIntervalSince(since) > (chat.lines.isEmpty ? 4 : 1.5) ? (sight, chat) : nil
        }
    }

    /// The chat line by line, with whose side each one stands on.
    func readChat(_ hidden: AgentPage, user: String) async throws -> [[String: Any]] {
        try await steadyChat(hidden, user: user).chat.lines.map { ["from": $0.from.rawValue, "text": InstagramSight.plain($0.text)] }
    }

    /// Runs only after the person pressed Send. Does that one follow or message, checks that it worked,
    /// and never tries twice.
    func performApproved(url: URL, hidden: AgentPage) async -> (failure: String?, note: String?) {
        func end(_ status: OutboxItem.Status, _ detail: String) async -> (failure: String?, note: String?) {
            let bad = status == .failed || status == .unsure
            AgentOutbox.shared.finish(job.id, status, detail, shot: bad ? await keepShot(hidden) : nil)
            let follow = job.action == "follow"
            switch status {
            case .sent: return (nil, follow ? "Followed @\(job.to)" : "Sent to @\(job.to)")
            case .already: return (nil, detail)
            default: return ((follow ? "couldn't follow: " : "couldn't send: ") + detail, nil)
            }
        }
        do {
            try await gate()
            try online()
            // It can stand in line behind other tasks. A press from a while ago is not a press for now.
            let item = AgentOutbox.shared.items.first { $0.id == job.id }
            guard let approved = item?.approved, Date().timeIntervalSince(approved) < 300 else { throw AgentStop.putBack }
            do { try await hidden.load(url, for: self, store: store, timeout: 45) } catch AgentPageError.timedOut {
                AppLog.write("outbox: the page didn't finish loading; carrying on with what it shows")
            }
            if job.action == "follow" { return try await follow(hidden, end) }
            return try await message(hidden, end)
        } catch AgentStop.putBack {
            AgentOutbox.shared.putBack(job.id)
            return (nil, "Nothing was pressed. It is back behind the Send button.")
        } catch AgentStop.tunnelBlocked(let reason) {
            return await end(outboxPressed ? .unsure : .failed, reason)
        } catch let f as Failed {
            return await end(outboxPressed ? .unsure : .failed, f.why)
        } catch {
            return await end(outboxPressed ? .unsure : .failed, outboxPressed ? "The page closed before Instagram confirmed it. Check it on Instagram." : "It didn't work (\(error.localizedDescription)).")
        }
    }

    /// Its own folder, so later pictures of other tasks don't push it out.
    private func keepShot(_ hidden: AgentPage) async -> String? {
        guard let data = await hidden.snapshotJPEG(width: 1100) else { return nil }
        let folder = AgentDesk.folder().appendingPathComponent("outbox-shots", isDirectory: true)
        let file = folder.appendingPathComponent("\(job.id).jpg")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            return file.path
        } catch { return nil }
    }

    /// The proof: the page is loaded again, so what it shows now comes from Instagram and not from the click.
    /// The old page gets a mark first. While the mark is still there, nothing new has arrived and nothing is proven.
    private func reload(_ hidden: AgentPage) async throws {
        // An address with a # part would only scroll the old page.
        guard let old = hidden.web?.url, var parts = URLComponents(url: old, resolvingAgainstBaseURL: false) else {
            throw Failed(why: "The page closed before Instagram confirmed it. Check it on Instagram.")
        }
        parts.fragment = nil
        try online()
        guard try await value(hidden, "(window.fqOld = 'old')") == "old" else { throw AgentPageError.timedOut }
        do { try await hidden.navigate(parts.url ?? old, timeout: 45, fresh: true) } catch AgentPageError.timedOut {
            AppLog.write("outbox: the second look didn't finish loading")
        }
        _ = try await waitFor(5, "Instagram didn't load again, so it isn't confirmed. Check it on Instagram.") { () -> Bool? in
            try await self.value(hidden, "(window.fqOld || 'new')") == "new" ? true : nil
        }
    }

    private typealias End = (OutboxItem.Status, String) async -> (failure: String?, note: String?)

    private func follow(_ hidden: AgentPage, _ end: End) async throws -> (failure: String?, note: String?) {
        task.update("Following @\(job.to)…")
        let top = try await openProfile(hidden, user: job.to, ["Follow", "Follow Back", "Following", "Requested"])
        if top.followed != nil { return await end(.already, "@\(job.to) was already followed or asked, so nothing was pressed.") }
        guard let name = ["Follow", "Follow Back"].first(where: top.buttons.contains) else { throw Failed(why: "The Follow button wasn't there.") }
        try await pressForReal(hidden, "\(Self.button)|\(name)", "Follow")
        // Instagram can show Following for a moment and then take it back, so it has to stay.
        var since: Date?
        _ = try await waitFor(15, "Instagram didn't keep showing it as followed. Check it on Instagram.") { () -> Bool? in
            guard try await self.look(hidden, self.job.to).followed != nil else { since = nil; return nil }
            since = since ?? self.clock
            return self.clock.timeIntervalSince(since!) > 2.5 ? true : nil
        }
        try await reload(hidden)
        let kept = try await waitFor(25, "After loading the profile again, Instagram didn't show it as followed. Check it on Instagram.") {
            try await self.look(hidden, self.job.to).followed
        }
        return await end(.sent, kept)
    }

    private func message(_ hidden: AgentPage, _ end: End) async throws -> (failure: String?, note: String?) {
        task.update("Writing to @\(job.to)…")
        let text = InstagramSight.plain(job.message)
        try await openChat(hidden, user: job.to)
        let opened = clock
        var before = try await steadyChat(hidden, user: job.to), beforeAt = clock
        // Exactly this text, left from a press that was cut off, is used as it is. Anything else is yours.
        let draft = InstagramSight.plain(before.chat.draft)
        guard draft.isEmpty || draft == text else { throw Failed(why: "There was already something typed in that chat, so it was left alone.") }
        if let why = try await press(hidden, "[data-fq-box]", 8) { throw Failed(why: "Couldn't click the message box (\(why)).") }
        _ = try await waitFor(5, "The message box didn't take the cursor, so nothing was typed.") { () -> Bool? in
            let js = "(() => { const b = document.querySelector('[data-fq-box]'), a = document.activeElement; return b && a && (b === a || b.contains(a)) ? 'yes' : 'no' })()"
            return try await self.value(hidden, js) == "yes" ? true : nil
        }
        try await gate()
        do {
            if draft.isEmpty {
                let still = "(() => { const b = document.querySelector('[data-fq-box]'), a = document.activeElement; return !!(b && a && (b === a || b.contains(a))) })()"
                guard try await hidden.typeText(job.message, still: still) else { throw Failed(why: "The message box lost the cursor while the message was typed, so it was not sent.") }
            } else if !hidden.takeCursor() { throw Failed(why: "The page closed.") }
            var send = ""
            func ready() async throws -> Bool? {
                guard let chat = try await look(hidden, job.to).chat else { return nil }
                send = chat.send
                return !send.isEmpty && InstagramSight.plain(chat.draft) == text ? true : nil
            }
            do { _ = try await waitFor(8, "", ready) } catch let f as Failed where f.why.isEmpty {
                throw Failed(why: !send.isEmpty ? "The box didn't show your message exactly, so it was not sent." : "Instagram's Send button wasn't there, so it was not sent.")
            }
            // Messages can have come in while this was typed. What counts is the chat right before the press.
            before = try await steadyChat(hidden, user: job.to)
            beforeAt = clock
            if InstagramSight.isEmpty(before.chat, besides: text), AgentOutbox.shared.hasWritten(job.id) {
                throw Failed(why: "The chat with @\(job.to) looked empty, but Frequency has sent messages there. Instagram wasn't ready, so it was not sent.")
            }
            guard try await ready() == true else { throw Failed(why: "The chat changed while the message was typed, so it was not sent.") }
            // Looked up once more in the moment of the click: if Instagram turned it into another button, nothing is pressed.
            try await pressForReal(hidden, send == "text" ? "[data-fq-send]|Send" : #"[data-fq-send][aria-label="Send"], [data-fq-send]:has(svg[aria-label="Send"])"#, "Send")
        } catch {
            // Send wasn't pressed, so the text, or as much of it as was typed, doesn't stay behind in that chat either.
            if !outboxPressed { await clearDraft(hidden, text) }
            throw error
        }
        // The glide to Send can take a moment after `before` was read; don't count that as time the chat was watched.
        let clicked = clock, watched = beforeAt.timeIntervalSince(opened)
        // Instagram draws the message at once and only then sends it. So it has to be there right away, and stay.
        try await proof(hidden, text, before, from: clicked, within: 5, stays: 3, emptyBox: true, "Instagram didn't show it as sent. Check the chat.")
        // A chat page comes back as it was. A small chat on top of the profile has to be opened again.
        let page = hidden.web?.url?.path.hasPrefix("/direct/") == true
        try await reload(hidden)
        if !page { try await openChat(hidden, user: job.to) }
        // Old messages that load slowly would have shown up while the chat was watched before the press. So only a
        // line that is there sooner than that after opening the chat is the new one.
        try await proof(hidden, text, before, from: nil, within: watched, stays: 1.5, emptyBox: false, "After loading the chat again, the message wasn't there. Check the chat.")
        return await end(.sent, "")
    }

    /// Waits until the chat is what it was before the press plus exactly this message. The message must show up
    /// `within` so many seconds (counted `from` a moment, or from when the chat is there), and then nothing may
    /// change for as long as `stays` says. `emptyBox`: it must also have left the message box.
    private func proof(_ hidden: AgentPage, _ text: String, _ before: (sight: InstagramSight, chat: InstagramSight.Chat), from: Date?,
                       within: TimeInterval, stays: TimeInterval, emptyBox: Bool, _ missing: String) async throws {
        var start = from, shown: Date?, still = clock, lines: [InstagramSight.Line] = [], last = InstagramSight.Arrival.notThere
        do {
            _ = try await waitFor(25, "") { () -> Bool? in
                let sight = try await self.look(hidden, self.job.to)
                guard let chat = sight.chat else { shown = nil; return nil }
                let now = self.clock
                start = start ?? now
                last = InstagramSight.arrival(of: text, before: before.chat, now: chat, alertsBefore: before.sight.alerts, alertsNow: sight.alerts)
                if last == .refused { throw Failed(why: "Instagram says the message wasn't delivered. Check the chat.") }
                guard last == .arrived, !emptyBox || InstagramSight.plain(chat.draft).isEmpty else { shown = nil; return nil }
                if shown == nil || lines != chat.lines { still = now; lines = chat.lines }
                shown = shown ?? now
                if shown!.timeIntervalSince(start!) > within { throw Failed(why: "The message showed up so late that it could be an old one, so it isn't certain. Check the chat.") }
                return now.timeIntervalSince(still) > stays ? true : nil
            }
        } catch let f as Failed where f.why.isEmpty {
            throw Failed(why: last == .unclear ? "The chat doesn't look like it did before the press, so it isn't certain. Check the chat." : missing)
        }
    }

    /// Takes back what was typed, and only if the box holds exactly that or its beginning (stopped between letters).
    private func clearDraft(_ hidden: AgentPage, _ text: String) async {
        func left() async -> Bool { (try? await look(hidden, job.to))?.chat.map { let d = InstagramSight.plain($0.draft); return !d.isEmpty && text.hasPrefix(d) } ?? false }
        guard await left() else { return }
        _ = try? await hidden.script("(() => { const b = document.querySelector('[data-fq-box]'); b.focus(); getSelection().selectAllChildren(b); return 'ok' })()")
        try? await Task.sleep(for: .milliseconds(100))   // the page hears about a selection a moment later
        hidden.web?.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        try? await Task.sleep(for: .milliseconds(300))
        AppLog.write("outbox: the text that wasn't sent was \(await left() ? "NOT " : "")removed from the chat")
    }

    /// Asks again until there is an answer. Time spent paused doesn't count. A page that is just moving to
    /// the next address can't answer for a moment; that is not a failure.
    private func waitFor<T>(_ seconds: TimeInterval, _ why: String, _ check: () async throws -> T?) async throws -> T {
        var until = Date().addingTimeInterval(seconds)
        while Date() < until {
            until += try await gate()
            do { if let v = try await check() { return v } } catch let e where !(e is Failed || e is AgentStop || e is CancellationError) {}
            try await Task.sleep(for: .milliseconds(400))
        }
        throw Failed(why: why)
    }

    private func value(_ hidden: AgentPage, _ js: String) async throws -> String {
        let raw = try await hidden.script(js)
        let v = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed)
        if v is [String: Any] || raw.isEmpty { throw AgentPageError.timedOut }   // the script itself failed: never "nothing typed"
        return v as? String ?? raw
    }
}

// MARK: - The button

/// A press counts only for the item whose card is on screen, and has been for a moment. Clicking the button
/// closes the card first (that is how macOS pop-ups work), so the moment right after that still counts.
struct OutboxSeen {
    private(set) var id: String?
    private var from = Date.distantFuture
    private var closed: Date?

    mutating func show(_ item: String?, at now: Date = Date()) {
        if item != id || closed != nil { id = item; from = now }
        closed = nil
    }
    mutating func close(at now: Date = Date()) { if closed == nil { closed = now } }
    func allows(_ item: String, at now: Date = Date()) -> Bool {
        id == item && now.timeIntervalSince(from) > 0.4 && (closed.map { now.timeIntervalSince($0) < 0.4 } ?? true)
    }
}

/// "Send" in the toolbar. Grey when nothing needs you, blue when something does. The card under it shows
/// who it is for and the whole message.
struct OutboxButton: View {
    let height: CGFloat
    let font: Font
    @State private var box = AgentOutbox.shared
    @State private var lock = AppLock.shared
    @State private var showCard = false
    @State private var hoverTask: Task<Void, Never>?
    @State private var seen = OutboxSeen()

    var body: some View {
        let next = lock.locked ? nil : box.next
        let bad = !lock.locked && (box.unreadable || next == nil && !box.problems.isEmpty)
        Button(action: press) {
            HStack(spacing: 4) {
                Image(systemName: bad ? "exclamationmark.triangle.fill" : "paperplane.fill").font(.system(size: 9, weight: .bold))
                Text(verbatim: next.map(Self.short) ?? (bad ? "Check" : box.doing != nil ? "Sending…" : box.onHold ? "Paused" : "Send")).font(font).lineLimit(1)
                if next != nil, box.ready.count > 1 { Text("\(box.ready.count)").font(font).monospacedDigit().opacity(0.8) }
            }
            .foregroundStyle(next != nil ? Color.white : bad ? Color.orange : Color.secondary)
            .padding(.horizontal, 9)
            .frame(height: height)
            .background(Capsule().fill(next != nil ? Color.accentColor : Color.primary.opacity(0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(next.map { "\($0.title). \($0.text)" } ?? (bad ? "Something didn't go out" : "Send, nothing is waiting"))
        .onHover { hover($0) }
        .popover(isPresented: $showCard, arrowEdge: .bottom) {
            OutboxCard(send: { if seen.allows($0) { box.approve($0); closeIfDone() } }, close: { showCard = false })
                .onHover { hover($0) }
        }
        .onChange(of: showCard) { _, open in if open { seen.show(box.next?.id) } else { seen.close() } }
        .onChange(of: box.next?.id) { _, id in if showCard { seen.show(id) } }
        .onChange(of: lock.locked) { _, locked in if locked { showCard = false } }
    }

    /// Long names are cut here; the card has the whole one.
    private static func short(_ i: OutboxItem) -> String {
        i.to.count <= 16 ? i.title : i.title.replacingOccurrences(of: i.to, with: i.to.prefix(14) + "…")
    }

    private func press() {
        hoverTask?.cancel()
        guard !lock.locked else { return }
        if let next = box.next, seen.allows(next.id) {
            box.approve(next.id)
            closeIfDone()
        } else {
            showCard = true
        }
    }

    private func closeIfDone() { if box.next == nil { showCard = false } }

    private func hover(_ inside: Bool) {
        hoverTask?.cancel()
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(inside ? 120 : 600))
            if Task.isCancelled { return }
            showCard = inside && !lock.locked && (box.unreadable || box.onHold || box.next != nil || !box.problems.isEmpty)
        }
    }
}

struct OutboxCard: View {
    let send: (String) -> Void
    let close: () -> Void
    @State private var box = AgentOutbox.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let next = box.next {
                Text(verbatim: "\(next.title) from \(box.accountName(next))").font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if !next.text.isEmpty {
                    Text(verbatim: next.text).font(.system(size: 13)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if box.now.timeIntervalSince(next.added) > 3600 {
                        Text("Written \(next.added, format: .relative(presentation: .numeric)). They may have written since.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let before = box.before(next) {
                    Label { Text(verbatim: before) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Skip") { box.skip(next.id) }.help("Don't do this one")
                    Spacer()
                    Button(next.action == "follow" ? "Follow" : "Send") { send(next.id) }.buttonStyle(.borderedProminent)
                }
            }
            if !box.problems.isEmpty {
                if box.next != nil { Divider() }
                // A few at a time, so the card stays small and Got It only covers what was on it.
                let shown = Array(box.problems.suffix(3).reversed()), more = box.problems.count - shown.count
                ForEach(shown) { f in
                    Text(verbatim: "\(f.title) from \(box.accountName(f)): \(f.status == .unsure ? "it may have gone out." : "nothing went out.") \(f.detail)")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Got It") { box.saw(shown); if box.next == nil && box.problems.isEmpty { close() } }.controlSize(.small)
                    if more > 0 { Text("\(more) more after these").font(.caption).foregroundStyle(.secondary) }
                }
            }
            if box.unreadable {
                Text(verbatim: AgentOutbox.unreadableNote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if box.next == nil && box.problems.isEmpty {
                Text(box.onHold ? "This account is paused. Press Done on its pause to go on." : "Nothing is waiting for you.").foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
    }
}
