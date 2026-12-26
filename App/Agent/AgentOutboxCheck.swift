import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-outbox <dir> <path to frequency-agent.sh>`): the Send button's outbox on a made-up
/// profile page. Instagram itself is never opened. Pictures go to `<dir>`; nothing is shown.
@MainActor
enum AgentOutboxCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-outbox"), args.indices.contains(i + 2) else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1], isDirectory: true), script: args[i + 2]) }
    }

    /// A made-up Instagram that counts only real clicks: a profile, and the chat page its Message button leads to
    /// (another address, no profile header, a side menu and a list of other chats, like the real one).
    private struct Fake {
        var follow = "Follow", typed = "", earlier = "", with = "someone"
        /// Open the chat as a small window on top of the profile instead, with this already there.
        var popup: String?
        /// What Send does: "ok", "nothing", "undelivered", "late" (undelivered after a moment), "gone"
        /// (the message disappears again), "shown" (it stays on screen but never reached Instagram),
        /// "limit" or "latelimit"; "echo" (never arrived, but they write the same word), "elsewhere" (it arrives
        /// while another chat shows a failure), "nobutton" (there is no Send to press),
        /// "swallow" (the box empties and that's all),
        /// "icon" (only an icon says that it failed).
        var send = "ok", error = "Couldn't send"
        /// The message is drawn as a link in a paragraph, and after loading again only the newest part is there.
        var linked = false, newestOnly = false
        /// What was said before is drawn only after this many seconds, with a spinner until then or without.
        var slow = 0.0, spinner = true
        /// More of what was said before, drawn under it after `slow` seconds.
        var more = ""
        /// The messages have no scrolling part of their own, so header and messages can't be told apart.
        var flat = false
        /// What Follow does: "ok", "back" (shows Following, then takes it back), "shown" or "limit".
        var onFollow = "ok"
        /// What "Instagram" itself remembers, so loading the page again shows what really arrived.
        let key = UUID().uuidString
        var html: String {
            """
            <html><body><div role=dialog style="display:none">Try again later <button>Not Now</button></div><header style="display:none"><button>Message</button></header><div id=app><nav><a href="/me/">me</a><a href="/direct/inbox/">Messages</a></nav>\(popup ?? "")<main id=main><header><h2>someone</h2><button id=f>\(follow)</button><div role=button id=m>Message</div>
            <div role=button>Message</div></header><a href="/someone/">posts</a></main></div><script>
            window.moves = 0; window.typings = 0;
            document.addEventListener('mousemove', e => { if (e.isTrusted) moves++; });
            document.addEventListener('beforeinput', e => { if (e.isTrusted && e.data) typings++; }, true);
            const db = JSON.parse(localStorage.getItem('\(key)') || '{"n":0,"sent":[],"log":[],"theirs":[],"draft":"","followed":false}');
            const keep = () => localStorage.setItem('\(key)', JSON.stringify(db));
            const hit = () => { db.n++; window.n = db.n; keep(); };
            window.n = db.n; window.sent = db.sent;
            if (db.followed) f.innerText = 'Following';
            const limit = () => document.body.insertAdjacentHTML('beforeend', '<div role=dialog style="position:fixed;top:0">Try Again Later. We restrict certain activity.</div>');
            f.onclick = e => { if (!e.isTrusted) return; hit(); if ('\(onFollow)' === 'limit') return limit(); f.innerText = 'Following'; if ('\(onFollow)' === 'ok') { db.followed = true; keep(); } if ('\(onFollow)' === 'back') setTimeout(() => f.innerText = 'Follow', 1200); };
            const chat = '<div style="width:600px"><div contenteditable=true role=textbox style="display:none"></div><div><a href="/\(with)/">\(with)</a></div><div id=log style="height:300px;\(flat ? "" : "overflow-y:auto")">\(slow > 0 && more.isEmpty ? (spinner ? "<div role=progressbar style=width:20px;height:20px></div>" : "") : earlier)</div><div><div contenteditable=true role=textbox style="width:400px;height:40px">\(typed)</div><div role=button id=s style="width:60px">Send</div><div role=button style="display:none">Send</div></div></div>';
            const line = t => { const d = document.createElement('div'); d.style = 'text-align:right'; d.innerHTML = \(linked) ? '<p><a href="https://example.com"></a></p>' : '<span></span>'; d.querySelector('a, span').textContent = t; log.append(d); return d; };
            const reply = t => log.insertAdjacentHTML('beforeend', '<div><span>' + t + '</span></div>');
            const open = () => {
                if (\(popup == nil)) { if (!location.pathname.startsWith('/direct/')) history.pushState({}, '', '/direct/t/12345/'); main.innerHTML = '<div style="display:flex"><div style="width:200px"><a href="/me/">me</a><div id=other>somebodyelse: hi</div></div><section>' + chat + '</section></div>'; }
                else { const d = document.createElement('div'); d.style = 'position:fixed;top:0;right:0;background:#fff'; d.innerHTML = chat; app.append(d); }
                if (\(newestOnly) && db.log.length) while (log.children.length > 1) log.firstChild.remove();
                const typing = s.parentElement.querySelector('[role=textbox]');
                if (db.draft) typing.innerText = db.draft;
                typing.oninput = () => { db.draft = typing.innerText.trim(); keep(); };
                if ('\(send)' === 'nobutton') s.style.display = 'none';
                if (\(slow > 0)) setTimeout(() => { log.innerHTML = `\(earlier + more)`; }, \(Int(slow * 1000)));
                db.log.forEach(line); db.theirs.forEach(reply);
                s.onclick = e => { const b = s.parentElement.querySelector('[role=textbox]'); if (!e.isTrusted) return; hit(); const how = '\(send)'; if (how === 'nothing') return; if (how === 'limit') return limit(); if (how === 'swallow') { b.innerText = ''; return; }
                  const t = b.innerText; sent.push(t); db.draft = ''; if (how === 'ok' || how === 'elsewhere') db.log.push(t); if (how === 'echo') db.theirs.push(t); keep(); const d = line(t); b.innerText = '';
                  const no = () => log.insertAdjacentHTML('beforeend', "<p style='text-align:right'>\(error)</p>");
                  if (how === 'icon') d.insertAdjacentHTML('beforeend', '<svg aria-label="Failed to send" width=12 height=12></svg>'); if (how === 'echo') reply(t); if (how === 'elsewhere') other.innerText = 'Message not delivered';
                  if (how === 'undelivered') no(); if (how === 'late') setTimeout(no, 1500); if (how === 'gone') setTimeout(() => d.remove(), 1500); if (how === 'latelimit') setTimeout(limit, 1500); };
            };
            document.querySelectorAll('main [role=button]').forEach(b => { b.hidden = true; setTimeout(() => b.hidden = false, 600); });   // later than Follow
            m.onclick = e => { if (e.isTrusted) setTimeout(open, 300); };
            if (location.pathname.startsWith('/direct/')) open();
            </script></body></html>
            """
        }
    }

    private static func ask(_ script: String, _ args: [String]) async -> [String: Any] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [script, "--test"] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let data = await Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }.value
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func run(_ out: URL, script: String) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            AppLog.write("check outbox: \(ok ? "PASS" : "FAIL") \(name) \(detail)")
            if !ok { failures += 1 }
        }
        try? await Task.sleep(for: .milliseconds(1200))
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let box = AgentOutbox.shared, desk = AgentActivity.shared
        box.emptyForCheck()
        // A cookie store whose data store was released drops what it was given, so these are held.
        var stores: [WKWebsiteDataStore] = []

        func account(_ signedIn: Bool = true) async -> (id: UUID, name: String) {
            let id = InstagramProfiles.shared.addProfile()
            InstagramProfiles.shared.setRequireVPN(id, false)   // the checks that need it turn it on
            let name = "Outbox check \(id.uuidString.prefix(6))"
            InstagramProfiles.shared.rename(id, to: name)
            if signedIn, let c = HTTPCookie(properties: [.name: "sessionid", .value: "x", .domain: ".instagram.com", .path: "/", .secure: "TRUE",
                                                                   .expires: Date().addingTimeInterval(3600)]) {
                stores.append(WKWebsiteDataStore(forIdentifier: id))
                await stores[stores.count - 1].httpCookieStore.setCookie(c)
            }
            return (id, name)
        }
        func add(_ who: String, _ extra: [String]) async -> [String: Any] {
            await ask(script, ["outbox-add", "--site", "instagram", "--account", who, "--to", "someone"] + extra)
        }
        func id(_ a: [String: Any]) -> String { a["item"] as? String ?? "" }
        /// What the page saw while the item ran: presses, and the texts that went out.
        var presses = 0, sent: [String] = [], moves = 0, letters = 0
        func run(_ item: String) async -> OutboxItem? {
            presses = 0; sent = []; moves = 0; letters = 0
            box.approve(item)
            for _ in 0..<1400 {
                guard let i = box.items.first(where: { $0.id == item }) else { return nil }
                if i.status != .doing { return i }
                if let web = desk.tasks.first?.page?.web, let v = try? await web.evaluateJavaScript("[window.n || 0, window.sent || [], window.moves || 0, window.typings || 0]") as? [Any] {
                    moves = max(moves, (v[2] as? NSNumber)?.intValue ?? 0); letters = max(letters, (v[3] as? NSNumber)?.intValue ?? 0)
                    presses = (v[0] as? NSNumber)?.intValue ?? presses; sent = v[1] as? [String] ?? sent
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return box.items.first { $0.id == item }
        }
        func say(_ i: OutboxItem?) -> String { "\(i?.status.rawValue ?? "-") presses=\(presses) \(i?.detail ?? "")" }
        let hello = "hey, thanks for the follow back 😄 what's keeping you busy this week? <b>&amp;"

        // 1. Nothing happens, and no page opens, until the press. A double press is one press.
        let a = await account()
        AgentPage.checkHTML = Fake().html
        let follow = id(await add(a.name, ["--do", "follow"]))
        let message = id(await add(a.name, ["--do", "message", "--message", hello]))
        try? await Task.sleep(for: .seconds(3))
        check("waits_for_the_press", box.ready.count == 2 && desk.tasks.isEmpty && box.next?.id == follow)
        await picture(OutboxButton(height: 20, font: .system(size: 11.5, weight: .semibold)).padding(8), CGSize(width: 220, height: 40), out.appendingPathComponent("button-blue.png"))
        box.approve(follow)
        box.approve(message)
        check("one_thing_at_a_time", box.next == nil && box.items.first { $0.id == message }?.status == .waiting)
        let f = await run(follow)
        check("follow_done", f?.status == .sent && presses == 1, say(f))
        check("mouse_travels_to_follow", moves > 10, "moves=\(moves)")
        await picture(OutboxCard(send: { _ in }, close: {}), CGSize(width: 320, height: 160), out.appendingPathComponent("card.png"))
        AgentPage.checkHTML = Fake().html
        let m = await run(message)
        check("message_sent_exactly_once", m?.status == .sent && sent == [hello] && presses == 1, say(m))
        check("mouse_travels_and_types_letters", moves > 30 && letters == hello.count, "moves=\(moves) letters=\(letters) of \(hello.count)")
        // Paused between two letters: nothing goes out, and the half message is taken out of the box again.
        AgentPage.checkHTML = Fake().html
        let halfway = id(await add(a.name, ["--do", "message", "--message", "this one is stopped in the middle of typing"]))
        box.approve(halfway)
        var typedSoFar = ""
        func inTheBox() async -> String { (try? await desk.tasks.first?.page?.web?.evaluateJavaScript("db.draft") as? String) ?? "" }
        for _ in 0..<900 where typedSoFar.count < 8 { typedSoFar = await inTheBox(); try? await Task.sleep(for: .milliseconds(30)) }
        let halfLane = InstagramProfiles.lane(a.id)
        var leftOver = "?"
        let peek0 = Task { @MainActor in while !Task.isCancelled { if desk.tasks.first?.page?.web != nil { leftOver = await inTheBox() }; try? await Task.sleep(for: .milliseconds(20)) } }
        desk.pause(lane: halfLane, label: "Instagram 1")
        try? await Task.sleep(for: .milliseconds(600))
        desk.resume(lane: halfLane)
        for _ in 0..<200 where box.doing != nil { try? await Task.sleep(for: .milliseconds(50)) }
        peek0.cancel()
        let halfItem = box.items.first { $0.id == halfway }
        check("pause_between_letters_takes_it_all_back", (8..<40).contains(typedSoFar.count) && leftOver.isEmpty && halfItem?.status == .waiting && halfItem?.pressed != true, "typed=\(typedSoFar) left=\(leftOver)")
        _ = box.remove(halfway)

        func followOn(_ fake: Fake, signedIn: Bool = true) async -> (OutboxItem?, UUID) {
            let b = await account(signedIn)
            AgentPage.checkHTML = fake.html
            return (await run(id(await add(b.name, ["--do", "follow", "--again"]))), b.id)
        }
        func signedOut() async -> UUID {
            let (out1, b3) = await followOn(Fake(), signedIn: false)
            check("signed_out", out1?.status == .failed && presses == 0 && out1?.detail.contains("signed out") == true, say(out1))
            return b3
        }
        func reported(_ who: String) async {
            let skip = id(await add(who, ["--do", "message", "--message", "skip me"])); box.skip(skip)
            let report = await ask(script, ["outbox"])["items"] as? [[String: Any]] ?? []
            check("report_has_results", report.contains { $0["item"] as? String == message && $0["status"] as? String == "sent" && $0["text"] as? String == hello }
                  && report.contains { $0["item"] as? String == skip && $0["status"] as? String == "skipped" })
        }
        // The whole check takes 16 minutes. This part (under a minute) is for trying the start and the end of it.
        if CommandLine.arguments.contains("--only-short") {
            let b3 = await signedOut()
            await reported(a.name)
            AgentPage.checkHTML = nil
            box.emptyForCheck()
            stores = []
            for p in [a.id, b3] { InstagramProfiles.shared.remove(p) }
            AppLog.write("check outbox: finished failures=\(failures)")
            try? await Task.sleep(for: .seconds(1))
            NSApp.terminate(nil)
            return
        }

        // Every one goes to a new person, because Frequency remembers whom it wrote to.
        var person = "someone", people = 0
        func tell(_ fake: Fake, _ text: String) async -> OutboxItem? {
            people += 1
            person = "person\(people)"
            AgentPage.checkHTML = fake.html.replacingOccurrences(of: "someone", with: person)
            let i = await run(id(await ask(script, ["outbox-add", "--site", "instagram", "--account", a.name, "--to", person, "--do", "message", "--message", text])))
            for (lane, _) in desk.pauses { desk.resume(lane: lane) }
            return i
        }
        let ours = { (t: String) in "<div style=text-align:right><span>\(t)</span></div>" }

        // The whole check takes 16 minutes. `--part 1` to `--part 5` do a part each, after the start above, so they
        // can run at the same time (each in a home folder of its own).
        let args = CommandLine.arguments
        let part = args.firstIndex(of: "--part").flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil }
        func only(_ n: Int) -> Bool { part == nil || part == n }
        var extra: [UUID] = []

        if only(1) {
            // 2. No second follow or same message, one follow a day, and no two messages in line for one person.
            check("no_second_follow", (await add(a.name, ["--do", "follow"]))["ok"] as? Bool == false)
            check("no_same_message_again", (await add(a.name, ["--do", "message", "--message", hello]))["ok"] as? Bool == false)
            let tomorrow = id(await ask(script, ["outbox-add", "--site", "instagram", "--account", a.name, "--to", "another", "--do", "follow"]))
            check("one_follow_a_day", !tomorrow.isEmpty && box.next == nil)
            _ = box.remove(tomorrow)
            let first = id(await add(a.name, ["--do", "message", "--message", "one"]))
            check("one_message_in_line", (await add(a.name, ["--do", "message", "--message", "two"]))["ok"] as? Bool == false && box.ready.count == 1)

            // 3. Never the wrong chat, never over your typing, never called sent when it wasn't.
            AgentPage.checkHTML = Fake(with: "somebodyelse").html
            let wrong = await run(first)
            check("wrong_chat_is_left_alone", wrong?.status == .failed && presses == 0 && sent.isEmpty && wrong?.shot != nil, say(wrong))
            // Someone else's chat in which this person's profile was shared: a link inside a message proves nothing.
            let shared = await tell(Fake(earlier: #"<div><a href="/someone/">someone</a></div>"#, with: "somebodyelse"), "shared link")
            check("shared_profile_is_not_the_person", shared?.status == .failed && presses == 0, say(shared))
            let popup = #"<div style="position:fixed;bottom:0"><a href="/somebodyelse/">x</a><div contenteditable=true role=textbox style="width:300px;height:30px"></div><div role=button>Send</div></div>"#
            let two = await tell(Fake(popup: popup), "hi with another chat open")
            check("picks_the_right_chat", two?.status == .sent && sent == ["hi with another chat open"], say(two))
            let typed = await tell(Fake(typed: "my own words"), "hi there")
            check("leaves_your_typing_alone", typed?.status == .failed && presses == 0 && typed?.detail.contains("already something typed") == true, say(typed))
            let same = await tell(Fake(earlier: "<div><span>hi again</span></div>", send: "nothing"), "hi again")
            check("same_text_already_there_is_not_proof", same?.status == .unsure && presses == 1, say(same))
            check("unsure_blocks_the_next", (await ask(script, ["outbox-add", "--site", "instagram", "--account", a.name, "--to", person, "--do", "message", "--message", "hello?"]))["ok"] as? Bool == false)
            for how in ["undelivered", "late", "gone", "shown", "latelimit"] {
                let bad = await tell(Fake(send: how), "are you there \(how)")
                check("not_called_sent_when_\(how)", bad?.status == .unsure, say(bad))
            }
            let words = await tell(Fake(), "did it not send earlier?")
            check("its_own_words_are_not_an_error", words?.status == .sent, say(words))
            let wordsBad = await tell(Fake(send: "undelivered"), "did it not send again?")
            check("its_own_words_hide_no_error", wordsBad?.status == .unsure, say(wordsBad))

            // Short messages that are part of the failure words themselves.
            for word in ["send", "not", "delivered"] {
                let w = await tell(Fake(send: "undelivered"), word)
                check("short_word_hides_no_error_\(word)", w?.status == .unsure, say(w))
            }
            for (text, error) in [("couldn't send", "Couldn't send"), ("not sent", "Message not sent")] {
                let w = await tell(Fake(send: "undelivered", error: error), text)
                check("failure_words_hide_no_error", w?.status == .unsure && w?.detail.contains("wasn't delivered") == true, say(w))
            }
            let link = await tell(Fake(linked: true), "https://example.com/hello")
            check("a_link_counts_as_sent", link?.status == .sent, say(link))
            let elsewhere = await tell(Fake(send: "elsewhere"), "fine here")
            check("another_chats_failure_is_not_ours", elsewhere?.status == .sent, say(elsewhere))
            let echo = await tell(Fake(send: "echo"), "yes")
            check("their_same_word_is_not_proof", echo?.status == .unsure, say(echo))
            let long = await tell(Fake(earlier: ours("hey you") + ours("later then"), newestOnly: true), "hey you")
            check("same_text_twice_when_the_first_is_no_longer_drawn", long?.status == .sent, say(long))

            // Got It covers only what was on the card.
            let many = box.problems.count
            box.saw(Array(box.problems.suffix(3)))
            check("got_it_covers_what_was_shown", many > 3 && box.problems.count == many - 3, "\(many)")
        }

        if only(2) {
            let late = await tell(Fake(earlier: ours("good morning"), send: "swallow", slow: 3), "good morning")
            check("late_history_is_not_proof", late?.status == .unsure && presses == 1, say(late))
            // Later than Frequency waits for an empty chat, and nothing says that it is still loading.
            for after in [4.6, 6.5] {
                let later = await tell(Fake(earlier: ours("good night") + ours("see you"), send: "swallow", slow: after, spinner: false), "good night")
                check("very_late_history_is_not_proof", later?.status == .unsure && presses == 1, say(later))
            }
            // The same for someone Frequency never wrote to, where the only old message is this very text, and it
            // takes longer to show up than the whole time before the press.
            for after in [9.0, 11, 12, 14] {
                let quiet = await tell(Fake(earlier: ours("good day"), send: "swallow", slow: after, spinner: false), "good day")
                check("one_old_message_is_not_proof", quiet?.status == .unsure && presses == 1, say(quiet))
            }
        }

        if only(3) {
            // The same at the end of a chat whose first part was there at once.
            for after in [4.0, 6, 7, 9] {
                let half = await tell(Fake(earlier: "<div><span>hi</span></div>", send: "swallow", slow: after, more: ours("good evening")), "good evening")
                check("last_old_message_is_not_proof", half?.status == .unsure && presses == 1, say(half))
            }
            // Frequency wrote to this one before, so an empty chat is one that isn't there yet.
            AgentPage.checkHTML = Fake(slow: 60, spinner: false).html
            let hollow = await run(id(await add(a.name, ["--do", "message", "--message", "anyone there"])))
            check("a_known_chat_is_never_empty", hollow?.status == .failed && presses == 0, say(hollow))
            let flat = await tell(Fake(earlier: "<div><a href=/someone/>someone</a></div>", flat: true), "flat chat")
            check("chat_without_its_own_messages_part", flat?.status == .failed && presses == 0, say(flat))
            // A long chat, and only an icon on the newest message says that it failed.
            let busy = (1...40).map { "<div><span>line \($0)</span><button aria-label=React style=width:9px></button><button aria-label=Reply style=width:9px></button></div>" }.joined()
            let icon = await tell(Fake(earlier: busy, send: "icon"), "only an icon")
            check("failure_icon_in_a_long_chat", icon?.status == .unsure && icon?.detail.contains("wasn't delivered") == true, say(icon))
            let longChat = await tell(Fake(earlier: busy + (1...200).map { "<div><span>\(String(repeating: "\"many\" words ", count: 60)) \($0)</span></div>" }.joined()), "after a long chat")
            check("sent_in_a_long_chat", longChat?.status == .sent, say(longChat))
            // The connection stalls after the press: the old page still shows it, and that proves nothing.
            AgentPage.checkStall = true
            let stalled = await tell(Fake(send: "shown"), "are you still there")
            check("old_page_is_not_proof", stalled?.status == .unsure && stalled?.detail.contains("didn't load again") == true, say(stalled))
            AgentPage.checkStall = false

            // An unsure one can be settled after a look, and only once. The card warns before a repeat.
            let last = box.items.last { $0.status == .unsure }?.id ?? ""
            let settle = await ask(script, ["outbox-settle", "--item", last, "--as", "failed"]), twice = await ask(script, ["outbox-settle", "--item", last, "--as", "sent"])
            check("unsure_can_be_settled", settle["ok"] as? Bool == true && twice["ok"] as? Bool == false && box.items.first { $0.id == last }?.status == .failed)
            let retry = id(await ask(script, ["outbox-add", "--site", "instagram", "--account", a.name, "--to", box.items.first { $0.id == last }?.to ?? "", "--do", "message", "--message", box.items.first { $0.id == last }?.text ?? "", "--again"]))
            check("card_warns_before_a_second_try", box.next?.id == retry && box.next.flatMap { box.before($0) }?.hasPrefix("Second try") == true)
            _ = box.remove(retry)
            let repeated = id(await add(a.name, ["--do", "message", "--message", hello, "--again"]))
            check("card_warns_before_a_repeat", box.next?.id == repeated && box.next.flatMap { box.before($0) }?.contains("exactly this") == true)
            await picture(OutboxCard(send: { _ in }, close: {}), CGSize(width: 320, height: 190), out.appendingPathComponent("card-repeat.png"))
            _ = box.remove(repeated)
        }

        if only(4) {
            // A pause takes back what wasn't pressed yet. Done doesn't send it: that needs a new press.
            let aLane = InstagramProfiles.lane(a.id)
            AgentPage.checkHTML = Fake(earlier: "<div><span>hi you</span></div>").html
            let paused = id(await add(a.name, ["--do", "message", "--message", "paused one", "--again"]))
            box.approve(paused)
            for _ in 0..<100 where desk.tasks.first?.page == nil { try? await Task.sleep(for: .milliseconds(30)) }
            desk.pause(lane: aLane, label: "Instagram 1")
            for _ in 0..<100 where box.doing != nil { try? await Task.sleep(for: .milliseconds(50)) }
            check("pause_takes_it_back", box.items.last?.status == .waiting && box.next == nil && box.onHold)
            box.approve(paused)
            check("paused_account_takes_no_press", box.doing == nil)
            desk.pauses[aLane]?.note = "for the AI"
            desk.resume(lane: aLane)
            try? await Task.sleep(for: .seconds(2))
            check("done_does_not_send", box.items.last?.status == .waiting && box.next?.id == paused && desk.tasks.isEmpty)
            let after = await run(paused)
            check("a_new_press_sends_it", after?.status == .sent && sent == ["paused one"], say(after))
            let noted = await ask(script, ["read", "--site", "instagram", "--account", a.name, "--url", "https://www.instagram.com/direct/inbox/"])
            check("the_note_still_reaches_the_ai", noted["userNote"] as? String == "for the AI")

            // Paused and Done in one go, with a note, while the page loads: also taken back, and the note is kept.
            AgentPage.checkHTML = Fake(earlier: "<div><span>hi you</span></div>").html
            func pauseAndDone(_ note: String) {
                desk.pause(lane: aLane, label: "Instagram 1")
                desk.pauses[aLane]?.note = note
                desk.resume(lane: aLane)
            }
            let quick = id(await add(a.name, ["--do", "message", "--message", "quick one", "--again"]))
            box.approve(quick)
            for _ in 0..<100 where desk.tasks.first?.page == nil { try? await Task.sleep(for: .milliseconds(10)) }
            pauseAndDone("second note")
            for _ in 0..<200 where box.doing != nil { try? await Task.sleep(for: .milliseconds(50)) }
            check("quick_pause_takes_it_back", box.next?.id == quick && box.items.last?.pressed != true)
            let kept = await ask(script, ["read", "--site", "instagram", "--account", a.name, "--url", "https://www.instagram.com/direct/inbox/"])
            check("quick_note_is_kept_for_the_ai", kept["userNote"] as? String == "second note")
            // The same while it stands in line behind a read on this account. The read gets the note.
            let slow = Task { await ask(script, ["read", "--site", "instagram", "--account", a.name, "--url", "https://www.instagram.com/someone/", "--click", "wait:never there"]) }
            for _ in 0..<200 where desk.tasks.first?.page == nil { try? await Task.sleep(for: .milliseconds(30)) }
            box.approve(quick)
            try? await Task.sleep(for: .milliseconds(900))
            let stood = box.doing?.id == quick && desk.tasks.count == 1 && desk.tasks.first?.fromSendButton == false
            pauseAndDone("third note")
            let interrupted = await slow.value
            try? await Task.sleep(for: .seconds(2))
            check("pause_takes_it_out_of_the_line", stood && box.next?.id == quick && desk.tasks.isEmpty, "stood=\(stood)")
            check("the_read_gets_its_note", interrupted["userNote"] as? String == "third note", "\(interrupted["userNote"] ?? "none")")
            _ = box.remove(quick)

            // Paused right after the press: it went out, and the pause doesn't count as time.
            people += 1
            AgentPage.checkHTML = Fake().html.replacingOccurrences(of: "someone", with: "person\(people)")
            let pressedOne = id(await ask(script, ["outbox-add", "--site", "instagram", "--account", a.name, "--to", "person\(people)", "--do", "message", "--message", "paused after the press"]))
            box.approve(pressedOne)
            for _ in 0..<900 where box.items.last?.pressed != true { try? await Task.sleep(for: .milliseconds(30)) }
            desk.pause(lane: aLane, label: "Instagram 1")
            try? await Task.sleep(for: .seconds(8))
            let held = box.doing?.id == pressedOne
            desk.resume(lane: aLane)
            for _ in 0..<1200 where box.doing != nil { try? await Task.sleep(for: .milliseconds(50)) }
            check("pause_after_the_press_is_not_time", held && box.items.last?.status == .sent, "held=\(held) \(say(box.items.last))")

            // "Instagram" keeps drafts here. Text that wasn't sent is taken out again, so the next message finds an empty box.
            var drafts = Fake(send: "nobutton")
            let stuck = await tell(drafts, "never sent")
            check("no_send_button", stuck?.status == .failed && presses == 0, say(stuck))
            drafts.send = "ok"
            let clean = await tell(drafts, "next one")
            check("unsent_text_is_taken_back", clean?.status == .sent && sent == ["next one"], say(clean))
            let half = await tell(Fake(typed: "cut off before"), "cut off before")
            check("its_own_old_draft_is_used_once", half?.status == .sent && sent == ["cut off before"], say(half))
            drafts = Fake(send: "nobutton")
            AgentPage.checkHTML = drafts.html
            let typedOne = id(await add(a.name, ["--do", "message", "--message", "paused while typed", "--again"]))
            box.approve(typedOne)
            var wasTyped = false
            for _ in 0..<400 where !wasTyped {
                wasTyped = (try? await desk.tasks.first?.page?.web?.evaluateJavaScript("db.draft === 'paused while typed'") as? Bool) ?? false
                try? await Task.sleep(for: .milliseconds(30))
            }
            pauseAndDone("")
            for _ in 0..<200 where box.doing != nil { try? await Task.sleep(for: .milliseconds(50)) }
            check("pause_after_typing_takes_it_back", wasTyped && box.next?.id == typedOne && box.next?.pressed != true, "typed=\(wasTyped)")
            _ = box.remove(typedOne)
            drafts.send = "ok"
            let empty = await tell(drafts, "another one")
            check("paused_text_is_taken_back", empty?.status == .sent && sent == ["another one"], say(empty))

            // The button: only the card on screen counts, for that item, after a moment.
            var eye = OutboxSeen(); let t0 = Date()
            eye.show("a", at: t0)
            let early = eye.allows("a", at: t0 + 0.2), good = eye.allows("a", at: t0 + 1), stranger = eye.allows("b", at: t0 + 1)
            eye.close(at: t0 + 2)
            let sameClick = eye.allows("a", at: t0 + 2.1), later = eye.allows("a", at: t0 + 3)
            eye.show("a", at: t0 + 4)
            check("press_needs_the_card", !early && good && !stranger && sameClick && !later && !eye.allows("a", at: t0 + 4.1))
        }

        if only(5) {
            // 4. Reading a chat opens it and presses nothing else. No other read can press on Instagram.
            AgentPage.checkHTML = Fake(earlier: #"<div style="text-align:center"><span>Today</span></div><div><span>their reply</span></div><div style="text-align:right"><span>our line</span></div><div>hey <span><img alt="😄" src="" width=16 height=16></span> see <a href="https://example.com">this</a> later</div><div style="text-align:right;padding:0 18px 0 40px">\#(String(repeating: "a long line ", count: 30))</div>"#, slow: 3, spinner: false).html
            let read = await ask(script, ["read", "--site", "instagram", "--account", a.name, "--chat", "someone"])
            let lines = (read["chat"] as? [[String: String]] ?? []).map { "\($0["from"] ?? ""):\($0["text"] ?? "")" }
            check("reads_a_chat", lines == ["note:Today", "them:their reply", "us:our line", "them:hey 😄 see this later", "us:" + String(repeating: "a long line ", count: 30).trimmingCharacters(in: .whitespaces)] && box.doing == nil, "\(lines) \(read["error"] ?? "")")
            let peek = await ask(script, ["read", "--site", "instagram", "--account", a.name, "--url", "https://www.instagram.com/someone/", "--script", "document.title"])
            check("no_scripts_on_instagram", peek["ok"] as? Bool == false)
            for site in [["--site", "instagram", "--account", a.name], ["--site", "web"], ["--site", "profile3"]] {
                let no = await ask(script, ["read"] + site + ["--url", "https://www.instagram.com/someone/", "--step", "Follow"])
                check("plain_read_cannot_press_\(site[1])", no["ok"] as? Bool == false && "\(no["error"] ?? "")".contains("person's click"))
            }
            // Another address was asked for, but the page is Instagram by the time of the click.
            AgentPage.checkURL = URL(string: "https://www.instagram.com/someone/")
            let moved = await ask(script, ["read", "--site", "web", "--url", "https://example.com/", "--click", "button|Follow"])
            check("moved_page_cannot_press", "\(moved["error"] ?? "")".contains("person's click") && (moved["clicked"] as? [String])?.isEmpty == true, "\(moved["error"] ?? "none")")
            AgentPage.checkURL = nil
            let other = await ask(script, ["read", "--site", "web", "--url", "https://example.com/", "--click", "button|Follow"])
            check("other_sites_still_press", other["ok"] as? Bool == true, "\(other["error"] ?? "")")

            // 5. Follow: taken back, signed out, and "try again later", which pauses the account.
            let (back, b1) = await followOn(Fake(onFollow: "back"))
            check("follow_taken_back", back?.status == .unsure, say(back))
            let (shownOnly, b5) = await followOn(Fake(onFollow: "shown"))
            AgentPage.checkStall = true
            let (stalledFollow, b6) = await followOn(Fake(onFollow: "shown"))
            AgentPage.checkStall = false
            check("old_profile_is_not_proof", stalledFollow?.status == .unsure, say(stalledFollow))
            check("follow_only_on_screen", shownOnly?.status == .unsure, say(shownOnly))
            let (already, b2) = await followOn(Fake(follow: "Following"))
            check("already_followed", already?.status == .already && presses == 0, say(already))
            let b3 = await signedOut()
            let (limited, b4) = await followOn(Fake(onFollow: "limit"))
            let lane = InstagramProfiles.lane(b4)
            check("limit_pauses_the_account", limited?.status == .unsure && desk.pauses[lane] != nil, say(limited))
            desk.resume(lane: lane)

            // 6. A renamed or replaced account never gets another account's message.
            let c = await account()
            let moving = id(await add(c.name, ["--do", "message", "--message", "for the old one"]))
            InstagramProfiles.shared.remove(c.id)
            let d = await account()
            InstagramProfiles.shared.rename(d.id, to: c.name)
            let gone = await run(moving)
            check("goes_to_its_own_account_only", gone?.status == .failed && gone?.detail.contains("no longer") == true, say(gone))

            // 7. Skip, the report, and what is on disk.
            await reported(c.name)
            check("saved", AgentOutbox().items == box.items)
            let tmp = out.appendingPathComponent("outbox.json")
            func reload(_ i: OutboxItem) -> OutboxItem? { try? JSONEncoder().encode([i]).write(to: tmp); return AgentOutbox(file: tmp).items.first }
            var crash = OutboxItem(id: "1", account: "a", label: "a", lane: "a", action: "message", to: "x", text: "y", added: Date(), status: .doing)
            check("closed_before_the_press_waits_again", reload(crash)?.status == .waiting)
            crash.pressed = true
            check("closed_after_the_press_is_unsure", reload(crash)?.status == .unsure && AgentOutbox(file: tmp).items.first?.status == .unsure)
            crash.status = .waiting; crash.added = Date().addingTimeInterval(-90_000)
            try? JSONEncoder().encode([crash]).write(to: tmp)
            check("old_message_is_not_offered", AgentOutbox(file: tmp).next == nil)
            try? Data("{broken".utf8).write(to: tmp)
            let broken = AgentOutbox(file: tmp)
            var wish = AgentJob.Request(id: "x", op: "outbox-add", site: "instagram", account: "1", url: "", steps: [], script: "", seconds: 60)
            wish.action = "follow"; wish.to = "someone"
            var refused = false
            if case .failure = broken.add(wish, label: "a", account: "a", lane: "a") { refused = true }
            check("unreadable_list_stops_everything", broken.unreadable && refused && (try? String(contentsOf: tmp, encoding: .utf8)) == "{broken")

            extra = [b1, b2, b3, b4, b5, b6, d.id]
        }

        AgentPage.checkHTML = nil
        box.emptyForCheck()
        stores = []
        for p in [a.id] + extra { InstagramProfiles.shared.remove(p) }
        AppLog.write("check outbox: finished failures=\(failures)")
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
    }

    private static func picture(_ view: some View, _ size: CGSize, _ url: URL) async {
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color(nsColor: .windowBackgroundColor)))
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(600))
        if let v = win.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
        win.contentView = nil
        win.close()
    }
}
