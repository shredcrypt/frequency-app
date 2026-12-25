import AppKit
import SwiftUI
import WebKit

/// Test app only (`--check-mail-render`): builds a pretend conversation with one real HTML email,
/// lays it out in a window parked far off every screen, and writes what the layout actually did to
/// app.log — how many points of space the email body got and how tall its page is. Nothing touches
/// the database, no mail is fetched, and the real Frequency app ignores the flag.
@MainActor
enum MailRenderCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-mail-render") else { return }
        Task { await run() }
    }

    /// Shaped like the Google review notification that showed up blank: a heading, a few lines of
    /// text and one blocked remote image.
    private static let html = """
        <div style="font:13px -apple-system;color:#5f6368">Corner Cafe replied to your review on Google</div>
        <h2 style="font:21px -apple-system;margin:16px 0 6px">Corner Cafe</h2>
        <p style="font:14px -apple-system;line-height:1.45">Thanks for taking the time to review us, Sam. We are glad the flat white and the garden seats made the morning.</p>
        <p style="font:14px -apple-system;line-height:1.45">If anything was not right, reply here and we will put it right.</p>
        <p style="font:14px -apple-system"><img src="https://maps.gstatic.com/tactile/checkin/blue_checkin_48dp.png" width="16" height="16" alt=""> <a href="https://maps.google.com/maps/place">View the reply on Google Maps</a></p>
        """

    private static func chatRow() -> ChatRow {
        ChatRow(id: -301, accountID: -1, network: "gmail", kind: "mail_thread",
                title: "Corner Cafe replied to your review on Google",
                lastTS: 0, lastPreview: "", lastSender: "", lastFromMe: false, unread: 0, markedUnread: false,
                pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "personal", draft: "")
    }

    private static func message(_ id: Int64, chat: Int64, fromMe: Bool, _ body: String, _ ts: Int64) -> MessageRow {
        MessageRow(id: id, chatID: chat, remoteID: nil, senderName: fromMe ? "Me" : "Corner Cafe",
                   isFromMe: fromMe, ts: ts, kind: "text", body: body, replyTo: nil, status: "",
                   queuedUntil: 0, reactions: [], error: "")
    }

    private static func webViews(in view: NSView) -> [WKWebView] {
        var found: [WKWebView] = []
        if let w = view as? WKWebView { found.append(w) }
        for s in view.subviews { found += webViews(in: s) }
        return found
    }

    /// macOS WKWebView keeps the page inside a private NSScrollView; this reads a number out of the
    /// rendered page itself (the text is already on screen, so this only reports it).
    private static func jsNumber(_ w: WKWebView, _ script: String) async -> Double {
        await withCheckedContinuation { cont in
            w.evaluateJavaScript(script) { value, _ in
                cont.resume(returning: (value as? NSNumber)?.doubleValue ?? 0)
            }
        }
    }

    private static func wheelEvent(_ dy: CGFloat) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: Int32(dy), wheel2: 0, wheel3: 0) else { return nil }
        return NSEvent(cgEvent: cg)
    }

    /// A long thread must scroll with the wheel, including when the pointer is over an email body.
    private static func scrollStage(window: NSWindow) async {
        let chat = chatRow()
        var messages: [MessageRow] = []
        var infos: [Int64: MailInfo] = [:]
        for i in 0..<12 {
            let m = message(Int64(-2000 - i), chat: chat.id, fromMe: i % 2 == 1,
                            "Message \(i + 1): one line of text, so the thread is long enough to scroll.",
                            Int64(1_764_000_000_000 - Int64(i) * 60_000))
            messages.append(m)
            infos[m.id] = MailInfo(subject: chat.title, from: "Corner Cafe <reviews@google.com>",
                                   to: ["sam@example.com"], cc: [], labels: ["INBOX"], hasBody: true)
        }
        let host = NSHostingView(rootView: AnyView(
            MailThreadContent(chat: chat, messages: messages, infos: infos, bodyLoader: { _ in
                ["text": "Plain text version.", "html": html, "attachments": []] as [String: Any]
            })
            .environment(AppModel.shared)
        ))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        window.setContentSize(NSSize(width: 900, height: 700))
        window.contentView = host
        try? await Task.sleep(for: .seconds(3))

        guard let wv = webViews(in: host).first else {
            AppLog.write("mail render check: FAIL — scrolling: no email body to test")
            return
        }
        guard let outer = wv.enclosingScrollView else {
            AppLog.write("mail render check: FAIL — scrolling: the thread has no scroll view")
            return
        }
        let viewport = outer.contentView.bounds.height
        let content = outer.documentView?.frame.height ?? 0
        let delta = wheelEvent(-120)?.scrollingDeltaY ?? -1

        func origin() -> CGFloat { outer.contentView.bounds.origin.y }
        func reset() {
            outer.contentView.scroll(to: .zero)
            outer.reflectScrolledClipView(outer.contentView)
        }

        reset()
        let beforeDirect = origin()
        if let e = wheelEvent(-120) { outer.scrollWheel(with: e) }
        let direct = origin() - beforeDirect

        // The thread itself must be able to scroll (content taller than the window).
        reset()
        outer.contentView.scroll(to: NSPoint(x: 0, y: 160))
        outer.reflectScrolledClipView(outer.contentView)
        let canScroll = origin() > 100
        reset()

        // And a wheel event over the email body must leave the page for the thread.
        let point = wv.convert(NSPoint(x: wv.bounds.midX, y: wv.bounds.midY), to: nil)
        let target = window.contentView?.hitTest(point)
        let beforeHandoff = MailWebView.handedOff
        if let e = wheelEvent(-120) { target?.scrollWheel(with: e) }
        let handedOff = MailWebView.handedOff - beforeHandoff

        AppLog.write("mail render check: scroll viewport=\(Int(viewport)) content=\(Int(content))"
                     + " delta=\(Int(delta)) direct=\(Int(direct)) canScroll=\(canScroll)"
                     + " handedOff=\(handedOff)"
                     + " target=\(target.map { String(describing: type(of: $0)) } ?? "none")")
        if content > viewport, canScroll, handedOff > 0 {
            AppLog.write("mail render check: PASS — a wheel over the email scrolls the thread")
        } else {
            AppLog.write("mail render check: FAIL — the thread does not scroll"
                         + " (content \(Int(content)) vs viewport \(Int(viewport)),"
                         + " canScroll \(canScroll), handedOff \(handedOff))")
        }
    }

    private static func run() async {
        try? await Task.sleep(for: .seconds(2)) // let the app finish starting
        AppLog.write("mail render check: start")

        let chat = chatRow()
        let newest = message(-1302, chat: chat.id, fromMe: false, "Corner Cafe replied to your review on Google", 1_764_000_000_000)
        let older = message(-1301, chat: chat.id, fromMe: true, "Left a review about the flat white.", 1_763_900_000_000)
        let infos: [Int64: MailInfo] = [
            newest.id: MailInfo(subject: chat.title, from: "Corner Cafe <reviews@google.com>",
                                to: ["sam@example.com"], cc: [], labels: ["INBOX"], hasBody: true),
            older.id: MailInfo(subject: chat.title, from: "Me <sam@example.com>",
                               to: ["reviews@google.com"], cc: [], labels: ["SENT"], hasBody: true)
        ]

        let host = NSHostingView(rootView: AnyView(
            MailThreadContent(chat: chat, messages: [newest, older], infos: infos, bodyLoader: { id in
                AppLog.write("mail render check: body asked for message \(id)")
                return ["text": "Plain text version of the reply.", "html": html, "attachments": []] as [String: Any]
            })
            .environment(AppModel.shared)
        ))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 760)

        let window = MailCheckWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 900, height: 760),
                                     styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = host
        // Parked far outside every display, so nothing appears on screen.
        window.orderFrontRegardless()
        AppLog.write("mail render check: window at \(Int(window.frame.origin.x)),\(Int(window.frame.origin.y))")

        var found: [WKWebView] = []
        var pageTall = 0.0
        var textLength = 0.0
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(250))
            found = webViews(in: host)
            guard let w = found.first else { continue }
            pageTall = await jsNumber(w, "document.documentElement.scrollHeight")
            textLength = await jsNumber(w, "document.body.innerText.trim().length")
            if pageTall > 40, textLength > 40 { break }
        }
        var nameFound = 0.0
        if let w = found.first {
            nameFound = await jsNumber(w, "document.body.innerText.includes('Corner Cafe') ? 1 : 0")
        }

        AppLog.write("mail render check: webviews=\(found.count) hostHeight=\(Int(host.fittingSize.height))")
        for (i, w) in found.enumerated() {
            AppLog.write("mail render check: view \(i) space \(Int(w.frame.width))x\(Int(w.frame.height))"
                         + ", needed=\(Int(MailBodySizing.height(measured: pageTall)))")
        }
        AppLog.write("mail render check: page tall=\(Int(pageTall)) text=\(Int(textLength)) characters"
                     + " senderNameShown=\(nameFound == 1)")

        // Give SwiftUI the moment it needs to apply the reported height, then look again.
        try? await Task.sleep(for: .seconds(2))
        host.layoutSubtreeIfNeeded()
        found = webViews(in: host)
        let settled = found.first?.frame.height ?? 0
        var finalPage = pageTall
        if let w = found.first {
            finalPage = await jsNumber(w, "Math.max(document.body.scrollHeight, document.documentElement.scrollHeight)")
        }
        let wanted = MailBodySizing.height(measured: finalPage)
        AppLog.write("mail render check: settled body height=\(Int(settled)), page tall=\(Int(finalPage)),"
                     + " wanted=\(Int(wanted)), webviews=\(found.count)")
        if settled >= wanted - 2, finalPage > 100, textLength > 40, nameFound == 1 {
            AppLog.write("mail render check: PASS — the email body has \(Int(settled)) points of space"
                         + " and \(Int(textLength)) characters of text")
        } else {
            AppLog.write("mail render check: FAIL — the email body is empty or has no space")
        }

        // A narrower window must re-measure the email, or text would be cut off.
        window.setContentSize(NSSize(width: 620, height: 760))
        try? await Task.sleep(for: .seconds(2))
        found = webViews(in: host)
        let narrow = found.first?.frame.height ?? 0
        var narrowPage = 0.0
        if let w = found.first {
            narrowPage = await jsNumber(w, "Math.max(document.body.scrollHeight, document.documentElement.scrollHeight)")
        }
        AppLog.write("mail render check: narrow body height=\(Int(narrow)), page tall=\(Int(narrowPage))")
        if narrow >= MailBodySizing.height(measured: narrowPage) - 2, narrowPage > 200 {
            AppLog.write("mail render check: PASS — a narrower window re-measures the email")
        } else {
            AppLog.write("mail render check: FAIL — the email did not re-measure after a resize")
        }

        // Two open emails at once must each keep their own page. (One shared web view used to be
        // pulled into the second one, leaving the first blank.)
        let second = NSHostingView(rootView: AnyView(
            TwoMailBodies(short: "<p style=\"font:14px -apple-system\">A short reply.</p>",
                          long: "<p style=\"font:14px -apple-system\">A longer reply that needs several lines of its own so the two bodies have different heights.</p>"
                              + "<p style=\"font:14px -apple-system\">Second paragraph.</p>"
                              + "<p style=\"font:14px -apple-system\">Third paragraph.</p>")
                .environment(AppModel.shared)
        ))
        second.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        window.contentView = second
        try? await Task.sleep(for: .seconds(3))
        let both = webViews(in: second)
        var bothText = [Double]()
        for w in both { bothText.append(await jsNumber(w, "document.body.innerText.trim().length")) }
        AppLog.write("mail render check: two bodies webviews=\(both.count)"
                     + " heights=\(both.map { Int($0.frame.height) }) text=\(bothText.map { Int($0) })")
        if both.count == 2, both.allSatisfy({ $0.frame.height > 100 }), bothText.allSatisfy({ $0 > 10 }) {
            AppLog.write("mail render check: PASS — two open emails each keep their own page")
        } else {
            AppLog.write("mail render check: FAIL — two open emails share or lose a page")
        }

        await scrollStage(window: window)

        window.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(400))
        AppLog.write("mail render check: done")
        NSApp.terminate(nil)
    }
}

/// Two HTML bodies side by side, each sized from its own page — the "two messages open" case.
private struct TwoMailBodies: View {
    let short: String
    let long: String
    @State private var shortHeight: CGFloat = 0
    @State private var longHeight: CGFloat = 0

    var body: some View {
        HStack(spacing: 0) {
            MailHTMLView(html: short, allowRemote: false, contentHeight: $shortHeight)
                .frame(width: 440, height: MailBodySizing.height(measured: shortHeight))
            MailHTMLView(html: long, allowRemote: false, contentHeight: $longHeight)
                .frame(width: 440, height: MailBodySizing.height(measured: longHeight))
        }
    }
}

/// A window that stays exactly where it is put — AppKit otherwise pulls windows back onto a screen,
/// which would make a background check flash on the person's display.
private final class MailCheckWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
