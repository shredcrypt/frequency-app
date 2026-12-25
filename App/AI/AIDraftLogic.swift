import Foundation

// The AI reply pop-ups' decisions, apart from windows and the database, so FrequencyTests can check them.

/// AI reply drafts (OpenRouter, free models) for the apps you choose — Signal by default.
/// Drafts are suggestions only: nothing is ever sent unless you press Send / ⌘↩.
struct AIDraft: Hashable {
    let chatID: Int64
    let text: String
    let model: String
    var title = ""
    var sender = ""
    var message = ""
    var context = 0
    var latencyMs = 0
    var feedbackCount = 0
    var tone = ""
    /// Other good answers the models wrote (best first); one click swaps one in.
    var alternatives: [String] = []
    /// A second look judged this draft against the whole conversation: it fits / why it may not.
    var checked = false
    var checkProblem = ""
    /// Their message this draft answers, and the chat's newest message when it was written (0 = not known).
    var forMessage: Int64 = 0
    var basedOn: Int64 = 0
    /// When one of their last messages had last been edited then (0 = none was, -1 = not known).
    var basedMark: Int64 = -1
    /// When it was written (nil: not known). The check judged it against the clock then.
    var writtenAt: Date?
    /// A backup draft, while a saved backup key is refused: "Groq refuses this key. Replace it with a new one."
    var keyProblem = ""

    /// After this long a draft is no longer vouched for: "tonight", "sleep well" or "on my way" may
    /// not be true any more, whatever the check said back then.
    static let freshFor: TimeInterval = 3600

    /// "Written at 11:40 PM, a while ago: it may not fit now" once it is old; nil while fresh.
    static func ageWarning(_ at: Date?, now: Date = Date()) -> String? {
        guard let at, now.timeIntervalSince(at) > freshFor else { return nil }
        let day = Calendar.current.isDate(at, inSameDayAs: now) ? "" : Calendar.current.isDateInYesterday(at) ? " yesterday" : " on \(at.formatted(.dateTime.day().month()))"
        return "Written at \(at.formatted(date: .omitted, time: .shortened))\(day): it may not fit now"
    }

    /// A draft still fits only while the chat's newest message is the one it was written against:
    /// theirs that it answers, or (a follow-up you asked for) your own last one. A newer message, your
    /// reply, or them unsending or editing what it answers all end that.
    static func isCurrent(forMessage: Int64, basedOn: Int64, basedMark: Int64 = -1, newestID: Int64, newestFromMe: Bool, mark: Int64 = 0) -> Bool {
        if basedMark >= 0 && basedMark != mark { return false }
        return (!newestFromMe && forMessage == newestID) || (basedOn > 0 && basedOn == newestID)
    }
}

/// Why a draft couldn't be written, in the engine's plain words. It is about one moment in one chat,
/// so it goes once that moment has passed, and once the time it gives has come.
struct AIFailure: Equatable {
    let text: String
    /// The chat's newest message when it failed (0 = not known).
    let newest: Int64
    /// When a draft can work again (nil: waiting doesn't help).
    var retryAt: Date?
    /// A key in Settings → AI solves it, so the card has a button that goes there.
    var needsKey = false
    /// The same words without when it works again, for once that time has passed.
    var reason = ""
    /// The engine asks again by itself at `retryAt`, the same request (it decides: a long wait always,
    /// a short one a few times for the same message).
    var retrying = false

    func isCurrent(newest now: Int64) -> Bool { newest == 0 || newest == now }
}

struct OverlayMsg: Identifiable, Hashable {
    let id: Int64
    let sender: String
    let text: String
    let ts: Int64
}

enum CardDraftState: Equatable {
    case none
    case drafting
    case ready(String)
    case failed(String)
}

enum CardSendState: Equatable {
    case idle
    case sending
    case failed(String)
}

struct UnsentReply: Equatable {
    let message: Int64
    let text: String
}

/// What became of a reply sent from a card (the message's status in the library).
enum ReplyOutcome: Equatable {
    case onItsWay
    case out
    case failed(String)

    /// nil: the message is gone (you cancelled it), so there is nothing to say.
    static func of(status: String?, error: String) -> ReplyOutcome {
        switch status {
        case "queued", "sending": .onItsWay
        case "failed": .failed(error.isEmpty ? "the app it goes through didn't take it" : error)
        default: .out
        }
    }
}

enum Outdated: Equatable {
    case no, wroteAgain, changedMessage, youReplied

    var warning: String? {
        switch self {
        case .no: nil
        case .wroteAgain: "They wrote again after you started this reply"
        case .changedMessage: "They changed or unsent a message after you started this reply"
        case .youReplied: "You've answered somewhere else since you started this reply"
        }
    }
}

