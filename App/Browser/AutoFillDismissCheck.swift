import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-autofill-dismiss`): a real page with a sign-in form, in a real browser
/// pane, off screen. Clicks the email box (Apple Passwords field opens), then clicks somewhere
/// else: the field must close and stay closed, whatever focus events the page sends, until the
/// box itself is clicked again. Nothing is typed and nothing is read from Apple Passwords.
@MainActor
enum AutoFillDismissCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-autofill-dismiss") else { return }
        Task { await run() }
    }

    private static func run() async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check autofill-dismiss: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("autofill-dismiss-check.html")
        try? """
        <!doctype html><meta charset="utf-8"><style>body{margin:0;font:16px system-ui}
        form{position:absolute;left:60px;top:60px} input{display:block;width:300px;height:34px;margin:0 0 20px}
        #empty{position:absolute;left:60px;top:320px;width:300px;height:120px;background:#ddd}</style>
        <form><input id="email" type="email" name="email" autocomplete="username">
        <input id="pass" type="password" name="password" autocomplete="current-password"></form>
        <div id="empty">empty space</div>
        """.write(to: file, atomically: true, encoding: .utf8)

        let browser = BrowserModel.shared
        let before = Set(browser.tabs.map(\.id))
        let id = browser.newTab(address: file.absoluteString)
        // The app's own (hidden) main window must not be the one that shows this page.
        for w in NSApp.windows { w.contentView = nil }
        AppModel.shared.filter = .webPage(id)
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 900, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BrowserPane(tabID: id).environment(AppModel.shared))
        window.orderFront(nil)
        for _ in 0..<80 {
            if let w = browser.view(for: id), !w.isLoading, w.url != nil, w.window === window { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let web = browser.view(for: id), web.window === window else {
            let v = browser.view(for: id)
            AppLog.write("check autofill-dismiss: FAIL setup (the page did not load in the window: view=\(v != nil) in_a_window=\(v?.window != nil) loading=\(v?.isLoading ?? false))")
            AppLog.write("check autofill-dismiss: done failures=1 setup")
            NSApp.terminate(nil)
            return
        }
        try? await Task.sleep(for: .milliseconds(500))
        let auto = SystemAutoFill.shared

        /// Centre of a page element, in window points.
        func point(_ elementID: String) async -> NSPoint? {
            let raw = (try? await web.evaluateJavaScript(
                "(() => { const r = document.getElementById('\(elementID)').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()")) as? [Double]
            guard let raw, raw.count == 2 else { return nil }
            let inWeb = NSPoint(x: raw[0], y: web.isFlipped ? raw[1] : Double(web.bounds.height) - raw[1])
            return web.convert(inWeb, to: nil)
        }
        func event(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        /// A press on the page itself, the way the video check does it (the page gets real mouse events).
        func clickPage(_ elementID: String, hold: Int = 90) async {
            guard let p = await point(elementID) else { return }
            window.makeFirstResponder(web)
            if let d = event(.leftMouseDown, p) { web.mouseDown(with: d) }
            try? await Task.sleep(for: .milliseconds(hold))
            let duringPress = auto.isShowing(on: web)
            if let u = event(.leftMouseUp, p) { web.mouseUp(with: u) }
            try? await Task.sleep(for: .milliseconds(900))
            AppLog.write("check autofill-dismiss: click on \(elementID) held \(hold) ms: open_during_press=\(duringPress) open_after=\(auto.isShowing(on: web))")
        }
        /// A press that goes through the app the way a real one does, so the "click elsewhere" watcher sees it.
        func pressThroughApp(_ p: NSPoint) async {
            if let d = event(.leftMouseDown, p) { NSApp.sendEvent(d) }
            try? await Task.sleep(for: .milliseconds(40))
            if let u = event(.leftMouseUp, p) { NSApp.sendEvent(u) }
            try? await Task.sleep(for: .milliseconds(300))
        }
        /// What WebKit does when the page gets the keyboard back: tells a box it has focus.
        func pageFocus(_ elementID: String, leaveFirst: Bool) async {
            _ = try? await web.evaluateJavaScript("""
            (() => { const el = document.getElementById('\(elementID)');
              if (\(leaveFirst)) el.dispatchEvent(new FocusEvent('focusout', { bubbles: true }));
              el.dispatchEvent(new FocusEvent('focusin', { bubbles: true })); return 1; })()
            """)
            try? await Task.sleep(for: .milliseconds(350))
        }

        // 1. Clicking the email box opens the Apple Passwords field: a quick click and a slow one.
        await clickPage("email", hold: 60)
        check("quick_click_opens", auto.isShowing(on: web), "showing=\(auto.isShowing(on: web))")
        auto.dismiss()
        try? await Task.sleep(for: .milliseconds(600))
        _ = try? await web.evaluateJavaScript("document.activeElement && document.activeElement.blur(); 1")
        try? await Task.sleep(for: .milliseconds(600))
        await clickPage("email", hold: 600)
        check("slow_click_opens", auto.isShowing(on: web), "showing=\(auto.isShowing(on: web))")

        // 2. A click inside the same box is not "elsewhere".
        if let p = await point("email") { await pressThroughApp(p) }
        check("click_in_box_keeps_it", auto.isShowing(on: web), "showing=\(auto.isShowing(on: web))")

        // 3. A click on empty page space closes it.
        if let p = await point("empty") { await pressThroughApp(p) }
        check("click_elsewhere_closes", !auto.isShowing && auto.isHeldClosed(on: web),
              "showing=\(auto.isShowing) held_closed=\(auto.isHeldClosed(on: web))")

        // 4. The bug: the page tells the same box it has focus again, at once and later. It must stay closed.
        await pageFocus("email", leaveFirst: false)
        let afterFirst = auto.isShowing
        try? await Task.sleep(for: .milliseconds(500))
        await pageFocus("email", leaveFirst: true)
        let afterSecond = auto.isShowing
        try? await Task.sleep(for: .milliseconds(1500))
        await pageFocus("email", leaveFirst: true)
        await pageFocus("pass", leaveFirst: true)
        check("stays_closed", !afterFirst && !afterSecond && !auto.isShowing,
              "at_once=\(afterFirst) after_half_second=\(afterSecond) after_two_seconds=\(auto.isShowing)")

        // 5. A box the page moves on to by itself (a new step of a sign-in) still gets the field.
        _ = try? await web.evaluateJavaScript("""
        (() => { const i = document.createElement('input'); i.id = 'next'; i.type = 'password'; i.name = 'password';
          i.autocomplete = 'current-password'; document.querySelector('form').appendChild(i); return 1; })()
        """)
        window.makeFirstResponder(web)
        await pageFocus("next", leaveFirst: false)
        check("new_box_opens", auto.isShowing(on: web), "showing=\(auto.isShowing(on: web))")

        // 6. A click outside the page (the toolbar above it) closes it too.
        let top = NSPoint(x: 450, y: (window.contentView?.bounds.height ?? 640) - 6)
        await pressThroughApp(top)
        check("click_on_toolbar_closes", !auto.isShowing, "showing=\(auto.isShowing)")
        await pageFocus("next", leaveFirst: true)
        check("stays_closed_after_toolbar", !auto.isShowing, "showing=\(auto.isShowing)")

        // 7. Clicking the box that was closed opens it again.
        await clickPage("email")
        check("click_box_reopens", auto.isShowing(on: web), "showing=\(auto.isShowing(on: web))")

        // 8. Another window's clicks (macOS's own AutoFill list is one) never close it.
        auto.mouseWentDown(in: nil, at: .zero)
        check("other_window_ignored", auto.isShowing(on: web), "showing=\(auto.isShowing(on: web))")

        auto.dismiss()
        for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
        window.contentView = nil
        window.close()
        try? FileManager.default.removeItem(at: file)
        AppLog.write("check autofill-dismiss: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }
}
