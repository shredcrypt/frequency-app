import AppKit
import WebKit
import XCTest

/// ⌘-click must open a real link in a new background Frequency page, and must never hijack a
/// normal click or navigate the current page away.
final class BrowserOpenTabTests: XCTestCase {
    func testOnlyRealWebLinksOpenANewPage() {
        XCTAssertEqual(BrowserSitePolicy.metaClickAddress("https://example.com/a"),
                       "https://example.com/a")
        XCTAssertEqual(BrowserSitePolicy.metaClickAddress("http://example.com/"),
                       "http://example.com/")
        XCTAssertNil(BrowserSitePolicy.metaClickAddress("javascript:alert(1)"))
        XCTAssertNil(BrowserSitePolicy.metaClickAddress("mailto:someone@example.com"))
        XCTAssertNil(BrowserSitePolicy.metaClickAddress("file:///etc/passwd"))
        XCTAssertNil(BrowserSitePolicy.metaClickAddress("not a link"))
    }

    func testAYouTubeRedirectOpensTheRealSite() {
        XCTAssertEqual(
            BrowserSitePolicy.metaClickAddress("https://www.youtube.com/redirect?q=https%3A%2F%2Fexample.com%2Fpage&v=abc"),
            "https://example.com/page")
    }

    /// A site's "Sign in with Apple" is a link-like click with no size. It must become a real
    /// window that can report back, or the site never hears the login finished and asks for the
    /// email and password again.
    func testSignInWithAppleOpensAWindowEvenOnAPlainLinkClick() {
        let apple = "https://appleid.apple.com/auth/authorize?client_id=abc&redirect_uri=https%3A%2F%2Fexample.com"
        XCTAssertEqual(BrowserSitePolicy.newWindowChoice(address: apple, linkClick: true, hasSize: false), .window)
        XCTAssertEqual(BrowserSitePolicy.newWindowChoice(address: apple, linkClick: false, hasSize: false), .window)
        let idmsa = "https://idmsa.apple.com/appleauth/auth/authorize/signin?frame_id=123"
        XCTAssertEqual(BrowserSitePolicy.newWindowChoice(address: idmsa, linkClick: true, hasSize: false), .window)
        XCTAssertTrue(BrowserSitePolicy.isSignInFlow(apple))
        XCTAssertTrue(BrowserSitePolicy.isSignInFlow(idmsa))
    }

    func testOtherSignInPagesAlsoKeepTheirWindow() {
        for address in [
            "https://accounts.google.com/o/oauth2/v2/auth?client_id=abc",
            "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
            "https://github.com/login/oauth/authorize?client_id=abc",
            "https://www.facebook.com/dialog/oauth?client_id=abc",
        ] {
            XCTAssertEqual(BrowserSitePolicy.newWindowChoice(address: address, linkClick: true, hasSize: false),
                           .window, address)
        }
    }

    /// Ordinary links and ads keep their old behaviour.
    func testNormalLinksAndAdsAreUnchanged() {
        XCTAssertEqual(BrowserSitePolicy.newWindowChoice(address: "https://example.com/story", linkClick: true,
                                                          hasSize: false), .newTab)
        XCTAssertEqual(BrowserSitePolicy.newWindowChoice(address: "https://github.com/example/repo",
                                                          linkClick: true, hasSize: false), .newTab)
        XCTAssertEqual(BrowserSitePolicy.newWindowChoice(address: "https://doubleclick.net/ad",
                                                          linkClick: false, hasSize: true), .refuse)
    }

    func testThePageScriptForwardsOnlyCommandClicks() {
        let source = BrowserOpenTabRelay.script.source
        XCTAssertTrue(source.contains("metaKey"), "the script must look for the ⌘ key")
        XCTAssertTrue(source.contains(BrowserOpenTabRelay.name), "the script must reach the app")
        XCTAssertTrue(source.contains("preventDefault"), "the page must not also navigate itself")
        XCTAssertTrue(source.contains("stopPropagation"), "the click must not bubble to page handlers")
        XCTAssertTrue(source.contains("stopImmediatePropagation"), "SPA handlers on the same target must not fire")
        XCTAssertTrue(source.contains("yt-simple-endpoint"), "YouTube SPA links must be supported")
        XCTAssertTrue(source.contains("button !== 0"), "right-clicks are left alone")
        XCTAssertFalse(BrowserOpenTabRelay.script.isForMainFrameOnly, "the script must also run inside iframes")
    }

    // MARK: WebKit behavior checks (off-screen, offline)

    @MainActor
    private final class RelayNavDelegate: NSObject, WKNavigationDelegate {
        var onFinish: ((Error?) -> Void)?
        var attemptedFollowUpNavigation = false
        private var finishedInitialLoad = false

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if finishedInitialLoad && navigationAction.navigationType == .linkActivated {
                attemptedFollowUpNavigation = true
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finishedInitialLoad = true
            onFinish?(nil)
            onFinish = nil
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onFinish?(error)
            onFinish = nil
        }
    }

