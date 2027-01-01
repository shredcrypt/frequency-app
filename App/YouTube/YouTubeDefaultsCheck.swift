import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-youtube-defaults`): the real YouTube tab, off screen, on a real video
/// that has captions, once with the lean setting on and once with it off. Captions that come on
/// without your click must go off again within 8 seconds, and the ambient glow must be off.
/// The lean setting is put back afterwards.
@MainActor
enum YouTubeDefaultsCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-youtube-defaults") else { return }
        if CommandLine.arguments.contains("--queue-make") { Task { await YouTubeQueueCheck.make() }; return }
        if CommandLine.arguments.contains("--layout") { Task { await YouTubeQueueCheck.layout() }; return }
        if CommandLine.arguments.contains("--queue-after") { Task { await YouTubeQueueCheck.after() }; return }
        Task { await run() }
    }

    private static let video = "https://www.youtube.com/watch?v=jNQXAC9IVRw"

    private static func run() async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check youtube-defaults: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let defaults = UserDefaults.standard
        let savedLean = defaults.object(forKey: "yt.lean")
        let model = AppModel.shared
        model.filter = .youtube
        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1280, height: 800),
                           styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environment(model))
        win.orderFront(nil)
        try? await Task.sleep(for: .seconds(2))
        let browser = YouTubeBrowser.shared

        func js(_ source: String) async -> [String: Any] {
            guard let web = browser.view else { return ["error": "no page"] }
            let raw = (try? await web.evaluateJavaScript("JSON.stringify(\(source))")) as? String ?? "{\"error\":\"unreadable\"}"
            return (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? ["error": "unreadable"]
        }
        let read = """
        (() => { const p = document.getElementById('movie_player'); const s = window.__frequencyYTDefaults;
          const c = document.querySelector('#cinematics, #cinematics-container, .ytp-cinematics');
          let on = null; try { on = !!p.isSubtitlesOn(); } catch (e) {}
          let tracks = -1; try { tracks = (p.getOption('captions', 'tracklist') || []).length; } catch (e) {}
          const v = document.querySelector('video');
          return { script: !!s, turnedOff: s ? s.turnedOff : -1, checks: s ? s.checks : -1, on: on, tracks: tracks,
                   style: !!document.getElementById('frequency-yt-defaults'), glow: c ? getComputedStyle(c).display : 'absent',
                   playing: !!v && !v.paused, time: v ? v.currentTime : -1 }; })()
        """

        for lean in [true, false] {
            let label = lean ? "lean_on" : "lean_off"
            defaults.set(lean, forKey: "yt.lean")
            browser.go(video)
            try? await Task.sleep(for: .seconds(9))
            let host = browser.view?.url?.host?.lowercased() ?? ""
            guard host == "youtube.com" || host.hasSuffix(".youtube.com") else {
                check("\(label)_reached_youtube", false, "landed on \(host.isEmpty ? "nothing" : host)")
                continue
            }
            // Start the video without sound (allowed for this check only).
            _ = try? await browser.view?.evaluateJavaScript(
                "(() => { const v = document.querySelector('video'); if (!v) return 0; v.muted = true; const p = v.play(); if (p && p.catch) p.catch(() => {}); return 1; })()")
            try? await Task.sleep(for: .seconds(4))
            var s = await js(read)
            check("\(label)_script_and_glow", s["script"] as? Bool == true && s["style"] as? Bool == true
                  && ["none", "absent"].contains(s["glow"] as? String ?? ""),
                  "script=\(s["script"] ?? "-") style=\(s["style"] ?? "-") glow=\(s["glow"] ?? "-") playing=\(s["playing"] ?? "-")")
            check("\(label)_captions_off_at_start", s["on"] as? Bool == false, "on=\(s["on"] ?? "-") tracks=\(s["tracks"] ?? "-")")

            // Captions come on without a click (what YouTube does from a remembered choice), and
            // the video carries on: they must be switched off again.
            let forced = await js("""
            (() => { const p = document.getElementById('movie_player'); let before = null, after = null;
              try { before = !!p.isSubtitlesOn(); (p.toggleSubtitlesOn || p.toggleSubtitles).call(p); after = !!p.isSubtitlesOn(); } catch (e) { return { error: String(e) }; }
              const v = document.querySelector('video'); try { v.pause(); v.play(); } catch (e) {}
              return { before: before, after: after }; })()
            """)
            try? await Task.sleep(for: .seconds(4))
            s = await js(read)
            let cameOn = forced["after"] as? Bool == true
            check("\(label)_captions_turned_back_off", cameOn && s["on"] as? Bool == false && (s["turnedOff"] as? Int ?? 0) >= 1,
                  "came_on=\(cameOn) on_now=\(s["on"] ?? "-") turned_off=\(s["turnedOff"] ?? "-") looks=\(s["checks"] ?? "-") error=\(forced["error"] ?? "-")")
            browser.pausePlayback()
        }

        if let savedLean { defaults.set(savedLean, forKey: "yt.lean") } else { defaults.removeObject(forKey: "yt.lean") }
        win.contentView = nil
        win.close()
        AppLog.write("check youtube-defaults: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }
}

/// Test app only: a real YouTube queue in a browser tab, then a real restart. Run in this order:
/// `--check-youtube-defaults --queue-make`, then `--check-youtube-defaults --queue-after`.
@MainActor
enum YouTubeQueueCheck {
    private static let first = "jNQXAC9IVRw"
    private static let added = ["dQw4w9WgXcQ", "9bZkp7q19f0", "kJQP7kiw5Fk", "OPf0YbXqDm0"]
    private static let noteKey = "check.ytQueueTab"
    private static var failures: [String] = []

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check youtube-defaults: \(ok ? "PASS" : "FAIL") queue_\(name) (\(detail))")
        if !ok { failures.append(name) }
    }

    private static func finish() {
        AppLog.write("check youtube-defaults: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }

    private static func window() -> NSWindow {
        for w in NSApp.windows {
            w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil)
            // Two main windows would show the same tab, and whichever draws last takes the page.
            if w.styleMask.contains(.titled) { w.contentView = NSView() }
        }
        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1280, height: 800),
                           styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environment(AppModel.shared))
        win.orderFront(nil)
        return win
    }

    /// The queue as YouTube's own list shows it: ids in order, `*` on the current one.
    private static func shown(_ tab: String) async -> String {
        guard let web = YouTubeBrowser.existing(tab)?.view else { return "no page" }
        return (try? await web.evaluateJavaScript("""
        [...document.querySelectorAll('ytd-playlist-panel-renderer#playlist ytd-playlist-panel-video-renderer')]
          .map(x => x.data.videoId + (x.selected ? '*' : '')).join(',')
        """)) as? String ?? "unreadable"
    }

    private static func waitFor(_ tab: String, _ want: String, seconds: Int = 30) async -> String {
        var now = ""
        for _ in 0..<(seconds * 2) {
            now = await shown(tab)
            if now == want { return now }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return now
    }

    private static func videoNow(_ tab: String) -> String {
        YouTubeQueue.video(in: YouTubeBrowser.existing(tab)?.view?.url?.absoluteString ?? "") ?? "-"
    }

    /// Lets the video run out by itself: the next one in the queue must start, not the same one again.
    private static func runOut(_ tab: String, next: String, _ name: String) async {
        let state = "(() => { const p = document.querySelector('#movie_player'), v = document.querySelector('video'); return 'player=' + p.getPlayerState() + ' at=' + Math.round(v.currentTime) + '/' + Math.round(v.duration) + ' ready=' + v.readyState + ' paused=' + v.paused + ' ad=' + p.classList.contains('ad-showing') + ' dialog=' + [...document.querySelectorAll('yt-confirm-dialog-renderer, .ytp-autonav-endscreen-upnext-container')].filter(x => x.offsetWidth).map(x => x.className).join() })()"
        let web = YouTubeBrowser.existing(tab)?.view
        // An ad can't be wound forward: wait for the video itself.
        for _ in 0..<70 where ((try? await web?.evaluateJavaScript("document.querySelector('#movie_player').classList.contains('ad-showing')")) as? Bool) == true {
            try? await Task.sleep(for: .seconds(1))
        }
        let before = (try? await web?.evaluateJavaScript(state)) as? String ?? "-"
        await run(tab, "const p = document.querySelector('#movie_player'); p.mute(); p.seekTo(p.getDuration() - 3, true); p.playVideo()")
        for _ in 0..<40 where videoNow(tab) != next { try? await Task.sleep(for: .milliseconds(500)) }
        check(name, videoNow(tab) == next, "video=\(videoNow(tab)) \(await shown(tab)) before[\(before)] after[\((try? await web?.evaluateJavaScript(state)) as? String ?? "-")]")
    }

    private static func run(_ tab: String, _ js: String) async {
        do { _ = try await YouTubeBrowser.existing(tab)?.view?.evaluateJavaScript("(() => { \(js); return 1; })()") }
        catch { AppLog.write("check youtube-defaults: queue script error \((error as NSError).userInfo["WKJavaScriptExceptionMessage"] ?? error)") }
    }

    static func make() async {
        let win = window()
        let model = BrowserModel.shared
        let tab = model.newTab(address: "https://www.youtube.com/watch?v=\(first)")
        AppModel.shared.filter = .webPage(tab)
        UserDefaults.standard.set(tab, forKey: noteKey)
        let player = YouTubeBrowser.existing(tab)
        for _ in 0..<60 where !((try? await player?.view?.evaluateJavaScript(
            "!!(window.__frequencyQueue && document.querySelector('ytd-watch-flexy')?.data && document.querySelector('#movie_player')?.getVideoData?.().video_id)")) as? Bool ?? false) {
            try? await Task.sleep(for: .milliseconds(500))
        }
        // The same restore step adds the videos: first one watched before this one, then three to come.
        let later = added.dropFirst().map { "'" + $0 + "'" }.joined(separator: ",")
        await run(tab, "window.__frequencyQueue.restore('\(first)', ['\(added[0])'], [\(later)])")
        let start = "\(added[0]),\(first)*,\(added[1]),\(added[2]),\(added[3])"
        check("made_in_order", await waitFor(tab, start) == start, await shown(tab))
        try? await Task.sleep(for: .seconds(1))
        check("remembered", player?.savedQueue == YouTubeQueue(ids: [added[0], first, added[1], added[2], added[3]], current: 1), "\(player?.savedQueue as Any)")

        // Next video, then ⌘R.
        await run(tab, "document.querySelector('.ytp-next-button').click()")
        let moved = "\(added[0]),\(first),\(added[1])*,\(added[2]),\(added[3])"
        check("next", await waitFor(tab, moved, seconds: 12) == moved, await shown(tab))
        try? await Task.sleep(for: .seconds(1))
        check("next_remembered", player?.savedQueue?.current == 2, "\(player?.savedQueue?.current ?? -1)")
        if CommandLine.arguments.contains("--control") {   // the same step on a queue that was never restored
            try? await Task.sleep(for: .seconds(4))
            await runOut(tab, next: added[2], "control_plays_on")
            win.orderOut(nil); finish(); return
        }
        await run(tab, "window.__old = 1")
        player?.reload()
        try? await Task.sleep(for: .seconds(2))
        check("back_after_reload", await waitFor(tab, moved) == moved, await shown(tab))
        let old = (try? await player?.view?.evaluateJavaScript("window.__old === 1")) as? Bool ?? true
        check("really_reloaded", !old, "old page=\(old)")
        // The small player on the home page keeps the queue; it must not look like a cleared one.
        if CommandLine.arguments.contains("--mini") {
            await run(tab, "document.querySelector('a#logo').click()")
            try? await Task.sleep(for: .seconds(6))
            check("kept_in_small_player", player?.savedQueue?.ids.count == 5, "videos=\(player?.savedQueue?.ids.count ?? 0) path=\(player?.view?.url?.path ?? "-")")
        }
        win.orderOut(nil)
        finish()   // quits the app for real: `--queue-after` is the other side of the restart
    }

    /// `--layout`: watch pages with and without a queue, wide and normal player, at many window widths.
    /// Nothing may start left of the page's edge, reach past its right edge, make it scroll sideways,
    /// or slide under the queue. The first video is cinema-shaped (2.4:1), the second 16:9.
    static func layout() async {
        let win = window()
        let measure = """
        (() => {
          const flexy = document.querySelector('ytd-watch-flexy'), wide = document.documentElement.clientWidth;
          const box = (q) => { const e = flexy.querySelector(q); if (!e || !e.offsetWidth) return null; const r = e.getBoundingClientRect();
            return { q: q, l: Math.round(r.left + scrollX), r: Math.round(r.right + scrollX), min: getComputedStyle(e).minWidth }; };
          const boxes = ['#columns', '#primary', '#below', '#movie_player', '#secondary', 'ytd-playlist-panel-renderer#playlist'].map(box).filter(Boolean);
          const over = document.documentElement.scrollWidth - wide, theater = flexy.hasAttribute('theater');
          const video = boxes.find(b => b.q === '#movie_player'), side = boxes.find(b => b.q === '#secondary');
          const under = !!(video && side && !theater && flexy.hasAttribute('is-two-columns_') && video.r > side.l + 1);
          const ok = !!video && over <= 1 && !under && boxes.every(b => b.l >= -1 && b.r <= wide + 1);
          return JSON.stringify({ ok: ok, wide: wide, over: over, under: under, theater: theater, cinema: flexy.hasAttribute('is-extra-wide-video_'),
            queue: boxes.some(b => b.q.includes('playlist')), boxes: boxes.map(b => Object.values(b).join(' ')) });
        })()
        """
        let widths: [CGFloat] = [1470, 1263, 1170, 1050, 1200, 1700]
        var opened: [String] = []
        for (video, cinema) in [("M6UNAHx3mtQ", true), ("dQw4w9WgXcQ", false)] {
            let tab = BrowserModel.shared.newTab(address: "https://www.youtube.com/watch?v=\(video)")
            opened.append(tab)
            AppModel.shared.filter = .webPage(tab)
            let player = YouTubeBrowser.existing(tab)
            for _ in 0..<60 where !((try? await player?.view?.evaluateJavaScript(
                "!!(window.__frequencyQueue && document.querySelector('ytd-watch-flexy')?.data && document.querySelector('#movie_player')?.getVideoData?.().video_id)")) as? Bool ?? false) {
                try? await Task.sleep(for: .milliseconds(500))
            }
            await run(tab, "document.querySelector('#movie_player').mute()")
            for queue in cinema ? [false, true] : [true] {
                if queue {
                    await run(tab, "window.__frequencyQueue.restore('\(video)', ['\(added[1])'], ['\(added[2])', '\(added[3])'])")
                    try? await Task.sleep(for: .seconds(3))
                }
                for theater in [false, true] {
                    await run(tab, "if (document.querySelector('ytd-watch-flexy').hasAttribute('theater') !== \(theater)) document.querySelector('.ytp-size-button').click()")
                    for width in widths {
                        win.setContentSize(NSSize(width: width, height: 900))
                        // YouTube re-lays the page a moment after a resize; look until two looks in a row agree.
                        try? await Task.sleep(for: .milliseconds(700))
                        var raw = "", last = "", right = false, read: [String: Any] = [:]
                        for _ in 0..<8 {
                            raw = (try? await player?.view?.evaluateJavaScript(measure)) as? String ?? "unreadable"
                            read = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
                            right = read["ok"] as? Bool == true && read["theater"] as? Bool == theater
                                && read["queue"] as? Bool == queue && read["cinema"] as? Bool == cinema
                            if right, raw == last { break }
                            last = raw
                            try? await Task.sleep(for: .milliseconds(300))
                        }
                        check("layout_\(cinema ? "cinema" : "16x9")_\(queue ? "queue" : "plain")_\(theater ? "wide" : "normal")_\(Int(width))", right,
                              "page=\(read["wide"] ?? "-") over=\(read["over"] ?? "-") under=\(read["under"] ?? "-") queue=\(read["queue"] ?? "-") theater=\(read["theater"] ?? "-") cinema=\(read["cinema"] ?? "-") on_screen=\(AppModel.shared.filter == .webPage(tab))")
                        if !right {
                            AppLog.write("check youtube-defaults: queue_boxes \((read["boxes"] as? [String])?.joined(separator: " | ") ?? raw)")
                            let view = player?.view
                            let drawn = (try? await view?.callAsyncJavaScript("return await Promise.race([new Promise(r => requestAnimationFrame(() => r('yes'))), new Promise(r => setTimeout(() => r('no'), 1000))]) + ', hidden=' + document.hidden + ', inner=' + innerWidth + ', queue=' + !!document.querySelector('ytd-playlist-panel-renderer#playlist')?.data", contentWorld: .page)) as? String
                            AppLog.write("check youtube-defaults: queue_page draws=\(drawn ?? "unreadable") view=\(Int(view?.frame.width ?? 0)) in_window=\(view?.window === win) other=\(view?.window.map { "\(type(of: $0)) \($0.title)" } ?? "none") covered=\(!win.occlusionState.contains(.visible))")
                        }
                    }
                }
            }
        }
        for tab in opened { BrowserModel.shared.close(tab) }   // at the end: closing one picks another tab to show
        win.orderOut(nil)
        finish()
    }

    static func after() async {
        let win = window()
        let tab = UserDefaults.standard.string(forKey: noteKey) ?? ""
        let there = BrowserModel.shared.tabs.contains { $0.id == tab }
        check("tab_restored", there, "address=\(BrowserModel.shared.tabs.first { $0.id == tab }?.address.prefix(60) ?? "-")")
        if there {
            AppModel.shared.filter = .webPage(tab)
            let want = "\(added[0]),\(first),\(added[1])*,\(added[2]),\(added[3])"
            check("back_after_restart", await waitFor(tab, want) == want, await shown(tab))
            check("no_card", YouTubeBrowser.existing(tab)?.queueProblem == nil, "\(YouTubeBrowser.existing(tab)?.queueProblem ?? "none")")
            // The list is YouTube's real queue: Next follows it, and Clear ends it for good.
            // The list is back before the player has loaded its video; a person presses Next once it plays.
            for _ in 0..<40 where ((try? await YouTubeBrowser.existing(tab)?.view?.evaluateJavaScript("(document.querySelector('video')?.readyState || 0) > 2")) as? Bool) != true {
                try? await Task.sleep(for: .milliseconds(250))
            }
            await run(tab, "document.querySelector('.ytp-next-button').click()")
            let next = "\(added[0]),\(first),\(added[1]),\(added[2])*,\(added[3])"
            // Looked at once it has settled: the right row for a moment is not enough.
            try? await Task.sleep(for: .seconds(5))
            check("next_after_restart", await waitFor(tab, next, seconds: 4) == next, "\(await shown(tab)) video=\(videoNow(tab))")
            // The video runs out by itself: the next one in the queue must start, not the same one again.
            await runOut(tab, next: added[3], "plays_on_by_itself")
            try? await Task.sleep(for: .seconds(4))
            await run(tab, """
            const app = document.querySelector('ytd-app');
            const c = document.querySelector('ytd-playlist-panel-renderer#playlist').data.menu.menuRenderer.topLevelButtons[0].buttonRenderer.command;
            app.dispatchEvent(new CustomEvent('yt-action', { bubbles: true, composed: true, detail: { actionName: 'yt-service-request', returnValue: [], args: [app, c], optionalAction: false } }))
            """)
            try? await Task.sleep(for: .seconds(3))
            check("cleared_is_forgotten", YouTubeBrowser.existing(tab)?.savedQueue == nil, "\(YouTubeBrowser.existing(tab)?.savedQueue?.ids.count ?? 0)")
            BrowserModel.shared.close(tab)
        }
        UserDefaults.standard.removeObject(forKey: noteKey)
        win.orderOut(nil)
        finish()
    }
}
