import AppKit
import SwiftUI

/// Test app only (`--check-mark-read <folder>`): "Mark Everything as Read" on every tab and sidebar row, chosen from the
/// real right-click menus of a window nobody sees, on made-up chats and mail. Pictures are saved into the folder.
@MainActor
enum MarkAllReadCheck {
    private static var failures: [String] = []
    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        AppLog.write("check mark-read: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        if !ok { failures.append(name) }
    }

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-mark-read"), i + 1 < args.count else { return }
        Task {
            await run(URL(fileURLWithPath: args[i + 1], isDirectory: true))
            PracticeChats.stop()
            AppLog.write("check mark-read: done failures=\(failures.count) \(failures.joined(separator: ","))")
            AppLog.flush()
            NSApp.terminate(nil)
        }
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil); w.contentView = nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let model = AppModel.shared
        for _ in 0..<200 where !(model.db != nil && model.core.isReady) { await pause(0.05) }
        guard await PracticeChats.startForCheck() else { return check("practice_chats", false, "none were made") }
        let maya: Int64 = -8_999_999, leo = maya + 1, surf = maya + 2, nina = maya + 3, tom = maya + 4
        let post: Int64 = -8_999_880, inbox = maya + 20, second = maya + 21, junk = maya + 22
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // An email account with two new emails and one in Junk.
        var mail = "INSERT INTO accounts (id, network, remote_id, display_name, enabled, state, created_at) VALUES (\(post), 'gmail', 'me@example.com', 'Practice mail', 1, 'connected', \(now));"
        for (id, title) in [(inbox, "Your invoice"), (second, "Lunch?"), (junk, "You won")] {
            mail += "INSERT INTO chats (id, account_id, remote_id, kind, title, last_ts) VALUES (\(id), \(post), 'thread\(id)', 'mail_thread', '\(title)', \(now));"
        }
        check("made_up_mail", PracticeChats.prepare(mail))
        let everyone = [maya, leo, surf, nina, tom, inbox, second]
        func unread() async -> [Int64: Int] {
            guard let db = model.db else { return [:] }
            return await db.read { d in
                var out: [Int64: Int] = [:]
                for id in everyone { if let c = d.chat(id) { out[id] = Int(c.unread) + (c.markedUnread ? 100 : 0) } }
                return out
            }
        }
        func fill() async {
            _ = PracticeChats.prepare("UPDATE chats SET unread = 3, marked_unread = 0 WHERE id IN (\(everyone.map(String.init).joined(separator: ","))); UPDATE chats SET unread = 0, marked_unread = 1 WHERE id = \(tom);")
            model.reloadAccounts(reloadChatsAfter: true)
            await pause(0.25)
        }
        /// Which of them became read.
        func cleared(_ act: () -> Bool) async -> Set<Int64>? {
            await fill()
            model.notice = nil
            guard act() else { return nil }
            for _ in 0..<60 { await pause(0.05); if await unread().values.contains(0) { break }; if model.notice != nil { break } }
            await pause(0.2)
            return Set(await unread().filter { $0.value == 0 }.keys)
        }

        model.workMode = false
        await fill()
        // What each tab marks, asked directly.
        let cases: [(String, InboxFilter, Set<Int64>)] = [
            ("signal", .network("signal"), [maya, leo]), ("whatsapp", .network("whatsapp"), [surf, nina]), ("telegram", .network("telegram"), [tom]),
            ("all_chats", .all, [maya, leo, surf, nina, tom]), ("mail", .mail, [inbox, second, junk]), ("mail_account", .account(post), [inbox, second, junk]),
        ]
        for (name, filter, want) in cases {
            let got = await cleared { model.markAllRead(filter, via: "check"); return true } ?? []
            check("marks_\(name)", got == want.intersection(everyone), "\(got.count) of \(want.intersection(everyone).count)")
        }
        let quiet = await cleared { model.markAllRead(.network("signal"), privately: true, via: "check"); return true }
        check("marks_privately", quiet == [maya, leo], "\(quiet?.count ?? -1)")
        let every = await cleared { model.markEveryAppRead(via: "check"); return true }
        check("marks_every_app", every == Set(everyone), "\(every?.count ?? -1) of \(everyone.count)")
        model.notice = nil
        model.markAllRead(.network("signal"), via: "check")
        for _ in 0..<30 where model.notice == nil { await pause(0.1) }
        check("says_when_nothing_is_unread", model.notice == "Nothing is unread here.", model.notice ?? "nothing said")
        model.notice = nil

        // The real menus, in each layout of the window.
        for layout in [LayoutMode.compact, .tabs, .sidebar] {
            await fill()
            model.layoutMode = layout
            model.filter = .network("signal")
            let hand = OffscreenHand(RootView(), NSSize(width: 1470, height: 857))
            await pause(2.5)
            hand.picture(folder.appendingPathComponent("mark-\(layout.rawValue).png"))
            // Right-click everywhere along the tabs and the sidebar, and keep one place for each tab that answers.
            var places: [(CGPoint, [String])] = []
            for y in stride(from: 6.0, to: 110, by: 8) { for x in stride(from: 10.0, to: 1460, by: 16) { if let m = hand.menu(CGPoint(x: x, y: y)) { places.append((CGPoint(x: x, y: y), m.items.map(\.title))) } } }
            for y in stride(from: 110.0, to: 850, by: 10) { if let m = hand.menu(CGPoint(x: 110, y: y)) { places.append((CGPoint(x: 110, y: y), m.items.map(\.title))) } }
            let marking = places.filter { $0.1.contains("Mark Everything as Read") }
            var seen: [Set<Int64>] = []
            var tried: [CGPoint] = []
            for (p, _) in marking {
                // Neighbouring places are the same tab; one click for each is enough.
                if tried.contains(where: { abs($0.x - p.x) < 60 && abs($0.y - p.y) < 24 }) { continue }
                tried.append(p)
                guard let got = await cleared({ hand.choose("Mark Everything as Read", in: hand.menu(p)) }) else { continue }
                if !seen.contains(got) { seen.append(got) }
                if seen.count >= 7 { break }
            }
            let names = [maya: "Maya", leo: "Leo", surf: "Surf", nina: "Nina", tom: "Tom", inbox: "mail1", second: "mail2"]
            check("menus_\(layout.rawValue)", seen.contains([maya, leo]) && seen.contains([surf, nina]) && seen.contains([tom]),
                  "\(places.count) menus, \(marking.count) offer it; they marked \(seen.map { $0.compactMap { names[$0] }.sorted().joined(separator: "+") })")
            if let p = marking.first?.0, let got = await cleared({ hand.choose("Mark Every App as Read", in: hand.menu(p)) }) {
                check("menu_every_app_\(layout.rawValue)", got == Set(everyone), "\(got.count) of \(everyone.count)")
            } else { check("menu_every_app_\(layout.rawValue)", false, "not in the menu: \(marking.first?.1 ?? [])") }
            hand.close()
        }
    }
}
