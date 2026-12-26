import AppKit
import CSQLCipher
import Observation
import SwiftUI

/// Test app only (`--check-chat-open <folder> [--part open|back] [--rounds N] [--all-shots]`): opens made-up chats the way a click does (the real
/// chat pane, the real library reads) and looks at the picture: are there messages in the visible part of
/// the list, and is the newest one at the bottom? An open chat that shows an empty list is the failure this
/// looks for. Then it scrolls back through older messages and lets a new one arrive.
/// Messages go into the test app's own empty library and are removed afterwards. Nothing is sent.
@MainActor
enum ChatOpenCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-chat-open") else { return }
        folder = URL(fileURLWithPath: args.indices.contains(i + 1) ? args[i + 1] : NSTemporaryDirectory(), isDirectory: true)
        Task { await run() }
    }

    /// `--part open` only opens and resizes, `--part back` only reads back; without it, both. Each part has its own
    /// chats, so the two can run at the same time.
    private static let part = CommandLine.arguments.firstIndex(of: "--part").flatMap { CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil }
    private static let base: Int64 = part == "back" ? 9_210_000 : 9_200_000
    private static let account = base + 1
    private static let tag = "check chat-open" + (part.map { "-\($0)" } ?? "")
    /// Chat id → how many messages it has.
    private static let chats: [(id: Int64, count: Int)] = [(base + 10, 6), (base + 11, 60), (base + 12, 149), (base + 13, 420), (base + 14, 1000)]
    private static var db: OpaquePointer?

    private static var results = ""
    /// The log, and `result<part>.txt` in the folder: two test apps writing to one log at once lose lines.
    private static func say(_ line: String) {
        AppLog.write("\(tag): \(line)")
        results += line + "\n"
        try? results.write(to: folder.appendingPathComponent("result\(part.map { "-\($0)" } ?? "").txt"), atomically: true, encoding: .utf8)
    }

    private static func sql(_ s: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, s, nil, nil, &err) != SQLITE_OK {
            say("FAIL database: \(err.map { String(cString: $0) } ?? "?")")
            sqlite3_free(err)
        }
    }

    private static func cleanUp() {
        let ids = chats.map { "\($0.id)" }.joined(separator: ",")
        sql("DELETE FROM messages WHERE chat_id IN (\(ids)); DELETE FROM chats WHERE account_id = \(account); DELETE FROM accounts WHERE id = \(account)")
    }

    /// The chat pane, the way the window shows it: gone while another tab is on screen, any width.
    @Observable final class Place { var shown = true; var width: CGFloat = 1000 }

    private struct Pane: View {
        let place: Place
        var body: some View {
            Group { if place.shown { ChatDetailPane() } else { Color.clear } }.frame(width: place.width, height: 780)
        }
    }

    private static var folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)

    private static func run() async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = AppModel.shared
        var failures = 0
        func finish() {
            say("done failures=\(failures)")
            NSApp.terminate(nil)
        }
        for _ in 0..<100 where model.db == nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard model.db != nil, let key = try? KeychainKey.databaseKey(),
              sqlite3_open_v2(CoreClient.databaseURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            say("FAIL test library did not open"); failures += 1; finish(); return
        }
        sql("PRAGMA hexkey = '\(key.map { String(format: "%02x", $0) }.joined())'")
        sql("PRAGMA busy_timeout = 3000")
        cleanUp()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        sql("INSERT INTO accounts (id, network, remote_id, display_name, enabled, created_at) VALUES (\(account), 'signal', 'chat-open-check-\(base)', 'Check', 0, \(now))")
        sql("BEGIN")
        var mid = base + 100
        for c in chats {
            sql("INSERT INTO chats (id, account_id, remote_id, title, last_ts, unread, muted_until) VALUES (\(c.id), \(account), 'o\(c.id)', 'Chat with \(c.count)', \(now), 0, -1)")
            for n in 0..<c.count {
                mid += 1
                // Like a real chat: mostly short lines, some long ones, now and then a very long one, gaps in time.
                let body: String
                switch n % 11 {
                case 3, 8: body = "Message \(n): " + String(repeating: "a longer one that wraps onto more lines, like real chats do. ", count: 3)
                case 6: body = "Message \(n): " + String(repeating: "somebody tells a whole story here and it goes on for quite a while. ", count: 14)
                default: body = "Message \(n)"
                }
                let mine = n % 3 == 0
                sql("INSERT INTO messages (id, chat_id, sender_name, is_from_me, ts, body) VALUES (\(mid), \(c.id), '\(mine ? "" : "Sam")', \(mine ? 1 : 0), \(now - Int64(c.count - n) * (n % 5 == 0 ? 60_000 : 59_000) * 12), '\(body)')")
            }
        }
        sql("COMMIT")

        let size = NSSize(width: 1000, height: 780)
        let win = NSWindow(contentRect: NSRect(origin: NSPoint(x: -40_000, y: -40_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.appearance = NSAppearance(named: .darkAqua)
        let place = Place()
        let host = NSHostingView(rootView: Pane(place: place).environment(model).frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)))
        win.contentView = host
        win.orderFront(nil)
        try? await Task.sleep(for: .seconds(1))

        /// `moved`: how far the message you were reading went down after scrolling up 400 pt (nil: it left the screen).
        func look(_ name: String, atNewest: Bool = true, reading: Bool = false, moved: CGFloat? = nil) {
            let (ink, geo) = sight(host)
            let full = model.messages.count > 10 ? 0.85 : 0.35
            let ok = ink.filled > full && (atNewest ? geo.gap <= 2 : geo.gap > 250) && (!reading || (moved.map { $0 > -5 && $0 < 460 } ?? false))
            if !ok { failures += 1 }
            say("\(ok ? "PASS" : "FAIL") \(name) rows with something in them=\(Int(ink.filled * 100))% list=\(Int(geo.doc)) visible=\(Int(geo.visible)) gap=\(Int(geo.gap)) loaded=\(model.messages.count)\(reading ? " message moved=\(moved.map { "\(Int($0))" } ?? "GONE")" : "")")
            if !ok || CommandLine.arguments.contains("--all-shots"), let rep = ink.rep {
                try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("shot-\(name).png"))
            }
        }
        let args = CommandLine.arguments
        let rounds = args.firstIndex(of: "--rounds").flatMap { args.indices.contains($0 + 1) ? Int(args[$0 + 1]) : nil } ?? 3
        var stalls: [Double] = []
        for round in 1...rounds where part != "back" {
            for c in chats {
                var worst = 0.0, last = CFAbsoluteTimeGetCurrent()
                let t = Timer(timeInterval: 0.002, repeats: true) { _ in let n = CFAbsoluteTimeGetCurrent(); worst = max(worst, n - last); last = n }
                RunLoop.main.add(t, forMode: .common)
                                model.selectedChatID = c.id
                // Quick and slow looks: a list that is empty for good is a failure, one that fills in at once is not.
                try? await Task.sleep(for: .seconds(round % 2 == 0 ? 0.6 : 1.4))
                t.invalidate()
                if c.count > 100 { stalls.append(worst) }
                look("open-\(c.count)-round\(round)")
                // Another tab and back, with the chat still open and its messages already loaded.
                place.shown = false
                try? await Task.sleep(for: .milliseconds(120))
                place.shown = true
                try? await Task.sleep(for: .milliseconds(600))
                look("tab-back-\(c.count)-round\(round)")
                // Split View opens and closes: every row wraps differently.
                place.width = 560
                try? await Task.sleep(for: .milliseconds(400))
                look("narrow-\(c.count)-round\(round)")
                place.width = 1000
                try? await Task.sleep(for: .milliseconds(400))
                look("wide-\(c.count)-round\(round)")
            }
            model.selectedChatID = nil
            try? await Task.sleep(for: .milliseconds(200))
        }
        stalls.sort()
        if !stalls.isEmpty { say("longest pause while opening a long chat: middle \(Int((stalls[stalls.count / 2]) * 1000)) ms, worst \(Int((stalls.last ?? 0) * 1000)) ms") }
        // Reading back: every stop on the way up shows messages, also while older ones load on top,
        // and so does a jump far up (dragging the scroll bar).
        func scrollBy(_ dy: CGFloat) async {
            guard let s = list(host) else { return }
            let c = NotificationCenter.default
            c.post(name: NSScrollView.willStartLiveScrollNotification, object: s)
            for _ in 0..<10 {
                var b = s.contentView.bounds
                b.origin.y += dy / 10
                s.contentView.scroll(to: s.contentView.constrainBoundsRect(b).origin)
                s.reflectScrolledClipView(s.contentView)
                c.post(name: NSScrollView.didLiveScrollNotification, object: s)
                try? await Task.sleep(for: .milliseconds(10)) // a hand scrolls over several frames
            }
            c.post(name: NSScrollView.didEndLiveScrollNotification, object: s)
        }
        for c in part == "open" ? [] : [chats[2], chats[4]] {
            model.selectedChatID = c.id
            try? await Task.sleep(for: .seconds(1))
            for step in 1...30 {
                // One message near the top: it goes down as far as you scroll (less at the very top of the list),
                // also when older messages are added above it meanwhile.
                let was = ReadingPlace.lastUsed?.top
                await scrollBy(-400)
                try? await Task.sleep(for: .milliseconds(150))
                let now = was.flatMap { ReadingPlace.lastUsed?.spots[$0.id] }
                look("back-\(c.count)-step\(step)", atNewest: false, reading: true, moved: now.map { $0.top - (was?.spot.top ?? 0) })
            }
            for (n, dy) in [CGFloat(-100_000), 3000, -2000, 5000].enumerated() {
                await scrollBy(dy)
                try? await Task.sleep(for: .milliseconds(500))
                look("jump-\(c.count)-\(n + 1)", atNewest: false)
            }
            // They write while you are reading back: you are taken to it.
            mid += 1
            sql("INSERT INTO messages (id, chat_id, sender_name, is_from_me, ts, body) VALUES (\(mid), \(c.id), 'Sam', 0, \(now + mid), 'you still there?')")
            model.handle(event: "chats_changed", data: ["chat_ids": [NSNumber(value: c.id)]])
            try? await Task.sleep(for: .seconds(1.2))
            look("new-message-\(c.count)")
        }
        model.selectedChatID = nil
        win.contentView = nil
        win.close()
        cleanUp()
        sqlite3_close(db)
        finish()
    }

    /// How much of the visible message list has something drawn in it (share of its horizontal bands), and where it is scrolled.
    private static func sight(_ host: NSView) -> ((filled: Double, rep: NSBitmapImageRep?), (doc: CGFloat, visible: CGFloat, gap: CGFloat)) {
        guard let s = list(host), let doc = s.documentView, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return ((0, nil), (0, 0, -1)) }
        host.cacheDisplay(in: host.bounds, to: rep)
        let b = s.contentView.bounds
        let gap = doc.isFlipped ? doc.frame.height - b.maxY : b.minY - doc.frame.minY
        let r = s.convert(s.bounds, to: host)
        let scale = CGFloat(rep.pixelsWide) / host.bounds.width
        let top = host.isFlipped ? r.minY : host.bounds.height - r.maxY
        // 20 pt bands: a band counts when anything in it differs from the plain background.
        let bands = Int(r.height / 20)
        var filled = 0
        for band in 0..<bands {
            var seen = Set<Int>()
            for dy in stride(from: 2.0, to: 20.0, by: 3.0) {
                for x in stride(from: r.minX + 12, to: r.maxX - 24, by: 6) {
                    guard let c = rep.colorAt(x: Int(x * scale), y: Int((top + CGFloat(band) * 20 + dy) * scale))?.usingColorSpace(.deviceRGB) else { continue }
                    seen.insert(Int(c.redComponent * 40) << 12 | Int(c.greenComponent * 40) << 6 | Int(c.blueComponent * 40))
                }
            }
            if seen.count > 1 { filled += 1 }
        }
        return ((bands > 0 ? Double(filled) / Double(bands) : 0, rep), (doc.frame.height, b.height, gap))
    }

    /// The message list: the tallest vertical scroll view in the window.
    private static func list(_ root: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView, !(s.documentView is NSTextView), s.frame.height > (best?.frame.height ?? 0) { best = s }
            v.subviews.forEach(walk)
        }
        walk(root)
        return best
    }
}
