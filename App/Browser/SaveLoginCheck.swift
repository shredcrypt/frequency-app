import AppKit
import Network
import SwiftUI
import WebKit

/// Test app only (`--check-save-login <folder>`): a small server inside the app shows made-up sign-in pages, a real
/// browser tab off screen signs in, and "Save this login?" must come up (or not) for each kind of page.
/// The made-up logins are removed again at the end. A picture of the question goes in the folder.
@MainActor
enum SaveLoginCheck {
    private static var failures: [String] = []
    private static let person = "ann@example.test"

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-save-login"),
              args.indices.contains(i + 1) else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1])) }
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check save-login: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        if !ok { failures.append(name) }
    }

    private nonisolated static func page(_ path: String, host: String) -> String {
        let port = host.split(separator: ":").last.map(String.init) ?? "80"
        switch path {
        case "/form":
            return "<form action='/in' method='post'><input id='u' type='email' name='email'><input id='p' type='password' name='password'><button id='go'>Sign in</button></form>"
        case "/name":
            return "<form action='/pass' method='post'><input id='u' type='email' name='identifier'><button id='go'>Next</button></form>"
        case "/pass":
            return "<form action='/in' method='post'><input id='p' type='password' name='password'><button id='go'>Sign in</button></form>"
        case "/script", "/popup":
            let then = path == "/popup" ? "window.close()" : "document.getElementById('box').remove()"
            return "<div id='box'><input id='u' type='text' name='x1'><input id='p' type='password'><div role='button' id='go' onclick=\"setTimeout(() => { \(then) }, 400)\">Continue</div></div>"
        case "/wrong":
            return "<div><input id='u' type='email'><input id='p' type='password'><button id='go'>Sign in</button><p>Wrong password</p></div>"
        case "/frame":
            // Another site inside the page, the way many sign-in boxes are.
            return "<iframe width='600' height='300' src='http://localhost:\(port)/framed'></iframe>"
        case "/framed":
            return """
            <div id='box'><input id='u' type='email'><input id='p' type='password'><button id='go' onclick="document.getElementById('box').remove()">Sign in</button></div>
            <script>setTimeout(() => { for (const [i, v] of [['u', '\(person)'], ['p', 'made-up-frame']]) { const e = document.getElementById(i);
              e.value = v; e.dispatchEvent(new Event('input', { bubbles: true, composed: true })); } document.getElementById('go').click(); }, 800)</script>
            """
        case "/opener":
            return "<button id='go' onclick=\"window.open('/popup', 'signin', 'width=500,height=600')\">Sign in</button>"
        default:
            return "<p id='in'>You're in.</p>"
        }
    }

    private nonisolated static func serve(_ c: NWConnection) {
        c.start(queue: .global())
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
            let asked = String(decoding: data ?? Data(), as: UTF8.self)
            let path = asked.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let host = asked.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("host:") }.map { String($0.dropFirst(5)).trimmingCharacters(in: .whitespaces) } ?? ""
            let body = Data("<!doctype html><meta charset='utf-8'><title>Made-up sign-in</title>\(page(path, host: host))".utf8)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            c.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                   completion: .contentProcessed { _ in c.cancel() })
        }
    }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let browser = BrowserModel.shared
        let before = Set(browser.tabs.map(\.id))
        let wasOn = BrowserPasswordStore.enabled
        BrowserPasswordStore.enabled = true
        removeMadeUp()
        guard let listener = try? NWListener(using: .tcp) else {
            check("server", false, "couldn't start")
            return await finish()
        }
        listener.newConnectionHandler = { serve($0) }
        listener.start(queue: .global())
        for _ in 0..<50 where (listener.port?.rawValue ?? 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
        let root = "http://127.0.0.1:\(listener.port?.rawValue ?? 0)"

        let id = browser.newTab(address: root + "/start")
        for w in NSApp.windows { w.contentView = nil }
        AppModel.shared.filter = .webPage(id)
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 900, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: BrowserPane(tabID: id).environment(AppModel.shared))
        window.contentView = host
        window.orderFront(nil)

        func until(_ seconds: Double, _ ok: () async -> Bool) async -> Bool {
            for _ in 0..<Int(seconds * 10) {
                if await ok() { return true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return await ok()
        }
        func has(_ element: String, in web: WKWebView) async -> Bool {
            (try? await web.evaluateJavaScript("!!document.getElementById('\(element)')")) as? Bool ?? false
        }
        func type(_ values: [String: String], in web: WKWebView) async {
            for (box, value) in values.sorted(by: { $0.key > $1.key }) {
                _ = try? await web.evaluateJavaScript("(() => { const e = document.getElementById('\(box)'); e.focus(); e.value = '\(value)'; e.dispatchEvent(new Event('input', { bubbles: true, composed: true })); return 1; })()")
            }
        }
        func press(in web: WKWebView) async {
            _ = try? await web.evaluateJavaScript("document.getElementById('go').click(); 1")
        }
        guard await until(10, { if let w = browser.view(for: id) { return await has("in", in: w) } else { return false } }),
              let web = browser.view(for: id) else {
            check("setup", false, "the page did not load")
            return await finish()
        }
        func open(_ path: String, waitFor element: String) async -> Bool {
            browser.saveOffer = nil
            web.load(URLRequest(url: URL(string: root + path)!))
            return await until(8) { web.url?.path == path && !web.isLoading ? await has(element, in: web) : false }
        }
        func asked(_ password: String, on tab: String? = nil) -> Bool {
            guard let o = browser.saveOffer else { return false }
            return o.username == person && o.password == password && o.tabID == (tab ?? id)
        }
        func state() -> String {
            guard let o = browser.saveOffer else { return "not asked" }
            return "asked, right_name=\(o.username == person) on_this_page=\(o.tabID == id)"
        }

        // 1. An ordinary form. Save stores it, and the same login is not asked about again.
        var ready = await open("/form", waitFor: "p")
        await type(["u": person, "p": "made-up-1"], in: web)
        await press(in: web)
        check("form", await until(5) { asked("made-up-1") } && ready, state())
        try? await Task.sleep(for: .milliseconds(500))
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("save-login.png"))
        }
        if let o = browser.saveOffer { browser.answerSaveOffer(o.id, save: true) }
        func stored() -> [String] { BrowserPasswordStore.matches("127.0.0.1").filter { $0.username == person }.map(\.password) }
        check("save_stores_it", stored() == ["made-up-1"], "stored=\(stored().count)")
        ready = await open("/form", waitFor: "p")
        await type(["u": person, "p": "made-up-1"], in: web)
        await press(in: web)
        let again = await until(2.5) { browser.saveOffer != nil }
        check("saved_not_asked_again", ready && !again, state())

        // 2. A new password for a saved name is asked about.
        ready = await open("/form", waitFor: "p")
        await type(["u": person, "p": "made-up-2"], in: web)
        await press(in: web)
        check("changed_password", await until(5) { asked("made-up-2") } && ready, state())
        if let o = browser.saveOffer { browser.answerSaveOffer(o.id, save: true) }
        check("changed_password_replaces", stored() == ["made-up-2"], "stored=\(stored().count)")

        // 3. The name first, the password on the next page.
        ready = await open("/name", waitFor: "u")
        await type(["u": person], in: web)
        await press(in: web)
        let second = await until(8) { web.url?.path == "/pass" && !web.isLoading ? await has("p", in: web) : false }
        await type(["p": "made-up-3"], in: web)
        await press(in: web)
        check("name_first", await until(5) { asked("made-up-3") } && ready && second, state())

        // 4. No form at all: the page takes the box away when you're in.
        ready = await open("/script", waitFor: "p")
        await type(["u": person, "p": "made-up-4"], in: web)
        await press(in: web)
        check("no_form", await until(5) { asked("made-up-4") } && ready, state())

        // 5. A wrong password: the box stays, so nothing is asked.
        ready = await open("/wrong", waitFor: "p")
        await type(["u": person, "p": "made-up-5"], in: web)
        await press(in: web)
        let wrong = await until(2.5) { browser.saveOffer != nil }
        check("wrong_password_not_asked", ready && !wrong, state())

        // 6. A sign-in box from another site inside the page.
        browser.saveOffer = nil
        web.load(URLRequest(url: URL(string: root + "/frame")!))
        check("in_a_frame", await until(8) { asked("made-up-frame") } && browser.saveOffer?.site == "localhost", state())

        // 7. A sign-in window that closes itself: the question moves to the page that opened it.
        ready = await open("/opener", waitFor: "go")
        let old = Set(browser.openPopups.keys)
        await press(in: web)
        _ = await until(5) { browser.openPopups.keys.contains { !old.contains($0) } }
        if let (popupID, popup) = browser.openPopups.first(where: { !old.contains($0.key) }) {
            _ = await until(8) { await has("p", in: popup) }
            await type(["u": person, "p": "made-up-7"], in: popup)
            await press(in: popup)
            let closed = await until(6) { browser.openPopups[popupID] == nil }
            check("window_that_closes", await until(3) { asked("made-up-7") } && closed && ready, "closed=\(closed) \(state())")
        } else {
            check("window_that_closes", false, "the window did not open")
        }

        browser.saveOffer = nil
        for t in browser.tabs where !before.contains(t.id) { browser.close(t.id) }
        BrowserPasswordStore.enabled = wasOn
        listener.cancel()
        window.contentView = nil
        window.close()
        await finish()
    }

    private static func removeMadeUp() {
        for login in BrowserPasswordStore.all() where login.username == person { BrowserPasswordStore.remove(id: login.id) }
    }

    private static func finish() async {
        removeMadeUp()
        AppLog.write("check save-login: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        AppLog.flush()
        try? await Task.sleep(for: .milliseconds(300))
        exit(0)
    }
}
