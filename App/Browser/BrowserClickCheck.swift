import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-meta-click`): loads a small local page in a real Frequency page view,
/// then clicks a link the way ⌘-click and an ordinary click do. ⌘-click must open a new page in
/// the background (without switching away from the active tab or filter); an ordinary click must not.
/// The window is parked far off every screen and nothing is fetched from the internet.
@MainActor
enum BrowserClickCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-meta-click") else { return }
        Task { await run() }
    }

    private static func run() async {
        let page = """
            <!doctype html><meta charset="utf-8">
            <a id="plain" href="#somewhere">plain link</a><br>
            <a id="meta" href="http://127.0.0.1:9/other">command link</a><br>
            <a id="yt" href="https://www.youtube.com/watch?v=dQw4w9WgXcQ">youtube link</a><br>
            <iframe id="subframe" srcdoc="<a id='frameLink' href='http://127.0.0.1:9/frame'>frame link</a>"></iframe>
            """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("meta-click-check.html")
        do {
            try page.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            AppLog.write("check meta click: FAILED to write the test page — \(error.localizedDescription)")
            return
        }

        let browser = BrowserModel.shared
        let previousFilter = AppModel.shared.filter
        let before = browser.tabs.map(\.id)
        let id = browser.newTab(address: file.absoluteURL.absoluteString)
        guard !id.isEmpty else {
            AppLog.write("check meta click: FAILED to open a page")
            return
        }
        AppModel.shared.filter = .webPage(id)

        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 900, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BrowserPane(tabID: id).environment(AppModel.shared))
        window.orderFront(nil)

        // Wait for the local page to finish loading.
        var loaded = false
        for _ in 0..<80 {
            if let w = browser.view(for: id), !w.isLoading, w.url != nil {
                loaded = true
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        AppLog.write("check meta click: page_loaded=\(loaded) view=\(browser.view(for: id) != nil)")
        guard loaded, let web = browser.view(for: id) else {
            AppLog.write("check meta click: FAILED to load the test page")
            for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
            AppModel.shared.filter = previousFilter
            window.contentView = nil
            window.close()
            return
        }

        // An ordinary click must not open a page.
        let countBeforePlain = browser.tabs.count
        _ = await js(web, "document.getElementById('plain').click()")
        try? await Task.sleep(for: .milliseconds(700))
        AppLog.write("check meta click: plain_click_opened=\(browser.tabs.count - countBeforePlain) "
                     + "(expected 0)")

        // A ⌘-click must open the link as a new background Frequency page without switching away.
        let countBeforeMeta = browser.tabs.count
        let activeBeforeMeta = browser.activeID
        let filterBeforeMeta = AppModel.shared.filter
        _ = await js(web, """
            document.getElementById('meta').dispatchEvent(
              new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: true, button: 0}))
            """)
        try? await Task.sleep(for: .milliseconds(1200))
        let opened = browser.tabs.filter { !before.contains($0.id) && $0.id != id }
        let stayedOnOriginalTab = browser.activeID == activeBeforeMeta && AppModel.shared.filter == filterBeforeMeta
        AppLog.write("check meta click: meta_click_opened=\(browser.tabs.count - countBeforeMeta) "
                     + "(expected 1) stayed_in_background=\(stayedOnOriginalTab) (expected true) "
                     + "unloaded=\(opened.first?.unloaded == true) address=\(opened.first?.address ?? "-")")

        // A ⌘-click inside an iframe must also open in the background.
        let countBeforeFrame = browser.tabs.count
        _ = await js(web, """
            document.getElementById('subframe').contentDocument.getElementById('frameLink').dispatchEvent(
              new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: true, button: 0}))
            """)
        try? await Task.sleep(for: .milliseconds(1000))
        let stayedAfterFrame = browser.activeID == activeBeforeMeta && AppModel.shared.filter == filterBeforeMeta
        AppLog.write("check meta click: iframe_click_opened=\(browser.tabs.count - countBeforeFrame) "
                     + "(expected 1) stayed_in_background=\(stayedAfterFrame)")

        // A ⌘-clicked YouTube link must open unloaded in the background without starting a player.
        let countBeforeYT = browser.tabs.count
        _ = await js(web, """
            document.getElementById('yt').dispatchEvent(
              new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: true, button: 0}))
            """)
        try? await Task.sleep(for: .milliseconds(1000))
        let ytTab = browser.tabs.last
        let ytStayed = browser.activeID == activeBeforeMeta && AppModel.shared.filter == filterBeforeMeta
        let ytUnloaded = ytTab.map { $0.leanTube && $0.unloaded && YouTubeBrowser.existing($0.id) == nil } ?? false
        AppLog.write("check meta click: yt_click_opened=\(browser.tabs.count - countBeforeYT) "
                     + "(expected 1) stayed_in_background=\(ytStayed) yt_unloaded=\(ytUnloaded)")

        // Tidy up: the check leaves no page, changed filter, or window behind.
        for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
        AppModel.shared.filter = previousFilter
        window.contentView = nil
        window.close()
        AppLog.write("check meta click: done")
    }

    private static func js(_ web: WKWebView, _ source: String) async -> Any? {
        await withCheckedContinuation { cont in
            web.evaluateJavaScript(source) { value, error in
                if let error { AppLog.write("check meta click: script error — \(error.localizedDescription)") }
                cont.resume(returning: value)
            }
        }
    }
}