    @MainActor
    private func makeRelayView(html: String, baseURL: URL, relay: BrowserOpenTabRelay) async throws -> (WKWebView, NSWindow, RelayNavDelegate) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(relay, name: BrowserOpenTabRelay.name)
        config.userContentController.addUserScript(BrowserOpenTabRelay.script)
        let web = WKWebView(frame: NSRect(x: -4000, y: -4000, width: 480, height: 320), configuration: config)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 480, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        let nav = RelayNavDelegate()
        web.navigationDelegate = nav
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            nav.onFinish = { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
            web.loadHTMLString(html, baseURL: baseURL)
        }
        return (web, window, nav)
    }

    @MainActor
    func testCommandClickForwardsLinkAndPreventsCurrentPageNavigation() async throws {
        let relay = BrowserOpenTabRelay()
        var opened: [String] = []
        relay.onOpen = { href, _ in opened.append(href) }

        let base = URL(string: "https://www.youtube.com/feed/subscriptions")!
        let html = """
        <!doctype html><meta charset="utf-8">
        <a id="plain" href="https://example.com/plain">plain</a>
        <a id="meta" href="https://example.com/meta">meta</a>
        <a id="yt" class="yt-simple-endpoint" href="/watch?v=abc"><span id="ytChild">yt</span></a>
        <iframe id="frame" srcdoc="<a id='sub' href='https://example.com/iframe'>sub</a>"></iframe>
        <script>
          window.__bubbled = 0;
          window.__sameTargetSecondListener = 0;
          document.addEventListener('click', function () { window.__bubbled++; }, false);
          document.getElementById('yt').addEventListener('click', function () {
            window.__sameTargetSecondListener++;
          }, true);
        </script>
        """
        let (web, window, nav) = try await makeRelayView(html: html, baseURL: base, relay: relay)
        defer {
            web.configuration.userContentController.removeScriptMessageHandler(forName: BrowserOpenTabRelay.name)
            window.close()
        }

        // Plain click must not trigger openTabRelay, must not be prevented, and must bubble normally.
        let plainNotPrevented = try await web.evaluateJavaScript("""
            document.getElementById('plain').dispatchEvent(
              new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: false, button: 0}))
            """) as? Bool
        try? await Task.sleep(for: .milliseconds(150))
        let bubbledAfterPlain = try await web.evaluateJavaScript("window.__bubbled") as? Int
        XCTAssertEqual(plainNotPrevented, true, "plain click must not be preventDefault'd")
        XCTAssertEqual(bubbledAfterPlain, 1, "plain click must continue bubbling normally")
        XCTAssertTrue(opened.isEmpty, "plain click must not open a new tab")
        nav.attemptedFollowUpNavigation = false

        // ⌘-click on a standard link forwards the URL, calls preventDefault, and stops propagation.
        let metaNotPrevented = try await web.evaluateJavaScript("""
            document.getElementById('meta').dispatchEvent(
              new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: true, button: 0}))
            """) as? Bool
        for _ in 0..<20 where opened.count < 1 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let bubbledAfterMeta = try await web.evaluateJavaScript("window.__bubbled") as? Int
        XCTAssertEqual(metaNotPrevented, false, "⌘-click must call preventDefault")
        XCTAssertEqual(bubbledAfterMeta, 1, "⌘-click must not bubble to page listeners")
        XCTAssertEqual(opened, ["https://example.com/meta"])
        XCTAssertFalse(nav.attemptedFollowUpNavigation, "⌘-click must not navigate the current page")
        XCTAssertEqual(web.url, base)

        // ⌘-click on a nested span inside a YouTube .yt-simple-endpoint anchor resolves, forwards,
        // and blocks capture/bubble SPA handlers on the anchor via stopImmediatePropagation.
        let ytNotPrevented = try await web.evaluateJavaScript("""
            document.getElementById('ytChild').dispatchEvent(
              new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: true, button: 0}))
            """) as? Bool
        for _ in 0..<20 where opened.count < 2 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        let sameTargetFired = try await web.evaluateJavaScript("window.__sameTargetSecondListener") as? Int
        XCTAssertEqual(ytNotPrevented, false)
        XCTAssertEqual(sameTargetFired, 0, "⌘-click must stopImmediatePropagation on YouTube SPA links")
        XCTAssertEqual(opened.last, "https://www.youtube.com/watch?v=abc")
        XCTAssertFalse(nav.attemptedFollowUpNavigation)

        // ⌘-click inside an iframe is also caught (forMainFrameOnly: false).
        let frameNotPrevented = try await web.evaluateJavaScript("""
            document.getElementById('frame').contentDocument.getElementById('sub').dispatchEvent(
              new MouseEvent('click', {bubbles: true, cancelable: true, metaKey: true, button: 0}))
            """) as? Bool
        for _ in 0..<20 where opened.count < 3 {
            try? await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(frameNotPrevented, false)
        XCTAssertEqual(opened.last, "https://example.com/iframe")
        XCTAssertFalse(nav.attemptedFollowUpNavigation)
    }
}
