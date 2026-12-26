import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-agent-tasks <dir> <path to frequency-agent.sh>`): several background asks at
/// once through the real script, taking turns on one sign-in, Pause in the middle of clicking, Done with
/// and without a note, and an ask whose caller has gone. Pictures go to `<dir>`; nothing is shown.
@MainActor
enum AgentTasksCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-agent-tasks"),
              args.indices.contains(i + 2) else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1], isDirectory: true), script: args[i + 2]) }
    }

    /// A page with one button that counts its real clicks.
    private static let setup = "js:(() => { document.body.innerHTML = '<button id=b style=\"font-size:40px\">Go</button><p id=n>0</p>'; document.getElementById('b').onclick = e => { if (e.isTrusted) n.textContent = +n.textContent + 1 }; return 1 })()"

    private static func ask(_ script: String, _ args: [String]) -> (Process, () async -> [String: Any]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [script, "--test"] + args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let reading = Task.detached { pipe.fileHandleForReading.readDataToEndOfFile() }
        return (p, {
            let data = await reading.value
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        })
    }

    private static func clicks(site: String, _ n: Int) -> [String] {
        ["read", "--site", site, "--url", "https://example.com/", "--click", setup]
            + Array(repeating: ["--click", "#b"], count: n).flatMap { $0 }
            + ["--script", "document.getElementById('n').textContent"]
    }

    private static func run(_ out: URL, script: String) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            AppLog.write("check agent-tasks: \(ok ? "PASS" : "FAIL") \(name) \(detail)")
            if !ok { failures += 1 }
        }
        func until(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
            return done()
        }
        let activity = AgentActivity.shared
        try? await Task.sleep(for: .milliseconds(1200))
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        for lane in activity.pauses.keys { activity.resume(lane: lane) }

        // One part alone, each about a minute.
        let parts = ["--only-typing", "--only-waiting", "--only-moving", "--only-switches", "--only-tasks"].filter { CommandLine.arguments.contains($0) }
        // Each is a part of its own, so they can run at the same time (each in a home folder of its own).
        if !parts.isEmpty, !parts.contains("--only-tasks") {
            if parts.contains("--only-typing") { await clicksAndTyping(script, check) }
            if parts.contains("--only-waiting") { await waiting(script, check) }
            if parts.contains("--only-moving") { await moving(script, check) }
            if parts.contains("--only-switches") { await switches(script, check, out) }
            AppLog.write("check agent-tasks: finished failures=\(failures)")
            try? await Task.sleep(for: .seconds(1))
            NSApp.terminate(nil)
            return
        }

        // 1. Four asks at once, two of them on the same sign-in. Every click on every page counts.
        let four = ["profile4", "profile3", "web", "profile4"].map { ask(script, clicks(site: $0, 4)) }
        var most = 0, sameLane = 0
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                most = max(most, activity.tasks.count)
                sameLane = max(sameLane, activity.tasks.filter { $0.lane == "profile4" }.count)
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        _ = await until(30) { activity.tasks.filter { $0.page != nil }.count >= 3 }
        try? await Task.sleep(for: .seconds(2))
        picture(AgentTasksCard(close: {}).frame(width: 430), CGSize(width: 430, height: 460), out.appendingPathComponent("card.png"), wait: 3)
        var texts: [String] = []
        for (_, answer) in four { let a = await answer(); texts.append("\(a["text"] as? String ?? "\(a["error"] ?? "none")")") }
        watcher.cancel()
        check("parallel_tasks_all_answer", texts.allSatisfy { $0.contains("4") && $0.count < 5 }, "\(texts)")
        check("three_at_once", most == 3, "most=\(most)")
        check("one_at_a_time_per_sign_in", sameLane == 1, "most=\(sameLane)")

        // 2. Pause in the middle: the count stops and stays, another sign-in carries on, Done carries on.
        func count() async -> Int {
            let web = activity.tasks.first { $0.lane == "profile4" }?.page?.web
            return Int((try? await web?.evaluateJavaScript("document.getElementById('n') ? +document.getElementById('n').textContent : -1") as? NSNumber)?.intValue ?? -1)
        }
        func reach(_ n: Int) async {
            for _ in 0..<400 { if await count() >= n { return }; try? await Task.sleep(for: .milliseconds(50)) }
        }
        let held = ask(script, clicks(site: "profile4", 8))
        await reach(2)
        activity.pause(lane: "profile4", label: "Profile 4")
        let atPause = await count()
        let other = ask(script, clicks(site: "profile3", 2))
        try? await Task.sleep(for: .seconds(5))
        let later = await count()
        check("pause_stops_clicks_at_once", atPause >= 2 && later == atPause, "at_pause=\(atPause) after_5s=\(later)")
        check("pill_says_paused", activity.history.running.contains { $0.paused })
        picture(AgentPauseBar(lane: "profile4", label: "Profile 4").padding(), CGSize(width: 620, height: 90), out.appendingPathComponent("paused-bar.png"), wait: 0.5)
        check("others_carry_on", (await other.1())["ok"] as? Bool == true)
        activity.resume(lane: "profile4")
        let heldText = (await held.1())["text"] as? String ?? ""
        check("done_without_note_finishes", heldText.contains("8"), heldText)

        // 3. Done with a note: the task ends there and the answer carries the note.
        let noted = ask(script, clicks(site: "profile4", 8))
        await reach(2)
        activity.pause(lane: "profile4", label: "Profile 4")
        try? await Task.sleep(for: .seconds(1))
        activity.pauses["profile4"]?.note = "Stop clicking that"
        activity.resume(lane: "profile4")
        let n = await noted.1()
        let did = (n["clicked"] as? [String])?.count ?? -1
        check("note_ends_task_and_is_passed_on", n["interrupted"] as? Bool == true && n["userNote"] as? String == "Stop clicking that" && did >= 3 && did < 9, "done=\(did)")

        // 4. A pause between tasks holds the next one before its page opens, and that one gets the note.
        activity.pause(lane: "profile4", label: "Profile 4")
        let next = ask(script, clicks(site: "profile4", 1))
        _ = await until(10) { activity.tasks.contains { $0.lane == "profile4" } }
        try? await Task.sleep(for: .seconds(2))
        check("paused_before_opening", activity.tasks.first { $0.lane == "profile4" }.map { $0.page == nil } == true)
        activity.pauses["profile4"]?.note = "Read this first"
        activity.resume(lane: "profile4")
        let first = await next.1()
        check("next_task_gets_the_note", first["userNote"] as? String == "Read this first" && (first["clicked"] as? [String])?.isEmpty == true)

        // 5. The caller gave up while it was paused: nothing more is clicked after Done.
        let gone = ask(script, clicks(site: "profile4", 8))
        await reach(1)
        activity.pause(lane: "profile4", label: "Profile 4")
        let before = await count()
        kill(gone.0.processIdentifier, SIGKILL)
        try? await Task.sleep(for: .seconds(1))
        let after = await count()
        activity.resume(lane: "profile4")
        let ended = await until(5) { !activity.tasks.contains { $0.lane == "profile4" } }
        check("caller_gone_stops_the_task", ended && after == before, "last=\(activity.history.latest?.outcome ?? .running)")

        // 6. A pause survives a restart of Frequency.
        activity.pause(lane: "profile4", label: "Profile 4")
        check("pause_is_saved", AgentActivity().pauses["profile4"] != nil)
        activity.resume(lane: "profile4")
        check("done_is_saved", AgentActivity().pauses["profile4"] == nil)

        if parts.isEmpty {
            await clicksAndTyping(script, check)
            await waiting(script, check)
            await moving(script, check)
            await switches(script, check, out)
        }

        AppLog.write("check agent-tasks: finished failures=\(failures)")
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
    }

    /// 8. A wait that can't come true ends soon and says what the page shows; a real wait still works.
    /// Alone with `--only-waiting` (about a minute).
    private static func waiting(_ script: String, _ check: (String, Bool, String) -> Void) async {
        func wait(_ step: String, _ more: [String] = []) async -> (answer: [String: Any], seconds: Double) {
            let from = Date()
            let a = await ask(script, ["read", "--site", "web", "--url", "https://example.com/", "--click", step] + more).1()
            return (a, Date().timeIntervalSince(from))
        }
        func error(_ a: [String: Any]) -> String { a["error"] as? String ?? "" }
        // Three at once (the most that may run together), so this takes as long as the longest one.
        async let neverAsk = wait("wait:never there", ["--step-wait", "8"])
        async let laterAsk = wait("until:(window.t = window.t || Date.now(), Date.now() - window.t > 9000)")
        async let usualAsk = wait("wait:never there")
        let never = await neverAsk
        check("wait_gives_up_at_its_limit", never.answer["ok"] as? Bool == false && error(never.answer).contains("8 seconds") && never.seconds < 30,
              "\(Int(never.seconds)) s: \(error(never.answer))")
        check("gave_up_says_what_the_page_shows", (never.answer["text"] as? String ?? "").contains("documentation examples")
              && (never.answer["url"] as? String ?? "").contains("example.com"), "\(never.answer["text"] ?? "none")")
        let broken = await wait("until:document.title ===")
        check("broken_step_stops_at_once", error(broken.answer).contains("not valid JavaScript") && broken.seconds < 25, "\(Int(broken.seconds)) s: \(error(broken.answer))")
        let missing = await wait("until:document.querySelector('#nope').value", ["--step-wait", "6"])
        check("script_error_is_passed_on", error(missing.answer).contains("TypeError"), error(missing.answer))
        let later = await laterAsk
        check("a_real_wait_still_works", later.answer["ok"] as? Bool == true && later.seconds > 9, "\(Int(later.seconds)) s")
        let usual = await usualAsk
        check("usual_limit_is_45_seconds", error(usual.answer).contains("45 seconds") && usual.seconds > 44 && usual.seconds < 75, "\(Int(usual.seconds)) s")
    }

    /// 7. One kind of click and typing everywhere: a step is a real click too, and text goes in as real key input.
    /// Alone with `--only-typing` (under a minute).
    private static func clicksAndTyping(_ script: String, _ check: (String, Bool, String) -> Void) async {
        let activity = AgentActivity.shared
        // A script's value comes back as JSON.
        func said(_ answer: [String: Any]) -> String? {
            (answer["text"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) as? String }
        }
        let stepPage = """
        document.body.innerHTML = '<p id=n></p><div><button id=r><span>Real one</span></button></div><div style="position:relative;height:60px"><button id=c>Under it</button><div style="position:absolute;inset:0;background:#eee"></div></div><button id=g disabled><span>Grey one</span></button>';
        for (const id of ['r', 'c', 'g']) document.getElementById(id).onclick = e => { n.textContent += id + (e.isTrusted ? '+' : '-'); }; 1
        """
        func steps(_ labels: [String]) async -> [String: Any] {
            let a = ask(script, ["read", "--site", "profile4", "--url", "https://example.com/"] + labels.flatMap { ["--step", $0] }
                        + ["--script", "document.getElementById('n').textContent"])
            for _ in 0..<400 {
                if let web = activity.tasks.first(where: { $0.lane == "profile4" })?.page?.web,
                   (try? await web.evaluateJavaScript("document.readyState === 'complete' && location.host === 'example.com'") as? Bool) == true {
                    _ = try? await web.evaluateJavaScript(stepPage)
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return await a.1()
        }
        let real = await steps(["Real one", "Under it"])
        check("steps_are_real_clicks", said(real) == "r+c-", "\(real["text"] ?? real["error"] ?? "none")")
        UserDefaults.standard.set(false, forKey: AgentRules.Key.covered)
        let under = await steps(["Under it"])["error"] as? String ?? ""
        UserDefaults.standard.removeObject(forKey: AgentRules.Key.covered)
        check("covered_button_is_left_alone", under.contains("on top of it"), under)
        let grey = await steps(["Grey one"])["error"] as? String ?? ""
        check("grey_button_is_not_called_done", grey.contains("greyed out"), grey)

        let boxes = "js:(() => { document.body.innerHTML = '<p id=k></p><input id=i value=old><textarea id=t>old text</textarea><div id=d contenteditable>old</div><input id=m maxlength=3>'; "
            + "for (const x of ['i','t','d']) document.getElementById(x).addEventListener('beforeinput', e => { if (e.isTrusted && e.data) k.textContent += x }); return 1 })()"
        // On its own page: a password box also counts as a login page, and that would ask the person to step in.
        let locked = "js:(() => { document.body.innerHTML = '<input id=p type=password>'; return 1 })()"
        func typing(_ into: [String], page: String? = nil) async -> [String: Any] {
            await ask(script, ["read", "--site", "profile4", "--url", "https://example.com/", "--click", page ?? boxes] + into.flatMap { ["--click", "type:" + $0] }
                      + ["--script", "[k.textContent, i.value, t.value, d.innerText.trim()].join('/')"]).1()
        }
        let typed = await typing(["#i|New \"title\" | 2", "#t|Hello there ❤️", "#d|Rich text"])
        check("typing_is_real_and_replaces", said(typed) == String(repeating: "i", count: 15) + String(repeating: "t", count: 13) + String(repeating: "d", count: 9) + "/New \"title\" | 2/Hello there ❤️/Rich text", "\(typed["text"] ?? typed["error"] ?? "none")")
        let secret = await typing(["#p|nope"], page: locked)["error"] as? String ?? ""
        check("password_box_is_refused", secret.contains("password box"), secret)
        let cut = await typing(["#m|toolong"])
        check("cut_off_text_is_reported", cut["ok"] as? Bool == false && cut["boxShows"] as? String == "too", "\(cut["error"] ?? "none")")
    }

    /// 10. How the mouse and keyboard move, with each of its switches on and off. Alone with `--only-moving` (about a minute).
    private static func moving(_ script: String, _ check: (String, Bool, String) -> Void) async {
        let d = UserDefaults.standard, page = ["read", "--site", "profile4", "--url", "https://example.com/"]
        func reset() { for key in AgentRules.Key.all { d.removeObject(forKey: key) } }
        reset()
        defer { reset() }

        // The mouse: real moves on the way to the button, also over a menu that opens only under the mouse.
        let menu = "js:(() => { document.body.innerHTML = '<style>#s{display:none;position:absolute;left:500px;top:300px}#h:hover #s{display:block}</style>"
            + "<div id=h style=\"position:absolute;left:300px;top:250px;width:700px;height:500px\"><button id=s>Menu item</button></div><button id=b style=\"position:absolute;left:20px;top:20px\">Go</button>'; "
            + "window.moves = []; window.hits = ''; document.addEventListener('mousemove', e => { if (e.isTrusted) moves.push([e.clientX, e.clientY]) }); "
            + "for (const x of ['s', 'b']) document.getElementById(x).onclick = () => { window.hits += x }; return 1 })()"
        func moves(_ clicks: [String]) async -> (Int, String) {
            let a = await ask(script, page + ["--click", menu] + clicks.flatMap { ["--click", $0] } + ["--script", "moves.length + ' ' + hits"]).1()
            let said = (a["text"] as? String ?? "-1 \(a["error"] ?? "")").trimmingCharacters(in: CharacterSet(charactersIn: "\"")).split(separator: " ", maxSplits: 1)
            return (Int(said.first ?? "") ?? -1, said.count > 1 ? String(said[1]) : "")
        }
        // The arrow you see when you watch: it has to end up where the last button is.
        // And once the menu is open, macOS says that the mouse has left (your own mouse moving can do that).
        var arrow = CGPoint.zero, left = false
        let eye = Task { @MainActor in
            while !Task.isCancelled {
                if let web = AgentActivity.shared.tasks.first(where: { $0.lane == "profile4" })?.page?.web, let a = web.subviews.first(where: { $0 is AgentPointer }) {
                    arrow = a.frame.origin
                    if !left, abs(arrow.x - 645) < 8, abs(arrow.y - 495) < 8 {
                        try? await Task.sleep(for: .milliseconds(300))
                        if let window = web.window, let gone = NSEvent.enterExitEvent(with: .mouseExited, location: NSPoint(x: -5, y: -5), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
                            for area in web.trackingAreas where area.options.contains(.mouseEnteredAndExited) {
                                if let o = area.owner as? NSObject, o !== web, o.responds(to: #selector(NSResponder.mouseExited(with:))) { o.perform(#selector(NSResponder.mouseExited(with:)), with: gone); left = true }
                            }
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        d.set(false, forKey: AgentRules.Key.wobble)   // to the exact middle, for the two places above
        let glided = await moves(["#b", "#h", "#s"])
        eye.cancel()
        check("arrow_is_where_the_mouse_is", arrow.x > 780 && arrow.x < 900 && arrow.y > 530 && arrow.y < 590, "\(arrow)")
        check("mouse_travels_and_opens_menus", left && glided.0 > 40 && glided.1 == "bs", "left=\(left) moves=\(glided.0) pressed=\(glided.1)")
        reset()
        let hands = await moves(["#b", "#h", "#s"])
        check("a_hand_opens_menus_too", hands.0 > 40 && hands.1 == "bs", "moves=\(hands.0) pressed=\(hands.1)")

        // A new way each time, and always the same one with "Move like a real hand" off. A page hears some of the
        // moves together, so what counts is how far they are from the smooth way.
        func trail() async -> [CGPoint] {
            let a = await ask(script, page + ["--click", menu, "--click", "#b", "--script", "JSON.stringify(moves)"]).1()
            // A script's value comes back as JSON, and here it is JSON itself.
            let text = (a["text"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed) as? String } ?? "[]"
            return ((try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[Double]]) ?? []).map { CGPoint(x: $0[0], y: $0[1]) }
        }
        func away(_ trail: [CGPoint]) -> CGFloat {
            guard let end = trail.last, trail.count > 15 else { return -1 }
            let smooth = MousePath.points(from: CGPoint(x: 550, y: 400), to: end)
            return trail.map { p in smooth.map { hypot($0.x - p.x, $0.y - p.y) }.min() ?? 999 }.max() ?? 999
        }
        let one = await trail(), another = await trail()
        d.set(false, forKey: AgentRules.Key.wobble)
        let smoothTrail = await trail()
        let smooth = away(smoothTrail)
        check("every_way_is_new", away(one) > 8 && away(another) > 8 && one != another, "\(away(one)) \(away(another))")
        check("smooth_way_is_the_same", smooth >= 0 && smooth < 8, "\(smooth) w=\(AgentRules.current.wobble) n=\(smoothTrail.count) first=\(smoothTrail.first.map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil") last=\(smoothTrail.last.map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil")")
        reset()

        // Letter by letter or at once, and a button far down: the page glides there, or jumps.
        let form = "js:(() => { document.body.innerHTML = '<textarea id=t></textarea><div style=height:4000px></div><button id=b>Far</button><div style=height:900px></div>'; "
            + "window.typed = 0; window.ys = new Set(); window.hits = 0; window.down = 0; window.held = 0; t.oninput = () => typed++; document.onscroll = () => ys.add(Math.round(scrollY)); "
            + "document.addEventListener('mousedown', () => down = performance.now()); b.onclick = () => { hits++; held = performance.now() - down }; return 1 })()"
        func fill() async -> [Double] {
            let a = await ask(script, page + ["--click", form, "--click", "type:#t|Hello, you\nthere ❤️", "--click", "#b", "--script", "[typed, ys.size, hits, held, t.value === 'Hello, you\\nthere ❤️' ? 1 : 0]"]).1()
            return (a["text"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [Double] } ?? []
        }
        let hand = await fill()
        check("letters_and_smooth_scroll", hand.count == 5 && hand[0] == 18 && hand[1] > 5 && hand[2] == 1 && hand[3] > 40 && hand[4] == 1, "\(hand)")
        for key in [AgentRules.Key.letters, AgentRules.Key.scroll, AgentRules.Key.pauses] { d.set(false, forKey: key) }
        let quickly = await fill()
        check("all_at_once_when_off", quickly.count == 5 && quickly[0] <= 3 && quickly[1] <= 2 && quickly[2] == 1 && quickly[3] < 40 && quickly[4] == 1, "\(quickly)")
        reset()

        d.set(false, forKey: AgentRules.Key.glide)
        let straight = await moves(["#b"])
        check("no_travel_when_off", straight.0 <= 2 && straight.1 == "b", "moves=\(straight.0) pressed=\(straight.1)")
        reset()
    }

    /// 9. Settings → AI on Websites: every switch does what it says, also for a task that is already running.
    /// Alone with `--only-switches` (about a minute).
    private static func switches(_ script: String, _ check: (String, Bool, String) -> Void, _ out: URL) async {
        let d = UserDefaults.standard, page = ["read", "--site", "profile4", "--url", "https://example.com/"]
        func reset() { for key in AgentRules.Key.all { d.removeObject(forKey: key) } }
        reset()
        defer { reset() }
        picture(SettingsView().environment(AppModel.shared), CGSize(width: 900, height: 760), out.appendingPathComponent("settings.png"), wait: 2)
        d.set("AI on Websites", forKey: "settings.tab")

        d.set(false, forKey: AgentRules.Key.press)
        let read = await ask(script, page).1(), press = await ask(script, page + ["--step", "Learn more"]).1()
        check("read_only_reads", (read["text"] as? String)?.contains("documentation") == true, "\(read["error"] ?? "")")
        check("read_only_never_presses", press["ok"] as? Bool == false && press["error"] as? String == AgentRules.pressOff, "\(press["error"] ?? "none")")
        d.set(false, forKey: AgentRules.Key.on)
        let off = await ask(script, page).1()
        check("off_opens_nothing", off["error"] as? String == AgentRules.isOff, "\(off["error"] ?? "none")")
        reset()

        // Switched off in the middle: the clicks stop there.
        let running = ask(script, clicks(site: "profile4", 8))
        func count() async -> Int {
            let web = AgentActivity.shared.tasks.first { $0.lane == "profile4" }?.page?.web
            return Int((try? await web?.evaluateJavaScript("document.getElementById('n') ? +document.getElementById('n').textContent : -1") as? NSNumber)?.intValue ?? -1)
        }
        for _ in 0..<300 { if await count() >= 2 { break }; try? await Task.sleep(for: .milliseconds(50)) }
        d.set(false, forKey: AgentRules.Key.on)
        let cut = await running.1(), did = (cut["clicked"] as? [String])?.count ?? -1
        check("off_stops_a_running_task", cut["error"] as? String == AgentRules.isOff && did >= 2 && did < 9, "done=\(did)")
        reset()

        // Slow: the same task, 2 seconds more for each press. The first of them only makes the page.
        func seconds() async -> Double {
            let from = Date()
            let a = await ask(script, clicks(site: "profile4", 2)).1()
            return (a["text"] as? String)?.contains("2") == true ? Date().timeIntervalSince(from) : -1
        }
        d.set(false, forKey: AgentRules.Key.pauses)   // they are never the same length
        let quick = await seconds()
        d.set(true, forKey: AgentRules.Key.slow)
        let slow = await seconds()
        check("slow_waits_2_seconds_each", quick > 0 && abs(slow - quick - 6) < 3, "quick=\(quick) slow=\(slow)")
        reset()

        // One page at a time: two sign-ins take turns.
        d.set(1, forKey: AgentRules.Key.pages)
        let two = ["profile4", "profile3"].map { ask(script, clicks(site: $0, 1)) }
        var most = 0
        let watcher = Task { @MainActor in
            while !Task.isCancelled { most = max(most, AgentActivity.shared.tasks.count); try? await Task.sleep(for: .milliseconds(40)) }
        }
        var both = true
        for (_, answer) in two { both = (await answer())["ok"] as? Bool == true && both }
        watcher.cancel()
        check("one_page_at_a_time", both && most == 1, "most=\(most)")
    }

    private static func picture(_ view: some View, _ size: CGSize, _ url: URL, wait: Double) {
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color(nsColor: .windowBackgroundColor)))
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.orderFront(nil)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            if let v = win.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
            }
            win.contentView = nil
            win.close()
        }
    }
}
