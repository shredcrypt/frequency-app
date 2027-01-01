import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-video-play`): the real browser (real tabs, the real main window, a tab in
/// its own window, real mouse clicks), all off screen, on a local page with a short video. Proves a
/// video never stays frozen: leaving a tab stops it, coming back plays it, a tab in its own window
/// keeps playing when the main window moves on, and a click always unlocks a page.
@MainActor
enum VideoPlayCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-video-play") else { return }
        Task { await run() }
    }

    private static let video = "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"

    private static func run() async {
        for w in NSApp.windows {
            w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
            w.orderOut(nil)
            // Two main windows would show the same tab, and whichever draws last takes the page.
            if w.styleMask.contains(.titled) { w.contentView = NSView() }
        }
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check video: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("video-play-check", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data(base64Encoded: video)?.write(to: dir.appendingPathComponent("tiny.mp4"))
        let page = dir.appendingPathComponent("video.html")
        let other = dir.appendingPathComponent("other.html")
        try? """
        <!doctype html><meta charset="utf-8"><style>body{margin:0}#b{position:fixed;inset:0}</style>
        <button id="b">play</button><video id="v" loop playsinline preload="auto" src="tiny.mp4"></video>
        <script>
          const v = document.getElementById('v');
          // Like X: the player fetches first, then asks to play.
          document.getElementById('b').onclick = () => fetch(URL.createObjectURL(new Blob(['s'])))
            .then(r => r.text()).then(() => v.play()).catch(e => { window.__err = e.name; });
        </script>
        """.write(to: page, atomically: true, encoding: .utf8)
        try? "<!doctype html><p>another tab</p>".write(to: other, atomically: true, encoding: .utf8)

        let model = AppModel.shared
        let browser = BrowserModel.shared
        let before = Set(browser.tabs.map(\.id))
        let v = browser.newTab(address: page.absoluteString)
        let o = browser.newTab(address: other.absoluteString)

        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1000, height: 700),
                           styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environment(model))
        win.orderFront(nil)

        func show(_ id: String) async {
            // One switch, like a person. Calling focus() here too unlocked the page twice, which
            // hid the bug where one unlock left a twice-locked page frozen.
            model.filter = .webPage(id)
            try? await Task.sleep(for: .milliseconds(1200))
        }
        func state() async -> (paused: Bool, time: Double, err: String) {
            guard let web = browser.view(for: v) else { return (true, 0, "no page") }
            let raw = (try? await web.evaluateJavaScript(
                "JSON.stringify([v.paused, v.currentTime, window.__err || ''])")) as? String ?? "[true,0,\"unreadable\"]"
            let parts = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [Any] ?? []
            return (parts.first as? Bool ?? true, (parts.count > 1 ? parts[1] as? Double : nil) ?? 0,
                    parts.count > 2 ? parts[2] as? String ?? "" : "")
        }
        func click() async {
            guard let web = browser.view(for: v), let window = web.window else { return }
            let point = web.convert(NSPoint(x: web.bounds.midX, y: web.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
                if type == .leftMouseDown { web.mouseDown(with: e) } else { web.mouseUp(with: e) }
                try? await Task.sleep(for: .milliseconds(40))
            }
            try? await Task.sleep(for: .milliseconds(900))
        }
        var locked: Bool { (browser.view(for: v) as? FrequencyWebView)?.mediaLocked ?? false }

        await show(v)
        for _ in 0..<50 where browser.view(for: v)?.isLoading != false { try? await Task.sleep(for: .milliseconds(100)) }
        await click()
        var s = await state()
        check("click_plays", !s.paused && s.time > 0, "paused=\(s.paused) time=\(s.time) err=\(s.err)")

        await show(o)
        s = await state()
        check("leaving_stops", s.paused && locked, "paused=\(s.paused) locked=\(locked)")

        await show(v)
        s = await state()
        check("coming_back_plays", !s.paused && !locked, "paused=\(s.paused) locked=\(locked)")

        // The same tab in its own window. Before, switching the main window locked it there.
        model.popoutFilter = .webPage(v)
        let pop = NSWindow(contentRect: NSRect(x: -40_000, y: -38_000, width: 900, height: 600),
                           styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        pop.isReleasedWhenClosed = false
        pop.contentView = NSHostingView(rootView: PopoutView().environment(model))
        pop.orderFront(nil)
        try? await Task.sleep(for: .milliseconds(1200))
        await show(o)
        let inPop = browser.view(for: v)?.window === pop
        s = await state()
        check("own_window_keeps_playing", inPop && !s.paused && !locked,
              "in_own_window=\(inPop) paused=\(s.paused) locked=\(locked)")
        pop.contentView = nil
        pop.close()

        // Whatever locks a page on screen, your click must unlock it and play.
        await show(v)
        if let web = browser.view(for: v) as? FrequencyWebView {
            _ = try? await web.evaluateJavaScript("v.pause(); 1")
            web.lockMedia()
            try? await Task.sleep(for: .milliseconds(300))
            await click()
        }
        s = await state()
        check("click_unlocks", !s.paused && !locked, "paused=\(s.paused) locked=\(locked) err=\(s.err)")

        for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
        win.contentView = nil
        win.close()
        try? FileManager.default.removeItem(at: dir)
        AppLog.write("check video: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }
}
