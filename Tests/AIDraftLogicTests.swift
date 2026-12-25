import XCTest

/// The AI reply pop-ups never show a draft for a moment that has passed, never overwrite what you
/// typed, and say plainly who wrote a draft and what the check said.
final class AIDraftLogicTests: XCTestCase {
    private func msg(_ id: Int64, _ text: String = "hey") -> OverlayMsg { OverlayMsg(id: id, sender: "Sam", text: text, ts: id * 1000) }

    private func draft(_ text: String, for message: Int64, model: String = "google/gemma-4-31b-it:free", checked: Bool = true, note: String = "") -> AIDraft {
        AIDraft(chatID: 7, text: text, model: model, context: 30, latencyMs: 2100, alternatives: ["or this"],
                checked: checked, checkProblem: note, forMessage: message, basedOn: message)
    }

    private func readyCard() -> OverlayCard {
        var c = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: [msg(1)])
        c.apply(draft("glad you made it", for: 1), force: false)
        return c
    }

    func testNewMessageTakesAwayTheDraftForTheEarlierOne() {
        var c = readyCard()
        XCTAssertEqual(c.draft, "glad you made it")
        XCTAssertTrue(c.receive(msg(2, "wait actually"), maxMessages: 6, drafting: true))
        XCTAssertEqual(c.draft, "", "a draft written for their earlier message stayed in the card")
        XCTAssertEqual(c.alternatives, [])
        XCTAssertFalse(c.checked)
        XCTAssertEqual(c.draftState, .drafting)
        XCTAssertEqual(c.messages.map(\.id), [1, 2])
    }

    func testSameMessageAgainChangesNothing() {
        var c = readyCard()
        XCTAssertFalse(c.receive(msg(1), maxMessages: 6, drafting: true))
        XCTAssertEqual(c.draft, "glad you made it")
        XCTAssertEqual(c.draftState, .ready(OverlayCard.readyLabel(draft("glad you made it", for: 1))))
    }

    func testWhatYouTypedIsNeverTouched() {
        var c = readyCard()
        c.draft = "my own words"
        c.userEdited = true
        c.receive(msg(2), maxMessages: 6, drafting: true)
        XCTAssertEqual(c.draft, "my own words")
        XCTAssertNotEqual(c.draftState, .drafting)
        c.show([msg(1), msg(2), msg(3)], drafting: true)
        XCTAssertEqual(c.draft, "my own words")
        // A draft that finishes meanwhile doesn't replace it; only Regenerate (force) does.
        c.apply(draft("ai text", for: 3), force: false)
        XCTAssertEqual(c.draft, "my own words")
        XCTAssertEqual(c.offered, ["ai text", "or this"], "the draft that finished meanwhile isn't offered")
        c.apply(draft("ai text", for: 3), force: true)
        XCTAssertEqual(c.draft, "ai text")
        XCTAssertFalse(c.userEdited)
    }

    /// "Checked" is about the AI's words and the messages it saw: neither your edit nor their newer
    /// message was checked, so the mark goes, and the card says they wrote again.
    func testCheckMarkNeverOutlivesItsMoment() {
        var c = readyCard()
        XCTAssertTrue(c.checked)
        c.type("glad you made it!!")
        XCTAssertFalse(c.checked)
        XCTAssertTrue(c.userEdited)
        XCTAssertFalse(c.wroteAgain)
        c.receive(msg(2), maxMessages: 6, drafting: true)
        XCTAssertEqual(c.draft, "glad you made it!!")
        XCTAssertTrue(c.wroteAgain)
        XCTAssertTrue(c.notes.contains(.warning("They wrote again after you started this reply")))
        c.apply(draft("fresh", for: 2), force: true)
        XCTAssertFalse(c.wroteAgain)
        XCTAssertTrue(c.checked)
        // Wiping the box starts over: their next message brings a fresh draft again.
        c.type("x"); c.type("")
        XCTAssertFalse(c.userEdited)
        c.receive(msg(3), maxMessages: 6, drafting: true)
        XCTAssertEqual(c.draftState, .drafting)
    }

    /// They unsent the message the draft answers: the draft goes, but nobody "wrote again".
    func testUnsentMessageTakesItsDraftAway() {
        // "can you pay me today?" + "lol", and the question is unsent: the newest is the same, the draft isn't right.
        var q = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: [msg(1, "can you pay me today?"), msg(2, "lol")])
        q.apply(draft("yes, tonight", for: 2), force: false)
        XCTAssertTrue(q.show([msg(2, "lol")], drafting: true))
        XCTAssertEqual(q.draft, "")
        // The oldest of 6 only makes room for a newer one: that is not an unsent message.
        var full = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: (1...6).map { msg($0) })
        full.type("mine")
        full.show((2...7).map { msg($0) }, drafting: true)
        XCTAssertEqual(full.outdated, .wroteAgain)
        var c = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: [msg(1), msg(2)])
        c.apply(draft("sure, 8pm", for: 2), force: false)
        XCTAssertTrue(c.show([msg(1)], drafting: true))
        XCTAssertEqual(c.draft, "")
        var d = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: [msg(1), msg(2)])
        d.type("mine")
        d.show([msg(1)], drafting: true)
        XCTAssertEqual(d.draft, "mine")
        XCTAssertEqual(d.outdated, .changedMessage)
        // An older message turning up late changes nothing about the newest one.
        var e = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: [msg(2)])
        e.apply(draft("sure, 8pm", for: 2), force: false)
        XCTAssertFalse(e.show([msg(1), msg(2)], drafting: true))
        XCTAssertEqual(e.draft, "sure, 8pm")
    }

    /// Opening a chat takes what you typed in its pop-up along, and never over what is in the box.
    func testTextFromAPopUpGoesIntoTheBox() {
        XCTAssertEqual(addToBox("", "on my way", aiDraft: nil), "on my way")
        XCTAssertEqual(addToBox("AI text", "on my way", aiDraft: "AI text"), "on my way")
        XCTAssertEqual(addToBox("on my", "on my way", aiDraft: nil), "on my way", "the copy saved a second earlier doubled it")
        XCTAssertEqual(addToBox("on my way", "on my way", aiDraft: nil), "on my way")
        XCTAssertEqual(addToBox("my own note", "on my way", aiDraft: "AI text"), "my own note\non my way")
    }

    /// A draft written hours ago is no longer vouched for, wherever it is.
    func testOldDraftsSaySo() {
        let now = Date()
        XCTAssertNil(AIDraft.ageWarning(now.addingTimeInterval(-3600), now: now))
        XCTAssertNil(AIDraft.ageWarning(nil, now: now))
        let w = AIDraft.ageWarning(now.addingTimeInterval(-4 * 3600), now: now)
        XCTAssertNotNil(w)
        XCTAssertTrue(w?.hasSuffix("it may not fit now") == true)
        var c = readyCard()
        c.writtenAt = now.addingTimeInterval(-5 * 3600)
        XCTAssertFalse(c.notes(now: now).contains(.checked("Checked: fits this moment")), "an old draft still says it fits")
        XCTAssertTrue(c.notes(now: now).contains { if case .warning(let t) = $0 { t.contains("may not fit now") } else { false } })
        c.writtenAt = now.addingTimeInterval(-600)
        XCTAssertTrue(c.notes(now: now).contains(.checked("Checked: fits this moment")))
        // A draft offered beside your own text ages the same way: hours later it isn't "Checked" any more.
        c.type("my own words")
        var offer = draft("on my way", for: 1)
        offer.writtenAt = now.addingTimeInterval(-600)
        c.suggestion = offer
        func offerNote() -> (String?, Bool)? {
            for n in c.notes(now: now) { if case .offers(_, _, let check, let warning) = n { return (check, warning) } }
            return nil
        }
        XCTAssertEqual(offerNote()?.0, "Checked: fits this moment")
        XCTAssertEqual(offerNote()?.1, false)
        c.suggestion?.writtenAt = now.addingTimeInterval(-5 * 3600)
        XCTAssertTrue(offerNote()?.0?.hasSuffix("it may not fit now") == true, "an old offered draft still says it fits: \(String(describing: offerNote()))")
        XCTAssertEqual(offerNote()?.1, true)
    }

    /// A refused backup key is said on the backup draft it affects, and goes with the next draft that has none.
    func testRefusedBackupKeyIsSaid() {
        var c = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: [msg(1)])
        var d = draft("glad you made it", for: 1, model: "google:gemma-4-31b-it")
        d.keyProblem = "Groq refuses this key. Replace it with a new one."
        c.apply(d, force: false)
        XCTAssertTrue(c.notes.contains(.keyProblem("Groq refuses this key. Replace it with a new one.")))
        XCTAssertTrue(c.notes.contains(.checked("Checked: fits this moment")), "the key note pushed out what the check said")
        c.apply(draft("nice", for: 1, model: "groq:openai/gpt-oss-120b"), force: true)
        XCTAssertFalse(c.notes.contains { if case .keyProblem = $0 { true } else { false } }, "an old key problem stayed")
    }

    /// Regenerate can't help while a key is missing or the reason's time is still to come.
    func testRegenerateWaitsForTheReason() {
        var c = readyCard()
        XCTAssertFalse(c.regenerateWaits())
        c.draftState = .failed("busy")
        XCTAssertFalse(c.regenerateWaits(), "no time given: asking again may work")
        c.failedUntil = Date().addingTimeInterval(300)
        XCTAssertTrue(c.regenerateWaits())
        c.failedUntil = Date().addingTimeInterval(-1)
        XCTAssertFalse(c.regenerateWaits())
        c.needsKey = true
        XCTAssertTrue(c.regenerateWaits())
    }

    /// Pop-ups stack up from the bottom of the screen only as far as they fit whole; one never lies
    /// over another (a laptop screen holds about two tall ones).
    func testPopUpsNeverOverlap() {
        XCTAssertEqual(OverlayStack.shownCount([355, 355, 355], bottom: 0, top: 850), 2)
        XCTAssertEqual(OverlayStack.shownCount([560, 355], bottom: 0, top: 850), 1)
        XCTAssertEqual(OverlayStack.shownCount([300, 300], bottom: 0, top: 1400), 2)
        XCTAssertEqual(OverlayStack.shownCount([1200], bottom: 0, top: 850), 1, "the newest always shows")
        var y: CGFloat = 0, last: (CGFloat, CGFloat)? = nil
        for (i, h) in [355.0, 355.0].enumerated() {
            let p = OverlayStack.place(h, at: y, stacked: i, bottom: 0, top: 850)
            if let last { XCTAssertGreaterThanOrEqual(p.y, last.0 + last.1 - OverlayStack.shadowOverlap, "cards overlap") }
            last = (p.y, h); y = p.next
        }
    }

    func testFailureGoesWithItsMomentAndItsTime() {
        let now = Date(timeIntervalSince1970: 1_797_789_600)
        let out = AIFailure(text: "used up", newest: 5, retryAt: now.addingTimeInterval(6 * 3600))
        XCTAssertTrue(out.isCurrent(newest: 5))
        XCTAssertFalse(out.isCurrent(newest: 6), "a failure stayed after they wrote again or you replied")
        XCTAssertTrue(AIFailure(text: "busy", newest: 0).isCurrent(newest: 9))
        // (Whether it is asked again is the engine's call: core/internal/engine/airetry_test.go.)
    }

    /// ⌘1 and the lines under the box offer exactly the same texts, and never one for their earlier message.
    func testWhatIsOfferedIsWhatYouSee() {
        var c = readyCard()
        XCTAssertEqual(c.offered, ["or this"])
        c.type("my own words")
        XCTAssertEqual(c.offered, ["or this"], "still the same moment: you may change your mind")
        c.receive(msg(2, "wait actually"), maxMessages: 6, drafting: true)
        XCTAssertEqual(c.offered, [], "an answer to their earlier message is still offered")
        c.apply(draft("oh nvm then", for: 2), force: false)
        XCTAssertEqual(c.draft, "my own words")
        XCTAssertTrue(c.wroteAgain, "the warning went away although your text is still the old one")
        XCTAssertEqual(c.offered, ["oh nvm then", "or this"])
        c.receive(msg(3, "ok now"), maxMessages: 6, drafting: true)
        XCTAssertEqual(c.offered, [])
        c.apply(draft("sure", for: 3), force: false)
        c.type("my own words, 2")
        c.keepTyped(); c.apply(c.suggestion ?? draft("sure", for: 3), force: true) // you pick it
        XCTAssertEqual(c.replacedText, "my own words, 2", "your words are gone for good")
        XCTAssertTrue(c.notes.contains(.yourText("my own words, 2")))
        var back = c
        back.putBack()
        XCTAssertEqual(back.draft, "my own words, 2")
        XCTAssertTrue(back.userEdited)
        XCTAssertNil(back.replacedText)
        XCTAssertEqual(back.outdated, .no, "nothing came since: no warning")
        // They wrote after you picked: your words come back with the warning that the chat moved on.
        var later = c
        later.receive(msg(4, "hello??"), maxMessages: 6, drafting: false)
        later.putBack()
        XCTAssertEqual(later.draft, "my own words, 2")
        XCTAssertEqual(later.outdated, .wroteAgain, "text for an earlier moment came back without a warning")
        XCTAssertEqual(c.draft, "sure")
        XCTAssertTrue(c.checked)
        XCTAssertFalse(c.wroteAgain)
        XCTAssertNil(c.suggestion)
        XCTAssertEqual(c.offered, ["or this"])
    }

    /// They change "8pm works" to "can't make it": the draft for the old words goes, like for a new message.
    func testAnEditedMessageTakesTheDraftAway() {
        var c = readyCard()
        XCTAssertTrue(c.show([OverlayMsg(id: 1, sender: "Sam", text: "can't make it", ts: 1000)], drafting: true))
        XCTAssertEqual(c.draft, "")
        XCTAssertEqual(c.draftState, .drafting)
        var d = readyCard()
        d.type("see you at 8")
        d.show([OverlayMsg(id: 1, sender: "Sam", text: "can't make it", ts: 1000)], drafting: true)
        XCTAssertEqual(d.draft, "see you at 8")
        XCTAssertTrue(d.notes.contains(.warning("They changed or unsent a message after you started this reply")))
        XCTAssertTrue(AIDraft.isCurrent(forMessage: 5, basedOn: 5, basedMark: 700, newestID: 5, newestFromMe: false, mark: 700))
        XCTAssertFalse(AIDraft.isCurrent(forMessage: 5, basedOn: 5, basedMark: 0, newestID: 5, newestFromMe: false, mark: 700))
        XCTAssertTrue(AIDraft.isCurrent(forMessage: 5, basedOn: 5, newestID: 5, newestFromMe: false, mark: 700), "an older saved draft without the mark")
    }

    /// In every state a card can be in, what it says is complete: nothing can be sent or swapped in
    /// without its warning on screen.
    func testEveryStateSaysEverything() {
        let states: [CardDraftState] = [.none, .drafting, .ready("m · 2.0s"), .failed("The free AI models are busy.")]
        let sends: [CardSendState] = [.idle, .sending, .failed("Signal is not connected")]
        var seen = 0
        for state in states { for send in sends { for edited in [false, true] { for outdated in [Outdated.no, .wroteAgain, .changedMessage, .youReplied] {
            for (checked, note) in [(true, ""), (false, ""), (false, "not checked: the check ran out of time"), (false, "answers the wrong question")] {
                for suggested in [false, true] {
                    var c = readyCard()
                    c.draftState = state; c.sendState = send; c.checked = checked; c.checkNote = note
                    if edited { c.userEdited = true; c.outdated = outdated; c.checked = false; c.checkNote = "" }
                    if suggested { c.suggestion = draft("new one", for: 2, checked: checked, note: note); c.alternatives = [] }
                    let n = c.notes, where_ = "\(state) \(send) edited=\(edited) \(outdated) checked=\(checked) “\(note)” suggested=\(suggested)"
                    let warnings = n.compactMap { if case .warning(let t) = $0 { t } else { nil } }
                    if !edited {
                        if checked { XCTAssertTrue(n.contains(.checked("Checked: fits this moment")), where_) }
                        else { XCTAssertEqual(warnings.count, 1, "AI text without its warning: \(where_)") }
                    } else {
                        XCTAssertEqual(warnings.isEmpty, outdated == .no, where_)
                        XCTAssertFalse(n.contains(.checked("Checked: fits this moment")), "your words vouched for: \(where_)")
                    }
                    let offers = n.compactMap { if case .offers(_, let l, let check, _) = $0 { (l, check) } else { nil } }
                    XCTAssertEqual(offers.first?.0 ?? [], c.offered, "⌘1 could put in a text that isn't shown: \(where_)")
                    if suggested { XCTAssertNotNil(offers.first?.1, "an offered draft without its check: \(where_)") }
                    if case .failed(let w) = send { XCTAssertEqual(n.first, .notSent(w), where_) }
                    if case .failed = state { XCTAssertTrue(n.contains { if case .noDraft = $0 { true } else { false } }, where_) }
                    if state == .drafting { XCTAssertTrue(n.contains(.writing), where_) }
                    seen += 1
                }
            }
        } } } }
        XCTAssertEqual(seen, 4 * 3 * 2 * 4 * 4 * 2)
    }

    func testShowOnlyClearsWhenANewMessageCame() {
        var c = readyCard()
        XCTAssertFalse(c.show([msg(1)], drafting: true))
        XCTAssertEqual(c.draft, "glad you made it")
        XCTAssertTrue(c.show([msg(1), msg(4)], drafting: true))
        XCTAssertEqual(c.draft, "")
        XCTAssertEqual(c.draftState, .drafting)
        // Drafts turned off: the stale draft still goes, but nothing claims to be drafting.
        var d = readyCard()
        d.show([msg(1), msg(5)], drafting: false)
        XCTAssertEqual(d.draft, "")
        XCTAssertNotEqual(d.draftState, .drafting)
    }

    /// A reply that didn't go out: your text is back, marked as yours, and nothing vouches for it.
    func testReplyThatDidNotGoOut() {
        var c = readyCard()
        c.notSent("Signal is not connected", text: "glad you made it", message: 44)
        XCTAssertEqual(c.sendState, .failed("Signal is not connected"))
        XCTAssertEqual(c.draft, "glad you made it")
        XCTAssertTrue(c.keepsText, "a new AI draft could replace a reply you already chose to send")
        XCTAssertFalse(c.userEdited, "the AI's words, sent as they were, are said to be edited by you")
        XCTAssertTrue(c.notes.contains(.checked("Checked: fits this moment")), "what the check said about the text going out again is gone")
        c.apply(draft("a newer one", for: 1), force: false)
        XCTAssertEqual(c.draft, "glad you made it", "a new draft replaced the reply that didn't go out")
        XCTAssertEqual(c.suggestion?.text, "a newer one")
        XCTAssertEqual(c.unsent, UnsentReply(message: 44, text: "glad you made it"))
        var edited = readyCard()
        edited.type("glad you made it!!")
        edited.notSent("Signal is not connected", text: "glad you made it!!", message: 45)
        XCTAssertTrue(edited.userEdited)
        XCTAssertFalse(edited.notes.contains(.checked("Checked: fits this moment")), "your words vouched for")
        XCTAssertEqual(ReplyOutcome.of(status: "failed", error: "x"), .failed("x"))
        XCTAssertEqual(ReplyOutcome.of(status: "queued", error: ""), .onItsWay)
        XCTAssertEqual(ReplyOutcome.of(status: "delivered", error: ""), .out)
        XCTAssertEqual(ReplyOutcome.of(status: nil, error: ""), .out, "a message you cancelled brought a card back")
    }

    func testEarlierCountsEveryWaitingMessage() {
        var c = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: (1...6).map { msg($0) })
        XCTAssertEqual(c.earlier, 0, "the card shows all six it holds")
        c.waiting = 11
        XCTAssertEqual(c.earlier, 5)
        c.messages = [msg(1)]
        c.waiting = 1
        XCTAssertEqual(c.earlier, 0)
    }

    func testOnlySixNewestMessages() {
        var c = OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false, messages: [])
        for i in 1...9 { c.receive(msg(Int64(i)), maxMessages: 6, drafting: true) }
        XCTAssertEqual(c.messages.map(\.id), [4, 5, 6, 7, 8, 9])
    }

    func testIsCurrent() {
        // Their newest message is the one it answers.
        XCTAssertTrue(AIDraft.isCurrent(forMessage: 5, basedOn: 5, newestID: 5, newestFromMe: false))
        // They wrote again.
        XCTAssertFalse(AIDraft.isCurrent(forMessage: 5, basedOn: 5, newestID: 6, newestFromMe: false))
        // They unsent the message it answers.
        XCTAssertFalse(AIDraft.isCurrent(forMessage: 5, basedOn: 5, newestID: 4, newestFromMe: false))
        // I replied after it was written.
        XCTAssertFalse(AIDraft.isCurrent(forMessage: 5, basedOn: 5, newestID: 6, newestFromMe: true))
        // A follow-up I asked for after my own message, nothing new since.
        XCTAssertTrue(AIDraft.isCurrent(forMessage: 5, basedOn: 6, newestID: 6, newestFromMe: true))
    }

    func testWhoWroteIt() {
        XCTAssertEqual(shortModel("google/gemma-4-31b-it:free"), "gemma-4-31b-it")
        XCTAssertEqual(shortModel("openrouter/free"), "free")
        XCTAssertEqual(shortModel("groq:openai/gpt-oss-120b"), "gpt-oss-120b via Groq (backup)")
        XCTAssertEqual(shortModel("google:gemma-4-31b-it"), "gemma-4-31b-it via Google AI Studio (backup)")
        XCTAssertEqual(OverlayCard.readyLabel(draft("x", for: 1, model: "groq:qwen/qwen3.8-27b")),
                       "qwen3.8-27b via Groq (backup)")
        // On the card: nothing for a normal draft, the backup in plain words, and your edit.
        var c = readyCard()
        XCTAssertNil(c.writerLabel())
        XCTAssertFalse(c.notes.contains { if case .writer = $0 { true } else { false } }, "a normal draft shows which model wrote it")
        c.apply(draft("hey", for: 1, model: "groq:openai/gpt-oss-120b"), force: true)
        XCTAssertEqual(c.writerLabel(), "From the Groq backup")
        c.type("hey you")
        XCTAssertEqual(c.writerLabel(), "Edited by you")
        XCTAssertNil(backupWords("google/gemma-4-31b-it:free"))
        // An offered draft a backup wrote says so too.
        c.suggestion = draft("on my way", for: 1, model: "google:gemma-4-31b-it")
        XCTAssertTrue(c.notes.contains { if case .offers(let h, _, _, _) = $0 { h == "The AI's draft (from the Google AI Studio backup):" } else { false } },
                      "\(c.notes)")
        XCTAssertEqual(backupWords("google:gemma-4-31b-it"), "Google AI Studio backup")
    }

    func testCheckLabel() {
        XCTAssertEqual(OverlayCard.checkLabel(checked: true, note: "")?.text, "Checked: fits this moment")
        XCTAssertEqual(OverlayCard.checkLabel(checked: true, note: "")?.warning, false)
        XCTAssertNil(OverlayCard.checkLabel(checked: false, note: ""))
        let notChecked = OverlayCard.checkLabel(checked: false, note: "not checked: the check ran out of time")
        XCTAssertEqual(notChecked?.text, "Not checked: the check ran out of time")
        XCTAssertEqual(notChecked?.warning, true)
        XCTAssertEqual(OverlayCard.checkLabel(checked: false, note: "answers a question she didn't ask")?.text,
                       "May not fit: answers a question she didn't ask")
    }
}
