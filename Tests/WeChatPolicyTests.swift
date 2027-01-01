import WebKit
import XCTest
@testable import FrequencyTests

@MainActor
final class WeChatPolicyTests: XCTestCase {
    func testOnlyWeChatsOwnServersAreRemembered() {
        for host in ["web.wechat.com", "web2.wechat.com", "wx.qq.com", "wx2.qq.com", "wx8.qq.com"] { XCTAssertTrue(WeChatPolicy.isOwnHost(host), host) }
        for host in [nil, "", "wechat.com", "evilweb.wechat.com", "web.wechat.com.evil.example", "wx.qq.com.evil.example", "webXwechat.com", "mail.qq.com", "127.0.0.1"] {
            XCTAssertFalse(WeChatPolicy.isOwnHost(host), host ?? "none")
        }
    }

    func testHomeOpensWhereTheAccountSignedInAndInTheMacsLanguage() {
        XCTAssertEqual(WeChatPolicy.home(host: nil, languages: ["en-GB"]).absoluteString, "https://web.wechat.com/?lang=en_US")
        XCTAssertEqual(WeChatPolicy.home(host: "wx2.qq.com", languages: ["zh-Hans-CN"]).absoluteString, "https://wx2.qq.com/?lang=zh_CN")
        XCTAssertEqual(WeChatPolicy.home(host: "evil.example", languages: []).absoluteString, "https://web.wechat.com/?lang=en_US")
        XCTAssertEqual(WeChatPolicy.language(["zh-Hant-TW", "en"]), "zh_TW")
        XCTAssertEqual(WeChatPolicy.language(["zh-HK"]), "zh_TW")
        XCTAssertEqual(WeChatPolicy.language(["zh"]), "zh_CN")
        XCTAssertEqual(WeChatPolicy.language(["id-ID", "zh-Hant"]), "en_US")
    }

    func testFilesPeopleSentAreSavedAndLinksAreNot() {
        func file(_ s: String) -> Bool { WeChatPolicy.isFile(URL(string: s)) }
        XCTAssertTrue(file("https://file.wx2.qq.com/cgi-bin/mmwebwx-bin/webwxgetmedia?sender=@a&mediaid=1&encryfilename=a.pdf"))
        XCTAssertTrue(file("https://file.web.wechat.com/cgi-bin/mmwebwx-bin/webwxgetmedia?mediaid=1"))
        XCTAssertTrue(file("https://web.wechat.com/cgi-bin/mmwebwx-bin/webwxgetmsgimg?MsgID=1&skey=2&fun=download"))
        XCTAssertFalse(file("https://web.wechat.com/cgi-bin/mmwebwx-bin/webwxgetmsgimg?MsgID=1&skey=2"))
        XCTAssertFalse(file("https://web.wechat.com/cgi-bin/mmwebwx-bin/webwxcheckurl?requrl=https%3A%2F%2Fexample.com&fun=download"))
        XCTAssertFalse(file("https://evil.example/cgi-bin/mmwebwx-bin/webwxgetmedia"))
        XCTAssertFalse(WeChatPolicy.isFile(nil))
    }

