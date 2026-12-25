import AppKit
import Carbon.HIToolbox
import SwiftUI

/// macOS's own emoji window. Frequency does not draw it. A text box can open it, and the window
/// stays up after that text box is gone unless something closes it.
enum CharacterPalette {
    private static var watching = false

    static func startWatching() {
        guard !watching else { return }
        watching = true
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { note in
            let key = note.object as? NSWindow
            MainActor.assumeIsolated { dismissDetached(from: key) }
        }
    }

    /// Close a picker that is not the window being typed in, and not attached to it.
    static func dismissDetached(from key: NSWindow?) {
        close(where: { window in
            guard let key else { return true }
            if window === key { return false }
            if key.childWindows?.contains(where: { $0 === window }) == true { return false }
            return true
        })
    }

    /// The text box is gone. Close the picker even if it still has the keyboard.
    static func dismissAll() {
        close(where: { _ in true })
    }

    private static func close(where shouldClose: (NSWindow) -> Bool) {
        var closed = false
        for window in NSApp.windows where isPalette(window) && shouldClose(window) {
            window.orderOut(nil)
            closed = true
        }
        if closed { AppLog.write("emoji picker closed") }
    }

    private static func isPalette(_ window: NSWindow) -> Bool {
        let names = [
            NSStringFromClass(type(of: window)),
            window.contentView.map { NSStringFromClass(type(of: $0)) } ?? "",
            window.contentViewController.map { NSStringFromClass(type(of: $0)) } ?? "",
        ].joined(separator: " ")
        return names.contains("CPK") || names.contains("CharacterPalette") || names.contains("CharacterPicker")
    }
}

// The floating reply cards — a port of Signal Overlay's behaviour:
// • cards sit at the bottom-right (macOS's own notifications use the top-right);
// • a card appears the moment a message arrives (showing "drafting…"), one card per chat, collecting
//   up to 6 unanswered messages;
// • once you type in a card, AI results never replace your text — only Regenerate does;
// • Esc hides a card into Pending (menu bar → Pending Replies); ⌥Space focuses the newest card and,
//   pressed again, hands focus back to the app you were in; with no cards on screen it reopens Pending;
// • ⌘↩ / Send is the ONLY way anything is sent; sending marks their messages read first;
// • replying anywhere else (phone, Frequency's chat) removes the card;
// • the panel never activates Frequency, so typing elsewhere is never interrupted.

/// Borderless, never activates Frequency; becomes key only when you click it or press the hotkey.
final class OverlayPanel: NSPanel {
    init() {
        super.init(contentRect: NSRect(x: -10_000, y: -10_000, width: 424, height: 200), // placed before it's shown
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false // cards draw their own
        animationBehavior = .utilityWindow
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// Any click on a card makes it take the keyboard, so ⌘↩ and Esc go to it (not to Frequency's
    /// main window or the app you were in).
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown && !isKeyWindow { makeKey() }
        super.sendEvent(event)
    }
    override func becomeKey() { super.becomeKey(); MainActor.assumeIsolated { AIOverlay.shared.keyChanged() } }
    override func resignKey() {
        super.resignKey()
        MainActor.assumeIsolated {
            AIOverlay.shared.keyChanged()
            CharacterPalette.dismissDetached(from: NSApp.keyWindow)
        }
    }
}

@MainActor
@Observable
final class AIOverlay {
    static let shared = AIOverlay()
    private(set) var cards: [OverlayCard] = []   // newest first
    private(set) var pending: [OverlayCard] = [] // newest first
    var focusRequest: Int64?
    var focusedCardId: Int64?
    /// The card whose window actually has the keyboard right now (drives the "⌘↩ send" hint).
    private(set) var keyCardId: Int64?
    func keyChanged() {
        let now = panels.first(where: { $0.value.isKeyWindow })?.key
        // A card that takes the keyboard (clicked, dragged, ⌥Space) also gets the text cursor, so what
        // you type and ⌘↩ always belong to the card you're looking at.
        if let now, now != keyCardId { focusRequest = now; refreshIfOld(now) }
        keyCardId = now
    }

    /// You're about to read a card (it took the keyboard: clicked, ⌥Space, handed over): an AI draft
    /// written a while ago is written again for now.
    private func refreshIfOld(_ id: Int64) {
        guard let c = card(id), c.holdsAIText, c.draftState != .drafting, AIDraft.ageWarning(c.writtenAt) != nil,
              !AIDrafts.shared.working.contains(id) else { return }
        AppLog.write("ai card: chat=\(id) its draft was written a while ago; a new one is written as you open it")
        AIDrafts.shared.regenerate(id, force: false, trigger: "opened")
    }

    /// One small window per card, only while it's on screen.
    @ObservationIgnored private var panels: [Int64: OverlayPanel] = [:]
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var placeScheduled = false
    /// Cards you dragged somewhere: their top-left corner (screen points). They stay put until closed.
    @ObservationIgnored private var pinned: [Int64: NSPoint] = [:]
    /// The screen the docked stack is on (where the pointer was when the first card came in).
    @ObservationIgnored private var dockScreen: NSScreen?
    private let maxMessages = 6
    /// Off in the test app's checks: cards work as always, but no window is ever made.
    @ObservationIgnored var opensWindows = true
    /// Replies sent from a card that aren't confirmed yet, by message id, with the card they came from.
    @ObservationIgnored private var sentCards: [Int64: OverlayCard] = [:]

    /// Count of floating overlay panels currently alive or visible on screen (used by E2E lock checks).
    var panelCount: Int { panels.count }
    var visiblePanelCount: Int { panels.values.filter(\.isVisible).count }

    /// Called immediately when Frequency locks: tear down every visible floating reply card so
    /// private messages and drafts can never remain on screen over the lock screen.
    func appLocked() {
        focusRequest = nil
        focusedCardId = nil
        keyCardId = nil
        if !cards.isEmpty {
            hideAllToPending()
        } else {
            hidePanel()
        }
    }

    // MARK: incoming

