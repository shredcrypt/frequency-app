import AppKit
import WebKit
import XCTest

/// Why a video sat frozen however often you clicked play. Checked with real (synthesized) mouse
/// clicks in an off-screen window:
/// - WebKit's click-to-play rule is NOT the cause: it keeps counting your click through a fetch and
///   a pause, so X-style players that fetch first and play later still start.
/// - The cause is the media lock (`setAllMediaPlaybackSuspended(true)`): while it is on, WebKit
///   refuses every play, even a real click. `FrequencyWebView` now only locks pages that are off
///   screen, and any click, key, or return to a window lifts it.
@MainActor
final class ClickToPlayTests: XCTestCase {
    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: ((Error?) -> Void)?
        var autoplay: Int?
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     preferences: WKWebpagePreferences,
                     decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
            let sel = NSSelectorFromString("_setAutoplayPolicy:")
            if let autoplay, preferences.responds(to: sel) {
                typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
                unsafeBitCast(preferences.method(for: sel), to: Setter.self)(preferences, sel, autoplay)
            }
            decisionHandler(.allow, preferences)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?(nil) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done?(error) }
    }

    /// How the browser page is set up (both are what the browser uses today).
    enum Setup {
        /// X: click-for-everything, plus "quiet videos may start".
        case x
        /// Every other site: click-for-everything.
        case other
    }

    /// What the page's player does when its button is clicked.
    enum Player: String {
        case now = "v.play()"
        case afterFetch = "fetch(URL.createObjectURL(new Blob(['stream']))).then(r => r.text()).then(() => new Promise(r => setTimeout(r, 300))).then(() => v.play())"
        case afterOneAndHalfSeconds = "setTimeout(() => v.play(), 1500)"
    }

    private func makePage(_ setup: Setup, player: Player?, autoplayAttr: String = "",
                          muted: Bool = false, ours: Bool = false) async throws -> (WKWebView, NSWindow, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("click-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(base64Encoded: PlaybackPolicyTests.video)!.write(to: dir.appendingPathComponent("tiny.mp4"))
        let onClick = player.map { "b.onclick = () => { const p = \($0.rawValue); if (p && p.catch) p.catch(e => { window.__err = e.name; }); };" } ?? ""
        try """
        <!doctype html><meta charset="utf-8">
        <style>body{margin:0}#b{position:fixed;left:0;top:0;width:320px;height:240px}</style>
        <button id="b">play</button>
        <video id="v" loop playsinline preload="auto" \(autoplayAttr) \(muted ? "muted" : "") src="tiny.mp4"></video>
        <script>
          const v = document.getElementById('v');
          const b = document.getElementById('b');
          \(onClick)
        </script>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let config = WKWebViewConfiguration()
        let loaded = Loaded()
        switch setup {
        case .x:
            config.mediaTypesRequiringUserActionForPlayback = .all
            loaded.autoplay = 2
        case .other:
            config.mediaTypesRequiringUserActionForPlayback = .all
        }
        let frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        let web = ours ? MediaLockWebView(frame: frame, configuration: config) : WKWebView(frame: frame, configuration: config)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        web.navigationDelegate = loaded
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            loaded.done = { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
            web.loadFileURL(dir.appendingPathComponent("index.html"), allowingReadAccessTo: dir)
        }
        objc_setAssociatedObject(web, "loaded", loaded, .OBJC_ASSOCIATION_RETAIN)
        return (web, window, dir)
    }

    /// A real mouse click in the middle of the page, the same events a trackpad sends.
    private func click(_ web: WKWebView, in window: NSWindow) async {
        let point = NSPoint(x: 160, y: 120)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            if type == .leftMouseDown { web.mouseDown(with: e) } else { web.mouseUp(with: e) }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    private struct State { var paused: Bool; var time: Double; var muted: Bool; var err: String? }

    private func read(_ web: WKWebView, after seconds: Double) async -> State {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let js = "JSON.stringify({paused: v.paused, time: v.currentTime, muted: v.muted, err: window.__err || null})"
        guard let raw = try? await web.evaluateJavaScript(js) as? String,
              let data = raw.data(using: .utf8),
              let p = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return State(paused: true, time: 0, muted: false, err: "unreadable")
        }
        return State(paused: p["paused"] as? Bool ?? true, time: p["time"] as? Double ?? 0,
                     muted: p["muted"] as? Bool ?? false, err: p["err"] as? String)
    }

    /// Waits until the video can play, so a busy machine doesn't turn "not loaded yet" into "refused".
    private func waitUntilReady(_ web: WKWebView) async {
        for _ in 0..<50 {
            if let ready = try? await web.evaluateJavaScript("v.readyState") as? Int, ready >= 2 { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Reads until the picture moves (or a few seconds pass), so a slow start isn't a false failure.
    private func readUntilMoving(_ web: WKWebView, first: Double) async -> State {
        var s = await read(web, after: first)
        for _ in 0..<12 where s.paused == false && s.time == 0 { s = await read(web, after: 0.25) }
        return s
    }

    private func run(_ setup: Setup, _ player: Player) async throws -> State {
        let (web, window, dir) = try await makePage(setup, player: player)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        await waitUntilReady(web)
        await click(web, in: window)
        return await readUntilMoving(web, first: player == .afterOneAndHalfSeconds ? 2.4 : 1.2)
    }

    // MARK: the click-to-play rule is not what freezes videos

    func testAClickStartsEveryKindOfPlayer() async throws {
        for setup in [Setup.x, .other] {
            for player in [Player.now, .afterFetch, .afterOneAndHalfSeconds] {
                let s = try await run(setup, player)
                XCTAssertFalse(s.paused, "\(setup) \(player): the click must start the video")
                XCTAssertGreaterThan(s.time, 0, "\(setup) \(player): the picture must move")
                XCTAssertFalse(s.muted, "\(setup) \(player): sound must be on after a click")
            }
        }
    }

    func testSoundNeverStartsWithoutAClick() async throws {
        let (web, window, dir) = try await makePage(.other, player: nil, autoplayAttr: "autoplay")
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let s = await read(web, after: 1.0)
        XCTAssertTrue(s.paused, "a video with sound must wait for a click")
    }

    // MARK: the media lock is

    func testALockedPageRefusesEvenARealClick() async throws {
        let (web, window, dir) = try await makePage(.x, player: .now)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        await waitUntilReady(web)
        await web.setAllMediaPlaybackSuspended(true)
        await click(web, in: window)
        let stuck = await read(web, after: 0.8)
        XCTAssertTrue(stuck.paused, "while locked, a real click cannot start the video (the frozen video)")
        XCTAssertEqual(stuck.err, "NotAllowedError")

        await web.setAllMediaPlaybackSuspended(false)
        await click(web, in: window)
        let freed = await readUntilMoving(web, first: 0.8)
        XCTAssertFalse(freed.paused, "once unlocked, the same click starts the video")
        XCTAssertGreaterThan(freed.time, 0)
    }

    /// Locks twice, unlocks once, then clicks: what one tab switch did.
    private func lockTwiceUnlockOnceClick(ours: Bool) async throws -> State {
        let (web, window, dir) = try await makePage(.x, player: .now, ours: ours)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        await waitUntilReady(web)
        await web.setAllMediaPlaybackSuspended(true)
        await web.setAllMediaPlaybackSuspended(true)
        await web.setAllMediaPlaybackSuspended(false)
        await click(web, in: window)
        return await readUntilMoving(web, first: 0.8)
    }

    /// The root cause: WebKit counts locks. If Apple ever changes this, this test says so.
    func testWebKitCountsLocksSoOneUnlockLeavesThePageFrozen() async throws {
        let s = try await lockTwiceUnlockOnceClick(ours: false)
        XCTAssertTrue(s.paused)
        XCTAssertEqual(s.err, "NotAllowedError")
    }

    func testOurPagesNeedOnlyOneUnlockHoweverOftenTheyWereLocked() async throws {
        let s = try await lockTwiceUnlockOnceClick(ours: true)
        XCTAssertFalse(s.paused, "one unlock must be enough")
        XCTAssertGreaterThan(s.time, 0)
    }

    func testOurFlagIsAlwaysTheTruth() async throws {
        let (web, window, dir) = try await makePage(.x, player: .now, ours: true)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let page = try XCTUnwrap(web as? MediaLockWebView)
        await waitUntilReady(web)
        for on in [false, true, true, true, false, false, true, false] {
            await web.setAllMediaPlaybackSuspended(on)
            XCTAssertEqual(page.mediaLocked, on)
        }
        await click(web, in: window)
        let s = await readUntilMoving(web, first: 0.8)
        XCTAssertFalse(s.paused, "unlocked by our flag must mean playable in WebKit")
    }
}
