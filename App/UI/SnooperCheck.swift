import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-snooper <folder>`): draws the real window (tabs, sidebar, chats, a chat)
/// and a real email thread far off every screen, and compares the pixels with Snooper Mode off, on,
/// and on with the pointer over one item. Pictures are written to the folder.
@MainActor
enum SnooperCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-snooper") else { return }
        NSApp.setActivationPolicy(.accessory)
        let dir = URL(fileURLWithPath: args.indices.contains(i + 1) ? args[i + 1] : NSTemporaryDirectory())
        Task { await run(dir) }
    }

    private static func log(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check snooper: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
    }

    /// What the window server really draws, web pages and blur included (a view's own cached drawing
    /// leaves both out). An app may always capture its own windows.
    private static func picture(_ win: NSWindow) -> CGImage? {
        typealias Fn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(sym, to: Fn.self)(.null, 8, UInt32(win.windowNumber), 1)?.takeRetainedValue()
    }

    /// How much neighbouring pixels differ inside `rect` (points, from the top left). Text is sharp; blur is not.
    private static func sharpness(_ image: CGImage, _ rect: CGRect, _ win: NSWindow) -> Double {
        let scale = CGFloat(image.width) / win.frame.width
        let r = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let part = image.cropping(to: r) else { return -1 }
        let w = part.width, h = part.height
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return -1 }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        var edges = 0
        for y in 0..<h { for x in 1..<w where abs(Int(px[y * w + x]) - Int(px[y * w + x - 1])) > 24 { edges += 1 } }
        return Double(edges) / Double(max(1, w * h)) * 1000
    }

    /// Sends the pointer to a place in the window the way AppKit does, without moving the real pointer.
    private static func point(_ p: CGPoint, in win: NSWindow) {
        let at = NSPoint(x: p.x, y: win.frame.height - p.y)
        guard let e = NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0),
              let root = win.contentView else { return }
        func walk(_ v: NSView) {
            for area in v.trackingAreas where area.options.contains(.mouseMoved) {
                // SwiftUI ignores a moving pointer until it has been told the pointer came in.
                // macOS may also have said "left" by itself (the real pointer is elsewhere), so always out, then in.
                for type in [NSEvent.EventType.mouseExited, .mouseEntered] {
                    guard let edge = NSEvent.enterExitEvent(with: type, location: at, modifierFlags: [], timestamp: e.timestamp,
                                                            windowNumber: win.windowNumber, context: nil, eventNumber: 0,
                                                            trackingNumber: unsafeBitCast(area, to: Int.self), userData: nil) else { continue }
                    if type == .mouseExited { (area.owner as? NSResponder)?.mouseExited(with: edge) }
                    else { (area.owner as? NSResponder)?.mouseEntered(with: edge) }
                }
                (area.owner as? NSResponder)?.mouseMoved(with: e)
            }
            v.subviews.forEach(walk)
        }
        walk(root)
    }

    private static func window(_ view: some View, _ size: NSSize) -> NSWindow {
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier("studio-snooper")
        win.isReleasedWhenClosed = false
        win.appearance = NSAppearance(named: .aqua)
        win.contentView = NSHostingView(rootView: view.environment(AppModel.shared))
        win.setContentSize(size)
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.orderFront(nil)
        return win
    }

    private static func hideOthers() {
        for w in NSApp.windows where w.identifier?.rawValue != "studio-snooper" {
            w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
            w.orderOut(nil)
        }
    }

    private static func pages(_ v: NSView) -> [WKWebView] { ((v as? WKWebView).map { [$0] } ?? []) + v.subviews.flatMap(pages) }

    /// WebKit stops drawing in a window nobody can see; the check needs it to draw.
    private static func keepDrawing(_ win: NSWindow) {
        let s = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        typealias Fn = @convention(c) (AnyObject, Selector, Bool) -> Void
        for page in win.contentView.map(pages) ?? [] where page.responds(to: s) {
            unsafeBitCast(page.method(for: s), to: Fn.self)(page, s, false)
        }
    }

    private static func run(_ dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        hideOthers()
        let wasOn = Snooper.shared.on
        Snooper.shared.on = false
        try? await Task.sleep(for: .milliseconds(800))
        hideOthers()

        func shoot(_ win: NSWindow, _ name: String) async -> CGImage? {
            try? await Task.sleep(for: .milliseconds(700))
            hideOthers()
            guard let img = picture(win) else { log(name, false, "no picture"); return nil }
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                .write(to: dir.appendingPathComponent(name + ".png"))
            return img
        }
        /// Sharp → blurred → sharp again only where the pointer is.
        func compare(_ win: NSWindow, _ tag: String, _ areas: [(String, CGRect)]) async {
            Snooper.shared.on = false
            guard let off = await shoot(win, tag + "-off") else { return }
            Snooper.shared.on = true
            guard let on = await shoot(win, tag + "-on") else { return }
            for (name, r) in areas {
                let a = sharpness(off, r, win), b = sharpness(on, r, win)
                log("\(name)_blurred", a > 3 && b < a * 0.25, String(format: "edges %.1f to %.1f", a, b))
            }
            for (i, (name, r)) in areas.enumerated() {
                point(CGPoint(x: r.midX, y: r.midY), in: win)
                guard let over = await shoot(win, "\(tag)-hover-\(name)") else { continue }
                let a = sharpness(off, r, win), c = sharpness(over, r, win)
                let other = areas[(i + 1) % areas.count]
                let d = sharpness(over, other.1, win), e = sharpness(off, other.1, win)
                log("\(name)_clear_under_pointer", c > a * 0.7 && d < e * 0.25,
                    String(format: "edges %.1f of %.1f, \(other.0) %.1f of %.1f", c, a, d, e))
            }
            point(CGPoint(x: -50, y: -50), in: win)
        }

        // Rows on their own, at known places: the same views the window uses.
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        func chat(_ id: Int64, _ kind: String, _ title: String) -> ChatRow {
            ChatRow(id: id, accountID: 901, network: kind == "dm" ? "signal" : "gmail", kind: kind, title: title, lastTS: now,
                    lastPreview: "The weather was fine and the tent is dry again", lastSender: "Oliver Stonefield", lastFromMe: false,
                    unread: 1, markedUnread: false, pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "work", draft: "")
        }
        let account = Account(id: 901, network: "gmail", remoteID: "someone.long.address@example.com", displayName: "Mail",
                              space: "work", enabled: true, state: "connected", stateDetail: "")
        let tab = AppTab(id: "net:signal", filter: .network("signal"), title: "Signal conversation tab", network: "signal")
        let rows = VStack(alignment: .leading, spacing: 0) {
            SidebarTabRow(tab: tab, selected: false).frame(height: 60)
            SidebarRow(filter: .account(901), title: account.remoteID, network: "gmail", state: "connected", detail: "").frame(height: 60)
            ChatRowView(chat: chat(1, "dm", "Oliver Stonefield Junior")).frame(height: 80)
            MailRowView(chat: chat(2, "mail_thread", "Your invoice for the month"), account: account).frame(height: 100)
            ChatHeaderBar(chat: chat(1, "dm", "Oliver Stonefield Junior")).frame(height: 60)
            Spacer(minLength: 0)
        }
        .frame(width: 420, height: 400).background(.white)
        let rowsWin = window(rows, NSSize(width: 420, height: 400))
        await compare(rowsWin, "rows", [
            ("tab_row", CGRect(x: 30, y: 10, width: 200, height: 40)),
            ("sidebar_row", CGRect(x: 30, y: 70, width: 240, height: 40)),
            ("chat_row", CGRect(x: 55, y: 125, width: 300, height: 60)),
            ("email_row", CGRect(x: 20, y: 205, width: 300, height: 80)),
            ("chat_header", CGRect(x: 48, y: 305, width: 160, height: 45)),
        ])
        rowsWin.contentView = nil
        rowsWin.close()

        // The real top bar.
        let browser = BrowserModel.shared, model = AppModel.shared
        let savedTabs = browser.tabs, savedActive = browser.activeID
        browser.tabs = ["Quarterly numbers page", "Apartment offer", "Reading list notes"].enumerated().map {
            BrowserTab(id: "snoop-\($0.offset)", title: $0.element, address: "https://example.com/\($0.offset)", pinned: false, unloaded: true,
                       separateData: false, privatePage: false, profile2: false, idleSeconds: 0, leanTube: false)
        }
        let barWin = window(StudioTabBar(), NSSize(width: 1000, height: 42))
        AppLog.write("check snooper: top bar tabs \(model.tabs.map(\.title))")
        await compare(barWin, "topbar", [("top_tabs_left", CGRect(x: 70, y: 8, width: 120, height: 26)),
                                         ("top_tabs_right", CGRect(x: 270, y: 8, width: 120, height: 26))])
        barWin.contentView = nil
        barWin.close()
        browser.restoreSession(tabs: savedTabs, activeID: savedActive)

        // A real email thread: one short message and one far taller than the window.
        let thread = chat(-301, "mail_thread", "Your invoice for the month")
        func mail(_ id: Int64, _ ts: Int64) -> MessageRow {
            MessageRow(id: id, chatID: thread.id, remoteID: nil, senderName: "Oliver Stonefield", isFromMe: false, ts: ts, kind: "text",
                       body: "Plain words of this email", replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: "")
        }
        let messages = [mail(-1, now), mail(-2, now - 60_000)]
        let infos = Dictionary(uniqueKeysWithValues: messages.map {
            ($0.id, MailInfo(subject: thread.title, from: "Oliver Stonefield <oliver@example.com>", to: ["me@example.com"], cc: [], labels: ["INBOX"], hasBody: true))
        })
        var loads = 0
        let html = (1...400).map { "<p>Line \($0) of a long private email with words in it.</p>" }.joined()
        let mailWin = window(MailThreadContent(chat: thread, messages: messages, infos: infos, bodyLoader: { _ in
            loads += 1
            return ["text": "Plain", "html": html, "attachments": []] as [String: Any]
        }).frame(width: 800, height: 700).background(.white), NSSize(width: 800, height: 700))
        // As soon as the email's page exists, before it loads, or it never draws out of sight.
        for _ in 0..<200 {
            keepDrawing(mailWin)
            if !(mailWin.contentView.map(pages) ?? []).isEmpty { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .seconds(3))
        let tall = mailWin.contentView.map(pages)?.first?.frame.height ?? 0
        await compare(mailWin, "email", [("email_body", CGRect(x: 30, y: 260, width: 400, height: 380)),
                                         ("email_subject", CGRect(x: 18, y: 10, width: 300, height: 36))])
        log("email_not_reloaded", loads == 1, "loads \(loads), email is \(Int(tall)) points tall")
        mailWin.contentView = nil
        mailWin.close()

        Snooper.shared.on = wasOn
        AppLog.write("check snooper: done")
        NSApp.terminate(nil)
    }
}
