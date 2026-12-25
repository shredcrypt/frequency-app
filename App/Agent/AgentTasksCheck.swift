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

        AppLog.write("check agent-tasks: finished failures=\(failures)")
        try? await Task.sleep(for: .seconds(1))
        NSApp.terminate(nil)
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
