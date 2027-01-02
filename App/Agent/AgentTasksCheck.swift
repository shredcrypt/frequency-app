import AppKit
import SwiftUI
import UniformTypeIdentifiers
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
        let parts = ["--only-typing", "--only-waiting", "--only-moving", "--only-switches", "--only-human", "--only-gentle", "--only-holding", "--only-note", "--only-saving", "--only-tasks"].filter { CommandLine.arguments.contains($0) }
        // Each is a part of its own, so they can run at the same time (each in a home folder of its own).
        if !parts.isEmpty, !parts.contains("--only-tasks") {
            if parts.contains("--only-typing") { await clicksAndTyping(script, check) }
            if parts.contains("--only-waiting") { await waiting(script, check) }
            if parts.contains("--only-moving") { await moving(script, check) }
            if parts.contains("--only-switches") { await switches(script, check, out) }
            if parts.contains("--only-human") { await humanChecks(script, check, out) }
            if parts.contains("--only-gentle") { await gentleLoads(script, check, out) }
            if parts.contains("--only-holding") { await holding(script, check) }
            if parts.contains("--only-note") { await notePictures(script, check, out) }
            if parts.contains("--only-saving") { await saving(script, check, out) }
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
            await humanChecks(script, check, out)
            await gentleLoads(script, check, out)
            await notePictures(script, check, out)
            await saving(script, check, out)
        }

        AppLog.write("check agent-tasks: finished failures=\(failures)")
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
    }

    /// 11. A made-up "Just a moment..." page on a normal site: it asks by itself, goes on by itself once passed, and is
    /// never handed back as the page that was asked for. Alone with `--only-human` (about a minute).
    private static func humanChecks(_ script: String, _ check: (String, Bool, String) -> Void, _ out: URL) async {
        let activity = AgentActivity.shared
        AgentPage.checkHTML = "<title>Just a moment...</title><body><h1>www.example.com</h1><p>Performing security verification</p></body>"
        defer { AgentPage.checkHTML = nil }
        func read(_ more: [String] = []) -> (Process, () async -> [String: Any]) {
            ask(script, ["read", "--site", "web", "--url", "https://example.com/"] + more)
        }
        func waitForHandoff() async -> AgentHandoff? {
            for _ in 0..<500 { if let h = activity.handoff { return h }; try? await Task.sleep(for: .milliseconds(50)) }
            return nil
        }
        // Passed: only the page changes, nobody presses Done.
        let from = Date()
        let passing = read()
        // The first 12 seconds the site may let it through by itself: full speed then too, though the page only reads.
        var waiting = -1, reads = false
        for _ in 0..<400 {
            if let w = activity.tasks.compactMap(\.page?.web).first as? FrequencyWebView, w.title == "Just a moment..." {
                try? await Task.sleep(for: .seconds(3))
                waiting = QuietLoad.process(of: w).map(priority) ?? -1
                reads = w.use == .taskReads
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        check("the_sites_own_check_has_full_speed", waiting > 4 && reads, "priority=\(waiting) reads=\(reads)")
        let first = await waitForHandoff()
        check("check_page_asks_by_itself", first != nil && first?.tabID == nil, "after \(Int(Date().timeIntervalSince(from))) s: \(first?.message ?? "never")")
        try? await Task.sleep(for: .seconds(3))
        check("check_page_keeps_waiting", activity.handoff === first && first != nil, "")
        let speed = activity.shown?.page?.web.flatMap { QuietLoad.process(of: $0) }.map(priority) ?? -1
        check("check_page_has_full_speed", speed > 4, "priority=\(speed)")
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "agent-task" }), let v = w.contentView,
           let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("human-check.png"))
        }
        _ = try? await activity.shown?.page?.web?.evaluateJavaScript("document.title = 'Real'; document.body.innerHTML = '<p>The real page</p>'; 1")
        let a = await passing.1()
        check("goes_on_by_itself_when_passed", a["ok"] as? Bool == true && a["handedOff"] as? Bool == true && a["text"] as? String == "The real page", "\(a["text"] ?? a["error"] ?? "none")")
        // Done although the check is still there, then nobody there at all.
        let early = read()
        (await waitForHandoff())?.finish(.done)
        let b = await early.1()
        check("done_too_early_is_not_read", b["ok"] as? Bool == false && b["stillBlocked"] != nil, "\(b["error"] ?? "none")")
        let late = await read(["--wait", "10"]).1()
        check("nobody_there_is_not_read", late["ok"] as? Bool == false && late["stillBlocked"] != nil && (late["error"] as? String ?? "").contains("in time"), "\(late["error"] ?? "none")")
        // It comes up in the middle: the step that failed isn't blamed on the page.
        AgentPage.checkHTML = "<title>Fine</title><body><p>Hello</p><script>setTimeout(() => { document.title = 'Just a moment...'; document.body.innerHTML = '<p>Performing security verification</p>' }, 2500)</script></body>"
        let middle = read(["--click", "wait:never there", "--step-wait", "6"])
        (await waitForHandoff())?.finish(.closed)
        let c = await middle.1()
        check("check_in_the_middle_asks_too", c["ok"] as? Bool == false && c["stillBlocked"] != nil && (c["error"] as? String ?? "").contains("closed"), "\(c["error"] ?? "none")")
        // A normal page isn't held up.
        AgentPage.checkHTML = "<title>Fine</title><body><p>Hello</p></body>"
        let quick = Date()
        let d = await read().1(), took = Date().timeIntervalSince(quick)
        // A page has full speed from the first press on, also while it then waits for what it sent and while energy is being saved
        // (`--energy-saving`). So has every Instagram page.
        let press = read(["--click", "js:(() => { setTimeout(() => document.body.append('It was sent'), 9000); document.body.click(); const t = performance.now(); while (performance.now() - t < 2000); return 1 })()", "--click", "wait:It was sent"])
        var pressed = -1, sending = -1
        for _ in 0..<400 {
            if let w = activity.tasks.compactMap(\.page?.web).first as? FrequencyWebView, w.use == .taskActs, let pid = QuietLoad.process(of: w) {
                try? await Task.sleep(for: .milliseconds(300))
                pressed = priority(pid)
                try? await Task.sleep(for: .seconds(8))
                sending = QuietLoad.process(of: w) == pid ? priority(pid) : -2
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let p = await press.1()
        check("a_press_has_full_speed", p["ok"] as? Bool == true && pressed > 4, "priority=\(pressed) \(p["error"] ?? "")")
        check("still_while_it_sends", p["ok"] as? Bool == true && sending > 4, "priority=\(sending)")
        let own = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 300), configuration: WKWebViewConfiguration())
        own.loadHTMLString("<p>made up</p>", baseURL: URL(string: "https://www.instagram.com/"))
        let instagram = own.needsFullSpeed
        own.loadHTMLString("<p>made up</p>", baseURL: URL(string: "https://example.com/"))
        check("instagram_is_never_slowed", instagram && !own.needsFullSpeed, "instagram=\(instagram) other=\(own.needsFullSpeed)")
        let step = FrequencyWebView(frame: .zero, configuration: WKWebViewConfiguration())
        step.openedBy = own
        own.use = .taskActs
        let during = step.needsFullSpeed
        own.use = .yours // the task let go of it
        check("a_tab_opened_from_your_turn_is_not_slowed", during && !step.needsFullSpeed, "during=\(during) after=\(step.needsFullSpeed)")
        let wasFast = own.needsFullSpeed
        let hour = ProcessInfo.processInfo.systemUptime + 3600
        own.getsFile(bytes: 300_000_000)
        let fast = own.needsFullSpeed, anHourLater = own.sendsFile(at: hour)
        own.loadHTMLString("<p>made up</p>", baseURL: URL(string: "https://upload.example.com/done"))
        let sameSite = own.needsFullSpeed
        own.loadHTMLString("<p>made up</p>", baseURL: URL(string: "https://example.org/"))
        check("a_page_you_gave_a_file_is_not_slowed", !wasFast && fast && anHourLater && sameSite && !own.needsFullSpeed,
              "before=\(wasFast) after=\(fast) an hour later=\(anHourLater) same site=\(sameSite) another site=\(own.needsFullSpeed)")
        // The same for a pasted picture, from a clipboard of its own; pasted words change nothing.
        let board = NSPasteboard(name: NSPasteboard.Name("local.frequency.testapp.page-paste-check"))
        defer { board.clearContents(); board.releaseGlobally() }
        let paste = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        let chat = FrequencyWebView(frame: .zero, configuration: WKWebViewConfiguration())
        chat.loadHTMLString("<p>made up</p>", baseURL: URL(string: "https://example.com/"))
        board.clearContents(); board.setString("words", forType: .string)
        FrequencyWebView.pasted(paste, into: chat, from: board)
        let words = chat.needsFullSpeed
        board.clearContents(); board.setData(NSImage(size: NSSize(width: 4, height: 4), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }.tiffRepresentation, forType: .tiff)
        FrequencyWebView.pasted(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"), into: chat, from: board)
        let copied = chat.needsFullSpeed
        FrequencyWebView.pasted(paste, into: chat, from: board)
        check("a_page_you_pasted_a_picture_into_is_not_slowed", !words && !copied && chat.needsFullSpeed && !chat.sendsFile(at: hour),
              "words=\(words) copied=\(copied) picture=\(chat.needsFullSpeed)")
        // A file that only comes after the drop (a video from Photos, an attachment from Mail), and moving things inside the page.
        func drop(_ type: UTType, _ times: Int = 1, from source: Any? = nil) -> (now: Bool, anHourLater: Bool) {
            let page = FrequencyWebView(frame: .zero, configuration: WKWebViewConfiguration())
            page.loadHTMLString("<p>made up</p>", baseURL: URL(string: "https://example.com/"))
            board.clearContents()
            board.writeObjects((0..<times).map { _ in NSFilePromiseProvider(fileType: type.identifier, delegate: NoFile.shared) })
            page.dropped(board, from: source as? String == "itself" ? page : source)
            return (page.needsFullSpeed, page.sendsFile(at: hour))
        }
        let video = drop(.quickTimeMovie, from: chat), picture = drop(.jpeg), many = drop(.heic, 8), inside = drop(.jpeg, from: "itself")
        check("a_page_you_dropped_a_video_from_photos_on_is_not_slowed", video == (true, true) && picture == (true, false) && many == (true, true) && inside == (false, false),
              "video=\(video) picture=\(picture) many=\(many) inside the page=\(inside)")
        // A load nobody told Frequency about, like a swipe back or Reload in the page's own menu, gets its second too.
        try? await Task.sleep(for: .seconds(1))
        chat.hurryUntil = 0
        _ = try? await chat.evaluateJavaScript("location.reload(); 1")
        for _ in 0..<40 where chat.hurryUntil == 0 { try? await Task.sleep(for: .milliseconds(50)) }
        check("every_load_gets_its_second", chat.hurryUntil > 0, "")
        // The app's own Paste item is one the watch knows.
        func items(_ m: NSMenu?) -> [NSMenuItem] { (m?.items ?? []).flatMap { [$0] + items($0.submenu) } }
        let pasteItems = items(NSApp.mainMenu).filter { $0.keyEquivalent == "v" && $0.keyEquivalentModifierMask == .command }
        check("the_paste_menu_is_known", pasteItems.contains { $0.action == #selector(NSText.paste(_:)) }, pasteItems.map { "\($0.title) \($0.action.map(NSStringFromSelector) ?? "none")" }.joined(separator: ", "))
        check("sound_can_be_seen", own.responds(to: NSSelectorFromString("_isPlayingAudio")) && !own.playsSound, "")
        check("normal_page_is_not_held_up", d["ok"] as? Bool == true && d["handedOff"] == nil && took < 8, "\(Int(took)) s")
    }

    /// 14. A Download button (a file the page makes itself): saved during "Your turn", with the page left as it was; a
    /// background read saves nothing and its answer never holds the file's text. Alone with `--only-saving`.
    private static func saving(_ script: String, _ check: (String, Bool, String) -> Void, _ out: URL) async {
        let activity = AgentActivity.shared, downloads = BrowserDownloads.shared
        AgentPage.checkHTML = """
        <title>Fine</title><body><p>The page</p><button id=b>Download</button><script>
        b.onclick = () => { const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob(['{"made":"up"}'], { type: 'application/json' })); a.download = 'made-up-key.json'; document.body.append(a); a.click(); a.remove() }
        </script></body>
        """
        defer { AgentPage.checkHTML = nil }
        let old = Set(downloads.items.map(\.id))
        let read = await ask(script, ["read", "--site", "web", "--url", "https://example.com/", "--click", "#b", "--click", "wait:The page"]).1()
        let text = read["text"] as? String ?? "\(read["error"] ?? "none")"
        check("a_background_read_saves_nothing", Set(downloads.items.map(\.id)) == old && text.contains("The page") && !text.contains("made"), text)
        let turn = ask(script, ["handoff", "--site", "web", "--url", "https://example.com/", "--message", "Press Download.", "--wait", "60"])
        for _ in 0..<500 where activity.handoff == nil { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .seconds(1))
        _ = try? await activity.shown?.page?.web?.evaluateJavaScript("document.getElementById('b').click(); 1")
        func saved() -> BrowserDownloadItem? { downloads.items.first { !old.contains($0.id) && $0.state == .done } }
        for _ in 0..<100 where saved() == nil { try? await Task.sleep(for: .milliseconds(50)) }
        let file = saved()?.destination
        let inside = file.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "nothing"
        check("your_turn_saves_the_file", inside == "{\"made\":\"up\"}" && file?.lastPathComponent.hasPrefix("made-up-key") == true, "\(file?.lastPathComponent ?? "no file"): \(inside)")
        try? await Task.sleep(for: .milliseconds(500))
        if let v = NSApp.windows.first(where: { $0.identifier?.rawValue == "agent-task" })?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("your-turn-saved.png"))
        }
        activity.handoff?.finish(.done)
        let answer = await turn.1(), after = answer["text"] as? String ?? "\(answer["error"] ?? "none")"
        check("the_page_stays", answer["ok"] as? Bool == true && after.contains("The page") && !after.contains("made"), after)
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    /// 13. A screenshot pasted with ⌘V into the note box of "Your turn", the bar above a tab and Pause reaches the AI.
    /// Uses a clipboard of its own; yours is never read or changed. Alone with `--only-note` (under a minute).
    private static func notePictures(_ script: String, _ check: (String, Bool, String) -> Void, _ out: URL) async {
        let activity = AgentActivity.shared
        let pb = NSPasteboard(name: NSPasteboard.Name("local.frequency.testapp.note-check"))
        defer { pb.clearContents(); pb.releaseGlobally(); AgentPage.checkHTML = nil }
        let bitmap = NSImage(size: NSSize(width: 400, height: 300), flipped: false) { rect in
            NSColor.systemTeal.setFill(); rect.fill(); return true
        }
        let tiff = bitmap.tiffRepresentation ?? Data()
        let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) ?? Data()
        func screenshot() { pb.clearContents(); pb.setData(png, forType: .png); pb.setData(tiff, forType: .tiff) }
        func field(_ view: NSView?) -> NSTextField? {
            guard let view else { return nil }
            if let f = view as? NSTextField, f.isEditable { return f }
            for s in view.subviews { if let f = field(s) { return f } }
            return nil
        }
        /// Puts the keyboard in the window's note box, like a click there.
        func type(in window: NSWindow?) async -> Bool {
            guard let window, let box = field(window.contentView), window.makeFirstResponder(box) else { return false }
            try? await Task.sleep(for: .milliseconds(400))
            return (window.firstResponder as? NSTextView)?.isFieldEditor == true
        }
        func save(_ window: NSWindow?, _ name: String) {
            guard let v = window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name))
        }
        func host(_ view: some View, _ size: CGSize) -> NSWindow {
            let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
            w.alphaValue = 0   // macOS can move a window with a title bar back onto the display
            w.ignoresMouseEvents = true
            w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
            w.orderFront(nil)
            return w
        }
        func isPNG(_ reply: [String: Any], _ count: Int) -> Bool {
            let paths = reply["userPictures"] as? [String] ?? []
            return paths.count == count && paths.allSatisfy { (FileManager.default.contents(atPath: $0) ?? Data()).starts(with: [0x89, 0x50, 0x4E, 0x47]) }
        }

        // The "Your turn" window.
        AgentPage.checkHTML = "<title>Fine</title><body><p>Hello</p></body>"
        let asked = ask(script, ["handoff", "--site", "web", "--url", "https://example.com/", "--message", "Send a screenshot back.", "--wait", "60"])
        for _ in 0..<500 where activity.handoff == nil { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .seconds(1))
        let turn = NSApp.windows.first { $0.identifier?.rawValue == "agent-task" }
        let note = activity.handoff
        let typing = await type(in: turn)
        screenshot()
        // The folder for pasted pictures is shared with every copy of Frequency: only what this paste adds counts.
        func copies() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("FrequencyPastes").path)) ?? []) }
        let before = copies()
        let taken = ComposerPaste.handle(window: turn, pasteboard: pb)
        let left = copies().subtracting(before)
        check("no_second_copy_is_left", left.isEmpty, "left=\(left.count)")
        check("screenshot_goes_into_your_turn", typing && taken && note?.pictures.files.count == 1, "typing=\(typing) taken=\(taken) pictures=\(note?.pictures.files.count ?? -1)")
        pb.clearContents(); pb.setData(tiff, forType: .tiff)
        ComposerPaste.handle(window: turn, pasteboard: pb)
        try? await Task.sleep(for: .milliseconds(500))
        save(turn, "note-your-turn.png")
        let second = note?.pictures.files.last
        if let second { note?.pictures.remove(second) }
        check("picture_can_be_taken_out", note?.pictures.files.count == 1 && second.map { !FileManager.default.fileExists(atPath: $0.path) } == true, "")
        // A file that isn't a picture is refused with a reason, and the file itself is left alone.
        let words = out.appendingPathComponent("note-check.txt")
        try? "hello".write(to: words, atomically: true, encoding: .utf8)
        pb.clearContents(); pb.writeObjects([words as NSURL])
        ComposerPaste.handle(window: turn, pasteboard: pb)
        try? await Task.sleep(for: .milliseconds(300))
        save(turn, "note-refused.png")
        check("other_files_are_refused_with_a_reason", note?.pictures.files.count == 1 && note?.pictures.problem != nil && FileManager.default.fileExists(atPath: words.path), note?.pictures.problem ?? "no reason")
        try? FileManager.default.removeItem(at: words)
        pb.clearContents(); pb.setString("just words", forType: .string)
        check("words_still_paste_as_words", !ComposerPaste.handle(window: turn, pasteboard: pb), "")
        // Keyboard not in the note box (you are on the page): not the note's paste.
        turn?.makeFirstResponder(nil)
        try? await Task.sleep(for: .milliseconds(400))
        screenshot()
        check("paste_elsewhere_is_left_alone", !ComposerPaste.handle(window: turn, pasteboard: pb) && note?.pictures.files.count == 1, "")
        note?.finish(.done)
        let a = await asked.1()
        check("your_turn_picture_reaches_the_ai", a["ok"] as? Bool == true && a["userNote"] as? String == "" && isPNG(a, 1), "\(a["userPictures"] ?? a["error"] ?? "none")")

        // The bar above a tab.
        let fromTab = AgentHandoff(message: "Finish this, then press Done.")
        let bar = host(AgentHandoffBar(handoff: fromTab), CGSize(width: 700, height: 190))
        try? await Task.sleep(for: .milliseconds(600))
        let barTyping = await type(in: bar)
        screenshot()
        let barTaken = ComposerPaste.handle(window: bar, pasteboard: pb)
        try? await Task.sleep(for: .milliseconds(400))
        save(bar, "note-tab-bar.png")
        check("screenshot_goes_into_the_tab_bar", barTyping && barTaken && fromTab.pictures.files.count == 1, "typing=\(barTyping) taken=\(barTaken)")
        for f in fromTab.pictures.files { fromTab.pictures.remove(f) }
        bar.contentView = nil; bar.close()

        // Pause, with a picture and no words: it counts as a note.
        activity.pause(lane: "profile4", label: "Profile 4")
        let pauseWindow = host(AgentPauseBar(lane: "profile4", label: "Profile 4").padding(), CGSize(width: 620, height: 190))
        try? await Task.sleep(for: .milliseconds(600))
        let pauseTyping = await type(in: pauseWindow)
        screenshot()
        let pauseTaken = ComposerPaste.handle(window: pauseWindow, pasteboard: pb)
        try? await Task.sleep(for: .milliseconds(400))
        save(pauseWindow, "note-pause.png")
        pauseWindow.contentView = nil; pauseWindow.close()
        activity.resume(lane: "profile4")
        let b = await ask(script, ["read", "--site", "profile4", "--url", "https://example.com/"]).1()
        check("pause_picture_reaches_the_ai", pauseTyping && pauseTaken && b["interrupted"] as? Bool == true && isPNG(b, 1) && (b["error"] as? String ?? "").contains("userPictures"), "typing=\(pauseTyping) taken=\(pauseTaken) \(b["userPictures"] ?? b["error"] ?? "none")")
        for path in (a["userPictures"] as? [String] ?? []) + (b["userPictures"] as? [String] ?? []) { try? FileManager.default.removeItem(atPath: path) }
    }

    /// How urgent macOS thinks the page's process is: 4 on the low-power cores, much more otherwise.
    private static func priority(_ pid: pid_t) -> Int {
        var info = proc_taskinfo()
        return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size)) > 0 ? Int(info.pti_priority) : -1
    }

    /// 12. Loading gently (QuietLoad): on the low-power cores only while the page loads, back at full speed before anything
    /// reads or presses it, and at once when you look at it or it closes. Alone with `--only-gentle` (about a minute).
    private static func gentleLoads(_ script: String, _ check: (String, Bool, String) -> Void, _ out: URL) async {
        let activity = AgentActivity.shared
        defer { AgentPage.checkHTML = nil; QuietLoad.checkForced = nil }
        // Works hard after it says it finished loading, and only then shows its text, like YouTube does.
        // (No timers: WebKit holds those back on a page nobody sees.)
        func heavy(_ rounds: Int) -> String { "<title>Heavy</title><body><p>empty</p><script>const work = ms => { const t = performance.now(); let x = 0; while (performance.now() - t < ms) x += Math.sqrt(x + 1); }; let n = 0; const next = new MessageChannel(); next.port1.onmessage = () => { work(150); if (++n < \(rounds)) next.port2.postMessage(0); else document.body.innerHTML = '<button id=b onclick=\"if (event.isTrusted) this.textContent = 1\">All there</button>'; }; onload = () => next.port2.postMessage(0)</script></body>" }
        func read(_ more: [String] = [], site: String = "web") -> (Process, () async -> [String: Any]) {
            ask(script, ["read", "--site", site, "--url", "https://example.com/"] + more)
        }
        /// The page's process and its lowest priority while loading, watched until `stop` says so.
        func watch(_ stop: (AgentPage, pid_t, Int) -> Bool) async -> (page: AgentPage?, pid: pid_t, lowest: Int) {
            var lowest = 99, pid: pid_t = 0
            for _ in 0..<600 {
                if let page = activity.tasks.compactMap(\.page).first, let p = QuietLoad.process(of: page.web) {
                    pid = p
                    let now = priority(p)
                    if now > 0 { lowest = min(lowest, now) }
                    if stop(page, p, now) { return (page, p, lowest) }
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return (nil, pid, lowest)
        }
        // While energy is saved everywhere (`--energy-saving`) a page with a fixed amount of work must still be whole: it gets full
        // speed after 8 s. And when macOS keeps it slow all the same (it does while the screen is locked), it is waited for longer.
        if CommandLine.arguments.contains("--energy-saving") {
            func much(_ rounds: Int) -> String { "<title>Much</title><body><p>empty</p><script>const work = () => { let x = 0; for (let i = 0; i < 1e8; i++) x += Math.sqrt(x + i); return x; }; let n = 0; const next = new MessageChannel(); next.port1.onmessage = () => { work(); if (++n < \(rounds)) next.port2.postMessage(0); else document.body.innerHTML = '<p>All there</p>'; }; onload = () => next.port2.postMessage(0)</script></body>" }
            let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
            for held in locked ? [true] : [false, true] {
                AgentPage.checkHTML = held ? heavy(120) : much(10)
                let from = Date()
                let asked = read()
                let slow = await watch { page, _, now in page.quiet != nil && now == 4 }
                let hold = Task { @MainActor in while held, !Task.isCancelled { setpriority(PRIO_DARWIN_PROCESS, id_t(slow.pid), PRIO_DARWIN_BG); try? await Task.sleep(for: .milliseconds(20)) } }
                var at = 0.0
                if !held, await watch({ _, _, now in now > 4 }).page != nil { at = Date().timeIntervalSince(from) }
                let m = await asked.1()
                hold.cancel()
                check(held ? "a_page_macos_keeps_slow_is_whole" : "a_slow_page_is_whole_while_saving", slow.page != nil && (held || at > 0) && m["text"] as? String == "All there",
                      String(format: "full speed after %.1f s, answer after %.1f s: ", at, Date().timeIntervalSince(from)) + "\(m["text"] ?? m["error"] ?? "none")")
            }
            return
        }
        AgentPage.checkHTML = heavy(12)

        QuietLoad.checkForced = true
        let one = read(["--click", "#b", "--click", "until:document.body.innerText == '1'", "--click", "js:(() => { const t = performance.now(); while (performance.now() - t < 1500); return 1 })()"])
        let low = await watch { page, _, now in page.quiet != nil && now == 4 }
        check("loads_on_the_low_power_cores", low.page != nil, "priority=\(low.lowest)")
        let back = await watch { page, _, now in page.quiet == nil && now > 4 }
        check("full_speed_before_it_is_used", back.page != nil, "priority=\(back.page.map { _ in priority(back.pid) } ?? -1)")
        let a = await one.1()
        check("click_after_a_gentle_load_counts", a["ok"] as? Bool == true && a["text"] as? String == "1", "\(a["text"] ?? a["error"] ?? "none")")
        let plain = await read().1()
        check("nothing_is_missing_from_the_page", plain["text"] as? String == "All there", "\(plain["text"] ?? plain["error"] ?? "none")")

        // Looking at it: full speed at once.
        let seen = read()
        let hidden = await watch { page, _, now in page.quiet != nil && now == 4 }
        let viewer = AgentViewerView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        hidden.page?.attach(to: viewer)
        try? await Task.sleep(for: .milliseconds(150))
        check("full_speed_when_you_look_at_it", hidden.page != nil && hidden.page?.quiet == nil && priority(hidden.pid) > 4, "priority=\(priority(hidden.pid))")
        hidden.page?.detach(from: viewer)
        let b = await seen.1()
        check("looking_does_not_change_the_answer", b["text"] as? String == "All there", "\(b["text"] ?? b["error"] ?? "none")")

        // The same for the small pictures: the toolbar's preview and the task card.
        AgentPage.checkHTML = heavy(30)
        for (name, view) in [("preview", AnyView(AgentPreviewCard())), ("card", AnyView(AgentTasksCard(close: {})))] {
            let small = read()
            let slowly = await watch { page, _, now in page.quiet != nil && now == 4 }
            picture(view, CGSize(width: 430, height: 460), out.appendingPathComponent("gentle-\(name).png"), wait: 2)
            let from = Date()
            let quick = await watch { page, _, now in page.quiet == nil && now > 4 }
            let took = Date().timeIntervalSince(from)
            let s = await small.1()
            check("full_speed_when_you_see_its_\(name)", slowly.page != nil && quick.page != nil && took < 2 && s["text"] as? String == "All there", String(format: "%.1f s ", took) + "\(s["text"] ?? s["error"] ?? "none")")
        }

        // Still drawing when the 8 seconds are up: full speed then, but it is still waited for.
        AgentPage.checkHTML = heavy(62)
        let long = read()
        let slow = await watch { page, _, now in page.quiet != nil && now == 4 }
        let from = Date()
        let lifted = await watch { page, _, now in now > 4 }
        let after8 = Date().timeIntervalSince(from)
        check("full_speed_after_8_seconds", slow.page != nil && lifted.page != nil && after8 > 6 && after8 < 9.5, String(format: "%.1f s", after8))
        let c = await long.1()
        check("still_waits_for_a_page_that_draws_longer", c["text"] as? String == "All there", "\(c["text"] ?? c["error"] ?? "none")")
        AgentPage.checkHTML = heavy(12)

        // On a busy Mac (a build, a render) the slow page hardly gets a turn and uses next to no processor time. That is not
        // "finished": its answer must be whole too. The helpers stop by themselves after 15 s, whatever happens here.
        let starved = read()
        let started = await watch { page, _, now in page.quiet != nil && now == 4 }
        let crowd = (0..<14).compactMap { _ -> Process? in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            p.arguments = ["-e", "alarm 15; 1 while 1"]
            return (try? p.run()) == nil ? nil : p
        }
        let e = await starved.1()
        crowd.forEach { $0.terminate() }
        check("a_page_without_a_turn_is_waited_for", started.page != nil && crowd.count == 14 && e["text"] as? String == "All there", "\(e["text"] ?? e["error"] ?? "none")")

        // Closed in the middle: macOS may keep that process for another page, so it must not stay slow.
        let closing = read()
        let gone = await watch { page, _, now in page.quiet != nil && now == 4 }
        gone.page?.close()
        try? await Task.sleep(for: .milliseconds(100))
        let after = priority(gone.pid)
        check("closed_page_is_not_left_slow", gone.page != nil && gone.page?.quiet == nil && after != 4, "priority=\(after)")
        closing.0.terminate()
        for task in activity.tasks { task.page?.close() }
        for _ in 0..<200 where !activity.tasks.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }

        // Never gently: a page you are asked to finish yourself, and everything when speed is what counts.
        let yours = ask(script, ["handoff", "--site", "web", "--url", "https://example.com/", "--message", "check", "--wait", "20"])
        let asked = await watch { _, _, _ in activity.handoff != nil }
        check("your_turn_page_loads_at_full_speed", asked.page != nil && asked.lowest > 4, "priority=\(asked.lowest)")
        activity.handoff?.finish(.done)
        _ = await yours.1()
        QuietLoad.checkForced = false
        let fast = read(["--click", "wait:All there"])
        let quick = await watch { page, _, _ in page.web?.isLoading == false && page.web?.url != nil }
        check("charger_loads_at_full_speed", quick.page != nil && quick.lowest > 4, "priority=\(quick.lowest)")
        _ = await fast.1()

        QuietLoad.checkForced = nil
        AgentPage.checkHTML = "<title>Fine</title><body><p>Hello</p></body>"
        let score = EnergyScore.now(AppHome.bundleID)
        check("macos_tells_the_energy_score", score != nil, "score=\(score.map { "\(Int($0))" } ?? "none")")
        let normal = await read().1()
        check("normal_ask_still_answers", normal["text"] as? String == "Hello", "\(normal["text"] ?? normal["error"] ?? "none")")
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

    /// A read waits in line while Frequency used a lot of energy, then opens by itself. A page you have to do something on
    /// doesn't wait, and neither does a read that clicks, types or may send. Alone with `--only-holding --energy-full` (a bit over a minute).
    private static func holding(_ script: String, _ check: (String, Bool, String) -> Void) async {
        let from = Date()
        async let readAsk = ask(script, ["read", "--site", "web", "--url", "https://example.com/"]).1()
        let yours = ask(script, ["handoff", "--site", "profile4", "--url", "https://example.com/", "--message", "check", "--wait", "4"])
        let page = await yours.1(), quick = Date().timeIntervalSince(from)
        check("a_page_for_you_opens_at_once", quick < 30 && (page["text"] as? String ?? "").contains("documentation examples"), "\(Int(quick)) s \(page["error"] ?? "")")
        let pressing = await ask(script, ["read", "--site", "web", "--url", "https://example.com/", "--click", "js:document.body.click()"]).1()
        let pressTook = Date().timeIntervalSince(from) - quick
        check("a_read_that_presses_does_not_wait", pressing["ok"] as? Bool == true && pressTook < 30, "\(Int(pressTook)) s \(pressing["error"] ?? "")")
        let read = await readAsk, took = Date().timeIntervalSince(from)
        check("a_read_waits_and_then_works", read["ok"] as? Bool == true && took >= EnergyForecast.longestHold - 2 && took < EnergyForecast.longestHold + 30, "\(Int(took)) s ok=\(read["ok"] ?? "none")")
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

/// Promises a file that is never written.
private final class NoFile: NSObject, NSFilePromiseProviderDelegate {
    static let shared = NoFile()
    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType type: String) -> String { "made up" }
    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) { completionHandler(CocoaError(.fileNoSuchFile)) }
}
