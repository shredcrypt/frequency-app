import AppKit
import Observation
import SwiftUI

/// Test app only (`--check-chat-bottom <folder>`): the real chat screen and message box, off screen.
/// A message arrives, then the AI draft bar and "typing…" appear under the list (what used to hide the
/// newest message). Also: reading older messages is never pulled down by the draft bar, and a new
/// message brings you back. A plain list built the old way is measured too, to show the cause.
/// Nothing is sent; pictures are saved into the folder.
@MainActor
enum ChatBottomCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-chat-bottom") else { return }
        let folder = URL(fileURLWithPath: args.indices.contains(i + 1) ? args[i + 1] : NSTemporaryDirectory(), isDirectory: true)
        Task { await run(folder) }
    }

    @Observable final class Box {
        var rows: [MessageRow] = []
        var bar = false
    }

    private struct Chat: View {
        let box: Box
        let chat: ChatRow
        var body: some View { ConversationView(chat: chat, overrideMessages: box.rows) }
    }

    /// The list as it was before the fix: only "start at the bottom" and "jump when a message arrives".
    private struct OldWay: View {
        let box: Box
        var body: some View {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(box.rows, id: \.id) { m in Text(m.body).frame(maxWidth: .infinity, alignment: .leading).padding(8).id(m.id) }
                        }
                    }
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: box.rows.last?.id) { _, id in if let id { proxy.scrollTo(id, anchor: .bottom) } }
                }
                if box.bar { Color.purple.frame(height: 88) }
                Color.gray.frame(height: 50)
            }
        }
    }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            AppLog.write("check chat-bottom: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
            if !ok { failures.append(name) }
        }
        let model = AppModel.shared
        let ai = AIDrafts.shared
        let chatID: Int64 = 9_000_007
        let chat = ChatRow(id: chatID, accountID: 1, network: "signal", kind: "dm", title: "Sam", lastTS: 0, lastPreview: "", lastSender: "",
                           lastFromMe: false, unread: 0, markedUnread: false, pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
        let now = Int64(Date().timeIntervalSince1970 * 1000) - 3_600_000
        func row(_ n: Int64, mine: Bool) -> MessageRow {
            MessageRow(id: 9_700_000 + n, chatID: chatID, remoteID: nil, senderName: mine ? "" : "Sam", isFromMe: mine, ts: now + n * 20_000, kind: "text",
                       body: n % 7 == 3 ? "Message \(n): a longer one that wraps onto a second line so the rows are not all the same height, like a real chat" : "Message \(n)",
                       replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: "", attachments: [])
        }
        let box = Box()
        box.rows = (1...40).map { row($0, mine: $0 % 3 == 0) }
        let size = NSSize(width: 760, height: 900)
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Chat(box: box, chat: chat).environment(model).frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)))
        win.contentView = host
        win.orderFront(nil)
        func settle(_ s: Double = 1.5) async { try? await Task.sleep(for: .seconds(s)); host.layoutSubtreeIfNeeded() }
        func shot(_ name: String) {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("shot-\(name).png"))
        }
        await settle(3)
        check("starts_at_newest", gap(host) <= 2, "gap=\(fmt(gap(host)))")

        box.rows.append(row(41, mine: false))
        await settle()
        check("new_message_in_view", gap(host) <= 2, "gap=\(fmt(gap(host)))")

        // The draft arrives a moment after the message and the bar appears under the list.
        ai.drafts[chatID] = AIDraft(chatID: chatID, text: "haha see you there", model: "test-model", latencyMs: 1200)
        await settle()
        let barShown = (list(host)?.contentView.bounds.height ?? 0) < size.height - 120
        check("draft_bar_shown", barShown, "list height=\(fmt(list(host)?.contentView.bounds.height ?? 0))")
        check("draft_bar_keeps_newest_in_view", gap(host) <= 2, "gap=\(fmt(gap(host)))")
        shot("after-draft")

        model.typing[chatID] = ""
        await settle()
        check("typing_keeps_newest_in_view", gap(host) <= 2, "gap=\(fmt(gap(host)))")
        model.typing[chatID] = nil
        // The newest message grows after it arrived (a photo or link preview finishing loading).
        if let last = box.rows.popLast() {
            box.rows.append(MessageRow(id: last.id, chatID: chatID, remoteID: nil, senderName: "Sam", isFromMe: false, ts: last.ts, kind: "text",
                                       body: String(repeating: "A photo finished loading and made this message much taller. ", count: 12),
                                       replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: "", attachments: []))
        }
        await settle()
        check("growing_newest_stays_in_view", gap(host) <= 2, "gap=\(fmt(gap(host)))")
        ai.drafts[chatID] = nil
        await settle()
        check("draft_gone_still_at_newest", gap(host) <= 2, "gap=\(fmt(gap(host)))")

        // Reading older messages: the draft bar must not move you.
        if let sv = list(host) {
            let y: CGFloat = sv.documentView?.isFlipped == true ? 200 : (sv.documentView?.frame.height ?? 0) - 200 - sv.contentView.bounds.height
            sv.contentView.scroll(to: NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(sv.contentView)
        }
        await settle(1)
        let readingGap = gap(host)
        ai.drafts[chatID] = AIDraft(chatID: chatID, text: "lol", model: "test-model")
        await settle()
        let after = gap(host)
        check("reading_older_left_alone", readingGap > 300 && abs(after - readingGap) <= 120,
              "gap before=\(fmt(readingGap)) after=\(fmt(after))")
        box.rows.append(row(42, mine: false))
        await settle()
        check("new_message_brings_you_back", gap(host) <= 2, "gap=\(fmt(gap(host)))")
        shot("new-message-while-reading")
        ai.drafts[chatID] = nil

        // Control: the list built the old way, same steps.
        let old = Box()
        old.rows = box.rows
        win.contentView = NSHostingView(rootView: OldWay(box: old).frame(width: size.width, height: size.height))
        let oldHost = win.contentView!
        await settle(2)
        old.rows.append(row(43, mine: false))
        try? await Task.sleep(for: .seconds(1))
        old.bar = true
        try? await Task.sleep(for: .seconds(1.5))
        oldHost.layoutSubtreeIfNeeded()
        AppLog.write("check chat-bottom: old way after the bar appears gap=\(fmt(gap(oldHost))) (88 = the newest message was hidden)")

        win.contentView = nil
        win.close()
        AppLog.write("check chat-bottom: done failures=\(failures.count)\(failures.isEmpty ? "" : " " + failures.joined(separator: ","))")
        NSApp.terminate(nil)
    }

    private static func fmt(_ v: CGFloat) -> String { String(format: "%.0f", v) }

    /// The message list: the tallest vertical scroll view in the window.
    private static func list(_ root: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, s.hasVerticalScroller || s.documentView != nil,
               (s.documentView?.frame.height ?? 0) > (best?.documentView?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        walk(root)
        return best
    }

    /// How far below the visible area the end of the list is (0 = the newest message is in view).
    private static func gap(_ root: NSView) -> CGFloat {
        guard let s = list(root), let doc = s.documentView else { return -1 }
        let b = s.contentView.bounds
        return doc.isFlipped ? doc.frame.height - b.maxY : b.minY - doc.frame.minY
    }
}
