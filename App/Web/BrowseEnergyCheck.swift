import AppKit
import WebKit

/// Test app only (`--check-browse-energy`): watches YouTube the way a person does, in the real main window made see-through
/// and click-through, and writes down what each thing costs (joules) and how long you would wait for it.
/// `--spree` instead goes through heavy tabs without a rest for four minutes, more than enough for macOS to list the app, and
/// says the most energy any two minutes took. Compare `--energy-budget` (as in the real app) with nothing (always full speed).
@MainActor
enum BrowseEnergyCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID), CommandLine.arguments.contains("--check-browse-energy") else { return }
        Task { await run() }
    }

    private static func value(_ flag: String) -> String? {
        CommandLine.arguments.first { $0.hasPrefix(flag + "=") }.map { String($0.dropFirst(flag.count + 1)) }
    }

    /// Your own windows may cover the check's. Its pages must not think nobody sees them.
    private static func seenEvenIfCovered(_ web: WKWebView) {
        let sel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        guard web.responds(to: sel) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: sel), to: Setter.self)(web, sel, false)
    }

    private static func run() async {
        let model = AppModel.shared
        NotifyStatus.shared.styleCardDismissed = true
        let browser = BrowserModel.shared
        for _ in 0..<200 where NSApp.windows.first(where: { $0.contentView != nil && $0.canBecomeMain }) == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for w in NSApp.windows { w.alphaValue = 0; w.ignoresMouseEvents = true; w.hasShadow = false }
        guard let win = NSApp.windows.first(where: { $0.contentView != nil && $0.canBecomeMain }) else {
            AppLog.write("check browse-energy: FAIL no window"); AppLog.write("check browse-energy: done"); NSApp.terminate(nil); return
        }
        win.setFrame(NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900), display: true)
        win.orderFrontRegardless()
        let before = Set(browser.tabs.map(\.id))
        let other = browser.newTab(address: "https://example.com/")
        let tab = browser.newTab()
        try? await Task.sleep(for: .seconds(4))

        func page() -> WKWebView? { browser.view(for: tab) ?? YouTubeBrowser.existing(tab)?.view }
        func js(_ s: String) async -> Any? { try? await page()?.evaluateJavaScript(s) }
        func prepare() {
            if let web = page() { seenEvenIfCovered(web) }
        }
        /// Runs one thing, says when `ready` came true, and counts the energy of `seconds` in all.
        func measure(_ name: String, _ seconds: Double, ready: String, _ act: () async -> Void) async {
            let from = Date(), j = EnergyMeter.joules() ?? -1
            await act()
            var wait = -1.0
            while Date().timeIntervalSince(from) < seconds {
                prepare()
                if wait < 0, await js(ready) as? Bool == true { wait = Date().timeIntervalSince(from) }
                try? await Task.sleep(for: .milliseconds(wait < 0 ? 60 : 250))
            }
            let took = Date().timeIntervalSince(from), used = (EnergyMeter.joules() ?? -1) - j
            AppLog.write(String(format: "check browse-energy: %@ %.1f J in %.0f s = %.0f, ready after %.2f s", name, used, took, used / took * 1000, wait))
        }
        if CommandLine.arguments.contains("--spree") {
            await spree(other)
            for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
            AppLog.write("check browse-energy: done")
            NSApp.terminate(nil)
            return
        }
        let playing = "(() => { const v = [...document.querySelectorAll('video')].find(v => !v.paused && v.readyState > 2 && v.currentTime > 0.05); return !!v && !document.hidden })()"
        model.filter = .webPage(tab)
        browser.focus(tab)
        await measure("open video", 12, ready: playing) { browser.go(tab, value("--video") ?? "https://www.youtube.com/watch?v=aqz-KE-bpKQ") }
        _ = await js("document.querySelectorAll('video').forEach(v => { v.muted = true; v.play() }); 1")
        await measure("calm video", 10, ready: playing) {}
        for n in 1...3 {
            await measure("leave tab \(n)", 4, ready: "true") { model.filter = .webPage(other); browser.focus(other) }
            await measure("back to tab \(n)", 4, ready: "!document.hidden") { model.filter = .webPage(tab); browser.focus(tab) }
        }
        await measure("open shorts", 10, ready: playing) { browser.go(tab, "https://www.youtube.com/shorts") }
        for n in 1...4 {
            _ = await js("window.__was = location.href; 1")
            await measure("next short \(n)", 5, ready: "location.href !== window.__was && " + playing) {
                _ = await js("document.querySelector('#navigation-button-down button, #navigation-button-down')?.click(); document.querySelectorAll('video').forEach(v => v.muted = true); 1")
            }
        }
        AppLog.write("check browse-energy: page \(await js("location.pathname + ' videos=' + document.querySelectorAll('video').length") ?? "none")")
        for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
        AppLog.write("check browse-energy: done")
        NSApp.terminate(nil)
    }

    /// Like the afternoon of 1 Jan 2027: a video playing, tab after tab, and pages loaded again and again.
    private static func spree(_ video: String) async {
        let model = AppModel.shared, browser = BrowserModel.shared
        let sites = (value("--sites") ?? "https://www.theverge.com/,https://edition.cnn.com/,https://www.apple.com/").components(separatedBy: ",")
        let tabs = sites.map { browser.newTab(address: $0) }
        func view(_ id: String) -> WKWebView? { browser.view(for: id) ?? YouTubeBrowser.existing(id)?.view }
        func show(_ id: String) { model.filter = .webPage(id); browser.focus(id) }
        /// Seconds until the page on screen has run what came before and answers `js` with yes. 15 at most.
        func wait(_ id: String, _ js: String) async -> Double {
            let from = Date()
            while Date().timeIntervalSince(from) < 15 {
                if let v = view(id) { seenEvenIfCovered(v) }
                if let v = view(id), await (try? v.evaluateJavaScript(js)) as? Bool == true { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let took = Date().timeIntervalSince(from)
            if took > 5 { AppLog.write(String(format: "check browse-energy: waited %.0f s for %@", took, view(id)?.url?.host ?? "a page that is gone")) }
            return took
        }
        var samples: [(at: Date, joules: Double)] = []
        let meter = Task { @MainActor in
            while !Task.isCancelled { samples.append((Date(), EnergyMeter.joules() ?? 0)); try? await Task.sleep(for: .seconds(1)) }
        }
        var switches: [Double] = [], loads: [Double] = []
        show(video)
        browser.go(video, value("--video") ?? "https://www.youtube.com/watch?v=aqz-KE-bpKQ")
        _ = await wait(video, "document.querySelector('video')?.readyState > 2")
        _ = try? await view(video)?.evaluateJavaScript("document.querySelectorAll('video').forEach(v => { v.muted = true; v.play() }); 1")
        /// Joules so far of the app itself, the process that draws for every page, and the one that downloads for them.
        func parts() -> [Double] {
            let store = view(video)?.configuration.websiteDataStore
            func pid(_ o: NSObject?, _ key: String) -> pid_t { o?.responds(to: NSSelectorFromString(key)) == true ? (o?.value(forKey: key) as? NSNumber)?.int32Value ?? 0 : 0 }
            let ids = [getpid(), pid(view(video), "_gpuProcessIdentifier"), pid(store, "_networkProcessIdentifier")]
            return ids.map { $0 > 0 ? EnergyMeter.joules(of: $0) : 0 } + [EnergyMeter.joules() ?? 0]
        }
        let start = parts()
        let began = Date(), long = Double(value("--seconds") ?? "") ?? 240, pause = Double(value("--pause") ?? "") ?? 3
        var n = 0
        while Date().timeIntervalSince(began) < long, n < Int(value("--rounds") ?? "") ?? .max {
            for id in tabs + [video] {
                show(id)
                switches.append(await wait(id, "!document.hidden"))
                try? await Task.sleep(for: .seconds(pause / 3))
                if id != video, let v = view(id) {
                    _ = try? await v.evaluateJavaScript("window.__old = 1; 1")
                    browser.reload(id)
                    loads.append(await wait(id, "!window.__old && document.readyState !== 'loading' && document.body && document.body.innerText.length > 200"))
                }
                try? await Task.sleep(for: .seconds(pause))
            }
            n += 1
            let first = samples.last { $0.at.timeIntervalSinceNow <= -120 } ?? samples[0]
            AppLog.write(String(format: "check browse-energy: round %d at %.0f s, %.0f J in the last two minutes, macOS's own score %.0f", n,
                                Date().timeIntervalSince(began), (samples.last?.joules ?? 0) - first.joules, EnergyScore.now(AppHome.bundleID) ?? -1))
        }
        let quality = (try? await view(video)?.evaluateJavaScript("(() => { const v = document.querySelector('video'), q = v.getVideoPlaybackQuality(); return q.droppedVideoFrames + ' of ' + q.totalVideoFrames + ' frames dropped, paused=' + v.paused })()")) as? String
        meter.cancel()
        let used = zip(parts(), start).map { $0 - $1 }
        AppLog.write(String(format: "check browse-energy: %d rounds in %.0f s: of %.0f J the app took %.0f, drawing %.0f, downloading %.0f, pages and the rest %.0f", n, Date().timeIntervalSince(began), used[3], used[0], used[1], used[2], used[3] - used[0] - used[1] - used[2]))
        AppLog.write("check browse-energy: \(EnergyBudget.shared.summary)")
        var most = 0.0
        for (i, a) in samples.enumerated() {
            if let b = samples[i...].last(where: { $0.at.timeIntervalSince(a.at) <= 120.5 }) { most = max(most, b.joules - a.joules) }
        }
        func middle(_ v: [Double]) -> Double { v.isEmpty ? -1 : v.sorted()[v.count / 2] }
        AppLog.write(String(format: "check browse-energy: %@ most in two minutes %.0f J (macOS lists an app at %.0f)", most < EnergyForecast.limit ? "ok" : "OVER", most, EnergyForecast.limit))
        AppLog.write(String(format: "check browse-energy: tab switch %.2f s (slowest %.2f), reload %.2f s (slowest %.2f), %d switches, %d reloads; video %@",
                            middle(switches), switches.max() ?? -1, middle(loads), loads.max() ?? -1, switches.count, loads.count, quality ?? "gone"))
    }
}