/// Text you wrote goes into the chat's message box without losing what is there: an untouched AI
/// draft makes room, your own words stay above it.
func addToBox(_ box: String, _ back: String, aiDraft: String?) -> String {
    let b = box.trimmingCharacters(in: .whitespacesAndNewlines)
    if b.isEmpty || box == aiDraft || back.hasPrefix(b) { return back }
    return box.contains(back) ? box : box + "\n" + back
}

struct OverlayCard: Identifiable, Equatable {
    let id: Int64 // chat id
    var title: String
    var network: String
    var isGroup: Bool
    /// Unanswered incoming messages, oldest first (capped at 6).
    var messages: [OverlayMsg]
    var draft = ""
    /// True once you've typed in the box; AI results then no longer overwrite it.
    var userEdited = false
    var originalDraft = ""
    var draftModel = ""
    var draftTone = ""
    /// When the AI text in the box was written (nil: not known).
    var writtenAt: Date?
    /// Other answers the models wrote; ⌘1 / ⌘2 or a click swaps one in.
    var alternatives: [String] = []
    /// The second look judged the draft to fit (checked), or why it may not ("not checked: …").
    var checked = false
    var checkNote = ""
    /// A saved backup key its provider refuses (only said on a backup draft, where it matters).
    var keyProblem = ""
    /// What you had typed before you picked an offered draft (⌘1/⌘2): one press puts it back.
    var replacedText: String?
    /// The moment that text was written for (their newest message then): put back later, it says if
    /// they have written since.
    var replacedFor: [OverlayMsg] = []
    /// A ⌘1/⌘2 pick found its option put away in the chat (✕): the card says so, once.
    var pickGone = false
    /// What they did after the text you are writing was started: your text stays, and the card says so.
    var outdated = Outdated.no
    var wroteAgain: Bool { outdated != .no }
    /// The AI's draft that finished while you were typing your own: offered below the box, never put
    /// over your text.
    var suggestion: AIDraft?
    /// The failure shown is solved by a key in Settings → AI.
    var needsKey = false
    /// The failure shown can't change before this time (nil: it may, or no failure).
    var failedUntil: Date?

    /// Regenerate can't help now: a key is missing, or the reason holds until a time to come.
    func regenerateWaits(now: Date = Date()) -> Bool {
        guard case .failed = draftState else { return false }
        return needsKey || (failedUntil.map { $0 > now } ?? false)
    }
    /// How many unanswered messages there are in all (the card holds the newest 6).
    var waiting = 0
    /// Your reply from this card that didn't go out: Send tries that same message again.
    var unsent: UnsentReply?
    var draftState: CardDraftState = .none
    var sendState: CardSendState = .idle
    var latestTS: Int64 { messages.last?.ts ?? 0 }
}

extension OverlayCard {
    /// The text in the box is yours to keep: you typed it, or it is a reply you already chose to send
    /// that didn't go out. No new draft replaces it, and their new messages only warn.
    var keepsText: Bool { userEdited || unsent != nil }

    /// Take an untouched AI draft out of the card (what you typed stays).
    mutating func clearDraft() {
        guard !keepsText else { return }
        draft = ""
        originalDraft = ""
        draftModel = ""
        alternatives = []
        checked = false
        checkNote = ""
        outdated = .no
        suggestion = nil
    }

    /// What ⌘1 / ⌘2 and the lines below the box offer: exactly these, so a key never puts in a text
    /// you can't see.
    var offered: [String] {
        guard let s = suggestion else { return alternatives }
        return [s.text] + s.alternatives.prefix(1)
    }

    /// What they said is not what the card's text was written for.
    private mutating func outdate(drafting: Bool, by what: Outdated) {
        guard keepsText else {
            clearDraft()
            if drafting { draftState = .drafting } else if case .ready = draftState { draftState = .none }
            return
        }
        checked = false // the check never saw their new message (nor your edit)
        checkNote = ""
        alternatives = [] // written for the earlier message, like the draft
        suggestion = nil
        if what != .no { outdated = what }
    }

    /// You picked an offered draft over what you had typed: your words are kept to put back.
    mutating func keepTyped() {
        if userEdited, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { replacedText = draft; replacedFor = messages }
    }

    /// "Put my text back": your words return to the box, as yours, warned if the chat moved on since.
    mutating func putBack() {
        guard let r = replacedText else { return }
        let then = replacedFor
        type(r)
        suggestion = nil
        if then != messages {
            let wrote = messages.contains { m in !then.contains { $0.id == m.id } }
            outdated = wrote ? .wroteAgain : .changedMessage
        }
    }

    /// You typed. The check judged the AI's words, not yours, so its mark goes.
    mutating func type(_ text: String) {
        replacedText = nil
        pickGone = false
        draft = text
        userEdited = !text.isEmpty
        checked = false
        checkNote = ""
        if text.isEmpty { outdated = .no }
    }

