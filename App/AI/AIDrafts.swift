import AppKit
import Carbon.HIToolbox
import SwiftUI

enum AITone: String, CaseIterable, Identifiable {
    case shorter
    case playful
    case direct
    case question
    case warmer
    case spicy

    var id: String { rawValue }

    var label: String {
        switch self {
        case .shorter: return "Shorter"
        case .playful: return "Playful"
        case .direct: return "Direct"
        case .question: return "Ask Q"
        case .warmer: return "Warmer"
        case .spicy: return "Spicy"
        }
    }

    static func chips(for network: String) -> [AITone] {
        var list: [AITone] = [.shorter, .playful, .direct, .question, .warmer]
        if network == "fanvue" || network == "signal" {
            list.append(.spicy)
        }
        return list
    }
}

@MainActor
@Observable
final class AIDrafts {
    static let shared = AIDrafts()
    var drafts: [Int64: AIDraft] = [:]
    var working: Set<Int64> = []
    /// Of those, the ones still waiting for their turn behind other chats' drafts.
    var inLine: Set<Int64> = []
    var errors: [Int64: String] = [:]
    @ObservationIgnored private var hotKey: AIHotKey?
    var hotKeyLabel = "⌥Space"

    // Settings mirrored from the engine (refreshed at launch and whenever AI settings change).
    var hasKey = false
    var enabled = true
    var popupOn = true
    var networks: Set<String> = ["signal"]
    /// May the AI look at photos people send? "on", "off", or "" = not asked yet.
    var photosChoice = ""
    /// Chats whose last draft had photos the AI didn't look at because nobody decided yet.
    var photosWaiting: [Int64: Int] = [:]
    /// Why their photo couldn't be looked at for the latest draft (plain words), by chat.
    var photoProblem: [Int64: String] = [:]
    /// Pop-ups paused until this time (distantFuture = until turned back on).
    var pausedUntil: Date? = {
        let t = UserDefaults.standard.double(forKey: "ai.pausedUntil")
        return t > Date().timeIntervalSince1970 ? Date(timeIntervalSince1970: t) : nil
    }()
    var popupsPaused: Bool { (pausedUntil ?? .distantPast) > Date() }

    @ObservationIgnored private var autoTried: Set<Int64> = []
    /// Chats where you pressed Regenerate (and which press): that result may replace your text,
    /// unless you type again before it lands.
    @ObservationIgnored private var forced: [Int64: Int] = [:]
    @ObservationIgnored private var presses = 0
    /// Last `chat.lastTS` checked in SQLite when no draft was loaded, avoiding redundant queries on re-render.
    @ObservationIgnored private var checkedChatTS: [Int64: Int64] = [:]
    @ObservationIgnored private var workingStartedAt: [Int64: Date] = [:]
    /// What each shown failure was about, so it goes when its moment or its time has passed.
    private(set) var failures: [Int64: AIFailure] = [:]
    /// Why a chat's last draft was taken away. The message box shows it while it still holds your
    /// edited version of that draft.
    var outdated: [Int64: Outdated] = [:]
    /// Quick tries again by themselves, for the message they were about.
    @ObservationIgnored private var draftingWatch: [Int64: Int] = [:]
    @ObservationIgnored private var watchCount = 0

    func refreshConfig() {
        Task {
            let r: [String: Any]
            do {
                guard let got = try await AppModel.shared.core.call("ai.getConfig") as? [String: Any] else {
                    AppLog.write("ai: settings reply from the engine was empty")
                    return
                }
                r = got
            } catch {
                AppLog.write("ai: couldn't read AI settings from the engine: \(error.localizedDescription)")
                return
            }
            guard let c = r["config"] as? [String: Any] else { AppLog.write("ai: settings reply had no config"); return }
            hasKey = r["has_key"] as? Bool ?? false
            enabled = c["enabled"] as? Bool ?? true
            popupOn = c["popup"] as? Bool ?? true
            networks = Set(c["networks"] as? [String] ?? ["signal"])
            photosChoice = c["photos"] as? String ?? ""
            AppLog.write("ai: settings key=\(hasKey) on=\(enabled) popups=\(popupOn) apps=\(networks.sorted().joined(separator: ","))"
                         + " paused=\(popupsPaused)")
            checkedChatTS.removeAll()
        }
    }

    /// Pausing hides the cards into Pending; new messages go there quietly.
    func pause(_ until: Date?) {
        pausedUntil = until
        UserDefaults.standard.set(until?.timeIntervalSince1970 ?? 0, forKey: "ai.pausedUntil")
        if until != nil { AIOverlay.shared.hideAllToPending() }
    }

    func drafts(for network: String) -> Bool { hasKey && networks.contains(network) }

    /// A card handles this chat's new messages (instead of a normal notification).
    /// Per app: "cards" = floating card + draft in the message box (default), "chat" = draft in the box only.
    static func mode(_ network: String) -> String { UserDefaults.standard.string(forKey: "ai.mode.\(network)") ?? "cards" }

    /// AI reply cards are set up for this app. Work Mode, mute, pause and lock are decided by `NotifyRoute`.
    func cardsSetUp(for network: String) -> Bool {
        hasKey && enabled && popupOn && networks.contains(network) && Self.mode(network) == "cards"
    }

    private func chatNetwork(_ chatID: Int64) -> String {
        if let n = AppModel.shared.chats.first(where: { $0.id == chatID })?.network, !n.isEmpty {
            return n
        }
        if let n = AppModel.shared.db?.chat(chatID)?.network, !n.isEmpty {
            return n
        }
        return ""
    }

    /// The moment a chat is at: its newest message by time, and a mark that changes when one of their
    /// last messages is edited or unsent (the engine asks the same: aiNewestMessage in aidraft.go).
    func newest(_ chatID: Int64) -> (id: Int64, fromMe: Bool, mark: Int64)? {
        guard let db = AppModel.shared.db else { return nil }
        do {
            return try db.query("""
                SELECT id, is_from_me, (SELECT IFNULL(MAX(CASE WHEN deleted = 0 THEN edited_ts END), 0) * 100 + IFNULL(SUM(deleted != 0), 0) FROM
                    (SELECT edited_ts, deleted, is_from_me FROM messages WHERE chat_id = ? ORDER BY ts DESC, id DESC LIMIT 30) WHERE is_from_me = 0)
                FROM messages WHERE chat_id = ? AND deleted = 0 AND NOT (is_from_me = 1 AND status = 'failed') ORDER BY ts DESC, id DESC LIMIT 1
                """, [chatID, chatID]) { r in (r.int(0), r.bool(1), r.int(2)) }.first // a reply of mine that didn't go out answers nothing
        } catch {
            AppLog.write("ai: chat=\(chatID) couldn't read its newest message: \(error.localizedDescription)")
            return nil
        }
    }