    /// A new message in an AI chat. `surface` false (paused / locked) → straight to Pending.
    func incoming(_ m: MessageRow, chat: ChatRow, surface: Bool) {
        let canSurface = surface && AppLock.canShowOverlay(locked: AppLock.shared.locked)
        var card: OverlayCard
        if let i = cards.firstIndex(where: { $0.id == chat.id }) {
            card = cards.remove(at: i)
        } else if let i = pending.firstIndex(where: { $0.id == chat.id }) {
            card = pending.remove(at: i)
        } else {
            card = OverlayCard(id: chat.id, title: chat.title, network: chat.network, isGroup: chat.kind == "group",
                               messages: [])
            do { card.messages = try unanswered(chat.id) } catch {
                AppLog.write("ai card: chat=\(chat.id) earlier unanswered messages couldn't be read: \(error.localizedDescription)")
            }
        }
        card.title = chat.title
        if case .failed = card.sendState, !card.keepsText { card.sendState = .idle }
        // The engine starts drafting on its own; a draft for their earlier message leaves the card.
        card.receive(OverlayMsg(id: m.id, sender: m.senderName, text: Self.display(m.body, kind: m.kind), ts: m.ts),
                     maxMessages: maxMessages, drafting: AIDrafts.shared.enabled)
        card.waiting = waitingCount(chat.id)
        if chat.id < 0 { // the test app's notification check: looks real, sends nothing
            card.draft = "Nothing is sent from a test card."
            card.draftState = .ready("test")
        }
        if canSurface {
            cards.insert(card, at: 0)
            showPanel()
            if opensWindows { NotificationSounds.shared.play(for: card.network) }
            layout()
        } else {
            pending.insert(card, at: 0)
            if !cards.isEmpty || !panels.isEmpty { layout() }
        }
        if card.draftState == .drafting { AIDrafts.shared.drafting(chat.id) }
        AppLog.write("ai card: \(chat.network) chat=\(chat.id) \(canSurface ? "on screen" : "in Pending Replies") cards=\(cards.count) pending=\(pending.count) panels=\(panels.count)")
    }

    /// A draft is being written. `asked`: you pressed Regenerate, so it may replace what you typed;
    /// otherwise a card you typed in keeps showing your text as it is.
    func drafting(_ id: Int64, asked: Bool) {
        // Also on a card you typed in: it says a new draft is coming (offered below, never over your text).
        guard let c = card(id), c.draftState != .drafting else { return }
        update(id) { $0.draftState = .drafting }
    }

    func draftReady(_ d: AIDraft, force: Bool) {
        let before = card(d.chatID)?.draft
        update(d.chatID) { $0.apply(d, force: force) }
        if let now = card(d.chatID)?.draft, now != before, !now.isEmpty { handedOver[d.chatID] = Date() } // (see sendByKey)
        if d.chatID > 0 {
            let place = cards.contains(where: { $0.id == d.chatID }) ? "on screen"
                : (pending.contains(where: { $0.id == d.chatID }) ? "pending" : "no card")
            AIDrafts.note(d.chatID, "card_ready", place)
        }
    }

    /// You chose one of the answers the card offers (a click, ⌘1 or ⌘2): that text goes in the box.
    func pickOption(_ id: Int64, index: Int) {
        guard let c = card(id), c.offered.indices.contains(index) else { return }
        let text = c.offered[index]
        if let s = c.suggestion { // the new draft, finished while you typed
            update(id) { $0.keepTyped(); $0.apply(s, force: true) }
            handedOver[id] = Date()
            AIDrafts.note(id, "picked_option", "new_draft")
            if text == s.text { return }
        }
        // You chose to replace what you typed, but only once the answer is really there: if it was
        // put away meanwhile (✕ in the chat), your text stays yours.
        guard AIDrafts.shared.canPick(id, text: text) else {
            AppLog.write("ai card: chat=\(id) the chosen answer is no longer offered")
            NSSound.beep()
            update(id) { $0.alternatives = []; $0.pickGone = true }
            return
        }
        update(id) { $0.keepTyped(); $0.userEdited = false }
        AIDrafts.shared.pick(id, text: text)
        handedOver[id] = Date() // (a ⌘↩ right after the pick doesn't send it unread)
    }

    /// "Put it back": what you had typed before picking a draft returns to the box.
    func putBack(_ id: Int64) {
        update(id) { $0.putBack() }
        AIDrafts.note(id, "put_back_own_text", "")
    }

    /// The draft was put away in the chat (✕): its other answers go from the card too, and the AI's
    /// text if it is still word for word the AI's. What you typed stays.
    func draftDismissed(_ id: Int64) {
        update(id) { c in
            c.alternatives = []
            c.suggestion = nil
            if c.draftState == .drafting { c.draftState = .none } // the engine stopped the one being written
            if c.holdsAIText && c.unsent == nil { c.draft = ""; c.originalDraft = ""; c.checked = false; c.checkNote = ""; c.keyProblem = "" }
        }
    }

    /// You chose another answer (in the card or the chat): it replaces the AI's text in the card.
    /// What the check said belongs to the text, so it comes along (also after you had typed).
    func optionPicked(_ d: AIDraft) {
        guard let card = card(d.chatID), !card.keepsText else { return } // picked in the chat: your typing here stays
        update(d.chatID) { c in
            let writing = c.draftState == .drafting
            c.apply(d, force: true)
            if writing { c.draftState = .drafting } // the new draft you asked for is still coming
        }
    }

    func draftFailed(_ id: Int64, _ f: AIFailure) {
        update(id) { $0.draftState = .failed(f.text); $0.needsKey = f.needsKey; $0.failedUntil = f.retryAt }
    }

    /// The draft being written was dropped because the chat moved on: stop showing it as in progress.
    func draftDropped(_ id: Int64) {
        guard card(id)?.draftState == .drafting else { return }
        update(id) { $0.draftState = .none }
    }

    /// The reason no draft could be written no longer holds (its time has come, or the moment passed).
    func failureOver(_ id: Int64) {
        guard case .failed = card(id)?.draftState else { return }
        update(id) { $0.draftState = .none }
    }

    /// The card's draft was written for an earlier message: it goes unless you've edited it.
    func draftOutOfDate(_ id: Int64) {
        update(id) { c in
            guard !c.userEdited else { return }
            c.clearDraft()
            if case .ready = c.draftState { c.draftState = .none }
        }
    }

    /// You replied or read it somewhere else: the card isn't needed any more. One you were typing in
    /// stays, because nothing else has that text.
    func answeredElsewhere(_ id: Int64, replied: Bool = true, settled: Bool = false) {
        if !settled, let c = card(id), c.keepsText, !c.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !(replied && wasSent(c.draft, in: id)) {
            if replied && c.outdated != .youReplied { update(id) { $0.outdated = .youReplied; $0.suggestion = nil; $0.alternatives = [] } }
            return
        }
        let wasKey = anyKey
        cards.removeAll { $0.id == id }
        pending.removeAll { $0.id == id }
        afterRemoval(wasKey: wasKey)
    }

    /// Your newest message in the chat is this very text: you sent it from there instead.
    private func wasSent(_ text: String, in id: Int64) -> Bool {
        guard let db = AppModel.shared.db else { return false }
        do {
            return try db.query("SELECT body FROM messages WHERE chat_id = ? AND is_from_me = 1 AND deleted = 0 ORDER BY ts DESC, id DESC LIMIT 1", [id]) { $0.string(0) }
                .first == text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            AppLog.write("ai card: chat=\(id) your last message couldn't be read: \(error.localizedDescription)")
            return false
        }
    }

