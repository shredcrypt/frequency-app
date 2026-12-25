import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-real-video <address> [--profile3] [--rounds=N] [--plain]`): a real site's
/// video in a real tab of the real main window, made see-through and click-through. It leaves the
/// tab and comes back the way a person does (one switch, nothing called twice), then pauses and
/// plays with real clicks only. Any play WebKit refuses is written down. `--plain` does the same
/// clicks on an untouched WebKit page, to tell our faults from the site's.
@MainActor
enum RealVideoCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              let i = CommandLine.arguments.firstIndex(of: "--check-real-video"),
              i + 1 < CommandLine.arguments.count else { return }
        let address = CommandLine.arguments[i + 1]
        Task { await run(address) }
    }

    /// Everything about the first video on the page that tells "playing" from "stuck".
    static let probe = """
    (() => {
      const vs = Array.from(document.querySelectorAll('video'));
      if (!vs.length) return JSON.stringify({videos: 0});
      const v = vs[0];
      const b = [];
      for (let i = 0; i < v.buffered.length; i++) b.push(v.buffered.start(i).toFixed(1) + '-' + v.buffered.end(i).toFixed(1));
      return JSON.stringify({videos: vs.length, paused: v.paused, t: +v.currentTime.toFixed(2), ready: v.readyState,
        net: v.networkState, err: v.error ? v.error.code + ':' + (v.error.message || '') : '', muted: v.muted,
        src: (v.currentSrc || v.src || '').slice(0, 12), buffered: b.join(','), seeking: v.seeking,
        hidden: document.hidden, vis: document.visibilityState, rejected: window.__rej || ''});
    })()
    """

    /// Notes every refused play() so the log shows WebKit's own reason.
    static let watchPlay = """
    (() => {
      if (window.__watching) return 1; window.__watching = true;
      window.__ev = [];
      const t0 = performance.now();
      const note = (s) => { window.__ev.push(Math.round(performance.now() - t0) + ' ' + s + ' vis=' + document.visibilityState); if (window.__ev.length > 60) window.__ev.shift(); };
      const orig = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () {
        note('play() by ' + ((new Error().stack || '').split('\\n')[1] || '?').slice(0, 80));
        const p = orig.apply(this, arguments);
        if (p && p.catch) p.catch(e => { window.__rej = (window.__rej ? window.__rej + ';' : '') + e.name; note('play rejected ' + e.name); });
        return p;
      };
      const origPause = HTMLMediaElement.prototype.pause;
      HTMLMediaElement.prototype.pause = function () {
        note('pause() by ' + ((new Error().stack || '').split('\\n').slice(1, 3).join(' < ') || '?').slice(0, 160));
        return origPause.apply(this, arguments);
      };
      ['pause', 'playing', 'waiting', 'stalled', 'suspend'].forEach(n => document.addEventListener(n, e => { if (e.target && e.target.tagName === 'VIDEO') note('event ' + n); }, true));
      document.addEventListener('visibilitychange', () => note('visibilitychange'));
      ['mousedown', 'click'].forEach(n => document.addEventListener(n, e => { const t = e.target; note(n + ' at ' + e.clientX + ',' + e.clientY + ' on ' + (t.tagName || '') + '[' + ((t.getAttribute && (t.getAttribute('data-testid') || t.getAttribute('aria-label'))) || '') + '] trusted=' + e.isTrusted); }, true));
      return 1;
    })()
    """

    private static func run(_ address: String) async {
        let model = AppModel.shared
        NotifyStatus.shared.styleCardDismissed = true // the test app's own "notifications are off" card
        let browser = BrowserModel.shared
        let before = Set(browser.tabs.map(\.id))
        var failures: [String] = []

        // The app's own window (one window, like yours), made see-through and click-through.
        for _ in 0..<30 where NSApp.windows.first(where: { $0.contentView != nil && $0.canBecomeMain }) == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        for w in NSApp.windows {
            w.alphaValue = 0
            w.ignoresMouseEvents = true
            w.hasShadow = false
        }
        guard let win = NSApp.windows.first(where: { $0.contentView != nil && $0.canBecomeMain }) else {
            AppLog.write("check real video: done failures=1 no_window")
            NSApp.terminate(nil)
            return
        }
        win.setFrame(screen, display: true)
        win.orderFrontRegardless()

        if CommandLine.arguments.contains("--plain") {
            // Apple's defaults, nothing of ours, in a see-through panel the same size.
            let plain = WKWebView(frame: NSRect(x: 0, y: 0, width: screen.width, height: screen.height), configuration: WKWebViewConfiguration())
            let panel = invisibleWindow()
            panel.setFrame(screen, display: false)
            panel.contentView = plain
            panel.orderFrontRegardless()
            if let url = URL(string: address) { plain.load(URLRequest(url: url)) }
            let ok = await clickPlays(name: "plain", web: plain)
            AppLog.write("check real video: done failures=\(ok ? 0 : 1) plain")
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--ours-panel") {
            // Our real tab page (every setting of ours), alone in a see-through panel: no app UI.
            win.orderOut(nil)
            model.filter = .all
            let id = browser.newTab(address: address, activate: false)
            browser.wake(id)
            for _ in 0..<50 where browser.view(for: id) == nil { try? await Task.sleep(for: .milliseconds(100)) }
            guard let page = browser.view(for: id) else {
                AppLog.write("check real video: done failures=1 no_page"); NSApp.terminate(nil); return
            }
            let panel = invisibleWindow()
            panel.setFrame(screen, display: false)
            let holder = NSView(frame: NSRect(origin: .zero, size: screen.size))
            panel.contentView = holder
            PageMount.place(page, in: holder)
            panel.orderFrontRegardless()
            let ok = await clickPlays(name: "ours-panel", web: page)
            AppLog.write("check real video: done failures=\(ok ? 0 : 1) ours-panel")
            NSApp.terminate(nil)
            return
        }
        // Like you did: a blank tab, the Profile 3 account, then the address.
        let profile3 = CommandLine.arguments.contains("--profile3")
        let tab = browser.newTab()
        let other = browser.newTab(address: "https://example.com/")
        model.filter = .webPage(tab)
        browser.focus(tab)
        if profile3 { browser.setProfile3(true, for: tab) }
        browser.go(tab, address)
        try? await Task.sleep(for: .milliseconds(500))

        func step(_ name: String) async {
            guard let web = browser.view(for: tab) else {
                AppLog.write("check real video: FAIL \(name) (no page)"); failures.append(name); return
            }
            let ok = await clickPlays(name: name, web: web)
            if !ok { failures.append(name) }
        }
        await step("fresh")
        let rounds = Int(CommandLine.arguments.first { $0.hasPrefix("--rounds=") }?.dropFirst(9) ?? "") ?? 3
        for r in 1...rounds {
            // Another tab, then back.
            model.filter = .webPage(other)
            try? await Task.sleep(for: .seconds(3))
            model.filter = .webPage(tab)
            try? await Task.sleep(for: .milliseconds(1500))
            await step("after_other_tab_\(r)")
            // Away from the browser (all chats), then back.
            model.filter = .all
            try? await Task.sleep(for: .seconds(3))
            model.filter = .webPage(tab)
            try? await Task.sleep(for: .milliseconds(1500))
            await step("after_chats_\(r)")
        }

        for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
        AppLog.write("check real video: done failures=\(failures.count) \(failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }

    /// On screen (so WebKit counts the page as shown) but see-through and click-through, so the
    /// person's screen doesn't change.
    private static func invisibleWindow() -> NSPanel {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let p = NSPanel(contentRect: NSRect(x: screen.minX, y: screen.minY, width: 1280, height: 860),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false
        p.ignoresMouseEvents = true
        p.hasShadow = false
        p.alphaValue = CommandLine.arguments.contains("--alpha0") ? 0 : 0.01
        p.isExcludedFromWindowsMenu = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        return p
    }

    /// Off-screen test windows count as hidden, and X never loads a hidden video. WebKit's own
    /// switch makes the page ignore that (test only).
    private static func ignoreHiddenWindow(_ web: WKWebView) {
        let sel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: sel) else { AppLog.write("check real video: no occlusion switch"); return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: sel), to: Setter.self)(web, sel, false)
    }

    private static func state(_ web: WKWebView) async -> [String: Any] {
        let raw = (try? await web.evaluateJavaScript(probe) as? String) ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
    }

    /// Clicks the first video like a person until it is paused, then clicks once more and says
    /// whether it really moved for two seconds. Only real clicks: nothing pauses it from outside.
    private static func clickPlays(name: String, web: WKWebView) async -> Bool {
        ignoreHiddenWindow(web)
        var found = false
        for _ in 0..<100 {
            _ = try? await web.evaluateJavaScript(watchPlay)
            if let n = await state(web)["videos"] as? Int, n > 0 { found = true; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard found else {
            AppLog.write("check real video: FAIL \(name) (no video on the page; title=\(web.title ?? ""))")
            return false
        }
        for _ in 0..<20 {
            if let r = await state(web)["ready"] as? Int, r >= 2 { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        let locked = (web as? FrequencyWebView)?.mediaLocked ?? false
        let earlier = await state(web)["rejected"] as? String ?? ""
        if !earlier.isEmpty { AppLog.write("check real video: \(name) refused before any click: \(earlier)") }
        _ = try? await web.evaluateJavaScript("window.__rej = ''; 1")
        // A short clip must not end in the middle of a step.
        if let t = await state(web)["t"] as? Double, t > 12 {
            _ = try? await web.evaluateJavaScript("document.querySelector('video').currentTime = 1; 1")
            try? await Task.sleep(for: .milliseconds(800))
        }
        func short(_ d: [String: Any]) -> String {
            "paused=\(d["paused"] ?? "?") t=\(d["t"] ?? "?") ready=\(d["ready"] ?? "?") muted=\(d["muted"] ?? "?") vis=\(d["vis"] ?? "?") err=\(d["err"] ?? "") rejected=\(d["rejected"] ?? "")"
        }
        func moving() async -> (Bool, [String: Any]) {
            let a = await state(web)
            try? await Task.sleep(for: .milliseconds(1500))
            let b = await state(web)
            let moved = (b["paused"] as? Bool) == false && (b["t"] as? Double ?? 0) > (a["t"] as? Double ?? 0) + 0.7
            return (moved, b)
        }
        // A person pauses it with a click (up to 3 clicks: the first may only turn sound on).
        var trail: [String] = []
        var (isMoving, st) = await moving()
        trail.append("start moving=\(isMoving) \(short(st))")
        var tries = 0
        while isMoving && tries < 3 {
            tries += 1
            let hit = await click(web)
            try? await Task.sleep(for: .milliseconds(700))
            (isMoving, st) = await moving()
            trail.append("pause-click \(tries) hit=\(hit) moving=\(isMoving) \(short(st))")
        }
        // Now the click that must play it.
        let hit = await click(web)
        try? await Task.sleep(for: .milliseconds(900))
        var (ok, end) = await moving()
        trail.append("play-click hit=\(hit) moving=\(ok) \(short(end))")
        // X sometimes redraws its button between press and release and never asks to play (plain
        // WebKit does the same). Nothing was refused, so click again. A refusal still fails.
        if !ok, (end["rejected"] as? String ?? "").isEmpty {
            let again = await click(web)
            try? await Task.sleep(for: .milliseconds(900))
            (ok, end) = await moving()
            trail.append("second play-click hit=\(again) moving=\(ok) \(short(end))")
        }
        let ev = (try? await web.evaluateJavaScript("(() => { const e = (window.__ev || []).join(' | '); window.__ev = []; return e; })()") as? String) ?? ""
        AppLog.write("check real video: \(name) events \(ev)")
        AppLog.write("check real video: \(ok ? "PASS" : "FAIL") \(name) (locked_before=\(locked) | \(trail.joined(separator: " → ")))")
        return ok
    }

    /// One left click in the middle of the visible part of the first video, delivered to the view
    /// a real click would land on (WebKit's own hit test included). The window isn't the active
    /// one, so AppKit would swallow a first click: it is handed over directly.
    private static func click(_ web: WKWebView) async -> String {
        let seen = web.visibleRect
        let scale = web.bounds.height / max(1, (try? await web.evaluateJavaScript("innerHeight") as? Double) ?? Double(web.bounds.height))
        let visTop = Double(seen.minY / scale), visBottom = Double(seen.maxY / scale)
        let rectJS = """
        (() => {
          const v = document.querySelector('video');
          const pick = () => { const r = v.getBoundingClientRect(); const y0 = Math.max(r.top, \(visTop) + 70), y1 = Math.min(r.bottom, \(visBottom) - 20); return [r, y0, y1]; };
          let [r, y0, y1] = pick();
          if (y1 - y0 < 40) { window.scrollBy(0, r.top - (\(visTop) + 90)); [r, y0, y1] = pick(); }
          const x = r.x + r.width / 2, y = (y0 + y1) / 2;
          const el = document.elementFromPoint(x, y);
          window.__target = el ? el.tagName + '[' + (el.getAttribute('data-testid') || el.getAttribute('aria-label') || '') + ']' : 'none';
          return JSON.stringify([x, y]);
        })()
        """
        guard let raw = try? await web.evaluateJavaScript(rectJS) as? String,
              let xy = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [Double], xy.count == 2,
              let window = web.window, let content = window.contentView else { return "no-point" }
        let inView = NSPoint(x: xy[0] * scale, y: web.isFlipped ? xy[1] * scale : web.bounds.height - xy[1] * scale)
        let point = web.convert(inView, to: nil)
        guard let hit = content.superview?.hitTest(point) ?? content.hitTest(point) else { return "nothing" }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 1, pressure: 1) {
                if type == .leftMouseDown { hit.mouseDown(with: e) } else { hit.mouseUp(with: e) }
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
        let target = (try? await web.evaluateJavaScript("window.__target || ''") as? String) ?? ""
        return "\(type(of: hit))>\(target)"
    }
}
