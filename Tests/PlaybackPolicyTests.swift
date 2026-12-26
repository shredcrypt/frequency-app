import AppKit
import WebKit
import XCTest

/// The browser used to require a click for every kind of media. On X and Reddit the player asks
/// WebKit to play from its own click handler, and WebKit refused it, so the video stayed frozen
/// even though the timeline showed frames. These checks prove which WebKit setting lets a quiet
/// video start while still keeping sound behind a click.
@MainActor
final class PlaybackPolicyTests: XCTestCase {
    /// One second of silent H.264 in a 64×64 frame, small enough to keep in the test itself.
    static let video = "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"

    private final class Loaded: NSObject, WKNavigationDelegate {
        /// nil until the page has loaded or failed.
        var result: Result<Void, Error>?
        /// The private `_setAutoplayPolicy:` value. Offered to every frame by default, as the
        /// browser does: a player like Reddit's lives in an iframe.
        var autoplay: Int?
        /// When true, only the top page is given the choice.
        var mainFrameOnly = false
        var finished: [String] = []

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     preferences: WKWebpagePreferences,
                     decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
            // The same private switch the browser sets per page (see BrowserModel.applyAutoplay).
            let sel = NSSelectorFromString("_setAutoplayPolicy:")
            let wanted = !mainFrameOnly || action.targetFrame?.isMainFrame == true
            if let autoplay, wanted, preferences.responds(to: sel) {
                typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
                unsafeBitCast(preferences.method(for: sel), to: Setter.self)(preferences, sel, autoplay)
            }
            decisionHandler(.allow, preferences)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finished.append(webView.url?.lastPathComponent ?? "")
            result = .success(())
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { result = .failure(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { result = .failure(error) }
    }

    private struct NeverLoaded: Error {}

    /// A page that never loads fails the test after two tries of 10 seconds, instead of waiting forever. macOS 27.3
    /// opens at most 63 pages in one test process: to repeat these tests more than 8 times, start a new process each time.
    private func load(_ page: URL, in web: WKWebView, _ loaded: Loaded, _ dir: URL) async throws {
        for _ in 0..<2 {
            loaded.result = nil
            web.loadFileURL(page, allowingReadAccessTo: dir)
            for _ in 0..<200 {
                if let result = loaded.result { return try result.get() }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        throw NeverLoaded()
    }

    /// The window sits off screen so a test never takes the screen, and macOS 27.3 refuses to start sound
    /// on a page it counts as hidden, whatever the page is allowed to do. With WebKit's own switch the page
    /// counts as visible, like the tab a person is looking at, so only the rule under test decides.
    private func countAsVisible(_ web: WKWebView) throws {
        let sel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        try XCTSkipUnless(web.responds(to: sel), "this macOS has no switch to make an off-screen page count as visible")
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(web.method(for: sel), to: Setter.self)(web, sel, false)
    }

    private struct Playing {
        var paused: Bool
        var time: Double
    }

    /// A real file, not a data: URL — WebKit refuses to load media from a data: URL, so a test
    /// built that way reports "blocked" for the wrong reason.
    private func makePage(muted: Bool, policy: WKAudiovisualMediaTypes) async throws -> (WKWebView, NSWindow, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("playback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(base64Encoded: Self.video)!.write(to: dir.appendingPathComponent("tiny.mp4"))
        let page = dir.appendingPathComponent("index.html")
        let mute = muted ? "muted" : ""
        try """
        <!doctype html><meta charset="utf-8">
        <video id="v" autoplay \(mute) playsinline preload="auto" src="tiny.mp4"></video>
        """.write(to: page, atomically: true, encoding: .utf8)

        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = policy
        let web = WKWebView(frame: NSRect(x: -4000, y: -4000, width: 320, height: 240), configuration: config)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        try countAsVisible(web)
        window.isReleasedWhenClosed = false
        // Off-screen, so the check never takes the screen.
        window.orderFrontRegardless()
        let loaded = Loaded()
        web.navigationDelegate = loaded
        try await load(page, in: web, loaded, dir)
        return (web, window, dir)
    }

    /// `starts`: the video should play, so it gets up to 5 seconds to move. Otherwise one look after 0.7 seconds,
    /// long enough for the media engine to refuse.
    private func waitAndRead(_ web: WKWebView, starts: Bool = false) async -> Playing {
        try? await Task.sleep(nanoseconds: 700_000_000)
        if starts {
            for _ in 0..<30 {
                if let time = try? await web.evaluateJavaScript("v.currentTime") as? Double, time > 0 { break }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        let js = "JSON.stringify({paused: v.paused, time: v.currentTime})"
        guard let raw = try? await web.evaluateJavaScript(js) as? String,
              let data = raw.data(using: .utf8),
              let parts = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            XCTFail("the page never answered")
            return Playing(paused: true, time: 0)
        }
        return Playing(paused: parts["paused"] as? Bool ?? true, time: parts["time"] as? Double ?? 0)
    }

    func testQuietVideosMayStartWithoutAClick() async throws {
        let (web, window, dir) = try await makePage(muted: true, policy: .audio)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitAndRead(web, starts: true)
        XCTAssertFalse(playing.paused, "a muted video should start on its own")
        XCTAssertGreaterThan(playing.time, 0)
    }

    func testSoundStillNeedsAClick() async throws {
        let (web, window, dir) = try await makePage(muted: false, policy: .audio)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitAndRead(web)
        XCTAssertTrue(playing.paused, "a video with sound must wait for a click")
        XCTAssertEqual(playing.time, 0)
    }

    func testRequiringAClickForEverythingAlsoBlocksQuietVideos() async throws {
        // This is what the browser used to do. It is why a player that calls play() from its own
        // click handler still ended up frozen on X and Reddit.
        let (web, window, dir) = try await makePage(muted: true, policy: .all)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitAndRead(web)
        XCTAssertTrue(playing.paused, "requiring a click for everything blocks muted autoplay too")
        XCTAssertEqual(playing.time, 0)
    }

    // MARK: Reddit-shaped players (a video inside an iframe)

    /// Reddit's player is a video inside an iframe. Its click handler asks the video to play a
    /// moment later, after a fetch — so WebKit sees no user gesture by then. The page-level choice
    /// therefore has to work inside the *iframe* too.
    private func makeFramePage(autoplay: Int?, mainFrameOnly: Bool,
                               muted: Bool) async throws -> (WKWebView, NSWindow, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("playback-frame-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(base64Encoded: Self.video)!.write(to: dir.appendingPathComponent("tiny.mp4"))
        try """
        <!doctype html><meta charset="utf-8">
        <video id="v" playsinline preload="auto" \(muted ? "muted" : "") src="tiny.mp4"></video>
        <script>
          const v = document.getElementById('v');
          const report = () => parent.postMessage(JSON.stringify({paused: v.paused, time: v.currentTime}), '*');
          // What Reddit's player does after the click: a little later, without a gesture.
          // A refusal is told at once. An allowed player answers when it really moves: the Mac's sound can
          // take a second to wake up. After 5 seconds it answers whatever the state is.
          setTimeout(() => { v.play().catch(report); }, 200);
          v.addEventListener('timeupdate', () => { if (v.currentTime > 0) report(); });
          setTimeout(report, 5000);
        </script>
        """.write(to: dir.appendingPathComponent("frame.html"), atomically: true, encoding: .utf8)
        try """
        <!doctype html><meta charset="utf-8">
        <iframe src="frame.html" width="320" height="240"></iframe>
        <script>
          window.addEventListener('message', e => { window.__frameState = e.data; });
        </script>
        """.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: NSRect(x: -4000, y: -4000, width: 320, height: 240), configuration: config)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        try countAsVisible(web)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        let loaded = Loaded()
        loaded.autoplay = autoplay
        loaded.mainFrameOnly = mainFrameOnly
        web.navigationDelegate = loaded
        try await load(dir.appendingPathComponent("index.html"), in: web, loaded, dir)
        return (web, window, dir)
    }

    private func waitForFrameState(_ web: WKWebView) async -> Playing {
        for _ in 0..<50 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            let js = "window.__frameState || null"
            guard let raw = try? await web.evaluateJavaScript(js) as? String,
                  let data = raw.data(using: .utf8),
                  let parts = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            return Playing(paused: parts["paused"] as? Bool ?? true, time: parts["time"] as? Double ?? 0)
        }
        XCTFail("the player inside the frame never answered")
        return Playing(paused: true, time: 0)
    }

    func testWithNoChoiceThePlayerInsideTheFrameStaysPaused() async throws {
        // This is the Reddit bug: with WebKit's click-for-everything rule, even a quiet player inside the
        // iframe is refused. The two tests below differ from this one only in the choice.
        let (web, window, dir) = try await makeFramePage(autoplay: nil, mainFrameOnly: false, muted: true)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitForFrameState(web)
        XCTAssertTrue(playing.paused, "without a choice a player inside the frame must wait for a click")
        XCTAssertEqual(playing.time, 0)
    }

    func testTheTopPageChoiceCoversThePlayerInsideTheFrame() async throws {
        // On macOS 27.3 the frame follows the choice made for the top page.
        let (web, window, dir) = try await makeFramePage(autoplay: 2, mainFrameOnly: true, muted: true)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitForFrameState(web)
        XCTAssertFalse(playing.paused, "the top page's quiet choice should let a muted player inside the frame start")
        XCTAssertGreaterThan(playing.time, 0)
    }

    func testTheChoiceReachesThePlayerInsideTheFrame() async throws {
        let (web, window, dir) = try await makeFramePage(autoplay: 2, mainFrameOnly: false, muted: true)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitForFrameState(web)
        XCTAssertFalse(playing.paused, "a muted player inside the frame should start on its own")
        XCTAssertGreaterThan(playing.time, 0)
    }

    func testASoundPlayerInsideTheFrameStaysPausedOnTheQuietChoice() async throws {
        // X's choice: quiet videos start, sound still needs a click.
        let (web, window, dir) = try await makeFramePage(autoplay: 2, mainFrameOnly: false, muted: false)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitForFrameState(web)
        XCTAssertTrue(playing.paused, "the quiet choice must not let a page start sound")
    }

    func testASoundPlayerInsideTheFrameStartsWhenTheChoiceAllowsSound() async throws {
        let (web, window, dir) = try await makeFramePage(autoplay: 1, mainFrameOnly: false, muted: false)
        defer { window.close(); try? FileManager.default.removeItem(at: dir) }
        let playing = await waitForFrameState(web)
        XCTAssertFalse(playing.paused, "an unmuted player should start once the page is allowed to play sound")
        XCTAssertGreaterThan(playing.time, 0)
    }
}