    /// What you type in a card is also kept as that chat's unsent text a moment later, so closing
    /// Frequency doesn't lose it. Unsent text you already had in the chat is never replaced.
    @ObservationIgnored private var keptText: [Int64: String] = [:]
    @ObservationIgnored private var keeping: [Int64: Task<Void, Never>] = [:]
    private func keepText(_ id: Int64) {
        guard id > 0, let c = card(id), (c.userEdited ? c.draft : (c.replacedText ?? "")) != keptText[id] ?? "" else { return }
        keeping[id]?.cancel()
        keeping[id] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, let c = self.card(id), c.sendState != .sending else { return }
            self.keeping[id] = nil
            // Your words, also while a picked draft stands in for them (they can be put back).
            let text = c.userEdited ? c.draft : (c.replacedText ?? ""), had = AppModel.shared.db?.chat(id)?.draft ?? ""
            guard had.isEmpty || had == self.keptText[id], had != text else { return }
            self.keptText[id] = text
            AppModel.shared.saveDraft(id, text)
        }
    }

    private func stopKeeping(_ id: Int64) {
        keeping.removeValue(forKey: id)?.cancel()
        keptText[id] = nil
    }

    /// Called when chats change, so cards stay in step with everything else:
    /// • you replied anywhere (phone, Frequency, another device) → the card goes;
    /// • you read the chat anywhere (opened it, marked it read, even privately) → the card goes;
    /// • more messages arrived, or one was edited/unsent → the card shows the current ones.
    func checkAnswered(_ chatIDs: [Int64]) {
        AIDrafts.shared.checkCurrent(chatIDs)
        AIDrafts.shared.chatsChanged(chatIDs)
        checkSent(chatIDs)
        guard !cards.isEmpty || !pending.isEmpty else { return }
        guard let db = AppModel.shared.db else { return }
        var ids: [Int64] = []
        if chatIDs.isEmpty {
            ids.reserveCapacity(cards.count + pending.count)
            for c in cards where c.id > 0 { ids.append(c.id) }
            for c in pending where c.id > 0 && !ids.contains(c.id) { ids.append(c.id) }
        } else {
            let filterSet = chatIDs.count > 4 ? Set(chatIDs) : nil
            for c in cards where c.id > 0 {
                if filterSet?.contains(c.id) ?? chatIDs.contains(c.id) { ids.append(c.id) }
            }
            for c in pending where c.id > 0 && !ids.contains(c.id) {
                if filterSet?.contains(c.id) ?? chatIDs.contains(c.id) { ids.append(c.id) }
            }
        }
        guard !ids.isEmpty else { return }
        for id in ids {
            guard let card = card(id), card.sendState != .sending else { continue }
            if case .failed = card.sendState { // your reply didn't go out: this card stays until that is settled
                if replySettled(card) {
                    // Sent again (from the chat, or the app's own retry): keep watching it, so a second
                    // failure brings the card back too instead of going unnoticed.
                    if let u = card.unsent, case .onItsWay? = outcome(of: u.message) {
                        if sentCards.count > 50 { sentCards.removeAll() }
                        var watched = card
                        watched.sendState = .idle
                        watched.draft = u.text // what failed again is that message, not later typing
                        sentCards[u.message] = watched
                        AppLog.write("ai card: chat=\(id) reply \(u.message) is on its way again; its card goes until it's out or fails")
                    }
                    answeredElsewhere(id, settled: true); continue
                }
                // It still follows what they say (edits, unsends) while it waits for you.
                do {
                    let mine = try db.query("SELECT IFNULL(MAX(ts),0) FROM messages WHERE chat_id = ? AND is_from_me = 1 AND status != 'failed'", [id]) { $0.int(0) }.first ?? 0
                    let now = try unanswered(id, afterTS: mine)
                    if !now.isEmpty, now != card.messages {
                        let waiting = waitingCount(id)
                        update(id) { _ = $0.show(now, drafting: false); $0.waiting = waiting }
                    }
                } catch {
                    AppLog.write("ai card: chat=\(id) couldn't be read, so its card stays as it is: \(error.localizedDescription)")
                }
                continue
            }
            let mine: Int64, read: Bool, now: [OverlayMsg]
            do {
                // A reply of mine that didn't go out answers nothing.
                mine = try db.query("SELECT IFNULL(MAX(ts),0) FROM messages WHERE chat_id = ? AND is_from_me = 1 AND status != 'failed'", [id]) { $0.int(0) }.first ?? 0
                read = try db.query("SELECT unread > 0 OR marked_unread = 1 FROM chats WHERE id = ?", [id]) { !$0.bool(0) }.first ?? true // (no row: the chat is gone)
                now = try unanswered(id, afterTS: mine)
            } catch { // not knowing is no reason to take a card away
                AppLog.write("ai card: chat=\(id) couldn't be read, so its card stays as it is: \(error.localizedDescription)")
                continue
            }
            // A card you typed in stays (answeredElsewhere): it still follows what they change.
            if mine >= card.latestTS {
                answeredElsewhere(id)
                if self.card(id) == nil { continue }
            } else if read || now.isEmpty {
                answeredElsewhere(id, replied: false)
                if self.card(id) == nil { continue }
            }
            if !now.isEmpty, now != card.messages {
                var grew = false
                let waiting = waitingCount(id)
                update(id) { grew = $0.show(now, drafting: AIDrafts.shared.enabled); $0.waiting = waiting }
                // They wrote or changed something after the draft was written: a fresh one, unless the
                // engine already writes it (it is offered, never put over your typing).
                if grew { AIDrafts.shared.draftUnlessComing(id) }
            }
        }
    }

    // MARK: user actions