    /// A draft is on its way (the engine started one for their new message, or you asked). Every one
    /// ends in `received`, `failed` or `dropped`; if none comes (the engine stopped), it says so.
    /// queued: it waits for its turn behind other chats' drafts; the 2½ minutes start when its turn comes
    /// (the engine says so again then). Waiting in line gets 10 minutes before it counts as no answer.
    func drafting(_ chatID: Int64, asked: Bool = false, queued: Bool = false) {
        guard chatID > 0 else { return }
        checkCurrent([chatID])
        clearFailure(chatID)
        working.insert(chatID)
        if queued { inLine.insert(chatID) } else { inLine.remove(chatID) }
        workingStartedAt[chatID] = Date()
        watchCount += 1
        let n = watchCount
        draftingWatch[chatID] = n
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(queued ? 600 : 150))
            guard let self, self.draftingWatch[chatID] == n, self.working.contains(chatID) else { return }
            self.failed(chatID, error: queued
                ? "No draft came within 10 minutes (other chats' drafts were ahead of it), so it stopped waiting. Ask for a new draft to try again."
                : "No answer from the AI within 2½ minutes, so it stopped waiting. Ask for a new draft to try again.")
        }
        AIOverlay.shared.drafting(chatID, asked: asked)
        PhoneLink.shared.draftUpdated(chatID)
    }

    private func stopWorking(_ chatID: Int64) {
        working.remove(chatID)
        inLine.remove(chatID)
        workingStartedAt.removeValue(forKey: chatID)
        draftingWatch.removeValue(forKey: chatID)
    }

    /// An `ai_error` event from the engine.
    func failed(_ d: [String: Any]) {
        guard let id = (d["chat_id"] as? NSNumber)?.int64Value else { return }
        if d["blocked"] as? Bool == true { // automatic drafts don't cover this chat (any more): nothing is asked again
            dropped(id, why: d["error"] as? String ?? "", askAgain: false)
            forced[id] = nil
            return
        }
        failed(id, error: d["error"] as? String ?? "", retryAt: (d["retry_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) },
               needsKey: d["needs_key"] as? Bool ?? false, reason: d["reason"] as? String ?? "", quotesChat: d["private"] as? Bool ?? false,
               retrying: d["retrying"] as? Bool ?? false)
        forced[id] = nil
    }

    /// You typed in the card after pressing Regenerate: the result is offered, not put over it.
    func typedInCard(_ chatID: Int64) { forced[chatID] = nil; replaceInCard[chatID] = nil }

    /// Chats whose next draft may replace the card's text: you pressed Regenerate or a tone in it.
    @ObservationIgnored private var replaceInCard: [Int64: Int] = [:]

    /// The chat's failure holds until a time still to come (or needs a key): a new draft can't work yet.
    /// The same rule as a card's Regenerate (`OverlayCard.regenerateWaits`).
    func failureWaits(_ chatID: Int64, now: Date = Date()) -> Bool {
        guard let f = failures[chatID] else { return false }
        return f.needsKey || (f.retryAt.map { $0 > now } ?? false)
    }

    /// "3:12 AM", or "8:00 AM on Tuesday" when it isn't today: the same words as the engine's.
    static func clockWords(_ at: Date, now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDate(at, inSameDayAs: now) ? "h:mm a" : "h:mm a 'on' EEEE"
        return f.string(from: at)
    }

    /// quotesChat: the reason is the check's own words about the conversation: on the card only, never in the log.
    /// retrying: the engine asks again by itself at `retryAt` (airetry.go); only then is that promised.
    func failed(_ chatID: Int64, error: String, retryAt: Date? = nil, needsKey: Bool = false, reason: String = "",
                quotesChat: Bool = false, retrying: Bool = false) {
        if Self.superseded(error).movedOn { dropped(chatID, why: error); return }
        let latencyMs = workingStartedAt[chatID].map { max(0, Int(Date().timeIntervalSince($0) * 1000)) } ?? 0
        stopWorking(chatID)
        checkCurrent([chatID])
        let newestID = newest(chatID)?.id ?? 0
        var shown = error
        if retrying, let retryAt {
            let when = Self.clockWords(retryAt)
            // One sentence for the time: "They should answer again at 3:12 AM." becomes "Frequency tries
            // again at 3:12 AM."; a text that names the time otherwise gets "then"; one that doesn't, the time.
            let said = "They should answer again at \(when)."
            if shown.contains(said) { shown = shown.replacingOccurrences(of: said, with: "Frequency tries again at \(when).") }
            else { shown += error.contains(when) ? " Frequency tries again then." : " Frequency tries again at \(when)." }
        }
        let failure = AIFailure(text: shown, newest: newestID, retryAt: retryAt, needsKey: needsKey, reason: reason, retrying: retrying)
        failures[chatID] = failure
        errors[chatID] = shown
        AppLog.write("ai: draft failed chat=\(chatID): \(quotesChat ? "no draft fits this moment (the check's reason is on the card only)" : error)\(retryAt.map { " (\(retrying ? "tried again" : "works again") at \($0.formatted(date: .omitted, time: .standard)))" } ?? "")")
        UsageTelemetry.shared.noteAIDraftFailed(network: chatNetwork(chatID), reason: error, latencyMs: latencyMs)
        AIOverlay.shared.draftFailed(chatID, failure)
        PhoneLink.shared.draftUpdated(chatID)
        if retryAt != nil { failureEnds(chatID, failure) }
    }

    /// The failure's time came. If the engine is asking again, its "drafting" takes the failure away;
    /// if that never comes (the engine was restarted), or nothing was going to ask again, the reason
    /// stays without the time that has passed, and says to ask. A card in Pending keeps its reason
    /// until it is back on screen (`cardBack`).
    private func failureEnds(_ chatID: Int64, _ failure: AIFailure) {
        guard let at = failure.retryAt else { return }
        Task { @MainActor [weak self] in
            // (The engine looks every 15 seconds and spreads retries over 12: give it 45.)
            try? await Task.sleep(for: .seconds(max(0.5, at.timeIntervalSinceNow + (failure.retrying ? 45 : 1))), clock: .continuous)
            guard let self, self.failures[chatID] == failure, !self.working.contains(chatID) else { return }
            if AIOverlay.shared.pending.contains(where: { $0.id == chatID }) { return }
            AppLog.write("ai: chat=\(chatID) the failure's time has come\(failure.retrying ? " and no retry started" : "")")
            self.clearFailure(chatID)
            self.autoTried.remove(failure.newest) // opening the chat later writes one then
            self.checkedChatTS.removeValue(forKey: chatID)
            PhoneLink.shared.draftUpdated(chatID)
            let card = AIOverlay.shared.cards.first { $0.id == chatID }
            guard card != nil || AppModel.shared.selectedChatID == chatID else { return }
            let why = failure.reason.isEmpty ? "The free AI is still busy." : failure.reason
            self.failed(chatID, error: why + " Ask for a new draft to try again.", needsKey: failure.needsKey)
        }
    }

    /// A card came back on screen (from Pending): one without a draft gets one, unless what stops it
    /// is still true (then it keeps saying why). An old draft in it is written again.
    func cardBack(_ chatID: Int64) {
        guard let c = AIOverlay.shared.card(chatID), !c.keepsText, !working.contains(chatID) else { return }
        let old = AIDraft.ageWarning(c.writtenAt) != nil && c.holdsAIText
        if let f = failures[chatID], let at = f.retryAt, at > Date() { return }
        if let f = failures[chatID], f.retryAt == nil, !old { return }
        guard c.draft.isEmpty || old else { return }
        let hadFailure = failures[chatID] != nil
        clearFailure(chatID)
        AppLog.write("ai: chat=\(chatID) card back from Pending \(old ? "with an old draft" : "without a draft"); asking for one")
        // A draft was asked for here already, so it is asked again whatever automatic drafts are set to.
        if hadFailure { regenerate(chatID, force: false, trigger: "opened") } else { draftUnlessComing(chatID, opened: true) }
    }

    /// A key was saved: what said "add a key" or "used up" may not be true any more. Those reasons
    /// go, and where you are looking (cards, the open chat) a draft is asked for at once.
    func keysChanged() {
        for (id, f) in failures where f.needsKey || f.retryAt != nil {
            clearFailure(id)
            autoTried.remove(f.newest)
            checkedChatTS.removeValue(forKey: id)
            PhoneLink.shared.draftUpdated(id)
            // A draft was asked for here already (automatic or by hand): the key answers it, whatever
            // automatic drafts are set to.
            if AIOverlay.shared.cards.contains(where: { $0.id == id && !$0.keepsText }) || AppModel.shared.selectedChatID == id {
                if !working.contains(id) { regenerate(id, force: false, trigger: "key_saved") }
            }
        }
        AppLog.write("ai: a key was saved; old reasons cleared")
    }

    private func clearFailure(_ chatID: Int64) {
        guard failures.removeValue(forKey: chatID) != nil || errors[chatID] != nil else { return }
        errors[chatID] = nil
        AIOverlay.shared.failureOver(chatID)
    }

    /// Chats changed (they wrote, you replied anywhere, something was unsent): a draft written
    /// against an earlier moment goes, from the box and the card too if you haven't touched it, and
    /// so does a failure about that moment. A follow-up you asked for after your own message stays
    /// until something newer; receipts and reactions change nothing.
    /// Drafts you put away (✕), by chat: the newest message then. Nothing writes one again by itself
    /// until they write something new (opening the chat, a receipt, a restart don't). ✨ still does.
    @ObservationIgnored private lazy var putAwayFor: [Int64: Int64] = {
        let raw = UserDefaults.standard.dictionary(forKey: "ai.putAwayFor") as? [String: NSNumber] ?? [:]
        return Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in Int64(k).map { ($0, v.int64Value) } })
    }()

    private func putAway(_ chatID: Int64, _ newestID: Int64) {
        putAwayFor[chatID] = newestID
        if putAwayFor.count > 500 { putAwayFor = putAwayFor.filter { $0.key == chatID } }
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: putAwayFor.map { (String($0.key), NSNumber(value: $0.value)) }), forKey: "ai.putAwayFor")
    }

    func isPutAway(_ chatID: Int64, _ newestID: Int64) -> Bool { putAwayFor[chatID] == newestID }

    /// The test app's checks start clean (their made-up chats reuse ids from run to run).
    func forgetPutAway(_ chatIDs: [Int64]) {
        for id in chatIDs { putAwayFor[id] = nil }
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: putAwayFor.map { (String($0.key), NSNumber(value: $0.value)) }), forKey: "ai.putAwayFor")
    }

    /// Chats changed (the database said so). The chat you're in: their new message gets a draft even
    /// where the engine doesn't start one by itself (muted, low priority, archived). Once per message;
    /// one already coming isn't doubled.
    func chatsChanged(_ chatIDs: [Int64]) {
        guard let sel = AppModel.shared.selectedChatID, chatIDs.isEmpty || chatIDs.contains(sel), enabled,
              drafts[sel] == nil, failures[sel] == nil, !working.contains(sel), let now = newest(sel), !now.fromMe,
              !autoTried.contains(now.id), !isPutAway(sel, now.id) else { return }
        if autoTried.count > 2000 { autoTried.removeAll() }
        autoTried.insert(now.id)
        draftUnlessComing(sel, opened: true)
    }

    func checkCurrent(_ chatIDs: [Int64]) {
        guard !drafts.isEmpty || !failures.isEmpty else { return }
        let ids = chatIDs.isEmpty ? Array(Set(drafts.keys).union(failures.keys)) : chatIDs
        for id in ids where id > 0 && (drafts[id] != nil || failures[id] != nil) {
            guard let now = newest(id) else { continue }
            if let d = drafts[id], d.forMessage > 0 || d.basedOn > 0,
               !AIDraft.isCurrent(forMessage: d.forMessage, basedOn: d.basedOn, basedMark: d.basedMark, newestID: now.id, newestFromMe: now.fromMe, mark: now.mark) {
                // Edited, or the one it answers was unsent: nothing new came in.
                let changed = now.id == d.forMessage || now.id == d.basedOn || now.id < d.forMessage
                drafts[id] = nil
                outdated[id] = now.fromMe ? .youReplied : changed ? .changedMessage : .wroteAgain
                AIOverlay.shared.draftOutOfDate(id)
                AppLog.write("ai: chat=\(id) draft taken away: \(changed ? "they changed or unsent a message" : now.fromMe ? "you replied" : "they wrote again") after it was written")
                PhoneLink.shared.draftUpdated(id)
                // The chat you're in always gets one for what they say now (the engine may not start
                // by itself: a muted or archived chat, or a change rather than a new message); a card
                // on screen whose draft went for a change does too.
                let onCard = AIOverlay.shared.cards.contains { $0.id == id && !$0.keepsText }
                if !now.fromMe && (AppModel.shared.selectedChatID == id || (changed && onCard)) { draftUnlessComing(id, opened: true) }
            }
            if let f = failures[id], !f.isCurrent(newest: now.id) {
                clearFailure(id)
                PhoneLink.shared.draftUpdated(id)
            }
        }
    }

    /// The chat moved on while a draft was being written (they wrote again or you replied): the
    /// engine dropped it. Not a failure; nothing is in progress any more, and an outdated draft goes.
    /// askAgain false: the engine dropped it because automatic drafts no longer cover the chat.
    func dropped(_ chatID: Int64, why: String, askAgain: Bool = true) {
        let asked = forced[chatID] != nil
        stopWorking(chatID)
        forced[chatID] = nil
        checkCurrent([chatID])
        AppLog.write("ai: chat=\(chatID) draft dropped: \(why)")
        AIOverlay.shared.draftDropped(chatID)
        PhoneLink.shared.draftUpdated(chatID)
        guard askAgain, let now = newest(chatID), !now.fromMe else { return } // you replied (or it's put away): nothing to say
        if enabled && drafts(for: chatNetwork(chatID)) {
            draftUnlessComing(chatID) // they wrote again: a draft for that comes by itself
        } else if asked {
            // No draft comes by itself here: say why yours went, and what helps.
            failed(chatID, error: "They wrote again while your draft was being written, so it no longer fit. Ask for a new draft for what they say now.")
        }
    }

    /// Write a draft for their newest message, unless the engine is already on it (it starts one by
    /// itself for every new message), so the same message never costs two.
    /// opened: you opened the chat (or its card): its draft goes ahead of drafts for chats you aren't
    /// looking at, also one already waiting its turn.
    func draftUnlessComing(_ chatID: Int64, opened: Bool = false) {
        guard enabled, chatID > 0, !working.contains(chatID), drafts(for: chatNetwork(chatID)) else { return }
        if let n = newest(chatID), isPutAway(chatID, n.id) { return } // you put this one away (✕)
        let trigger = opened ? "opened" : nil
        Task {
            do {
                let r = try await AppModel.shared.core.call("ai.busy", ["chat_ids": [chatID]]) as? [String: Any]
                let busy = (r?["busy"] as? [NSNumber])?.map(\.int64Value) ?? []
                guard !working.contains(chatID) else { return }
                if busy.contains(chatID) {
                    drafting(chatID)
                    if opened {
                        do { _ = try await AppModel.shared.core.call("ai.hurry", ["chat_id": chatID]) }
                        catch { AppLog.write("ai: chat=\(chatID) its waiting draft couldn't be moved up: \(error.localizedDescription)") }
                    }
                } else {
                    regenerate(chatID, force: false, trigger: trigger)
                }
            } catch {
                AppLog.write("ai: chat=\(chatID) couldn't ask the engine about drafts in progress: \(error.localizedDescription)")
                if !working.contains(chatID) { regenerate(chatID, force: false, trigger: trigger) }
            }
        }
    }

    /// The engine dropped a draft because the chat moved on or a newer one replaced it.
    private static func superseded(_ error: String) -> (replaced: Bool, movedOn: Bool) {
        (error.contains("replaced by a newer draft"), error.contains("the chat moved on while this draft was written"))
    }

    func setUp() {
        refreshConfig()
        hotKey = AIHotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) { AIOverlay.shared.toggleEngage() }
        if hotKey == nil {
            hotKey = AIHotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | controlKey)) { AIOverlay.shared.toggleEngage() }
            hotKeyLabel = "⌃⌥Space"
        }
    }

    /// The draft saved for a chat, if it still fits: written for the moment the chat is at now (no
    /// newer message, edit or unsend since) and not hours ago. The chat bar and the iPhone ask this.
    func savedDraft(_ chatID: Int64) -> AIDraft? {
        guard chatID > 0, let db = AppModel.shared.db, let latest = newest(chatID) else { return nil }
        let row: (String, String, Int64, String, Bool, String, Int64, Int64, Int64)?
        do {
            row = try db.query("SELECT text, model, for_message, IFNULL(options_json, '[]'), IFNULL(checked, 0), IFNULL(check_problem, ''), IFNULL(based_on, 0), IFNULL(based_mark, -1), IFNULL(created_at, 0) FROM ai_drafts WHERE chat_id = ?", [chatID]) { r in
                (r.string(0), r.string(1), r.int(2), r.string(3), r.bool(4), r.string(5), r.int(6), r.int(7), r.int(8)) }.first
        } catch {
            AppLog.write("ai: chat=\(chatID) its saved draft couldn't be read: \(error.localizedDescription)")
            return nil
        }
        guard let row else { return nil }
        let writtenAt = row.8 > 0 ? Date(timeIntervalSince1970: Double(row.8) / 1000) : nil
        guard AIDraft.ageWarning(writtenAt) == nil,
              AIDraft.isCurrent(forMessage: row.2, basedOn: row.6, basedMark: row.7, newestID: latest.id, newestFromMe: latest.fromMe, mark: latest.mark) else { return nil }
        let alts = (try? JSONSerialization.jsonObject(with: Data(row.3.utf8)) as? [String]) ?? []
        return AIDraft(chatID: chatID, text: row.0, model: row.1, alternatives: alts.filter { $0 != row.0 },
                       checked: row.4, checkProblem: row.5, forMessage: row.2, basedOn: row.6, basedMark: row.7, writtenAt: writtenAt)
    }

    /// Opening a chat: show its saved draft, or write one if the newest message is theirs and has no draft yet.
    func load(_ chat: ChatRow, db: Database?) {
        checkCurrent([chat.id])
        // Kept in memory for hours (the app stays open for days): too old to go into the box where
        // Enter sends. A new one is written instead, as for a saved one (see savedDraft).
        if let d = drafts[chat.id], AIDraft.ageWarning(d.writtenAt) != nil, !working.contains(chat.id) {
            AppLog.write("ai: chat=\(chat.id) its draft is too old to put in the box; a new one is written")
            drafts[chat.id] = nil
            checkedChatTS.removeValue(forKey: chat.id)
            autoTried.remove(d.forMessage)
            if let n = newest(chat.id) { autoTried.remove(n.id) }
        }
        guard drafts(for: chat.network), drafts[chat.id] == nil, !working.contains(chat.id), let db else { return }
        if checkedChatTS[chat.id] == chat.lastTS { return }
        let latest = newest(chat.id)
        // A saved draft is shown only while it still fits (see savedDraft); otherwise a fresh one is written.
        if let d = savedDraft(chat.id) {
            checkedChatTS.removeValue(forKey: chat.id)
            drafts[chat.id] = d
            return
        }
        if checkedChatTS.count > 2000 { checkedChatTS.removeAll() }
        checkedChatTS[chat.id] = chat.lastTS
        // Only while automatic drafts are on; the sparkles button always works.
        if enabled, errors[chat.id] == nil, let latest, !latest.fromMe, !autoTried.contains(latest.id), !isPutAway(chat.id, latest.id) {
            if autoTried.count > 2000 { autoTried.removeAll() }
            autoTried.insert(latest.id)
            draftUnlessComing(chat.id, opened: true)
        }
    }

    func received(_ d: [String: Any]) {
        guard let id = (d["chat_id"] as? NSNumber)?.int64Value else { return }
        let started = workingStartedAt[id]
        let rawLatency = (d["latency_ms"] as? NSNumber)?.intValue ?? 0
        let latencyMs = rawLatency > 0 ? rawLatency : (started.map { max(0, Int(Date().timeIntervalSince($0) * 1000)) } ?? 0)
        let feedbackCount = (d["feedback_count"] as? NSNumber)?.intValue ?? 0
        let tone = d["tone"] as? String ?? ""
        let draft = AIDraft(
            chatID: id,
            text: d["text"] as? String ?? "",
            model: d["model"] as? String ?? "",
            title: d["title"] as? String ?? "",
            sender: d["sender"] as? String ?? "",
            message: d["message"] as? String ?? "",
            context: (d["context"] as? NSNumber)?.intValue ?? 0,
            latencyMs: latencyMs,
            feedbackCount: feedbackCount,
            tone: tone,
            alternatives: (d["alternatives"] as? [String] ?? []).filter { !$0.isEmpty },
            checked: d["checked"] as? Bool ?? false,
            checkProblem: d["check_problem"] as? String ?? "",
            forMessage: (d["for_message"] as? NSNumber)?.int64Value ?? 0,
            basedOn: (d["based_on"] as? NSNumber)?.int64Value ?? 0,
            basedMark: (d["based_mark"] as? NSNumber)?.int64Value ?? -1,
            writtenAt: (d["written_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } ?? Date(),
            keyProblem: d["key_problem"] as? String ?? ""
        )
        checkedChatTS.removeValue(forKey: id)
        // Written against a moment that has passed (a message came in, or you replied, just as it
        // was finished): never shown. Their newer message gets its own draft from the engine.
        if id > 0, draft.forMessage > 0 || draft.basedOn > 0, let now = newest(id),
           !AIDraft.isCurrent(forMessage: draft.forMessage, basedOn: draft.basedOn, basedMark: draft.basedMark, newestID: now.id, newestFromMe: now.fromMe, mark: now.mark) {
            AppLog.write("ai: chat=\(id) draft for message \(draft.forMessage) arrived after the chat moved on (newest \(now.id)\(now.fromMe ? ", yours" : "")); not shown")
            dropped(id, why: "the chat moved on while this draft was written")
            return
        }
        photosWaiting[id] = (d["photos_waiting"] as? NSNumber)?.intValue ?? 0
        let problem = d["photo_problem"] as? String ?? ""
        photoProblem[id] = problem.isEmpty ? nil : problem
        if !problem.isEmpty { AppLog.write("ai: chat=\(id) photo not looked at: \(problem)") }
        drafts[id] = draft
        stopWorking(id)
        clearFailure(id)
        let network = (d["network"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? chatNetwork(id)
        UsageTelemetry.shared.noteAIDraftReady(
            network: network,
            model: draft.model,
            latencyMs: draft.latencyMs,
            contextMsgs: draft.context,
            tone: draft.tone,
            feedbackCount: draft.feedbackCount
        )
        forced[id] = nil
        // Over the text in a card only when you asked in that card (its Regenerate or a tone);
        // asked from the chat or the phone, it is offered below what you typed there.
        AIOverlay.shared.draftReady(draft, force: replaceInCard.removeValue(forKey: id) != nil)
        PhoneLink.shared.draftUpdated(id)
    }

    /// Ask for a new draft. From Regenerate this may replace what you typed (you asked for it).
    /// trigger: why, when it isn't a press (the engine lets drafts you asked for, "opened" included, go
    /// ahead of ones started by themselves).
    func regenerate(_ chatID: Int64, force: Bool = true, tone: AITone? = nil, currentDraft: String? = nil, trigger: String? = nil, fromCard: Bool = false) {
        if PracticeChats.isMine(chatID) { return PracticeChats.redraft(chatID, tone: tone) }
        guard chatID > 0 else { return } // test card
        if force { checkedChatTS.removeValue(forKey: chatID) }
        presses += 1
        let press = presses
        if force { forced[chatID] = press }
        if force && fromCard { replaceInCard[chatID] = press } else { replaceInCard[chatID] = nil }
        if let tone {
            UsageTelemetry.shared.noteAction("ai_tone", detail: tone.rawValue, extra: ["network": chatNetwork(chatID)])
        }
        drafting(chatID, asked: force)
        var params: [String: Any] = ["chat_id": chatID]
        if let tone { params["tone"] = tone.rawValue }
        // Only for the AI reply record: why this draft was asked for.
        params["trigger"] = trigger ?? (tone != nil ? "tone" : (force ? "regenerate" : "new_messages"))
        if let currentDraft, !currentDraft.isEmpty { params["current_draft"] = currentDraft }
        Task {
            do { _ = try await AppModel.shared.core.call("ai.draft", params) } // result arrives as an ai_draft event
            catch {
                let why = error.localizedDescription
                let s = Self.superseded(why)
                if s.replaced { // a newer draft for this chat is running and will report
                    if forced[chatID] == press { forced[chatID] = nil } // not the one a newer press asked for
                    return
                }
                if s.movedOn { dropped(chatID, why: why); return }
                failed(chatID, error: why); forced[chatID] = nil
            }
        }
    }

    /// Your answer to "may the AI look at photos?". Allowing it writes a fresh draft for this chat
    /// (never over text you typed).
    func setPhotos(_ on: Bool, chatID: Int64) {
        photosChoice = on ? "on" : "off"
        photosWaiting.removeAll()
        AIDrafts.note(chatID, "photos_choice", on ? "on" : "off")
        Task {
            do {
                guard let r = try await AppModel.shared.core.call("ai.getConfig") as? [String: Any], var c = r["config"] as? [String: Any] else {
                    throw NSError(domain: "Frequency", code: 1, userInfo: [NSLocalizedDescriptionKey: "the AI settings couldn't be read"])
                }
                c["photos"] = on ? "on" : "off"
                _ = try await AppModel.shared.core.call("ai.setConfig", c)
                AppLog.write("ai: photos \(on ? "allowed" : "not allowed")")
                refreshConfig()
                if on { regenerate(chatID, force: false) }
            } catch {
                AppLog.write("ai: couldn't save the photos choice: \(error.localizedDescription)")
                let why = "Couldn't save your photos choice: \(error.localizedDescription)"
                errors[chatID] = why
                failures[chatID] = AIFailure(text: why, newest: newest(chatID)?.id ?? 0)
                photosChoice = ""
            }
        }
    }

    /// The same, by the text you saw (a card's list can be older than the draft here).
    /// This answer can still be chosen (the draft it belongs to wasn't put away).
    func canPick(_ chatID: Int64, text: String) -> Bool { drafts[chatID]?.alternatives.contains(text) == true }

    func pick(_ chatID: Int64, text: String) {
        guard let i = drafts[chatID]?.alternatives.firstIndex(of: text) else {
            AppLog.write("ai: chat=\(chatID) the chosen answer is no longer offered")
            NSSound.beep()
            return
        }
        pick(chatID, index: i)
    }

    /// One of the other answers becomes the draft; the old draft takes its place in the list.
    /// The message box and the pop-up follow (never over text you typed yourself).
    func pick(_ chatID: Int64, index: Int) {
        guard var d = drafts[chatID], d.alternatives.indices.contains(index) else { return }
        let chosen = d.alternatives[index]
        d.alternatives[index] = d.text
        d = AIDraft(chatID: d.chatID, text: chosen, model: d.model, title: d.title, sender: d.sender, message: d.message,
                    context: d.context, latencyMs: d.latencyMs, feedbackCount: d.feedbackCount, tone: d.tone, alternatives: d.alternatives,
                    checked: d.checked, checkProblem: d.checkProblem, forMessage: d.forMessage, basedOn: d.basedOn, basedMark: d.basedMark, writtenAt: d.writtenAt,
                    keyProblem: d.keyProblem)
        drafts[chatID] = d
        AIOverlay.shared.optionPicked(d)
        UsageTelemetry.shared.noteAction("ai_option", detail: String(index + 1), extra: ["network": chatNetwork(chatID)])
        guard chatID > 0 else { return }
        Task {
            do { _ = try await AppModel.shared.core.call("ai.pick", ["chat_id": chatID, "text": chosen, "index": index + 1]) }
            catch { AppLog.write("ai: couldn't save the chosen option for chat=\(chatID): \(error.localizedDescription)") }
        }
    }

    /// You answered or put the draft away: nothing about it stays on screen.
    func forget(_ chatID: Int64) {
        outdated[chatID] = nil
        checkedChatTS.removeValue(forKey: chatID)
        drafts[chatID] = nil
        clearFailure(chatID)
    }

    /// The draft went out from the message box: forget it here (the engine already deleted it).
    func sent(_ chatID: Int64) {
        forget(chatID)
        AIOverlay.shared.answeredElsewhere(chatID)
    }

    /// One step you took with a pop-up or the bar (shown, hidden, typed, opened…), kept with that
    /// chat's latest draft in the AI reply record. Collection only; it changes nothing on screen.
    static func note(_ chatID: Int64, _ event: String, _ detail: String = "") {
        guard chatID > 0 else { return }
        Task {
            do { _ = try await AppModel.shared.core.call("ai.event", ["chat_id": chatID, "event": event, "detail": detail]) }
            catch { AppLog.write("ai record: couldn't save step \(event) for chat=\(chatID): \(error.localizedDescription)") }
        }
    }

    /// ✕ on the bar above the message box.
    func dismiss(_ chatID: Int64) {
        let existing = drafts[chatID]
        if let n = newest(chatID) { putAway(chatID, n.id) }
        forget(chatID)
        stopWorking(chatID) // the engine stops the draft being written and any planned retry too
        clearFailure(chatID)
        AIOverlay.shared.draftDismissed(chatID)
        if let existing {
            UsageTelemetry.shared.noteAIDraftOutcome(
                network: chatNetwork(chatID),
                outcome: "dismissed",
                model: existing.model,
                editRatio: nil,
                tone: existing.tone,
                surface: "composer"
            )
        }
        Task {
            do { _ = try await AppModel.shared.core.call("ai.dismiss", ["chat_id": chatID]) }
            catch { AppLog.write("ai: chat=\(chatID) the engine didn't take the dismissed draft away: \(error.localizedDescription)") }
        }
    }
}

/// Above the message box in a chat: the AI's suggested reply.
struct AIDraftBar: View {
    let chat: ChatRow
    /// The draft is already sitting in the message box.
    var inBox = false
    var clear: () -> Void = {}
    let use: (String) -> Void
    @State private var ai = AIDrafts.shared

    var body: some View {
        // A draft that still fits stays, with what the check said, while a new one is written or after
        // that failed: it may be in the box, where Enter sends it.
        if inBox, let d = ai.drafts[chat.id] {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(.purple)
                    Text(backupWords(d.model).map { "AI draft · from the \($0)" } ?? "AI draft") // the same words as the card
                        .font(.app(11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(draftMeta(d) + (d.context > 0 ? " · read \(d.context) msgs" : ""))
                    Spacer(minLength: 4)
                    Button { ai.regenerate(chat.id) } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(ai.failureWaits(chat.id)) // (the reason below holds until its time)
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .layoutPriority(1)
                        .help("New draft")
                    Button { clear(); ai.dismiss(chat.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .layoutPriority(1)
                        .help("Clear the draft")
                }
                AIToneChipStrip(network: chat.network, activeTone: d.tone) { chip in
                    ai.regenerate(chat.id, force: true, tone: chip, currentDraft: d.text)
                }
                .disabled(ai.failureWaits(chat.id)) // (a new draft can't work before the time shown)
                // Right above the box, where Enter sends: a draft that may not fit must not look like one that does.
                AICheckLine(checked: d.checked, note: d.checkProblem, writtenAt: d.writtenAt)
                AIKeyLine(text: d.keyProblem)
                AIOptionStrip(options: d.alternatives) { i in ai.pick(chat.id, index: i) }
                AIPhotoAsk(chatID: chat.id)
                writingLine
                AIFailureLine(chatID: chat.id, keepsDraft: true)
            }
            .padding(.horizontal, 14)
        } else if ai.working.contains(chat.id), ai.drafts[chat.id] == nil {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(ai.inLine.contains(chat.id) ? "Waiting for other chats' drafts first…" : "Drafting a reply…").font(.app(11)).foregroundStyle(.secondary); Spacer() }
                .padding(.horizontal, 14)
        } else if ai.errors[chat.id] != nil, ai.drafts[chat.id] == nil {
            AIFailureLine(chatID: chat.id, keepsDraft: false).padding(.horizontal, 14)
        } else if let d = ai.drafts[chat.id] {
            let studioChrome = StudioMode.shared.showChrome
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkles").foregroundStyle(.purple)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.text).font(.app(12)).lineLimit(3).textSelection(.enabled).snooped(9)
                        Text(backupWords(d.model).map { "AI draft · from the \($0)" } ?? "AI draft")
                            .font(.app(9))
                            .help(draftMeta(d) + (d.context > 0 ? " · read \(d.context) msgs" : ""))
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button("Use") { use(d.text) }
                        .controlSize(.small)
                        .fixedSize()
                        .layoutPriority(1)
                        .keyboardShortcut("u", modifiers: [.command, .option])
                    Button { ai.regenerate(chat.id) } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(ai.failureWaits(chat.id)) // (the reason below holds until its time)
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .layoutPriority(1)
                        .help("New draft")
                    Button { ai.dismiss(chat.id) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .layoutPriority(1)
                        .help("Dismiss")
                }
                // Right under the draft, as on the card: what the check said about it.
                AICheckLine(checked: d.checked, note: d.checkProblem, writtenAt: d.writtenAt)
                AIKeyLine(text: d.keyProblem)
                AIToneChipStrip(network: chat.network, activeTone: d.tone) { chip in
                    ai.regenerate(chat.id, force: true, tone: chip, currentDraft: d.text)
                }
                .disabled(ai.failureWaits(chat.id)) // (a new draft can't work before the time shown)
                AIOptionStrip(options: d.alternatives) { i in ai.pick(chat.id, index: i) }
                AIPhotoAsk(chatID: chat.id)
                writingLine
                AIFailureLine(chatID: chat.id, keepsDraft: true) // a new one failed; this one still fits
            }
            .padding(studioChrome ? 10 : 8)
            .background {
                if studioChrome {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.purple.opacity(0.06)))
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.purple.opacity(0.08))
                }
            }
            .overlay {
                if studioChrome {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.purple.opacity(0.22), lineWidth: 0.75)
                }
            }
            .padding(.horizontal, 10)
        }
    }

    @ViewBuilder private var writingLine: some View {
        if ai.working.contains(chat.id) {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Writing a new draft…").font(.app(11)).foregroundStyle(.secondary) }
        }
    }

    private func draftMeta(_ d: AIDraft) -> String {
        let modelPart = shortModel(d.model)
        let speedPart = d.latencyMs > 0 ? String(format: " · %.1fs", Double(d.latencyMs) / 1000.0) : ""
        let learnedPart = d.feedbackCount > 0 ? " · learned" : ""
        return modelPart + speedPart + learnedPart
    }
}