    /// The reply sent from this card didn't go out: the card is back with your text in the box.
    /// It stays as it was: the AI's words untouched keep what the check said about them (they are
    /// about to be sent again), and "edited by you" only if you did edit them.
    mutating func notSent(_ why: String, text: String, message: Int64?) {
        if text != draft || text != originalDraft { // not the AI's text word for word: yours
            userEdited = true
            checked = false
            checkNote = ""
        }
        draft = text
        alternatives = []
        suggestion = nil
        unsent = message.map { UnsentReply(message: $0, text: text) }
        sendState = .failed(why)
    }

    /// "+3 earlier": waiting messages older than the ones the card holds (it shows all of those, and
    /// they scroll when long).
    var earlier: Int { max(waiting, messages.count) - messages.count }

    /// Their message arrived. A draft for their earlier message no longer fits, so it leaves the card
    /// (never text you typed) while the engine writes a new one. Returns false for one already shown.
    @discardableResult
    mutating func receive(_ m: OverlayMsg, maxMessages: Int, drafting: Bool) -> Bool {
        guard !messages.contains(where: { $0.id == m.id }) else { return false }
        messages.append(m)
        if messages.count > maxMessages { messages.removeFirst(messages.count - maxMessages) }
        outdate(drafting: drafting, by: .wroteAgain)
        return true
    }

    /// The chat's unanswered messages now (after edits, unsends or new ones). Returns true when their
    /// newest message is a different one, or one shown here says something else now: that makes the
    /// draft out of date in the same way as `receive`.
    @discardableResult
    mutating func show(_ now: [OverlayMsg], drafting: Bool) -> Bool {
        guard now != messages else { return false }
        let other = now.last?.id != messages.last?.id
        let wrote = other && !messages.contains { $0.id == now.last?.id }
        // One that says something else now, or was unsent (not one that only made room for newer ones).
        let edited = now.contains { n in messages.contains { $0.id == n.id && $0.text != n.text } }
            || messages.contains { old in old.ts >= (now.first?.ts ?? 0) && !now.contains { $0.id == old.id } }
            || now.count < messages.count
        messages = now
        if other || edited { outdate(drafting: drafting, by: wrote ? .wroteAgain : edited ? .changedMessage : .no) }
        return other || edited
    }

    /// A finished draft: it fills the card unless you've typed (then only Regenerate, `force`, replaces it).
    mutating func apply(_ d: AIDraft, force: Bool) {
        pickGone = false
        guard !keepsText || force else { // you typed meanwhile, or this text already went out once: keep it, offer this one
            suggestion = d
            alternatives = []
            if case .ready = draftState {} else { draftState = .none }
            return
        }
        suggestion = nil
        keepTyped() // forced over your words (Regenerate, a tone, ⌘1): they can be put back
        draft = d.text
        originalDraft = d.text
        draftModel = d.model
        draftTone = d.tone
        writtenAt = d.writtenAt
        keyProblem = d.keyProblem
        alternatives = d.alternatives
        checked = d.checked
        checkNote = d.checkProblem
        outdated = .no
        userEdited = false
        if case .failed = sendState { sendState = .idle } // you asked for another text than the one that failed
        unsent = nil
        draftState = .ready(Self.readyLabel(d))
    }

    /// "gpt-oss-120b via Groq (backup)": who wrote it, nothing more (the card stays calm; speed and
    /// how much it read are in the log and the AI reply record).
    static func readyLabel(_ d: AIDraft) -> String { shortModel(d.model) }

    /// The text in the box is the AI's, word for word.
    var holdsAIText: Bool { !userEdited && !draft.isEmpty && !originalDraft.isEmpty }

    /// Everything the card says under the box, in order. One list for every state, so a warning can't
    /// go missing in one of them: whatever else is going on (writing a new draft, a failure, a reply
    /// that didn't go out), AI text in the box always carries what the check said about it, text of
    /// yours that they have written past always says so, and `offered` is always on screen.
    var notes: [CardNote] { notes(now: Date()) }