    func setDraft(_ text: String, for id: Int64) {
        if let c = card(id), c.draft != text {
            let old = c.draft
            if text.isEmpty && !old.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // ⌘⌫ / select-all-delete: the whole draft wiped.
                AIDrafts.note(id, "cleared_draft", "popup: " + old)
            }
            if !c.userEdited && !text.isEmpty { AIDrafts.note(id, "typed_in_card", old.isEmpty ? "after_clear" : "") }
            update(id) { $0.type(text) }
            if !text.isEmpty { AIDrafts.shared.typedInCard(id) }
        }
    }

    /// Esc / ✕: hide into Pending. `rejected` ("x" or "esc") records it as a draft too bad to send;
    /// nil (opening the chat) just records it as put away.
    func dismiss(_ id: Int64, rejected: String? = nil) {
        guard let i = cards.firstIndex(where: { $0.id == id }) else { return }
        let wasKey = anyKey
        let card = cards.remove(at: i)
        pending.removeAll { $0.id == id }
        pending.insert(card, at: 0)
        afterRemoval(wasKey: wasKey)
        if let how = rejected {
            AIDrafts.note(id, "dismissed", "popup_" + how)
        } else {
            AIDrafts.note(id, "hidden_to_pending")
        }
    }

    func reopen(_ id: Int64) {
        guard AppLock.canShowOverlay(locked: AppLock.shared.locked) else {
            AppLog.write("ai card: blocked reopening a pending card while Frequency is locked")
            return
        }
        guard let i = pending.firstIndex(where: { $0.id == id }) else { return }
        cards.insert(pending.remove(at: i), at: 0)
        showPanel()
        engage(id)
        AIDrafts.shared.cardBack(id)
        AIDrafts.note(id, "reopened")
    }

    func reopenAll() {
        guard AppLock.canShowOverlay(locked: AppLock.shared.locked) else {
            AppLog.write("ai card: blocked reopening pending cards while Frequency is locked")
            return
        }
        guard !pending.isEmpty else { return }
        let back = pending.map(\.id)
        cards.insert(contentsOf: pending, at: 0)
        pending.removeAll()
        showPanel()
        engage(cards.first?.id)
        back.forEach { AIDrafts.shared.cardBack($0) }
    }

    func clearPending() { pending.removeAll() }

    func hideAllToPending() {
        for c in cards where c.id > 0 { AIDrafts.note(c.id, "hidden_to_pending", "all") }
        let wasKey = anyKey
        pending.insert(contentsOf: cards, at: 0)
        cards.removeAll()
        afterRemoval(wasKey: wasKey)
    }

    /// The hotkey: focus the newest card; pressed again while focused, give focus back.
    func toggleEngage() {
        guard AppLock.canShowOverlay(locked: AppLock.shared.locked) else {
            AppLog.write("ai card: blocked hotkey while Frequency is locked")
            return
        }
        if let p = keyPanel {
            p.orderOut(nil)
            p.orderFrontRegardless() // still on screen, but the app you were in gets the keyboard back
        } else if !cards.isEmpty {
            showPanel()
            engage(cards.first?.id)
        } else if !pending.isEmpty {
            reopenAll()
        } else {
            NSSound.beep()
        }
    }

    /// ⌘↩ / Send — the ONLY path that sends.
    /// A pretend card from Settings (negative id): looks real, sends nothing.
    func showTest() {
        guard AppLock.canShowOverlay(locked: AppLock.shared.locked) else {
            AppLog.write("ai card: blocked test card while Frequency is locked")
            return
        }
        let lowest: Int64 = (cards.map(\.id) + pending.map(\.id)).filter { $0 < 0 }.min() ?? 0
        let id: Int64 = lowest - 1
        var card = OverlayCard(id: id, title: "Test \(-id)", network: "signal", isGroup: false,
                               messages: [OverlayMsg(id: id, sender: "", text: "This is a test pop-up. Drag me by my name.", ts: Int64(Date().timeIntervalSince1970 * 1000))])
        card.draft = "Nothing is sent from a test card."
        card.draftState = .ready("test")
        cards.insert(card, at: 0)
        showPanel()
        NotificationSounds.shared.play(for: card.network, bypassCooldown: true)
    }

    func send(_ id: Int64) {
        guard AppLock.canShowOverlay(locked: AppLock.shared.locked) else {
            AppLog.write("ai card: blocked send while Frequency is locked")
            return
        }
        if id < 0 { // test card
            let wasKey = anyKey
            cards.removeAll { $0.id == id }
            afterRemoval(wasKey: wasKey)
            return
        }
        guard let card = cards.first(where: { $0.id == id }), card.sendState != .sending else { return }
        let text = card.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { NSSound.beep(); return }
        // The AI's words, untouched, written over an hour ago ("on my way", "sleep well"): not sent as
        // they are; a new one is written for now (the same rule as the message box).
        if card.holdsAIText, AIDraft.ageWarning(card.writtenAt) != nil {
            AppLog.write("ai card: chat=\(id) send stopped: its AI draft is over an hour old; a new one is written")
            NSSound.beep()
            if card.draftState != .drafting && !AIDrafts.shared.working.contains(id) { AIDrafts.shared.regenerate(id, force: false, trigger: "opened") }
            return
        }
        let originalDraft = card.originalDraft
        let editedInCard = card.userEdited || (!originalDraft.isEmpty && text != originalDraft.trimmingCharacters(in: .whitespacesAndNewlines))
        let draftModel = card.draftModel
        let draftTone = card.draftTone
        let network = card.network
        let pressedFor = card.messages.map(\.id) // what you were answering when you pressed Send
        update(id) { $0.sendState = .sending }
        Task {
            // Mark their messages read first, like opening the chat on the phone would.
            do { _ = try await AppModel.shared.core.call("chat.markRead", ["chat_id": id]) }
            catch { AppLog.write("ai card: chat=\(id) couldn't be marked read before sending: \(error.localizedDescription)") }
            let message: Int64?
            do {
                if let u = card.unsent, u.text == text { // the same reply again: the same message, so it can't arrive twice
                    try await AppModel.shared.core.call("message.retry", ["message_id": u.message])
                    message = u.message
                } else {
                    message = try await AppModel.shared.sendText(text, to: id, surface: "overlay", editedInCard: editedInCard)
                }
            } catch {
                AppLog.write("ai card: chat=\(id) reply wasn't sent: \(error.localizedDescription)")
                update(id) { $0.notSent(error.localizedDescription, text: text, message: $0.unsent?.text == text ? $0.unsent?.message : nil) }
                return
            }
            if let message {
                var back = self.card(id) ?? card
                back.draft = text
                if sentCards.count > 50 { sentCards.removeAll() }
                sentCards[message] = back
            }
            if !originalDraft.isEmpty {
                let ratio = TelemetryPrivacy.editRatio(drafted: originalDraft, sent: text)
                let outcome = ratio == 0 ? "sent_as_is" : (ratio < 0.75 ? "sent_edited" : "sent_replaced")
                UsageTelemetry.shared.noteAIDraftOutcome(
                    network: network,
                    outcome: outcome,
                    model: draftModel,
                    editRatio: ratio,
                    tone: draftTone,
                    surface: "overlay"
                )
            }
            AIDrafts.shared.forget(id)
            stopKeeping(id) // sending cleared the chat's unsent text
            if let now = self.card(id), now.messages.map(\.id) != pressedFor {
                // They wrote (or changed something) while it went out: the card stays for that, without
                // what you sent, and shows only what came after your reply.
                AppLog.write("ai card: chat=\(id) they wrote while your reply went out; the card stays for that")
                update(id) { c in
                    c.draft = ""; c.originalDraft = ""; c.userEdited = false; c.sendState = .idle; c.unsent = nil
                    c.alternatives = []; c.suggestion = nil; c.checked = false; c.checkNote = ""; c.keyProblem = ""; c.outdated = .no
                }
                checkSent([id])
                checkAnswered([id])
                return
            }
            // The keyboard does not move on to the next card: a second ⌘↩ would send a draft you
            // haven't read to someone else. It goes back to where you were.
            cards.removeAll { $0.id == id }
            pending.removeAll { $0.id == id }
            afterRemoval(wasKey: false)
            checkSent([id]) // it may have failed already
        }
    }

    private func outcome(of message: Int64) -> ReplyOutcome? {
        guard let db = AppModel.shared.db else { return nil }
        do {
            let row = try db.query("SELECT status, error FROM messages WHERE id = ? AND deleted = 0", [message]) { r in (r.string(0), r.string(1)) }.first
            return ReplyOutcome.of(status: row?.0, error: row?.1 ?? "")
        } catch {
            AppLog.write("ai card: couldn't read what became of message \(message): \(error.localizedDescription)")
            return nil
        }
    }

    /// Replies you sent from a card: one that failed brings its card back, with your text and why.
    /// You were in another app, so nothing else would tell you.
    private func checkSent(_ chatIDs: [Int64]) {
        for (message, old) in sentCards where chatIDs.isEmpty || chatIDs.contains(old.id) {
            switch outcome(of: message) {
            case nil, .onItsWay: continue
            case .out: sentCards[message] = nil
            case .failed(let why):
                sentCards[message] = nil
                AppLog.write("ai card: chat=\(old.id) reply didn't go out (message \(message)): \(why); the card is back")
                var c = card(old.id) ?? old // they may have written again: that card gets your text back
                c.sendState = .idle
                if c.userEdited && c.draft != old.draft { // you are already writing the next reply there
                    c.sendState = .failed("\(why) (“\(old.draft.prefix(60))”)")
                } else {
                    c.notSent(why, text: old.draft, message: message)
                }
                if case .drafting = c.draftState { c.draftState = .none }
                cards.removeAll { $0.id == old.id }
                pending.removeAll { $0.id == old.id }
                if AppLock.canShowOverlay(locked: AppLock.shared.locked) {
                    cards.insert(c, at: 0)
                    showPanel()
                    if opensWindows { NSSound(named: "Basso")?.play() }
                } else {
                    pending.insert(c, at: 0)
                }
            }
        }
    }

    /// The failed reply no longer needs you: it went out after all, or you have written since.
    private func replySettled(_ card: OverlayCard) -> Bool {
        guard let db = AppModel.shared.db else { return false }
        if let u = card.unsent {
            switch outcome(of: u.message) {
            case .out, .onItsWay: return true
            case nil, .failed: break
            }
        }
        return ((try? db.query("""
            SELECT 1 FROM messages WHERE chat_id = ? AND is_from_me = 1 AND deleted = 0 AND status != 'failed' AND id > ? AND ts > ? LIMIT 1
            """, [card.id, card.unsent?.message ?? 0, card.latestTS]) { _ in true })?.first) == true
    }

    func open(_ id: Int64) {
        guard AppLock.canShowOverlay(locked: AppLock.shared.locked) else { return }
        if id > 0, let c = card(id), c.userEdited, !c.draft.isEmpty { // what you typed goes with you, into the chat's box
            stopKeeping(id)
            AppModel.shared.returnedCaption[id] = c.draft
            cards.removeAll { $0.id == id }
            pending.removeAll { $0.id == id }
            afterRemoval(wasKey: false)
        }
        if id > 0 {
            if opensWindows { MainWindow.show(chat: id) }
            AIDrafts.note(id, "opened_chat")
        }
        dismiss(id)
    }

    // MARK: helpers

    func card(_ id: Int64) -> OverlayCard? { cards.first { $0.id == id } ?? pending.first { $0.id == id } }

    private func update(_ id: Int64, _ change: (inout OverlayCard) -> Void) {
        if let i = cards.firstIndex(where: { $0.id == id }) {
            change(&cards[i])
            layout()
            keepText(id)
        } else if let i = pending.firstIndex(where: { $0.id == id }) {
            change(&pending[i])
            keepText(id)
        }
    }

    /// How many messages of theirs wait for an answer, in all.
    private func waitingCount(_ chatID: Int64) -> Int {
        guard chatID > 0, let db = AppModel.shared.db else { return 0 }
        do {
            return Int(try db.query("""
                SELECT COUNT(*) FROM messages WHERE chat_id = ? AND is_from_me = 0 AND deleted = 0
                  AND ts > (SELECT IFNULL(MAX(ts), 0) FROM messages WHERE chat_id = ? AND is_from_me = 1 AND status != 'failed')
                """, [chatID, chatID]) { $0.int(0) }.first ?? 0)
        } catch {
            AppLog.write("ai card: chat=\(chatID) waiting messages couldn't be counted: \(error.localizedDescription)")
            return 0
        }
    }

    /// Their messages since your last reply (newest 6).
    private func unanswered(_ chatID: Int64, afterTS: Int64? = nil) throws -> [OverlayMsg] {
        guard let db = AppModel.shared.db else { return [] }
        let rows: [OverlayMsg]
        if let afterTS {
            rows = try db.query("""
                SELECT id, sender_name, body, kind, ts FROM messages
                WHERE chat_id = ? AND is_from_me = 0 AND deleted = 0 AND ts > ?
                ORDER BY ts DESC LIMIT 6
                """, [chatID, afterTS]) { r in OverlayMsg(id: r.int(0), sender: r.string(1), text: Self.display(r.string(2), kind: r.string(3)), ts: r.int(4)) }
        } else {
            rows = try db.query("""
                SELECT id, sender_name, body, kind, ts FROM messages
                WHERE chat_id = ? AND is_from_me = 0 AND deleted = 0
                  AND ts > (SELECT IFNULL(MAX(ts), 0) FROM messages WHERE chat_id = ? AND is_from_me = 1 AND status != 'failed')
                ORDER BY ts DESC LIMIT 6
                """, [chatID, chatID]) { r in OverlayMsg(id: r.int(0), sender: r.string(1), text: Self.display(r.string(2), kind: r.string(3)), ts: r.int(4)) }
        }
        return rows.reversed()
    }

    /// A message as the card shows it: a photo, video, voice note or file says so, also when it came
    /// with words (the draft may be answering the picture).
    static func display(_ body: String, kind: String) -> String {
        let media: (icon: String, name: String)? = switch kind {
        case "image", "photo": ("📷", "Photo")
        case "video": ("🎥", "Video")
        case "audio", "voice": ("🎤", "Voice note")
        case "gif": ("🎞️", "GIF")
        case "sticker": ("🏷️", "Sticker")
        case "file", "document", "doc": ("📎", "File")
        default: nil
        }
        if let media { return body.isEmpty ? "\(media.icon) \(media.name)" : "\(media.icon) \(body)" }
        return body.isEmpty ? "📎 Attachment" : body
    }

    private var keyPanel: OverlayPanel? { panels.values.first { $0.isKeyWindow } }
    private var anyKey: Bool { keyPanel != nil }

    private func engage(_ id: Int64?) {
        // makeKey on a non-activating panel takes keystrokes without activating Frequency,
        // so the other app stays frontmost and gets focus back when we let go.
        guard let id else { return }
        layout()
        panels[id]?.makeKeyAndOrderFront(nil)
        focusRequest = id
        refreshIfOld(id)
    }

    private func afterRemoval(wasKey: Bool) {
        if cards.isEmpty {
            hidePanel()
        } else {
            layout()
            if wasKey, let next = cards.first?.id {
                engage(next)
                handedOver[next] = Date() // (see sendByKey)
            }
        }
    }

    /// Cards that got the keyboard by themselves when the one you were in went (Esc), or whose box an
    /// AI draft just filled, and when.
    @ObservationIgnored private var handedOver: [Int64: Date] = [:]

    /// ⌘↩ on a card: not in the first second after it got the keyboard by itself or a new AI draft
    /// landed in its box, so a ⌘↩ meant for something else never sends a draft you haven't read.
    func sendByKey(_ id: Int64) {
        if let at = handedOver[id], Date().timeIntervalSince(at) < 1 {
            AppLog.write("ai card: chat=\(id) ⌘↩ ignored: its keyboard or draft is \(Int(Date().timeIntervalSince(at) * 1000)) ms new")
            NSSound.beep()
            return
        }
        handedOver[id] = nil
        send(id)
    }

    // MARK: windows (exist only while cards are on screen)

    private func showPanel() {
        guard AppLock.canShowOverlay(locked: AppLock.shared.locked) else {
            hidePanel()
            return
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                guard let self, self.anyKey else { return e }
                return self.handleKey(e) ? nil : e
            }
        }
        layout()
    }

    private func hidePanel() {
        placeScheduled = false
        guard !panels.isEmpty || keyMonitor != nil else { return }
        CharacterPalette.dismissAll()
        for p in panels.values { p.orderOut(nil); p.contentView = nil }
        panels.removeAll()
        pinned.removeAll()
        dockScreen = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        MemoryTrim.soon()
    }

    private func makePanel(_ id: Int64) -> OverlayPanel {
        let p = OverlayPanel()
        let h = FirstClickHostingView(rootView: AnyView(AICardHost(id: id).environment(AppModel.shared)))
        h.sizingOptions = [.intrinsicContentSize]
        p.contentView = h
        return p
    }

    /// Re-place every card: dragged ones stay where you put them; the rest stack up from the
    /// bottom-right corner (newest in the corner, older ones pushed up). Frames are set before a
    /// window is shown, so nothing ever flashes in the wrong place.
    private func layout() {
        if !AppLock.canShowOverlay(locked: AppLock.shared.locked) {
            hidePanel()
            return
        }
        guard !cards.isEmpty, opensWindows else {
            hidePanel()
            return
        }
        var removedAny = false
        for (id, p) in panels where !cards.contains(where: { $0.id == id }) {
            p.orderOut(nil); p.contentView = nil
            panels[id] = nil
            pinned[id] = nil
            removedAny = true
        }
        if removedAny { CharacterPalette.dismissAll() }
        for c in cards where panels[c.id] == nil { panels[c.id] = makePanel(c.id) }
        schedulePlace()
    }

    func relayout() {
        guard !cards.isEmpty || !panels.isEmpty else { return }
        schedulePlace()
    }

    private func schedulePlace() {
        guard !cards.isEmpty || !panels.isEmpty else { return }
        guard !placeScheduled else { return }
        placeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.placeScheduled = false
            self.place()
        }
    }

    private func place() {
        guard !cards.isEmpty, AppLock.canShowOverlay(locked: AppLock.shared.locked) else {
            if !AppLock.canShowOverlay(locked: AppLock.shared.locked) { hidePanel() }
            return
        }
        if dockScreen == nil || !NSScreen.screens.contains(where: { $0 == dockScreen }) {
            let mouse = NSEvent.mouseLocation
            dockScreen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        }
        guard let v = dockScreen?.visibleFrame else { return }
        var y = v.minY
        var held = 0, stacked = 0
        for c in cards { // newest first
            guard let p = panels[c.id], let h = p.contentView else { continue }
            h.layoutSubtreeIfNeeded()
            let size = h.fittingSize
            var frame: NSRect
            if let tl = pinned[c.id], NSScreen.screens.contains(where: { $0.frame.contains(NSPoint(x: tl.x + 20, y: tl.y - 20)) }) {
                frame = NSRect(x: tl.x, y: tl.y - size.height, width: size.width, height: size.height)
            } else {
                pinned[c.id] = nil
                // Only as many as fit, whole, one above the other: the rest wait off screen (the newest
                // card says how many) and come up as these are answered or closed. Never one over another.
                let spot = OverlayStack.place(size.height, at: y, stacked: stacked, bottom: v.minY, top: v.maxY)
                if !spot.shown {
                    if p.isVisible { p.orderOut(nil) }
                    held += 1
                    continue
                }
                stacked += 1
                frame = NSRect(x: v.maxX - size.width, y: spot.y, width: size.width, height: min(size.height, v.height))
                y = spot.next
            }
            frame = frame.integral
            if !p.isVisible {
                p.setFrame(frame, display: true)
                p.orderFrontRegardless() // appear without taking focus
            } else if p.frame != frame {
                if pinned[c.id] == nil && p.frame.size == frame.size {
                    NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.2; p.animator().setFrame(frame, display: true) }
                } else {
                    p.setFrame(frame, display: true)
                }
            }
        }
        if heldBack != held { heldBack = held }
    }

    /// Cards waiting off screen because the ones showing fill it (see `place`).
    var heldBack = 0

    // MARK: dragging

    @ObservationIgnored private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    func dragBegan(_ id: Int64) {
        guard let p = panels[id] else { return }
        dragStart = (NSEvent.mouseLocation, p.frame.origin)
    }

    func dragMoved(_ id: Int64) {
        guard let p = panels[id], let start = dragStart else { return }
        let m = NSEvent.mouseLocation
        let origin = NSPoint(x: start.origin.x + m.x - start.mouse.x, y: start.origin.y + m.y - start.mouse.y)
        p.setFrameOrigin(origin)
        let wasDocked = pinned[id] == nil
        pinned[id] = NSPoint(x: origin.x, y: origin.y + p.frame.height)
        if wasDocked { place() } // the cards below close the gap
    }

    func dragEnded(_ id: Int64) { dragStart = nil }

    private func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // The card whose window got this keystroke — never a card you typed in earlier (after dragging
        // another card, that one would have sent the wrong person's reply).
        let target = panels.first(where: { $0.value === event.window })?.key
            ?? panels.first(where: { $0.value.isKeyWindow })?.key
        guard target != nil || Int(event.keyCode) != kVK_Return else { return false }
        switch Int(event.keyCode) {
        case kVK_Escape:
            if let target { dismiss(target, rejected: "esc") }
            return true
        case kVK_Return where flags.contains(.command), kVK_ANSI_KeypadEnter where flags.contains(.command):
            if let target { sendByKey(target) }
            return true
        default:
            // Frequency may not be the active app, so route ⌘A/C/V/X/Z by hand.
            guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option),
                  let ch = event.charactersIgnoringModifiers?.lowercased() else { return false }
            let action: Selector? = switch ch {
            case "a": #selector(NSText.selectAll(_:))
            case "c": #selector(NSText.copy(_:))
            case "v": #selector(NSText.paste(_:))
            case "x": #selector(NSText.cut(_:))
            case "z": flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:"))
            default: nil
            }
            if action == nil, let target, let n = Int(ch), (1...2).contains(n), card(target)?.offered.indices.contains(n - 1) == true {
                pickOption(target, index: n - 1)
                return true
            }
            guard let action else { return false }
            return NSApp.sendAction(action, to: nil, from: nil)
        }
    }
}