/// What the second look said, the same words everywhere a draft is shown: grey when it fits, orange
/// when it may not or wasn't checked.
struct AICheckLine: View {
    let checked: Bool
    let note: String
    var writtenAt: Date?

    var body: some View {
        // Every few minutes too, so a draft left in an open chat becomes "old" by itself.
        TimelineView(.periodic(from: .now, by: 300)) { t in
            let old = AIDraft.ageWarning(writtenAt, now: t.date).map { (text: $0, warning: true) }
            let l = old ?? OverlayCard.checkLabel(checked: checked, note: note) ?? (text: "Not checked", warning: true)
            Label(l.text, systemImage: l.warning ? "exclamationmark.triangle" : "checkmark.seal")
                .font(.caption2).foregroundStyle(l.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A saved backup key that is refused, said on a backup draft, with the one step that helps.
struct AIKeyLine: View {
    let text: String

    var body: some View {
        if !text.isEmpty {
            HStack(spacing: 8) {
                Label(text, systemImage: "key").font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Open AI Settings") { SettingsWindow.show(tab: "AI") }.controlSize(.small).fixedSize().layoutPriority(1)
            }
        }
    }
}

/// In the chat: why there is no (new) draft, in full, with the one step that helps.
struct AIFailureLine: View {
    let chatID: Int64
    /// An earlier draft that still fits is shown too.
    let keepsDraft: Bool
    @State private var ai = AIDrafts.shared

    var body: some View {
        if let err = ai.errors[chatID] {
            let needsKey = ai.failures[chatID]?.needsKey == true
            let waits = ai.failureWaits(chatID)
            HStack(spacing: 8) {
                Label(keepsDraft ? "No new draft: \(err)" : err, systemImage: "exclamationmark.triangle")
                    .font(.app(11)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                Button(needsKey ? "Open AI Settings" : "New draft") {
                    if needsKey { SettingsWindow.show(tab: "AI") } else { ai.regenerate(chatID) }
                }
                .disabled(!needsKey && waits) // the reason holds until its time: asking now can't work
                .help(waits && !needsKey ? "A new draft can't work until the time above" : "")
                .controlSize(.small)
                .fixedSize()
                .layoutPriority(1)
            }
        }
    }
}

struct AIToneChipStrip: View {
    let network: String
    let activeTone: String
    let onSelect: (AITone) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(AITone.chips(for: network)) { chip in
                    let selected = activeTone == chip.rawValue
                    Button { onSelect(chip) } label: {
                        Text(chip.label)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule().fill(selected ? Color.purple.opacity(0.20) : Color.primary.opacity(0.06))
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    selected ? Color.purple.opacity(0.45) : Color.primary.opacity(0.10),
                                    lineWidth: 0.75
                                )
                            )
                            .foregroundStyle(selected ? Color.purple : Color.secondary)
                            .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
            .padding(.vertical, 1)
        }
    }
}

/// Asked once, the first time a draft is written while they sent a photo: may the AI look at it?
struct AIPhotoAsk: View {
    let chatID: Int64
    @State private var ai = AIDrafts.shared

    var body: some View {
        if ai.photosChoice == "on", let problem = ai.photoProblem[chatID] {
            Label("Couldn't look at their photo: \(problem). This draft only knows a photo was sent.", systemImage: "photo.badge.exclamationmark")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if ai.photosChoice.isEmpty, (ai.photosWaiting[chatID] ?? 0) > 0 {
            VStack(alignment: .leading, spacing: 5) {
                Text("The AI didn't see their photo. Let it look at photos people send, so drafts can react to them? Photos go to OpenRouter's free models, which may keep what they receive. You can change this in Settings → AI.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Allow Photos") { ai.setPhotos(true, chatID: chatID) }.controlSize(.small)
                    Button("Don't Allow") { ai.setPhotos(false, chatID: chatID) }.controlSize(.small)
                }
            }
            .padding(7)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
        }
    }
}

/// The other answers, one line each; clicking one puts it in the box (⌘1 / ⌘2 on a pop-up).
struct AIOptionStrip: View {
    let options: [String]
    var keyHint = false
    let onPick: (Int) -> Void

    var body: some View {
        if !options.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(options.prefix(2).enumerated()), id: \.offset) { i, text in
                    Button { onPick(i) } label: {
                        HStack(spacing: 5) {
                            Text(keyHint ? "⌘\(i + 1)" : "Or").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(.purple.opacity(0.8))
                                .frame(minWidth: 18, alignment: .leading)
                            Text(text).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(3).truncationMode(.tail)
                                .fixedSize(horizontal: false, vertical: true) // (up to three lines: the whole reply, before you pick it)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Use this instead: \(text)")
                }
            }
        }
    }
}


/// System-wide hotkey (Carbon; no Accessibility permission needed).
@MainActor
final class AIHotKey {
    private var ref: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void
    private static var registry: [UInt32: AIHotKey] = [:]
    private static var nextID: UInt32 = 1
    private let id: UInt32

    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.action = action
        id = AIHotKey.nextID
        AIHotKey.nextID += 1
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let st = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { MainActor.assumeIsolated { AIHotKey.registry[id]?.action() } }
            return noErr
        }, 1, &spec, nil, &handlerRef)
        guard st == noErr else { return nil }
        let hkID = EventHotKeyID(signature: OSType(0x4652_5131) /* 'FRQ1' */, id: id)
        guard RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &ref) == noErr else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            return nil
        }
        AIHotKey.registry[id] = self
    }
}

