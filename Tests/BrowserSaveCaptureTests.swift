import WebKit
import XCTest

/// When does a page count as "someone just signed in"? Real pages in a web view, made-up logins.
/// Only sites with a normal form used to be noticed, so on many sites nobody was asked to save.
@MainActor
final class BrowserSaveCaptureTests: XCTestCase {
    private final class Loaded: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done?(); done = nil }
    }

    private var messages: [[String: Any]] = []
    private var web: WKWebView!
    private var window: NSWindow!
    private var relay: BrowserFormRelay!
    private let loaded = Loaded()

    private func open(_ html: String) async {
        messages = []
        let relay = BrowserFormRelay()
        self.relay = relay
        relay.onMessage = { [weak self] body, _ in self?.messages.append(body) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(relay, contentWorld: BrowserFormRelay.world, name: BrowserFormRelay.name)
        config.userContentController.addUserScript(BrowserFormRelay.script)
        config.userContentController.addUserScript(BrowserSaveCapture.script)
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 500), configuration: config)
        web.navigationDelegate = loaded
        // Off screen, but in a window: timers in a page without one are slowed down.
        window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 600, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.orderFront(nil)
        await withCheckedContinuation { c in
            loaded.done = { c.resume() }
            web.loadHTMLString("""
            <!doctype html><meta charset="utf-8"><style>button,a,input{display:block}</style>
            <script>
              const $ = (id) => document.getElementById(id);
              function type(el, v) { el.value = v; el.dispatchEvent(new Event('input', { bubbles: true, composed: true })); }
            </script>
            \(html)
            """, baseURL: URL(string: "https://login.example.test/"))
        }
    }

    private func js(_ code: String) async { _ = try? await web.evaluateJavaScript(code + "; 1") }
    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private var logins: [String] {
        messages.filter { $0["kind"] as? String == "submit" }
            .map { "\($0["username"] as? String ?? "?")/\($0["password"] as? String ?? "?")@\($0["site"] as? String ?? "?")" }
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window?.close()
        window = nil; web = nil; relay = nil
    }

    private let noForm = """
    <div id="box"><input id="u" type="email" name="email"><input id="p" type="password">
    <button id="go">Sign in</button></div>
    """

    func testNormalForm() async {
        await open("""
        <form onsubmit="return false"><input id="u" type="email" name="email"><input id="p" type="password"><button id="go">Go</button></form>
        """)
        await js("type($('u'), 'ann@example.test'); type($('p'), 'one'); $('go').click()")
        await wait(0.3)
        XCTAssertEqual(logins, ["ann@example.test/one@login.example.test"])
    }

    func testNoFormAsksOnceTheBoxIsGone() async {
        await open(noForm)
        await js("$('go').onclick = () => setTimeout(() => $('box').remove(), 400)")
        await js("type($('u'), 'ann@example.test'); type($('p'), 'one'); $('go').click()")
        await wait(0.2)
        XCTAssertEqual(logins, [], "not before the sign-in went through")
        await wait(1.6)
        XCTAssertEqual(logins, ["ann@example.test/one@login.example.test"], "and only once")
    }

    func testReturnKeyWithoutAForm() async {
        await open(noForm)
        await js("type($('u'), 'ann@example.test'); type($('p'), 'one'); $('p').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); $('box').hidden = true; $('box').style.display = 'none'")
        await wait(1.3)
        XCTAssertEqual(logins, ["ann@example.test/one@login.example.test"])
    }

    /// The page moves on at once after a try: signed in. Long after it: a wrong password, and they went elsewhere.
    func testLeavingThePageCountsOnlyRightAfterATry() async {
        for (later, expected) in [(0, ["ann@example.test/one@login.example.test"]), (11_000, [])] {
            await open(noForm)
            await js("type($('u'), 'ann@example.test'); type($('p'), 'one'); $('go').click()")
            _ = try? await web.evaluateJavaScript("(() => { const n = Date.now.bind(Date); Date.now = () => n() + \(later); return 1; })()",
                                                  in: nil, contentWorld: BrowserFormRelay.world)
            await js("location.href = 'about:blank'")
            await wait(0.8)
            XCTAssertEqual(logins, expected, "\(later) ms after the try")
            window.contentView = nil
            window.close()
        }
    }

    func testWrongPasswordIsNotAskedAboutThenTheRightOneIs() async {
        await open(noForm)
        await js("type($('u'), 'ann@example.test'); type($('p'), 'wrong'); $('go').click()")
        await wait(1.3)
        XCTAssertEqual(logins, [])
        await js("$('go').onclick = () => $('box').remove(); type($('p'), 'right'); $('go').click()")
        await wait(1.3)
        XCTAssertEqual(logins, ["ann@example.test/right@login.example.test"])
    }

    func testPageMovesOnAfterAButton() async {
        await open(noForm)
        await js("$('go').onclick = () => { location.href = 'about:blank' }")
        await js("type($('u'), 'ann@example.test'); type($('p'), 'one'); $('go').click()")
        await wait(1)
        XCTAssertEqual(logins, ["ann@example.test/one@login.example.test"])
    }

    func testFormSentByAScript() async {
        await open("""
        <form id="f" action="about:blank"><input id="u" name="user"><input id="p" type="password"></form><div id="go" style="cursor:pointer">Log in</div>
        """)
        await js("$('go').onclick = () => $('f').submit(); type($('u'), 'ann'); type($('p'), 'one'); $('go').click()")
        await wait(1)
        XCTAssertEqual(logins, ["ann/one@login.example.test"])
    }

    func testNameFirstThenPasswordOnTheSamePage() async {
        await open("<div id='s'><input id='u' type='email' name='identifier'><button id='next'>Next</button></div>")
        await js("$('next').onclick = () => { $('s').innerHTML = '<input id=p type=password><button id=go>Next</button>'; $('go').onclick = () => $('s').remove(); }")
        await js("type($('u'), 'ann@example.test'); $('next').click()")
        await wait(0.2)
        XCTAssertEqual(messages.last { $0["kind"] as? String == "username" }?["username"] as? String, "ann@example.test")
        await js("type($('p'), 'one'); $('go').click()")
        await wait(1.3)
        XCTAssertEqual(logins, ["ann@example.test/one@login.example.test"])
    }

    func testNameBoxWithoutAKnownWord() async {
        await open("<form onsubmit='return false'><input type='search' name='q' value='shoes'><input id='u' name='field_1' placeholder='帳號'><input id='p' type='password'><button id='go'>登入</button></form>")
        await js("type($('u'), 'ann'); type($('p'), 'one'); $('go').click()")
        await wait(0.3)
        XCTAssertEqual(logins, ["ann/one@login.example.test"])
    }

    func testBoxesInsideWebComponents() async {
        await open("<x-in id='a'></x-in><x-in id='b'></x-in><button id='go'>Log In</button>")
        await js("""
        for (const [id, kind, name] of [['a', 'text', 'username'], ['b', 'password', 'password']]) {
          $(id).attachShadow({ mode: 'open' }).innerHTML = `<input type="${kind}" name="${name}">`; }
        type($('a').shadowRoot.querySelector('input'), 'ann'); type($('b').shadowRoot.querySelector('input'), 'one');
        $('go').onclick = () => { $('a').remove(); $('b').remove(); }; $('go').click()
        """)
        await wait(1.3)
        XCTAssertEqual(logins, ["ann/one@login.example.test"])
    }

    func testFilledLoginIsNotAskedAboutButATypedOneIs() async {
        await open("<form onsubmit='return false'><input id='u' type='email'><input id='p' type='password'><button id='go'>Go</button></form>")
        _ = try? await web.evaluateJavaScript("window.__frequencySave.noteFill('ann@example.test'); window.__frequencySave.noteFill('apple'); 1", contentWorld: BrowserFormRelay.world)
        await js("type($('u'), 'ann@example.test'); type($('p'), 'apple'); $('go').click()")
        await wait(0.3)
        XCTAssertEqual(logins, [])
        XCTAssertTrue(messages.contains { $0["kind"] as? String == "saveSkipped" })
        // Only the email was filled in; the password was typed by hand.
        await js("type($('p'), 'typed'); $('go').click()")
        await wait(0.3)
        XCTAssertEqual(logins, ["ann@example.test/typed@login.example.test"])
    }

    func testNewPasswordOnAChangeForm() async {
        await open("<form onsubmit='return false'><input id='u' name='username' value='ann'><input id='a' type='password'><input id='b' type='password'><input id='c' type='password'><button id='go'>Save</button></form>")
        await js("type($('a'), 'old'); type($('b'), 'new'); type($('c'), 'new'); $('go').click()")
        await wait(0.3)
        XCTAssertEqual(logins, ["ann/new@login.example.test"])
    }

    func testShowPasswordThenSignIn() async {
        await open(noForm)
        await js("$('go').onclick = () => $('box').remove(); type($('u'), 'ann@example.test'); type($('p'), 'one'); $('p').type = 'text'; $('go').click()")
        await wait(1.3)
        XCTAssertEqual(logins, ["ann@example.test/one@login.example.test"])
    }

    func testForgotPasswordIsNotASignIn() async {
        await open(noForm + "<button id='forgot'>Forgot password?</button>")
        await js("$('forgot').onclick = () => $('box').remove(); type($('u'), 'ann@example.test'); type($('p'), 'one'); $('forgot').click()")
        await wait(1.3)
        XCTAssertEqual(logins, [])
    }

    func testSignInBoxInsideAFrame() async {
        await open("""
        <iframe id="f" srcdoc="<form onsubmit='return false'><input id=u type=email><input id=p type=password><button id=go>Go</button></form>"></iframe>
        """)
        await js("""
        const d = $('f').contentDocument, w = $('f').contentWindow;
        for (const [id, v] of [['u', 'ann@example.test'], ['p', 'one']]) { d.getElementById(id).value = v; d.getElementById(id).dispatchEvent(new w.Event('input', { bubbles: true })); }
        d.getElementById('go').click()
        """)
        await wait(0.3)
        XCTAssertEqual(logins, ["ann@example.test/one@login.example.test"])
    }
}