// MARK: - Views

enum AIOverlayView {
    static let cardWidth: CGFloat = 400
}

/// One card in its own window (so each can be dragged on its own).
struct AICardHost: View {
    let id: Int64
    @State private var overlay = AIOverlay.shared
    @FocusState private var focused: Int64?

    var body: some View {
        Group {
            if let card = overlay.cards.first(where: { $0.id == id }) {
                AICardView(card: card, isFocused: focused == id, focus: $focused)
            }
        }
        .padding(12) // room for shadows
        .frame(width: AIOverlayView.cardWidth + 24)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in overlay.relayout() }
        .onAppear { if overlay.focusRequest == id { focused = id; overlay.focusRequest = nil } }
        .onChange(of: overlay.focusRequest) { _, req in
            guard req == id else { return }
            focused = id
            overlay.focusRequest = nil
        }
        .onChange(of: focused) { _, f in
            if f == id { overlay.focusedCardId = id } else if overlay.focusedCardId == id { overlay.focusedCardId = nil }
        }
    }
}

/// Drag the card by its title bar. Moves the card's own window; where you drop it, it stays.
private struct CardDragHandle: NSViewRepresentable {
    let id: Int64
    func makeNSView(context: Context) -> NSView { HandleView(id: id) }
    func updateNSView(_ v: NSView, context: Context) {}

