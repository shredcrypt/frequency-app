import AppKit
import CSQLCipher
import SwiftUI

/// Test app only (`--check-ai-drafts`): a pretend chat lives through what really happens (they write
/// again while a draft is in the box, you reply from your phone, a draft lands late, the AI fails,
/// you edit) and after every step the real message box, pop-up card and iPhone draft must be right.
/// Messages go into the test app's own empty library and are removed afterwards; the AI's answers are
/// pretend events. Nothing is sent, no AI is asked, and no window is put on a display.
@MainActor
enum AIDraftFlowCheck {
    static func runIfAsked() -> Bool {
        guard AppHome.isTestApp(AppHome.bundleID), CommandLine.arguments.contains("--check-ai-drafts") else { return false }
        NSApp.setActivationPolicy(.accessory)
        Task { await run() }
        return true
    }

    private static let account: Int64 = 9_100_001
    private static let open: Int64 = 9_100_010 // a chat that is open and muted: no card ever
    private static let carded: Int64 = 9_100_020 // a chat with a pop-up card (kept in Pending, off screen)

    /// A second, writing connection to the test library (the app's own one only reads).
    private static var db: OpaquePointer?

    private static func sql(_ s: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, s, nil, nil, &err) != SQLITE_OK {
            AppLog.write("check ai-drafts: FAIL database: \(err.map { String(cString: $0) } ?? "?")")
            sqlite3_free(err)
        }
    }

    private static func cleanUp() {
        sql("DELETE FROM outbox WHERE message_id IN (SELECT id FROM messages WHERE chat_id IN (\(open), \(carded)))")
        sql("DELETE FROM messages WHERE chat_id IN (\(open), \(carded)); DELETE FROM chats WHERE account_id = \(account); DELETE FROM accounts WHERE id = \(account)")
    }

    private static func run() async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let model = AppModel.shared, ai = AIDrafts.shared, overlay = AIOverlay.shared
        ai.forgetPutAway([open, carded]) // (an earlier run's ✕ on these made-up chats)
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            AppLog.write("check ai-drafts: \(ok ? "PASS" : "FAIL") \(name)\(ok || detail().isEmpty ? "" : " (\(detail()))")")
            if !ok { failures.append(name) }
        }
        func until(seconds: Double = 3, _ ok: () -> Bool) async -> Bool {
            for _ in 0..<Int(seconds * 20) { if ok() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
            return ok()
        }
        func finish() {
            AppLog.write(failures.isEmpty ? "check ai-drafts: ALL PASSED" : "check ai-drafts: FAILED [\(failures.joined(separator: ", "))]")
            AppLog.write("check ai-drafts: done")
            NSApp.terminate(nil)
        }
        guard await until({ model.db != nil }), let key = try? KeychainKey.databaseKey(),
              sqlite3_open_v2(CoreClient.databaseURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            check("test library opened", false); finish(); return
        }
        sql("PRAGMA hexkey = '\(key.map { String(format: "%02x", $0) }.joined())'")
        sql("PRAGMA busy_timeout = 3000")
        cleanUp()
        let t0 = Int64(Date().timeIntervalSince1970 * 1000) - 600_000
        sql("INSERT INTO accounts (id, network, remote_id, display_name, enabled, created_at) VALUES (\(account), 'signal', 'ai-drafts-check', 'Check', 0, \(t0))")
        for (id, title) in [(open, "Sam"), (carded, "Alex")] {
            sql("INSERT INTO chats (id, account_id, remote_id, title, last_ts, unread, muted_until) VALUES (\(id), \(account), 'c\(id)', '\(title)', \(t0), 1, -1)")
        }
        var next: Int64 = 9_100_100
        /// A new message, the way the engine reports one: the row, then chats_changed.
        @discardableResult func message(_ chat: Int64, _ body: String, mine: Bool = false) -> Int64 {
            // Past any message the app itself added (a reply sent from a card).
            next = max(next + 1, ((try? model.db?.query("SELECT IFNULL(MAX(id), 0) + 1 FROM messages WHERE chat_id IN (?, ?)", [open, carded]) { $0.int(0) })?.first) ?? 0)
            sql("INSERT INTO messages (id, chat_id, sender_name, is_from_me, ts, body) VALUES (\(next), \(chat), '\(mine ? "" : "Them")', \(mine ? 1 : 0), \(t0 + (next - 9_100_100) * 1000), '\(body)')")
            return next
        }
        func changed(_ chat: Int64) { model.handle(event: "chats_changed", data: ["chat_ids": [NSNumber(value: chat)]]) }
        func coming(_ chat: Int64) { model.handle(event: "ai_drafting", data: ["chat_id": NSNumber(value: chat)]) }
        func draft(_ chat: Int64, _ text: String, for m: Int64, basedOn: Int64? = nil, checked: Bool = true) {
            model.handle(event: "ai_draft", data: ["chat_id": NSNumber(value: chat), "text": text, "model": "groq:openai/gpt-oss-120b", "checked": checked,
                                                   "for_message": NSNumber(value: m), "based_on": NSNumber(value: basedOn ?? m), "based_mark": NSNumber(value: ai.newest(chat)?.mark ?? -1), "network": "signal", "alternatives": ["or this"]])
        }
        /// retrying: the engine says it asks again by itself at that time.
        func fail(_ chat: Int64, _ why: String, retryIn: Double? = nil, retrying: Bool = false, reason: String = "") {
            var d: [String: Any] = ["chat_id": NSNumber(value: chat), "error": why, "retrying": retrying, "reason": reason]
            if let retryIn { d["retry_at"] = NSNumber(value: (Date().timeIntervalSince1970 + retryIn) * 1000) }
            model.handle(event: "ai_error", data: d)
        }
        let out = "OpenRouter's free AI requests for today are used up. They come back at 8:00 AM"
        let moved = "the chat moved on while this draft was written"

        // As if the AI were set up for Signal (this empty app has no key, so it can't ask any AI).
        try? await Task.sleep(for: .seconds(1))
        ai.hasKey = true

        // ---- A chat that is open, without a card: the message box itself.
        let m1 = message(open, "did you land?")
        guard let chat = model.db?.chat(open) else { check("pretend chat", false); cleanUp(); finish(); return }
        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 700, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        coming(open) // before the box opens, so opening it doesn't ask for another draft
        let host = NSHostingView(rootView: ComposerView(chat: chat).environment(model).frame(width: 700, height: 400))
        win.contentView = host
        win.orderFront(nil)
        func find(_ v: NSView) -> NSTextView? { (v as? NSTextView) ?? v.subviews.lazy.compactMap(find).first }
        func box() -> String { host.layoutSubtreeIfNeeded(); return find(host)?.string ?? "(no text box)" }

        check("open chat says drafting", ai.working.contains(open))
        draft(open, "just landed!", for: m1)
        check("draft fills the box", await until { box() == "just landed!" }, box())
        check("no longer drafting", !ai.working.contains(open))

        let m2 = message(open, "nvm saw your story lol")
        if let (row, c) = model.db?.message(m2) { model.routeIncoming(row, chat: c) } // muted: no card, no banner
        check("their next message takes the old draft away", ai.drafts[open] == nil)
        check("and empties the box", await until { box().isEmpty }, box())
        coming(open); changed(open)
        check("and says a new one is coming", ai.working.contains(open))
        draft(open, "just landed!", for: m1)
        check("a late draft for the earlier message never shows", ai.drafts[open] == nil && box().isEmpty, box())
        coming(open)
        draft(open, "haha busted", for: m2)
        check("the draft for the newest message shows", await until { box() == "haha busted" }, box())

        let mine = message(open, "haha busted on my phone", mine: true); changed(open)
        check("my reply from the phone takes the draft away", await until { ai.drafts[open] == nil && box().isEmpty }, box())
        draft(open, "also, dinner tonight?", for: m2, basedOn: mine)
        changed(open)
        check("a follow-up I asked for stays", await until { box() == "also, dinner tonight?" }, box())

        let m3 = message(open, "where are you staying"); changed(open)
        check("until they write", await until { ai.drafts[open] == nil && box().isEmpty }, box())
        coming(open); fail(open, out)
        check("a failure says why", ai.errors[open] == out && !ai.working.contains(open))
        changed(open)
        check("and stays while it is true", ai.errors[open] == out)
        _ = message(open, "in town", mine: true); changed(open)
        check("and goes once I reply", await until { ai.errors[open] == nil }, ai.errors[open] ?? "")
        let m4 = message(open, "nice"); coming(open)
        draft(open, "come visit", for: m4)
        _ = await until { box() == "come visit" }
        fail(open, out)
        check("a failed new draft keeps the one that fits", ai.drafts[open]?.text == "come visit" && ai.errors[open] == out && box() == "come visit", box())
        sql("UPDATE messages SET body = 'nice, not', edited_ts = 777 WHERE id = \(m4)"); changed(open)
        check("they edited it: the draft goes", await until { ai.drafts[open] == nil && box().isEmpty }, box())
        draft(open, "oh no why", for: m4)
        check("and one for the new words shows", await until { box() == "oh no why" }, box())
        fail(open, out)
        sql("UPDATE messages SET deleted = 1 WHERE id = \(m4)"); changed(open)
        check("they unsent it: the draft and the failure go", await until { ai.drafts[open] == nil && ai.errors[open] == nil && box().isEmpty }, box())
        _ = m3
        // "Busy, again in a moment" where the engine asks again by itself: the card says so, and the
        // engine's retry starting ("drafting") takes the reason away.
        model.selectedChatID = open
        _ = message(open, "you there?"); coming(open)
        fail(open, "The free AI models are busy.", retryIn: 1, retrying: true, reason: "The free AI models are busy.")
        check("busy says so, and that it tries again", ai.errors[open]?.hasPrefix("The free AI models are busy. Frequency tries again at ") == true, ai.errors[open] ?? "")
        coming(open)
        check("the engine's retry takes the reason away", ai.errors[open] == nil && ai.working.contains(open), ai.errors[open] ?? "")
        // Busy where nothing asks again (its quick tries are used): nothing is promised, and when the
        // time comes the reason stays, without a time that has passed, and says to ask.
        fail(open, "The free AI models are busy. They should answer again at 3:11 AM.", retryIn: 0.3, reason: "The free AI models are busy.")
        check("no retry is promised when none comes", ai.errors[open]?.contains("tries again") == false, ai.errors[open] ?? "")
        check("its time come, it says to ask", await until { ai.errors[open] == "The free AI models are busy. Ask for a new draft to try again." }, ai.errors[open] ?? "")
        model.selectedChatID = nil
        // The same while you are elsewhere: the reason goes, and opening the chat later asks again.
        let m5 = message(open, "hello?"); coming(open)
        fail(open, "The free AI models are busy.", retryIn: 0.2)
        check("while you are away the old reason goes", await until { ai.errors[open] == nil && !ai.working.contains(open) }, ai.errors[open] ?? "")
        if let c = model.db?.chat(open) { ai.load(c, db: model.db) }
        check("and opening the chat writes one after all", await until { ai.errors[open]?.contains("key") == true }, "nothing happened for message \(m5)")
        // A draft kept in memory for hours (the app stays open for days) never goes into the box:
        // opening the chat writes a new one instead.
        let m6 = message(open, "still up?"); changed(open)
        let fourHoursAgo = NSNumber(value: Int64(Date().addingTimeInterval(-4 * 3600).timeIntervalSince1970 * 1000))
        model.handle(event: "ai_draft", data: ["chat_id": NSNumber(value: open), "text": "night!", "model": "groq:openai/gpt-oss-120b", "checked": true,
                                               "for_message": NSNumber(value: m6), "based_on": NSNumber(value: m6), "based_mark": NSNumber(value: ai.newest(open)?.mark ?? -1),
                                               "written_at": fourHoursAgo, "network": "signal"])
        check("an hours-old draft is held", ai.drafts[open]?.text == "night!", "\(String(describing: ai.drafts[open]?.text))")
        if let c = model.db?.chat(open) { ai.load(c, db: model.db) }
        check("opening the chat drops it", ai.drafts[open] == nil, "\(String(describing: ai.drafts[open]?.text))")
        check("and the new one is really asked for", await until { ai.errors[open]?.contains("key") == true && ai.failures[open]?.newest == m6 }, ai.errors[open] ?? "nothing")
        // Waiting behind other chats' drafts says so, and its turn starting is drafting as usual.
        model.handle(event: "ai_drafting", data: ["chat_id": NSNumber(value: open), "queued": true])
        check("a draft waiting its turn says so", ai.inLine.contains(open) && ai.working.contains(open))
        model.handle(event: "ai_drafting", data: ["chat_id": NSNumber(value: open)])
        check("and its turn coming is ordinary drafting", !ai.inLine.contains(open) && ai.working.contains(open))
        fail(open, moved) // (ends it: the engine dropped it)
        check("and when it ends it is no longer in line", !ai.inLine.contains(open) && !ai.working.contains(open))
        // This chat is muted: the engine starts no draft by itself (nothing is faked here). Open, their
        // new message still gets one, asked by the app (no key here, so it says that).
        model.selectedChatID = open
        let m7 = message(open, "you around?"); changed(open)
        check("in the open muted chat a new message still gets a draft", await until { ai.failures[open]?.newest == m7 && ai.errors[open]?.contains("key") == true },
              "\(ai.errors[open] ?? "nothing") working=\(ai.working.contains(open))")
        // Put away (✕): a change to the chat, opening it again, nothing writes it again by itself.
        draft(open, "sure, what's up", for: m7)
        ai.dismiss(open)
        changed(open)
        if let c = model.db?.chat(open) { ai.load(c, db: model.db) }
        try? await Task.sleep(for: .milliseconds(800))
        check("a draft you put away isn't written again by itself", ai.drafts[open] == nil && !ai.working.contains(open) && ai.errors[open] == nil,
              "draft=\(ai.drafts[open]?.text ?? "") working=\(ai.working.contains(open)) error=\(ai.errors[open] ?? "")")
        model.selectedChatID = nil

        // ---- The pop-up card.
        overlay.opensWindows = false // real cards, no windows
        func card() -> OverlayCard? { overlay.card(carded) }
        func arrives(_ body: String) -> Int64 {
            let id = message(carded, body)
            if let (row, c) = model.db?.message(id) { overlay.incoming(row, chat: c, surface: true) }
            coming(carded); changed(carded)
            return id
        }
        let c1 = arrives("you up?")
        check("card says drafting", card()?.draftState == .drafting)
        draft(carded, "yeah whats up", for: c1)
        check("card shows the checked draft", card()?.draft == "yeah whats up" && card()?.checked == true)
        let c2 = arrives("can i call")
        check("card drops it for their next message", card()?.draft == "" && card()?.checked == false && card()?.draftState == .drafting && card()?.messages.map(\.id) == [c1, c2])
        // The draft for "you up?" is stopped by the engine while the next one is on its way.
        fail(carded, moved)
        check("a dropped draft is no failure", ai.errors[carded] == nil)
        coming(carded)
        draft(carded, "sure, 5 min", for: c2)
        check("card shows the new draft", card()?.draft == "sure, 5 min" && ai.drafts[carded]?.forMessage == c2)
        let c3 = arrives("actually tmrw")
        coming(carded); fail(carded, out)
        check("card says why there is no draft", card()?.draftState == .failed(out) && card()?.draft == "")
        coming(carded)
        check("a new try replaces the failure", card()?.draftState == .drafting && ai.errors[carded] == nil)
        draft(carded, "tmrw works", for: c3, checked: false)
        check("an unchecked draft isn't marked checked", card()?.draft == "tmrw works" && card()?.checked == false)
        // You edit, they write again, the new draft lands: your text stays, the new draft is offered,
        // and ⌘1 gives exactly the line you see.
        overlay.setDraft("tmrw works, 6?", for: carded)
        check("your edit isn't marked checked", card()?.draft == "tmrw works, 6?" && card()?.checked == false && card()?.userEdited == true)
        let c4 = arrives("or sunday")
        check("the old other answer is gone", card()?.offered == [] && card()?.wroteAgain == true)
        overlay.pickOption(carded, index: 0)
        check("⌘1 changes nothing when nothing is offered", card()?.draft == "tmrw works, 6?")
        draft(carded, "sunday's better tbh", for: c4)
        check("your text stays, the new draft is offered", card()?.draft == "tmrw works, 6?" && card()?.offered == ["sunday's better tbh", "or this"], "\(card()?.offered ?? [])")
        overlay.pickOption(carded, index: 1)
        check("⌘2 puts in the line it showed", card()?.draft == "or this" && card()?.userEdited == false && card()?.wroteAgain == false, card()?.draft ?? "")
        overlay.pickOption(carded, index: 0)
        check("and ⌘1 swaps back", card()?.draft == "sunday's better tbh", card()?.draft ?? "")
        // You type, the draft is put away in the chat (✕), then ⌘1: what you typed stays yours.
        overlay.setDraft("tmrw works!", for: carded) // (and then sent from the chat, below)
        ai.dismiss(carded)
        overlay.pickOption(carded, index: 0)
        check("a ⌘1 for an answer put away in the chat leaves your text alone", card()?.draft == "tmrw works!" && card()?.userEdited == true && card()?.offered == [],
              "\(card()?.draft ?? "") edited=\(String(describing: card()?.userEdited)) offered=\(card()?.offered ?? [])")
        _ = message(carded, "tmrw works!", mine: true); changed(carded)
        check("my reply closes the card and clears everything", await until { card() == nil && ai.drafts[carded] == nil && ai.errors[carded] == nil })

        // ---- What you type in a card is never lost: not by reading the chat, not by opening it.
        let t1 = arrives("are you coming?")
        draft(carded, "yes!", for: t1)
        overlay.setDraft("yes, bringing Maya", for: carded)
        check("your text is kept with the chat", await until(seconds: 4) { model.db?.chat(carded)?.draft == "yes, bringing Maya" }, model.db?.chat(carded)?.draft ?? "")
        sql("UPDATE chats SET unread = 0 WHERE id = \(carded)"); changed(carded)
        try? await Task.sleep(for: .milliseconds(200))
        check("reading the chat elsewhere keeps the card you type in", card()?.draft == "yes, bringing Maya")
        overlay.open(carded)
        check("opening the chat takes the text along", card() == nil && model.returnedCaption[carded] == "yes, bringing Maya")
        if let c = model.db?.chat(carded) {
            let h = NSHostingView(rootView: ComposerView(chat: c).environment(model).frame(width: 700, height: 400))
            win.contentView = h
            check("into the message box, once", await until { h.layoutSubtreeIfNeeded(); return find(h)?.string == "yes, bringing Maya" }, find(h)?.string ?? "no box")
            win.contentView = nil
        }
        sql("UPDATE chats SET unread = 1, draft = '' WHERE id = \(carded)")

        // An earlier message unsent: the newest is the same, but the draft answered the one that is gone.
        let u1 = arrives("can you pay me today?"), u2 = arrives("lol")
        draft(carded, "yes, tonight", for: u2)
        check("draft for both messages", card()?.draft == "yes, tonight")
        sql("UPDATE messages SET deleted = 1, body = '' WHERE id = \(u1)"); changed(carded)
        check("unsending the question takes its answer away", await until { card()?.draft == "" && ai.drafts[carded] == nil }, card()?.draft ?? "")

        // ---- A card in Pending whose reason's time came: back on screen it asks again (no key here, so
        // it says that), instead of reopening blank.
        let p1 = arrives("ping")
        overlay.dismiss(carded)
        fail(carded, "The free AI models are busy.", retryIn: 0.3)
        try? await Task.sleep(for: .seconds(1.5))
        check("in Pending the reason stays", card()?.draftState == .failed("The free AI models are busy."), "\(String(describing: card()?.draftState))")
        overlay.reopen(carded)
        check("back on screen it asks again", await until { ai.errors[carded]?.contains("key") == true }, ai.errors[carded] ?? "nothing")
        _ = p1

        // A key saved in Settings: "add a key" goes at once and a draft is asked for again.
        ai.keysChanged()
        check("a saved key clears the old reason", await until { ai.errors[carded]?.contains("key") == true && ai.failures[carded]?.needsKey == true })

        // ---- Sending from a card. The account is made up and switched off, so nothing can go out.
        func mineNow() -> (id: Int64, status: String)? {
            (try? model.db?.query("SELECT id, status FROM messages WHERE chat_id = ? AND is_from_me = 1 ORDER BY id DESC LIMIT 1", [carded]) { ($0.int(0), $0.string(1)) })?.first
        }
        let s1 = arrives("did you get my email?")
        draft(carded, "yep just saw it", for: s1)
        let before = mineNow()?.id ?? 0
        overlay.send(carded)
        check("a sent reply leaves the screen", await until { card() == nil && (mineNow()?.id ?? 0) != before })
        let sent = mineNow()?.id ?? 0
        // The engine finds no connection for this made-up account and marks it "queued" (again every
        // 10 seconds): wait for that, so the steps below don't race it.
        check("the engine took the reply", await until { mineNow()?.status == "queued" }, mineNow()?.status ?? "")
        sql("UPDATE messages SET status = 'failed', error = 'Signal is not connected' WHERE id = \(sent)"); changed(carded)
        check("a reply that didn't go out brings its card back, with your text and why",
              await until { card()?.sendState == .failed("Signal is not connected") && card()?.draft == "yep just saw it" }, "\(String(describing: card()?.sendState))")
        changed(carded)
        try? await Task.sleep(for: .milliseconds(200))
        check("and it stays until it's settled", card()?.unsent?.message == sent && card()?.messages.last?.id == s1)
        sql("UPDATE messages SET body = 'did you get my email? the second one', edited_ts = 999 WHERE id = \(s1)"); changed(carded)
        check("while it waits it still follows what they change", await until { card()?.messages.last?.text == "did you get my email? the second one" && card()?.outdated == .changedMessage },
              "\(card()?.messages.map(\.text) ?? []) \(String(describing: card()?.outdated)) \(String(describing: card()?.sendState))")
        // Tried again by itself (the app's own retry): the card goes, and a second failure brings it back.
        sql("UPDATE messages SET status = 'queued', error = '' WHERE id = \(sent)"); changed(carded)
        check("a retry on its way takes the card away", await until { card() == nil })
        sql("UPDATE messages SET status = 'failed', error = 'Signal is not connected' WHERE id = \(sent)"); changed(carded)
        check("and failing again brings it back", await until { card()?.sendState == .failed("Signal is not connected") && card()?.unsent?.message == sent && card()?.draft == "yep just saw it" },
              "\(String(describing: card()?.sendState)) \(card()?.draft ?? "")")
        overlay.send(carded)
        check("sending again uses the same message, so it can't arrive twice", await until { card() == nil } && mineNow()?.id == sent)
        sql("UPDATE messages SET status = 'sent', error = '' WHERE id = \(sent)"); changed(carded)
        try? await Task.sleep(for: .milliseconds(200))
        check("once it is out, nothing comes back", card() == nil)
        // They write while your reply is going out: the card stays for that, without what you sent.
        let r1 = arrives("can you call me?")
        draft(carded, "sure, give me 5", for: r1)
        overlay.send(carded)
        // (Written after the reply, as in life: this check's other messages carry made-up earlier times.)
        let r2 = message(carded, "actually text is fine")
        sql("UPDATE messages SET ts = \(Int64(Date().timeIntervalSince1970 * 1000) + 60_000) WHERE id = \(r2)")
        if let (row, c) = model.db?.message(r2) { overlay.incoming(row, chat: c, surface: true) }
        // Sending marked the chat read; their new message makes it unread again, as the engine does.
        func unread() -> Int64 { (try? model.db?.query("SELECT unread FROM chats WHERE id = ?", [carded]) { $0.int(0) })?.first ?? -1 }
        _ = await until { unread() == 0 }
        sql("UPDATE chats SET unread = 1 WHERE id = \(carded)")
        coming(carded); changed(carded)
        check("a message that came while sending keeps its card", await until { card()?.sendState == .idle && card()?.messages.map(\.id) == [r2] },
              "\(card()?.messages.map(\.text) ?? []) \(String(describing: card()?.sendState))")
        check("without the reply you sent", card()?.draft == "" && card()?.userEdited == false, card()?.draft ?? "")
        _ = r1

        overlay.opensWindows = true
        win.contentView = nil
        win.close()
        ai.hasKey = false
        check("nothing was sent", ((try? model.db?.query("SELECT COUNT(*) FROM messages WHERE chat_id IN (?, ?) AND is_from_me = 1 AND remote_id IS NOT NULL", [open, carded]) { $0.int(0) })?.first ?? -1) == 0)
        cleanUp()
        sqlite3_close(db); db = nil
        finish()
    }
}