// MARK: - Settings → AI

struct AISettings: View {
    @Environment(AppModel.self) private var model
    @State private var key = ""
    @State private var hasKey = false
    @State private var status = ""
    @State private var saveProblem = ""
    @State private var cfg: [String: Any] = [:]
    @State private var enabled = true
    @State private var popup = true
    @State private var m1 = ""
    @State private var m2 = ""
    @State private var m3 = ""
    @State private var m4 = ""
    @State private var photosChoice = ""
    @State private var answers = 3
    @State private var style = ""
    @State private var styles: [String: String] = [:]
    @State private var styleFor = ""
    @State private var modes: [String: String] = [:]
    @State private var noPeriods = false
    @State private var oneParagraph = false
    @State private var contextCount = 50
    @State private var networks: Set<String> = ["signal"]
    @State private var loaded = false
    /// Models past the four fields (the defaults have five): kept as they are when settings are saved.
    @State private var extraModels: [String] = []
    @State private var learnedCount = 0
    @State private var clearingFeedback = false

    var body: some View {
        SettingsForm(section: "AI") {
            Section {
                StudioSectionHeader(section: "AI")
            }
            Section {
                if hasKey {
                    HStack {
                        Text(status.isEmpty ? "Key saved" : status).font(.callout)
                        Spacer()
                        Button("Remove key", role: .destructive) {
                            Task {
                                do {
                                    status = (try await model.core.call("ai.setKey", ["key": ""]) as? String) ?? ""
                                    hasKey = false
                                    saveProblem = ""
                                    AIDrafts.shared.refreshConfig()
                                } catch {
                                    saveProblem = "The key wasn't removed: \(error.localizedDescription)"
                                    AppLog.write("ai: key not removed: \(error.localizedDescription)")
                                }
                            }
                        }
                    }
                }
                SecureField("OpenRouter API key (sk-or-…)", text: $key).textFieldStyle(.roundedBorder)
                Button("Save & check key") {
                    Task {
                        do {
                            status = try await model.core.call("ai.setKey", ["key": key]) as? String ?? ""
                            hasKey = !key.isEmpty; key = ""
                            AIDrafts.shared.keysChanged()
                        } catch {
                            status = "Not saved: \(error.localizedDescription)"
                            AppLog.write("ai: OpenRouter key not saved: \(error.localizedDescription)")
                        }
                        AIDrafts.shared.refreshConfig()
                    }
                }.disabled(key.isEmpty)
            } header: { SettingsHeader(SettingsIndex.aiKey) } footer: {
                Text("openrouter.ai → Keys → Create Key (call it \"Frequency\"). Free models' daily allowance is per OpenRouter account. Message text you draft replies for (and their photos, if you allow it below) is sent to OpenRouter and the model's provider.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            AIBackupKeysSection()
            Section {
                Toggle("Draft replies automatically for new messages", isOn: $enabled)
                Toggle("Show a pop-up card (\(AIDrafts.shared.hotKeyLabel) focuses it from any app)", isOn: $popup)
                if AIDrafts.shared.popupsPaused {
                    HStack {
                        Text(AIDrafts.shared.pausedUntil == .distantFuture ? "Pop-ups paused" :
                             "Pop-ups paused until \(AIDrafts.shared.pausedUntil!.formatted(date: .omitted, time: .shortened))").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Resume") { AIDrafts.shared.pause(nil) }
                    }
                }
                HStack {
                    Text("For")
                    ForEach(["signal", "fanvue", "whatsapp", "telegram", "imessage", "messenger"], id: \.self) { n in
                        Toggle(Networks.name(n), isOn: Binding(get: { networks.contains(n) }, set: { v in if v { networks.insert(n) } else { networks.remove(n) } }))
                            .toggleStyle(.checkbox)
                    }
                }
                Stepper("Read at least the last \(contextCount) messages (the whole current conversation is always read)", value: $contextCount, in: 5...100, step: 5)
                Toggle("Let the AI look at photos people send, so drafts can react to them", isOn: Binding(get: { photosChoice == "on" }, set: { photosChoice = $0 ? "on" : "off" }))
                Stepper("Models that answer each message: \(answers) (each uses 1 free request; the best reply wins, the others show under it)", value: $answers, in: 1...3)
                Text("Nothing is ever sent automatically. In a chat, the draft appears above the message box: Use, ↻ new draft, or ✕.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Test Pop-up") { AIOverlay.shared.showTest() }
                    Text("A pretend card (nothing is sent). Drag it by its name; new ones stack from the bottom-right.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { SettingsHeader(SettingsIndex.aiDrafts) }
            Section {
                ForEach(["signal", "fanvue", "whatsapp", "telegram", "imessage", "messenger"].filter { networks.contains($0) }, id: \.self) { n in
                    Picker(Networks.name(n), selection: Binding(get: { modes[n] ?? AIDrafts.mode(n) }, set: { v in
                        modes[n] = v
                        UserDefaults.standard.set(v, forKey: "ai.mode.\(n)")
                    })) {
                        Text("Pop-up card + draft in the message box").tag("cards")
                        Text("Draft in the message box only").tag("chat")
                    }
                }
            } header: { SettingsHeader(SettingsIndex.aiHow) } footer: {
                Text("Pop-up cards appear over whatever app you are in. Either way the draft also waits in the chat's message box, ready to edit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Style for", selection: $styleFor) {
                    Text("Everything (default)").tag("")
                    Text("Fanvue (fans)").tag("fanvue")
                }
                .pickerStyle(.segmented)
                StudioTextEditor(
                    text: styleFor.isEmpty ? $style : Binding(get: { styles[styleFor] ?? "" }, set: { styles[styleFor] = $0 }),
                    height: 90
                )
                if !styleFor.isEmpty && (styles[styleFor] ?? "").isEmpty {
                    Text("Empty = uses the default style.").font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Never use periods", isOn: $noPeriods)
                Toggle("One paragraph only", isOn: $oneParagraph)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Self-learning from your edits")
                        Text(learnedCount == 0
                             ? "No edited replies learned yet — Frequency learns quietly when you edit AI drafts."
                             : "\(learnedCount) learned correction\(learnedCount == 1 ? "" : "s") used to match your voice.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reset learned edits", role: .destructive) {
                        clearingFeedback = true
                        Task {
                            do {
                                _ = try await model.core.call("ai.clearFeedback")
                                saveProblem = ""
                            } catch {
                                saveProblem = "Learned edits weren't reset: \(error.localizedDescription)"
                                AppLog.write("ai: learned edits not reset: \(error.localizedDescription)")
                            }
                            await loadFeedbackStats()
                            clearingFeedback = false
                        }
                    }
                    .controlSize(.small)
                    .disabled(clearingFeedback || learnedCount == 0)
                }
            } header: { SettingsHeader(SettingsIndex.aiStyle) }
            AIContactsSection()
            Section {
                TextField("Primary", text: $m1)
                TextField("Fallback 1", text: $m2)
                TextField("Fallback 2", text: $m3)
                TextField("Fallback 3", text: $m4)
                if !saveProblem.isEmpty {
                    Label(saveProblem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: { SettingsHeader(SettingsIndex.aiModels) } footer: {
                SettingHelp("The first ones (as many as set under AI drafts) answer every message at the same time; the reply the check finds fits the conversation best wins (by how much it sounds like you when there's no check) and the others show under it. The rest, then OpenRouter's free router, step in when one fails. Another model then reads the whole conversation and checks each reply fits this moment (1 more free request, a few if it has to ask again or the first draft is rewritten). When about an eighth of the day's free requests are left (120 of 1,000, 6 of 50), only one answers and the check is skipped (the draft then says \"not checked\").")
            }
        }
        .task { await load() }
        .onChange(of: [enabled, popup, noPeriods, oneParagraph]) { save() }
        .onChange(of: photosChoice) { save() }
        .onChange(of: answers) { save() }
        .onChange(of: contextCount) { save() }
        .onChange(of: networks) { save() }
        .onChange(of: [m1, m2, m3, m4, style]) { save() }
        .onChange(of: styles) { save() }
    }

    private func load() async {
        let r: [String: Any]?
        do { r = try await model.core.call("ai.getConfig") as? [String: Any] } catch {
            saveProblem = "AI settings couldn't be read: \(error.localizedDescription)"
            AppLog.write("ai: settings couldn't be read: \(error.localizedDescription)")
            return
        }
        guard let r, let c = r["config"] as? [String: Any] else {
            saveProblem = "AI settings couldn't be read: the engine sent nothing."
            AppLog.write("ai: settings reply had no config")
            return
        }
        hasKey = r["has_key"] as? Bool ?? false
        enabled = c["enabled"] as? Bool ?? true
        popup = c["popup"] as? Bool ?? true
        let models = c["models"] as? [String] ?? []
        m1 = models.indices.contains(0) ? models[0] : ""
        m2 = models.indices.contains(1) ? models[1] : ""
        m3 = models.indices.contains(2) ? models[2] : ""
        m4 = models.indices.contains(3) ? models[3] : ""
        extraModels = Array(models.dropFirst(4)) // not shown here; kept when anything is saved
        photosChoice = c["photos"] as? String ?? ""
        answers = (c["answers"] as? NSNumber)?.intValue ?? 3
        if answers < 1 || answers > 3 { answers = 3 }
        style = c["style"] as? String ?? ""
        styles = c["styles"] as? [String: String] ?? [:]
        noPeriods = c["no_periods"] as? Bool ?? false
        oneParagraph = c["single_paragraph"] as? Bool ?? false
        contextCount = (c["context"] as? NSNumber)?.intValue ?? 50
        networks = Set(c["networks"] as? [String] ?? ["signal"])
        if hasKey {
            do { status = (try await model.core.call("ai.keyStatus") as? String) ?? "" }
            catch { AppLog.write("ai: key status couldn't be read: \(error.localizedDescription)") }
        }
        await loadFeedbackStats()
        loaded = true
    }

    private func loadFeedbackStats() async {
        let res: Any?
        do { res = try await model.core.call("ai.feedbackStats") } catch {
            AppLog.write("ai: learned edits count couldn't be read: \(error.localizedDescription)")
            return
        }
        guard let res else { return }
        if let dict = res as? [String: Any] {
            learnedCount = (dict["total"] as? NSNumber)?.intValue
                ?? (dict["count"] as? NSNumber)?.intValue
                ?? (dict["examples"] as? NSNumber)?.intValue
                ?? 0
        } else if let n = res as? NSNumber {
            learnedCount = n.intValue
        }
    }

    private func save() {
        guard loaded else { return }
        // An answer given in a chat while this window was open wins over the value loaded here.
        if photosChoice.isEmpty { photosChoice = AIDrafts.shared.photosChoice }
        let c: [String: Any] = ["enabled": enabled, "popup": popup, "models": ([m1, m2, m3, m4] + extraModels).filter { !$0.isEmpty }, "style": style, "styles": styles,
                                "photos": photosChoice, "answers": answers, "no_periods": noPeriods, "single_paragraph": oneParagraph, "context": contextCount, "networks": Array(networks)]
        Task {
            do {
                _ = try await model.core.call("ai.setConfig", c)
                saveProblem = ""
                AIDrafts.shared.refreshConfig()
            } catch {
                saveProblem = "Not saved: \(error.localizedDescription)"
                AppLog.write("ai: settings not saved: \(error.localizedDescription)")
            }
        }
    }
}

/// Settings → AI: free backup keys, used only once OpenRouter's free requests for the day are used up.
struct AIBackupKeysSection: View {
    @Environment(AppModel.self) private var model
    @State private var backupKeys: [String: String] = [:]
    @State private var backupHas: [String: Bool] = [:]
    @State private var backupStatus: [String: String] = [:]
    @State private var backupBusy: Set<String> = []

    var body: some View {
        Section {
            ForEach(["groq", "google"], id: \.self) { p in backupKeyRow(p) }
        } header: { SettingsHeader(SettingsIndex.aiBackups) } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Used only when OpenRouter's free requests for the day are used up (they come back at \(openRouterResetTime)): Groq first, then Google. Drafts from them say so.")
                Text("Both keys are free, no card needed: the link next to each field opens its page. To keep them free: a Groq account on the free plan (no card added), and the Google key in a project without billing.")
                Text("Privacy: Groq doesn't keep your messages (it may log some for up to 30 days to look into errors or abuse). Google may use free-plan messages to improve its models.")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            do {
                let r = try await model.core.call("ai.getConfig") as? [String: Any]
                backupHas = r?["backups"] as? [String: Bool] ?? [:]
                backupStatus = r?["backup_problems"] as? [String: String] ?? [:]
            } catch {
                AppLog.write("ai: couldn't read backup keys: \(error.localizedDescription)")
            }
        }
    }

    /// One backup provider: its state, and a field to add, replace or remove its key.
    @ViewBuilder private func backupKeyRow(_ p: String) -> some View {
        let label = backupProviderLabel[p] ?? p
        HStack {
            Text(backupHas[p] == true ? "\(label): key saved" : "\(label): no key").font(.callout)
            Spacer()
            if backupHas[p] == true {
                Button("Remove", role: .destructive) { setBackupKey(p, "") }.disabled(backupBusy.contains(p))
            }
        }
        HStack {
            SecureField(p == "groq" ? "Groq key" : "Google key", text: Binding(get: { backupKeys[p] ?? "" }, set: { backupKeys[p] = $0 }),
                        prompt: Text(p == "groq" ? "gsk_…" : "AIza…"))
                .textFieldStyle(.roundedBorder)
            if backupHas[p] != true, let url = URL(string: p == "groq" ? "https://console.groq.com/keys" : "https://aistudio.google.com/apikey") {
                SwiftUI.Link("Get a free key", destination: url).fixedSize()
            }
            Button(backupBusy.contains(p) ? "Checking…" : "Save & check") { setBackupKey(p, backupKeys[p] ?? "") }
                .disabled((backupKeys[p] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || backupBusy.contains(p))
        }
        if let s = backupStatus[p], !s.isEmpty {
            Text(s).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func setBackupKey(_ p: String, _ key: String) {
        backupBusy.insert(p)
        Task {
            defer { backupBusy.remove(p) }
            do {
                let msg = try await model.core.call("ai.setBackupKey", ["provider": p, "key": key]) as? String ?? ""
                backupStatus[p] = msg
                backupHas[p] = !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                backupKeys[p] = ""
                AIDrafts.shared.keysChanged()
            } catch {
                backupStatus[p] = "Not saved: \(error.localizedDescription)"
                AppLog.write("ai: backup key for \(p) not saved: \(error.localizedDescription)")
            }
        }
    }

    /// OpenRouter's free daily requests reset at midnight UTC, shown in this Mac's time.
    private var openRouterResetTime: String {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let next = utc.nextDate(after: Date(), matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime) ?? Date()
        return next.formatted(date: .omitted, time: .shortened)
    }

}


/// Where each person is and what to keep in mind about them; the AI uses it for the time of day,
/// and for gaps like "went to Fanvue, will be back".
struct AIContactsSection: View {
    struct Row: Identifiable {
        var id: String { key }
        var key: String
        var display: String
        var homePlace: String
        var homeTZ: String
        var place: String
        var tz: String
        var notes: String
    }
    @Environment(AppModel.self) private var model
    @State private var rows: [Row] = []
    @State private var message = ""

    var body: some View {
        Section {
            if rows.isEmpty {
                Text("No people saved yet.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach($rows) { $row in
                VStack(alignment: .leading, spacing: 6) {
                    Text(row.display.isEmpty ? row.key : row.display).font(.headline)
                    Text("Usually: \(row.homePlace.isEmpty ? "not set" : row.homePlace)\(row.homeTZ.isEmpty ? "" : " (\(row.homeTZ))")")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Where they are right now (leave empty if home)", text: $row.place)
                    TextField("Their time zone right now, e.g. America/Chicago (empty = usual)", text: $row.tz)
                    TextField("Notes for the AI", text: $row.notes, axis: .vertical)
                    HStack {
                        Spacer()
                        Button("Save") { save(row) }.controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            }
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } header: {
            Text("People the AI writes to")
        } footer: {
            Text("Their local time and place go into every draft.")
        }
        .task { await load() }
    }

    private func load() async {
        do {
            guard let r = try await model.core.call("ai.contacts") as? [String: Any],
                  let list = r["contacts"] as? [[String: Any]] else { return }
            rows = list.map {
                Row(key: $0["name_key"] as? String ?? "", display: $0["display"] as? String ?? "",
                    homePlace: $0["home_place"] as? String ?? "", homeTZ: $0["home_tz"] as? String ?? "",
                    place: $0["current_place"] as? String ?? "", tz: $0["current_tz"] as? String ?? "",
                    notes: $0["notes"] as? String ?? "")
            }
        } catch {
            message = "Could not load the people list: \(error.localizedDescription)"
            AppLog.write("ai contacts load failed: \(error.localizedDescription)")
        }
    }

    private func save(_ row: Row) {
        let c: [String: Any] = ["name_key": row.key, "display": row.display, "home_tz": row.homeTZ, "home_place": row.homePlace,
                                "current_tz": row.tz.trimmingCharacters(in: .whitespaces), "current_place": row.place, "notes": row.notes]
        Task {
            do {
                _ = try await model.core.call("ai.setContact", c)
                message = "Saved \(row.display)."
            } catch {
                message = "Could not save \(row.display): \(error.localizedDescription)"
                AppLog.write("ai contact save failed: \(error.localizedDescription)")
            }
        }
    }
}