    final class HandleView: NSView {
        let id: Int64
        init(id: Int64) { self.id = id; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with e: NSEvent) {
            if e.clickCount == 2 { MainActor.assumeIsolated { AIOverlay.shared.open(id) }; return } // double-click: open the chat
            MainActor.assumeIsolated { AIOverlay.shared.dragBegan(id) }; NSCursor.closedHand.push()
        }
        override func mouseDragged(with e: NSEvent) { MainActor.assumeIsolated { AIOverlay.shared.dragMoved(id) } }
        override func mouseUp(with e: NSEvent) {
            guard e.clickCount < 2 else { return }
            NSCursor.pop(); MainActor.assumeIsolated { AIOverlay.shared.dragEnded(id) }
        }
    }
}

private struct AICardView: View {
    let card: OverlayCard
    let isFocused: Bool
    var focus: FocusState<Int64?>.Binding
    /// The editor owns its text while you type (writing the model back on every keystroke would
    /// throw the cursor to the end). Only external changes — an AI draft, Regenerate — flow in.
    @State private var draft = ""
    @State private var overlay = AIOverlay.shared
    @State private var ai = AIDrafts.shared

    private var isSending: Bool { card.sendState == .sending }

    private var editorHeight: CGFloat {
        let lines = draft.split(separator: "\n", omittingEmptySubsequences: false)
            .reduce(0) { $0 + max(1, Int(ceil(Double($1.count) / 46.0))) }
        return min(max(CGFloat(lines) * 19 + 14, 84), 260)
    }