    func testMessagesSayWhatToDo() {
        XCTAssertTrue(WeChatPolicy.refusal("登陆失败").hasPrefix("登陆失败\n\nWeChat decides"))
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorSecureConnectionFailed, NSURLErrorCannotFindHost] {
            let text = WeChatPolicy.loadFailure(site: "WeChat", code: code)
            XCTAssertFalse(text.lowercased().contains("tunnel"), text)
            XCTAssertTrue(text.contains("WeChat") || text.contains("online"), text)
        }
    }

    func testWeChatHasItsOwnNameAndColourEverywhere() {
        XCTAssertEqual(StudioSpace.matchesTab(space: .chats, network: "wechat", host: nil, isProfile2: false), true)
        XCTAssertEqual(StudioSpace.matchesTab(space: .creator, network: "wechat", host: nil, isProfile2: false), false)
    }

    // MARK: The scripts, on a page that works the way WeChat's does

    private final class Ear: NSObject, WKScriptMessageHandler {
        var heard: [[String: Any]] = []
        func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { if let b = m.body as? [String: Any] { heard.append(b) } }
    }

    private static let page = """
    <body class="unlogin"><script>
    window.isFocus = true;
    window._chatContent = { '@friend': [], '@muted': [], '@news': [], '@group': [] };
    const unread = { '@friend': 0, '@muted': 0, '@news': 0, '@group': 0 }, hooks = {};
    let notify = true;
    const services = {
      chatFactory: { getUnreadMsgsCount: (u) => unread[u] },
      contactFactory: { getContact: (u) => u === '@group' ? undefined : ({ isMuted: () => u === '@muted', isShieldUser: () => false, isBrandContact: () => u === '@news' }) },
      accountFactory: { isNotifyOpen: () => notify },
      $rootScope: { $on: (n, f) => { hooks[n] = f; } },
    };
    window.angular = { element: () => ({ injector: () => ({ get: (n) => services[n] }) }) };
    </script></body>
    """

    private func open() async throws -> (WKWebView, Ear) {
        let ear = Ear(), cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let world = WKContentWorld.world(name: "frequency")
        cfg.userContentController.add(ear, contentWorld: world, name: "fq")
        cfg.userContentController.addUserScript(WKUserScript(source: WeChatPolicy.watcherJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        cfg.userContentController.addUserScript(WKUserScript(source: WeChatPolicy.pageJS, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: cfg)
        web.loadHTMLString(Self.page, baseURL: URL(string: "https://web.wechat.com/"))
        return (web, ear)
    }

    private func said(_ ear: Ear, _ what: String, _ ok: ([String: Any]) -> Bool) async {
        for _ in 0..<50 {
            if let last = ear.heard.last(where: { $0["wechat"] != nil })?["wechat"] as? [String: Any], ok(last) { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("\(what): \(ear.heard)")
    }

    func testPageTellsSignInUnreadAndSignOut() async throws {
        let (web, ear) = try await open()
        await said(ear, "signed out") { $0["signedIn"] as? Bool == false && $0["unread"] as? Int == 0 }
        _ = try await web.evaluateJavaScript("document.body.className = 'loaded'; 1")
        await said(ear, "signed in") { $0["signedIn"] as? Bool == true && $0["unread"] as? Int == 0 && $0["quiet"] as? Bool == false }
        // Muted chats and official accounts stay out of the number; a group it doesn't know yet counts.
        _ = try await web.evaluateJavaScript("Object.assign(unread, {'@friend': 2, '@muted': 5, '@news': 7, '@group': 1}); hooks['message:add:success'](); 1")
        await said(ear, "three unread") { $0["unread"] as? Int == 3 }
        _ = try await web.evaluateJavaScript("notify = false; document.dispatchEvent(new Event('click')); 1")
        await said(ear, "notifications off in WeChat") { $0["quiet"] as? Bool == true }
        _ = try await web.evaluateJavaScript("document.body.className = 'unlogin'; 1")
        await said(ear, "signed out again") { $0["signedIn"] as? Bool == false && $0["unread"] as? Int == 0 }
        // Nothing is said twice.
        let count = ear.heard.count
        _ = try await web.evaluateJavaScript("document.dispatchEvent(new Event('click')); 1")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(ear.heard.count, count)
    }

    func testAChangedWeChatPageStillSaysItIsSignedIn() async throws {
        let (web, ear) = try await open()
        await said(ear, "signed out") { $0["signedIn"] as? Bool == false }
        _ = try await web.evaluateJavaScript("delete services.chatFactory; document.body.className = 'loaded'; 1")
        await said(ear, "signed in, with the reason") { $0["signedIn"] as? Bool == true && ($0["error"] as? String)?.isEmpty == false && $0["unread"] == nil }
    }

    /// WeChat sets this itself, and only announces messages while it is false. This page is in no window, so nobody looks at it.
    func testABackgroundPageAnnouncesMessages() async throws {
        let (web, ear) = try await open()
        await said(ear, "signed out") { $0["signedIn"] as? Bool == false }
        let focus = try await web.evaluateJavaScript("'use strict'; window.isFocus = true; window.isFocus")
        XCTAssertEqual(focus as? Bool, false)
    }

    /// A page that is opened again loses what is typed in it, so only one that really didn't finish may be.
    func testHowFarThePageGot() async throws {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        func progress(_ body: String) async throws -> WeChatPolicy.Progress? {
            web.loadHTMLString("<html>\(body)</html>", baseURL: nil)
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(100))
                if try await web.evaluateJavaScript("document.readyState === 'complete' && !!document.getElementById('end')") as? Bool == true { break }
            }
            return (try await web.evaluateJavaScript(WeChatPolicy.progressJS) as? Int).flatMap(WeChatPolicy.Progress.init)
        }
        func angular(_ user: String) -> String { "<script>window.angular = { element: () => ({ injector: () => ({ get: () => ({ getUserName: () => \(user) }) }) }) };</script>" }
        let end = "<i id=end></i></body>", code = "data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==#/qrcode/x"
        for (body, expected, why) in [
            ("<body>\(end)", WeChatPolicy.Progress.nothing, "its scripts didn't run"),
            ("<body class=unlogin><div class=qrcode><img></div>\(end)", .nothing, "no code to scan yet"),
            ("<body class=unlogin><div class=qrcode><img src='\(code)'></div>\(end)", .ready, "a code to scan"),
            ("<body class=unlogin><div class='qrcode hide'><img></div>\(end)", .ready, "signs in without a code"),
            ("<body class=unlogin><div class='qrcode hide'><img></div><div class='broken_network show'></div>\(end)", .nothing, "WeChat says it has no network"),
            ("<body class=loaded>\(angular("undefined"))\(end)", .started, "no chats yet"),
            ("<body class=loaded>\(angular("'@me'"))\(end)", .ready, "the chats are there"),
            ("<body class=loaded>\(end)", .ready, "can't be asked"),
        ] { let got = try await progress(body); XCTAssertEqual(got, expected, why) }
    }

    func testOnlyTheChatPageIsWaitedFor() {
        for s in ["https://web.wechat.com/?lang=en_US", "https://wx2.qq.com", "http://127.0.0.1:80/"] { XCTAssertTrue(WeChatPolicy.isChatPage(URL(string: s)), s) }
        for s in ["https://www.wechat.com/en/cookies_policy.html", "about:blank", "blob:https://web.wechat.com/"] { XCTAssertFalse(WeChatPolicy.isChatPage(URL(string: s)), s) }
        XCTAssertFalse(WeChatPolicy.isChatPage(nil))
        XCTAssertEqual(WeChatPolicy.patience(.ready, lastTry: false), .infinity)
        for p in [WeChatPolicy.Progress.nothing, .started] { XCTAssertGreaterThan(WeChatPolicy.patience(p, lastTry: true), 60) }
    }
}
