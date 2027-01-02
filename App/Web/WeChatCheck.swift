import AppKit
import Network
import os
import SwiftUI
import WebKit

/// Test app only. `--check-wechat [folder for pictures]`: first WeChat's own page in a new account (up to its QR code), then a
/// small server inside the app that is "WeChat", for everything that needs someone signed in. Nothing is ever sent to WeChat.
@MainActor
enum WeChatCheck {
    private static var failures = 0

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-wechat") else { return }
        let folder = args.indices.contains(i + 1) && args[i + 1].hasPrefix("/") ? URL(fileURLWithPath: args[i + 1]) : nil
        Task { await run(folder) }
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check wechat: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        if !ok { failures += 1 }
    }

    private nonisolated static let page = """
    <!doctype html><body class="unlogin"><h1>Practice WeChat</h1>
    <a id=direct download="direct.txt" href="/file/direct">a</a> <a id=pop target="_blank" href="/file/popup">b</a>
    <script>
    window._chatContent = { '@friend': [] };
    let unread = 0; const hooks = {};
    const services = {
      chatFactory: { getUnreadMsgsCount: () => unread },
      contactFactory: { getContact: () => ({ isMuted: () => false, isShieldUser: () => false, isBrandContact: () => false }) },
      accountFactory: { isNotifyOpen: () => true, getUserName: () => '@me' }, $rootScope: { $on: (n, f) => { hooks[n] = f; } },
    };
    window.angular = { element: () => ({ injector: () => ({ get: (n) => services[n] }) }) };
    const enter = () => { document.body.className = 'loaded'; };
    const message = (rich) => { unread++; hooks['message:add:success'](); if (rich && !window.isFocus) new Notification('Practice friend', { body: 'Hello' }); };
    </script></body>
    """

    /// How many of the next connections get no answer.
    private nonisolated static let silent = OSAllocatedUnfairLock(initialState: 0)

    /// How many of the next pages arrive without what makes them work.
    private nonisolated static let half = OSAllocatedUnfairLock(initialState: 0)

    /// The server is gone. WebKit may have a connection ready from before, and must not get a page over that one.
    private nonisolated static let gone = OSAllocatedUnfairLock(initialState: false)

    private nonisolated static func serve(_ c: NWConnection) {
        c.start(queue: .global())
        if silent.withLock({ let quiet = $0 > 0; if quiet { $0 -= 1 }; return quiet }) {
            return c.receive(minimumIncompleteLength: 1 << 20, maximumLength: 1 << 20) { _, _, _, _ in c.cancel() }
        }
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            if gone.withLock({ $0 }) { return c.cancel() }
            let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let file = path.hasPrefix("/file/")
            let broken = !file && half.withLock { let b = $0 > 0; if b { $0 -= 1 }; return b }
            let body = Data((file ? "practice file" : broken ? "<!doctype html><body>Half a page</body>" : page).utf8)
            let kind = file ? "application/octet-stream\r\nContent-Disposition: attachment; filename=\"fq-check-\(path.dropFirst(6)).txt\"" : "text/html; charset=utf-8"
            c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: \(kind)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body,
                   completion: .contentProcessed { _ in c.cancel() })
        }
    }

    private static func wait(_ seconds: Double = 10, _ ok: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await ok() { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return await ok()
    }

    private static func run(_ folder: URL?) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let ig = InstagramProfiles.shared, model = AppModel.shared, loads = AccountPageLoads.shared, downloads = BrowserDownloads.shared
        for p in ig.profiles where p.isWeChat { ig.remove(p.id) } // left by a run that was stopped
        func profile(_ id: UUID) -> IGProfile? { ig.profiles.first { $0.id == id } }

        // 1. The real page.
        model.addWebAccount(site: "wechat")
        guard let id = ig.profiles.last(where: { $0.isWeChat })?.id else { check("account_added", false, "none"); return await finish() }
        ig.wake(id)
        check("account_added", profile(id)?.name == "WeChat 1" && profile(id)?.vpnMode == .off && profile(id)?.sleepAfter == 0 && model.filter == .instagram(id),
              "\(profile(id)?.name ?? "none") vpn=\(profile(id)?.vpnMode.rawValue ?? "?")")
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1100, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: InstagramPane(profileID: id).environment(model))
        window.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        window.orderFront(nil)
        let qr = "!!document.querySelector('.qrcode img') && document.querySelector('.qrcode img').naturalWidth > 100 && document.body.classList.contains('unlogin')"
        func real() async -> Bool {
            let answered = await wait(100) {
                if loads.failed[id] != nil { return true }
                return (try? await ig.webViews[id]?.evaluateJavaScript(qr)) as? Bool == true
            }
            return answered && loads.failed[id] == nil
        }
        let shown = await real() // WeChat's servers leave many connections without an answer: opened again by itself
        check("real_page_shows_its_code", shown && ig.webViews[id]?.url?.host == "web.wechat.com", "\(ig.webViews[id]?.url?.host ?? "none") \(loads.failed[id]?.message ?? "no failure")")
        check("real_page_is_signed_out", profile(id)?.signedIn != true && (ig.unread[id] ?? 0) == 0, "signedIn=\(String(describing: profile(id)?.signedIn))")
        if let folder, let web = ig.webViews[id], let image = try? await web.takeSnapshot(configuration: nil) { save(image, folder, "wechat-page.png") }
        if let folder { pictures(folder, model) }

        // 2. The practice page.
        guard let listener = try? NWListener(using: .tcp) else { check("server", false, "couldn't start"); return await finish() }
        listener.newConnectionHandler = { serve($0) }
        listener.start(queue: .global())
        _ = await wait(3) { (listener.port?.rawValue ?? 0) != 0 }
        let port = listener.port?.rawValue ?? 0, origin = "http://127.0.0.1:\(port)"
        guard let web = ig.webViews[id] else { check("page_kept", false, "gone"); return await finish() }
        func js(_ s: String) async -> Any? { try? await web.evaluateJavaScript(s) }
        web.load(URLRequest(url: URL(string: origin + "/")!))
        check("practice_page_opens", await wait { await js("typeof enter") as? String == "function" }, origin)
        check("its_sign_in_no_is_explained", ig.isSignedOutWeChat(web), "signed out")
        _ = await js("enter(); 1")
        check("sign_in_noticed", await wait { profile(id)?.signedIn == true } && !ig.isSignedOutWeChat(web), "\(String(describing: profile(id)?.signedIn))")
        check("only_wechats_servers_remembered", profile(id)?.webHost == nil, profile(id)?.webHost ?? "none")

        window.orderOut(nil)          // nobody looks at it any more
        ig.shown(nil)
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FrequencyTest/app.log")
        func posted() -> Int { AppLog.flush(); return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").components(separatedBy: "network=wechat").count - 1 }
        var before = posted()
        _ = await js("message(true); 1")
        check("unread_counted", await wait { ig.unread[id] == 1 }, "\(ig.unread[id] ?? -1)")
        try? await Task.sleep(for: .seconds(4))
        check("one_notification_with_who", posted() == before + 1, "\(posted() - before)")
        try? await Task.sleep(for: .seconds(3))
        before = posted()
        _ = await js("message(false); 1")
        check("notification_without_the_pages_own", await wait(8) { posted() == before + 1 }, "\(posted() - before), unread \(ig.unread[id] ?? -1)")

        // "Mark Everything as Read" takes the number away here; the page goes on counting them.
        let had = ig.unread[id] ?? -1
        check("number_cleared", ig.clearUnread([id]) == 1 && ig.unread[id] == 0, "\(had) → \(ig.unread[id] ?? -1)")
        try? await Task.sleep(for: .seconds(4))
        check("number_stays_away", ig.unread[id] == 0, "\(ig.unread[id] ?? -1)")
        _ = await js("message(false); 1")
        check("a_new_message_shows_again", await wait { ig.unread[id] == 1 }, "\(ig.unread[id] ?? -1)")
        try? await Task.sleep(for: .seconds(7)) // its notification

        for (button, name) in [("direct", "a link that is a download"), ("pop", "a link that opens a window")] {
            let old = Set(downloads.items.map(\.id)), windows = NSApp.windows.count
            _ = await js("document.getElementById('\(button)').click(); 1")
            _ = await wait { downloads.items.contains { !old.contains($0.id) && $0.state != .downloading } }
            let item = downloads.items.first { !old.contains($0.id) }
            let text = item?.destination.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            check("file_saved_\(button)", item?.state == .done && text == "practice file", "\(name): \(item.map { "\($0.state)" } ?? "nothing")")
            if let item { if let file = item.destination, file.lastPathComponent.contains("direct") || file.lastPathComponent.contains("fq-check") { try? FileManager.default.removeItem(at: file) }; downloads.dismiss(item.id) }
            check("no_empty_window_\(button)", await wait(3) { NSApp.windows.filter(\.isVisible).count <= windows }, "\(NSApp.windows.count) windows, \(windows) before")
        }

        before = posted()
        _ = await js("document.body.className = 'unlogin'; 1")
        check("sign_out_said", await wait { profile(id)?.signedIn == false && posted() == before + 1 } && ig.unread[id] == 0, "\(posted() - before)")

        // 3. A server that takes the connection and never answers, and is fine the third time.
        _ = await js("window.old = true; 1")
        silent.withLock { $0 = 2 }
        web.load(URLRequest(url: URL(string: origin + "/")!))
        check("still_trying_said", await wait(WeChatPolicy.secondsPerTry + 4) { loads.slow.contains(id) }, "\(loads.slow.count)")
        if let folder, let host = window.contentView, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.layoutSubtreeIfNeeded()
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("wechat-slow.png"))
        }
        check("opened_again_by_itself", await wait(WeChatPolicy.secondsPerTry + 10) { await js("!window.old && typeof enter === 'function'") as? Bool == true && loads.slow.isEmpty } && loads.failed[id] == nil, loads.failed[id]?.message ?? "no failure")

        // 4. The page arrives, but never what makes it work. Nobody looks at it.
        _ = await js("enter(); 1")
        check("signed_in_again", await wait { profile(id)?.signedIn == true }, "\(String(describing: profile(id)?.signedIn))")
        WeChatPage.shared.patienceScale = 0.05
        before = posted()
        for (round, name) in ["half_a_page_is_explained", "but_told_only_once"].enumerated() {
            half.withLock { $0 = WeChatPolicy.tries }
            web.load(URLRequest(url: URL(string: origin + "/")!))
            if round == 1 { _ = await wait(3) { loads.failed[id] == nil } }
            let said = await wait(40) { loads.failed[id]?.message == WeChatPolicy.notFinished }
            check(name, said && half.withLock({ $0 }) == 0 && !loads.slow.contains(id) && posted() == before + 1,
                  "\(loads.failed[id]?.message ?? "no failure"), \(half.withLock { $0 }) tries left, \(posted() - before) told")
        }
        half.withLock { $0 = 1 }
        web.load(URLRequest(url: URL(string: origin + "/")!))
        check("half_a_page_is_opened_again", await wait(15) { await js("typeof enter") as? String == "function" } && loads.failed[id] == nil, loads.failed[id]?.message ?? "no failure")
        try? await Task.sleep(for: .seconds(4))
        _ = await js("window.old = true; 1")
        try? await Task.sleep(for: .seconds(4))
        check("a_ready_page_is_left_alone", await js("window.old === true") as? Bool == true, "\(web.url?.host ?? "none")")
        WeChatPage.shared.patienceScale = 1

        // 5. A page that doesn't load, and Try Again.
        gone.withLock { $0 = true }
        listener.cancel()
        try? await Task.sleep(for: .milliseconds(300))
        web.load(URLRequest(url: URL(string: origin + "/")!))
        check("failure_said", await wait { loads.failed[id] != nil }, loads.failed[id]?.message ?? "none")
        check("failure_in_plain_words", loads.failed[id]?.message.lowercased().contains("tunnel") == false, loads.failed[id]?.message ?? "none")
        ig.reload(id)
        let again = await real() // never "finished loading": WeChat keeps a request open until someone scans the code
        check("try_again_opens_wechat", again && web.url?.host == "web.wechat.com", "\(web.url?.host ?? "none") \(loads.failed[id]?.message ?? "no failure")")

        // 6. The Mac runs low on memory. This page gets the messages, so it goes last and comes back.
        model.filter = .all
        ig.shown(nil)
        ig.handleMemoryPressure(critical: false)
        check("low_memory_keeps_it_open", ig.webViews[id] != nil, "\(ig.webViews.count) open")
        ig.handleMemoryPressure(critical: true)
        check("no_memory_closes_it", ig.webViews[id] == nil, "\(ig.webViews.count) open")
        ig.memoryIsFine()
        check("it_comes_back", ig.webViews[id] != nil, "\(ig.webViews.count) open")

        // 7. Settings that other accounts have too.
        ig.setRequireVPN(id, true)
        check("vpn_choice_is_the_macs", profile(id)?.vpnMode == .system && profile(id)?.usesDedicatedTunnel == false, "\(profile(id)?.vpnMode.rawValue ?? "?")")
        ig.setRequireVPN(id, false)
        check("vpn_off_again", profile(id)?.vpnMode == .off && profile(id)?.requireVPN == false, "\(profile(id)?.vpnMode.rawValue ?? "?")")
        let saved = profile(id).flatMap { try? JSONDecoder().decode(IGProfile.self, from: JSONEncoder().encode($0)) }
        check("saved_and_read_back", saved == profile(id), "\(saved?.site ?? "none")")
        window.contentView = nil
        window.close()
        ig.remove(id)
        check("account_removed", profile(id) == nil && ig.webViews[id] == nil, "gone")
        try? await Task.sleep(for: .seconds(4)) // its saved login is erased
        await finish()
    }

    private static func save(_ image: NSImage, _ folder: URL, _ name: String) {
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: folder.appendingPathComponent(name))
    }

    /// The toolbar and the sidebar with the account in them.
    private static func pictures(_ folder: URL, _ model: AppModel) {
        func draw(_ view: some View, _ name: String, _ size: NSSize?) {
            let host = NSHostingView(rootView: view.environment(model).background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(origin: .zero, size: size ?? host.fittingSize)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name))
        }
        draw(StudioToolbarContextual().padding(10), "wechat-toolbar.png", nil)
        draw(InstagramSidebarSection(dragging: .constant(nil), site: "wechat").padding(10).frame(width: 260), "wechat-sidebar.png", nil)
    }

    private static func finish() async {
        AppLog.write("check wechat: done failures=\(failures)")
        AppLog.flush()
        try? await Task.sleep(for: .milliseconds(300))
        exit(0)
    }
}