    var body: some View {
        let studioChrome = StudioMode.shared.showChrome
        let cornerRadius: CGFloat = studioChrome ? 16 : 14
        let cardShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            header
            if overlay.heldBack > 0, overlay.cards.first?.id == card.id {
                // The rest don't fit on screen with this one: they come up as you answer or close these.
                Label("\(overlay.heldBack) more pop-up\(overlay.heldBack == 1 ? "" : "s") waiting: \(overlay.heldBack == 1 ? "it shows" : "they show") as you answer or close these",
                      systemImage: "square.stack").font(.caption).foregroundStyle(.secondary)
            }
            messages
            editor
            status
            footer
        }
        .padding(12)
        .padding(.top, studioChrome ? 2 : 0)
        .frame(width: AIOverlayView.cardWidth, alignment: .leading)
        .background(.regularMaterial, in: cardShape)
        .overlay(alignment: .top) {
            if studioChrome {
                Rectangle()
                    .fill(Networks.color(card.network))
                    .frame(height: 2.5)
            }
        }
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(
                isFocused
                    ? (studioChrome ? Networks.color(card.network).opacity(0.75) : Color.accentColor.opacity(0.8))
                    : Color.primary.opacity(studioChrome ? 0.14 : 0.12),
                lineWidth: isFocused ? (studioChrome ? 1.5 : 2) : (studioChrome ? 0.75 : 1)
            )
        )
        .shadow(color: .black.opacity(studioChrome ? 0.28 : 0.25), radius: studioChrome ? 14 : 10, y: studioChrome ? 6 : 4)
    }

    private var header: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                NetworkBadge(network: card.network, size: 16)
                Text(card.title).font(.headline).lineLimit(1)
                Spacer(minLength: 8)
            }
            .overlay(CardDragHandle(id: card.id)) // drag here to move the card
            .snooped(9, keepsState: true)
            .help("Drag to move — it stays there until you close it. Double-click to open the chat.")
            if let ts = card.messages.last?.ts {
                Text(Date(timeIntervalSince1970: Double(ts) / 1000), style: .time).font(.caption).foregroundStyle(.secondary)
            }
            Button { overlay.dismiss(card.id, rejected: "x") } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                .buttonStyle(.plain).help("Dismiss (Esc) — stays in the menu bar's Pending Replies")
        }
    }

    /// The messages area never grows past this: long messages scroll inside it, so the box and Send
    /// always stay on screen and nothing they wrote is cut off.
    static let messagesMaxHeight: CGFloat = 240

    private var messages: some View {
        VStack(alignment: .leading, spacing: 4) {
            if card.earlier > 0 {
                Text("+\(card.earlier) earlier").font(.caption).foregroundStyle(.secondary)
            }
            CappedMessages(cap: Self.messagesMaxHeight) {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(card.messages) { m in // all it holds: the draft may answer any of them
                            Group {
                                if card.isGroup && !m.sender.isEmpty { Text(m.sender).bold() + Text(": ") + Text(m.text) }
                                else { Text(m.text) }
                            }
                            .font(.body).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.visible)
                .defaultScrollAnchor(.bottom) // the newest is what needs an answer
                // Shown only when the messages are taller than the area (CappedMessages gives it no room otherwise).
                Label("More above: scroll up to read it all", systemImage: "arrow.up")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .clipped() // given no room (nothing more above), it draws nothing at all
                    .clipped()
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { overlay.open(card.id) }) // double-click: open the chat
        .help("Double-click to open this chat in Frequency")
        .snooped(9)
    }

    private var editor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $draft)
                .onAppear { draft = card.draft }
                .onChange(of: card.draft) { _, new in if new != draft { draft = new } }
                .onChange(of: draft) { _, new in if new != card.draft { overlay.setDraft(new, for: card.id) } }
                .font(.body)
                .scrollContentBackground(.hidden)
                .focused(focus, equals: card.id)
                // ⌘↩ also handled right in the box, in case the window-level key watcher misses it.
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    overlay.sendByKey(card.id)
                    return .handled
                }
                .frame(height: editorHeight)
                .disabled(isSending)
            if draft.isEmpty {
                Group {
                    if card.draftState == .drafting {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text(AIDrafts.shared.inLine.contains(card.id) ? "waiting for other chats' drafts first…" : "drafting…") }
                    }
                    else { Text("Type a reply…") }
                }
                .foregroundStyle(.tertiary).padding(.leading, 5).allowsHitTesting(false)
            }
        }
        .padding(StudioMode.shared.showChrome ? 8 : 6)
        .background {
            if StudioMode.shared.showChrome {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.72))
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.06))
            }
        }
        .overlay {
            if StudioMode.shared.showChrome {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
            }
        }
        .snooped(9)
    }

    /// Under the box: exactly `card.notes`, then the tones and the photo question.
    @ViewBuilder private var status: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Every few minutes too: a draft left on screen becomes old without anything else changing.
            TimelineView(.periodic(from: .now, by: 300)) { t in
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(card.notes(now: t.date).enumerated()), id: \.offset) { _, n in note(n) }
                }
            }
            if card.id > 0 {
                if !draft.isEmpty && !card.draftModel.isEmpty {
                    AIToneChipStrip(network: card.network, activeTone: card.draftTone) { chip in
                        ai.regenerate(card.id, force: true, tone: chip, currentDraft: draft, fromCard: true)
                    }
                    .disabled(card.draftState == .drafting || isSending || card.regenerateWaits()) // (the same rule as Regenerate)
                }
                AIPhotoAsk(chatID: card.id)
            }
        }
    }

    @ViewBuilder private func note(_ n: CardNote) -> some View {
        switch n {
        case .notSent(let why):
            line("Not sent: \(why)", "exclamationmark.triangle.fill", .red)
        case .writing:
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Writing a new draft…") }.font(.caption).foregroundStyle(.secondary)
        case .noDraft(let why, let openSettings):
            line(why, "exclamationmark.triangle.fill", .orange)
            if openSettings { Button("Open AI Settings") { SettingsWindow.show(tab: "AI") }.controlSize(.small) }
        case .writer(let who):
            if StudioMode.shared.showChrome {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles").font(.system(size: 9, weight: .semibold))
                    Text(who).font(.system(size: 10, weight: .medium)).lineLimit(1).truncationMode(.tail)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.primary.opacity(0.06), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            } else {
                Text(who).font(.caption2).foregroundStyle(.tertiary)
            }
        case .yourText(let t):
            HStack(spacing: 8) {
                Text("Your text: \u{201C}\(t)\u{201D}").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 4)
                Button("Put it back") { overlay.putBack(card.id) }.controlSize(.small).fixedSize()
            }
        case .keyProblem(let t):
            HStack(spacing: 8) {
                line(t, "key", .orange)
                Spacer(minLength: 4)
                Button("Open AI Settings") { SettingsWindow.show(tab: "AI") }.controlSize(.small).fixedSize()
            }
        case .warning(let t):
            line(t, "exclamationmark.triangle", .orange)
        case .checked(let t):
            line(t, "checkmark.seal", .secondary)
        case .offers(let heading, let texts, let check, let warning):
            VStack(alignment: .leading, spacing: 3) {
                if !heading.isEmpty { Text(heading).font(.caption2).foregroundStyle(.secondary) }
                AIOptionStrip(options: texts, keyHint: true) { i in overlay.pickOption(card.id, index: i) }
                if let check { line(check, warning ? "exclamationmark.triangle" : "checkmark.seal", warning ? .orange : .secondary) }
            }
        }
    }

    private func line(_ text: String, _ icon: String, _ color: Color) -> some View {
        Label(text, systemImage: icon).font(.caption).foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text(overlay.keyCardId == card.id ? "⌘↩ send · esc dismiss" : "click or \(ai.hotKeyLabel) to reply").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Menu {
                Button("Open in Frequency") { overlay.open(card.id) }
                Divider()
                Button("Pause Pop-ups for 1 Hour") { ai.pause(Date().addingTimeInterval(3600)) }
                Button("Pause Until Tomorrow") { ai.pause(ScheduleTime.next(hour: 8, minute: 0, dayOffset: 1)) }
                Button("Pause Until I Turn Them Back On") { ai.pause(.distantFuture) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Open in Frequency, or pause these pop-ups")
            // While the reason above holds (a key missing, or a time still to come), a new draft can't
            // work: the card's one step is that reason's (its button, or waiting), not this.
            let waits = card.regenerateWaits()
            Button { ai.regenerate(card.id, fromCard: true) } label: { Label("Regenerate", systemImage: "arrow.clockwise") }
                .disabled(card.draftState == .drafting || isSending || waits)
                .help(waits ? "A new draft can't work until the reason above changes" : "Ask the AI for a new draft (replaces the text in the box)")
            if isSending { ProgressView().controlSize(.small) }
            Button { overlay.sendByKey(card.id) } label: { Text(isSending ? "Sending…" : "Send") } // (the same 1 s guard)
                .buttonStyle(.borderedProminent)
                .disabled(isSending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Send (⌘↩)")
        }
    }
}

/// Self-contained dark preview wrapper used by `--capture-visuals` to render an AI pop-up card
/// inside an offscreen window without touching live screen-docked `OverlayPanel`s.
/// The card's messages: as tall as they are, up to `cap`; past that they scroll (newest in view) and
/// the second view (a "more above" line) gets a row above them. Measured in the layout itself, so it
/// is right from the first frame (and in the check's pictures).
private struct CappedMessages: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 420
        let full = subviews.first?.sizeThatFits(ProposedViewSize(width: w, height: nil)).height ?? 0
        return CGSize(width: w, height: min(full, cap))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let full = content.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        let row: CGFloat = subviews.count > 1 && full > bounds.height + 1 ? 20 : 0
        if subviews.count > 1 {
            // Nothing above: no room, and out of the way, so not even its icon can show over their message.
            subviews[1].place(at: row > 0 ? bounds.origin : CGPoint(x: bounds.minX, y: bounds.minY - 10_000),
                              proposal: row > 0 ? ProposedViewSize(width: bounds.width, height: row) : .zero)
        }
        content.place(at: CGPoint(x: bounds.minX, y: bounds.minY + row), proposal: ProposedViewSize(width: bounds.width, height: bounds.height - row))
    }
}

struct AIOverlayCardSnapshotView: View {
    let card: OverlayCard
    @FocusState private var focus: Int64?

    var body: some View {
        AICardView(card: card, isFocused: true, focus: $focus)
            .padding(16)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}