    func notes(now: Date) -> [CardNote] {
        var l: [CardNote] = []
        // First what is true of the text in the box (it didn't go out; what the check said; who wrote
        // it), right under it; then what is going on with a new draft.
        if case .failed(let why) = sendState { l.append(.notSent(why)) }
        if let w = outdated.warning, !draft.isEmpty {
            l.append(.warning(w))
        } else if holdsAIText, let old = AIDraft.ageWarning(writtenAt, now: now) {
            l.append(.warning(old))
        } else if holdsAIText {
            let c = Self.checkLabel(checked: checked, note: checkNote) ?? ("Not checked", true)
            l.append(c.warning ? .warning(c.text) : .checked(c.text))
        }
        if !draft.isEmpty && !draftModel.isEmpty {
            if let who = writerLabel() { l.append(.writer(who)) }
            if !keyProblem.isEmpty { l.append(.keyProblem(keyProblem)) }
        }
        if draftState == .drafting && !draft.isEmpty { l.append(.writing) }
        if case .failed(let why) = draftState { l.append(.noDraft(draft.isEmpty ? why : "No new draft: \(why)", openSettings: needsKey)) }
        if let r = replacedText { l.append(.yourText(r)) }
        if pickGone { l.append(.warning("That option is no longer offered (the draft was put away in the chat). Regenerate writes a new one.")) }
        if !offered.isEmpty {
            // An offered draft a backup wrote says so, like one in the box.
            let from = suggestion.flatMap { backupWords($0.model) }.map { " (from the \($0))" } ?? ""
            let heading = suggestion == nil ? "" : (outdated == .no ? "The AI's draft" : "New draft for what they say now") + from + ":"
            var note: String?
            var warn = false
            if let s = suggestion { // an offered draft ages like one in the box: hours later it isn't vouched for
                let c = AIDraft.ageWarning(s.writtenAt, now: now).map { (text: $0, warning: true) }
                    ?? Self.checkLabel(checked: s.checked, note: s.checkProblem) ?? ("Not checked", true)
                note = c.text
                warn = c.warning
            }
            l.append(.offers(heading: heading, offered, check: note, warning: warn))
        }
        return l
    }

    /// The line under the box, only when there is something to know: that you changed the AI's text
    /// (so the check no longer speaks for it), or that a backup wrote it. Nothing for a normal draft;
    /// which model wrote it is in the log and the AI reply record.
    func writerLabel() -> String? {
        if userEdited { return draftModel.isEmpty ? nil : "Edited by you" }
        return backupWords(draftModel).map { "From the \($0)" }
    }

    /// What the second look said, for the card: nil when there's nothing to say.
    static func checkLabel(checked: Bool, note: String) -> (text: String, warning: Bool)? {
        if checked { return ("Checked: fits this moment", false) }
        guard !note.isEmpty else { return nil }
        if note.hasPrefix("not checked") { return (note.prefix(1).uppercased() + note.dropFirst(), true) }
        return ("May not fit: \(note)", true)
    }
}

/// One line (or the list of offers) under a card's box.
enum CardNote: Equatable {
    case notSent(String)
    case writing
    case noDraft(String, openSettings: Bool)
    case writer(String)
    case keyProblem(String)
    case yourText(String) // what you had typed before picking a draft, with "Put it back"
    case warning(String)
    case checked(String)
    case offers(heading: String, [String], check: String?, warning: Bool)
}

/// "gpt-oss-120b", or "gpt-oss-120b via Groq (backup)" for a draft written after OpenRouter's free
/// requests for the day ran out (the engine names those models "<provider>:<model>").
func shortModel(_ m: String) -> String {
    if let i = m.firstIndex(of: ":"), let label = backupProviderLabel[String(m[..<i])] {
        return "\(shortModel(String(m[m.index(after: i)...]))) via \(label) (backup)"
    }
    return (m.split(separator: "/").last.map(String.init) ?? m).replacingOccurrences(of: ":free", with: "")
}

/// "Groq backup" for a draft a backup wrote (after OpenRouter's free requests ran out); nil otherwise.
func backupWords(_ m: String) -> String? {
    guard let i = m.firstIndex(of: ":"), let label = backupProviderLabel[String(m[..<i])] else { return nil }
    return "\(label) backup"
}

/// Backup providers by the engine's name for them.
let backupProviderLabel = ["groq": "Groq", "google": "Google AI Studio"]

/// How many pop-ups (newest first, stacked up from the bottom of the screen) fit whole, one above the
/// other; the first one always shows. The rest wait off screen.
enum OverlayStack {
    /// The cards draw their shadows past their edges: stacked cards overlap that much.
    static let shadowOverlap: CGFloat = 14

    /// A card of height `h` placed at `y` (after `stacked` others) shows; where it goes, and where the next one starts.
    static func place(_ h: CGFloat, at y: CGFloat, stacked: Int, bottom: CGFloat, top: CGFloat) -> (shown: Bool, y: CGFloat, next: CGFloat) {
        if stacked > 0 && y + h > top { return (false, y, y) }
        let yy = min(y, max(bottom, top - h))
        return (true, yy, yy + h - shadowOverlap)
    }

    static func shownCount(_ heights: [CGFloat], bottom: CGFloat, top: CGFloat) -> Int {
        var y = bottom, n = 0
        for h in heights {
            let p = place(h, at: y, stacked: n, bottom: bottom, top: top)
            if !p.shown { break }
            n += 1
            y = p.next
        }
        return n
    }
}
