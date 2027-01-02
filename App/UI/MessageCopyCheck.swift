import AppKit
import SwiftUI

/// Test app only (`--check-copy <folder made by scripts/copy-samples.sh>`): copies every kind of message, in every app's
/// chat, with the button next to it and with the right-click menu, and looks at what really is on the clipboard. It
/// uses a clipboard of its own. Pictures are saved into the folder. Nothing is sent.
@MainActor
enum MessageCopyCheck {
    private static var failures: [String] = []
    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        AppLog.write("check copy: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        if !ok { failures.append(name) }
    }

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-copy"), i + 1 < args.count else { return }
        Task {
            await run(URL(fileURLWithPath: args[i + 1], isDirectory: true))
            PracticeChats.stop()
            AppLog.write("check copy: done failures=\(failures.count) \(failures.joined(separator: ","))")
            AppLog.flush()
            NSApp.terminate(nil)
        }
    }

    private static func pause(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let model = AppModel.shared, copier = MessageCopy.shared
        for _ in 0..<200 where !(model.db != nil && model.core.isReady) { await pause(0.05) }
        guard await PracticeChats.startForCheck() else { return check("practice_chats", false, "none were made") }
        let mine = NSPasteboard(name: .init("local.frequency.testapp.copy-check"))
        copier.board = mine
        copier.secondsShown = 0.2
        let yours = NSPasteboard.general.changeCount
        defer { mine.releaseGlobally() }

        // One message of every kind.
        let surf: Int64 = -8_999_997, t = Int64(Date().timeIntervalSince1970 * 1000)
        struct Sample { let id: Int64; let name: String; let title: String; let file: URL?; let words: String }
        var samples: [Sample] = []
        func say(_ name: String, _ title: String, _ words: String, _ file: String? = nil, _ mime: String = "", mineToo: Bool = false) {
            let url = file.map { folder.appendingPathComponent($0) }
            let id = PracticeChats.add(surf, from: mineToo ? nil : "Kai", words, ts: t + Int64(samples.count) * 1000, file: url.map { ($0.path, mime) })
            samples.append(Sample(id: id, name: name, title: title, file: url, words: words))
        }
        say("text", "Copy", "Hey 👋🏽 it's at 7:30\nbring \"both\" & a towel — https://example.com/a?b=1&c=ü")
        say("my_text", "Copy", "ok", mineToo: true)
        say("long_text", "Copy", String(repeating: "A long message that fills the whole width and more than one line. ", count: 12))
        say("photo_png", "Copy Photo", "", "photo.png", "image/png")
        say("photo_jpeg", "Copy Photo", "", "photo.jpg", "image/jpeg", mineToo: true)
        say("photo_heic", "Copy Photo", "", "photo.heic", "image/heic")
        say("sticker", "Copy Sticker", "", "sticker.webp", "image/webp")
        say("gif", "Copy GIF", "", "fun.gif", "image/gif")
        say("video", "Copy Video", "", "clip.mp4", "video/mp4")
        say("voice", "Copy Voice Message", "", "voice.m4a", "audio/mp4")
        say("file", "Copy File", "", "paper.pdf", "application/pdf")
        say("photo_with_words", "Copy Photo", "Look at this", "photo.jpg", "image/jpeg")
        say("gone", "Copy File", "", "gone.pdf", "application/pdf")
        let deleted = PracticeChats.add(surf, from: "Kai", "You should not see this", ts: t + 60_000)
        _ = PracticeChats.prepare("UPDATE messages SET deleted = 1 WHERE id = \(deleted); UPDATE messages SET kind = 'sticker' WHERE id = \(samples[6].id);")
        let wanted = Set(samples.map(\.id) + [deleted])
        let rows = (await model.db?.read { $0.messages(chatID: surf) } ?? []).filter { wanted.contains($0.id) }
        guard rows.count == samples.count + 1, let chat = await model.db?.read({ $0.chat(surf) }) else { return check("samples_in_the_library", false, "\(rows.count)") }
        func row(_ s: Sample) -> MessageRow { rows.first { $0.id == s.id }! }

        // What a paste gives afterwards.
        func files() -> [URL] { (mine.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? [] }
        func same(_ s: Sample) -> String? {
            guard let file = s.file else { return mine.string(forType: .string) == s.words ? nil : "text is \(mine.string(forType: .string) ?? "nothing")" }
            let got = files()
            guard got.count == 1, let a = try? Data(contentsOf: got[0]), a == (try? Data(contentsOf: file)) else { return "files=\(got.count)" }
            guard row(s).attachments[0].mime.hasPrefix("image/") else { return nil }
            guard let image = NSImage(pasteboard: mine), image.isValid else { return "no picture for apps that don't take files" }
            let types = (mine.pasteboardItems?.first?.types ?? []).map(\.rawValue)
            return s.name == "gif" ? (types.contains("com.compuserve.gif") ? nil : "no moving gif") : types.contains("public.png") ? nil : "no png in \(types)"
        }
        func copied(_ s: Sample, _ act: () -> Bool) async -> String? {
            let was = mine.clearContents()
            guard act() else { return "couldn't be chosen" }
            for _ in 0..<60 where mine.changeCount == was || copier.shown?.phase == .working { await pause(0.03) }
            return mine.changeCount == was ? "nothing was copied" : same(s)
        }

        // Every app's chat, in a window tall enough for all of it. Once with the message box at the top.
        let usedTop = MessageBoxPlace.shared.atTop
        for (round, network) in ["whatsapp", "signal", "telegram", "imessage", "messenger", "linkedin", "fanvue"].enumerated() {
            let atTop = round == 1
            MessageBoxPlace.shared.set(atTop, via: "check", save: false)
            let c = ChatRow(id: surf, accountID: chat.accountID, network: network, kind: "group", title: "Sunday Surf", lastTS: t, lastPreview: "", lastSender: "",
                            lastFromMe: false, unread: 0, markedUnread: false, pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
            NewestAtTop.place = atTop ? ReadingPlace() : nil
            let hand = OffscreenHand(ConversationView(chat: c, overrideMessages: rows).frame(width: 760, height: 3200), NSSize(width: 760, height: 3200), dark: round % 2 == 1)
            await pause(2.5)
            let spots = spots(hand, rows, newestFirst: atTop)
            if round == 0 { hand.picture(folder.appendingPathComponent("shot-\(network).png")) }
            var byMenu: [String] = [], byButton: [String] = [], tries = round
            for s in samples where s.name != "gone" {
                guard let r = spots[s.id] else { byMenu.append("\(s.name): not on the screen"); continue }
                let m = row(s), y = r.midY
                let bubble = CGPoint(x: m.isFromMe ? r.maxX - 14 - 30 : r.minX + 14 + 30, y: y)
                // The button beside it, found by what appears when the pointer comes.
                if (round < 2 || s.name == "text" || s.name == "photo_png") && !["photo_with_words", "gif"].contains(s.name) {
                    for _ in 0..<40 where copier.shown != nil { await pause(0.05) }
                    let strip = CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height)
                    hand.point(CGPoint(x: bubble.x, y: 4))
                    await pause(0.15)
                    let before = hand.pixels(strip)
                    // macOS says "the pointer left" whenever it likes, as the real one is elsewhere. So: come, look, click at once.
                    func come() async -> CGRect? {
                        for _ in 0..<12 {
                            hand.point(CGPoint(x: bubble.x, y: y))
                            await pause(0.05)
                            if let f = OffscreenHand.changed(before, hand.pixels(strip), strip.size) { return f }
                        }
                        return nil
                    }
                    if round < 2, ["text", "my_text", "long_text", "photo_jpeg"].contains(s.name), await come() != nil {
                        hand.picture(folder.appendingPathComponent("shot-\(network)-pointer-\(s.name).png"), CGRect(x: 0, y: y - 110, width: 760, height: 220))
                    }
                    if let found = await come() {
                        if let why = await copied(s, { 
                            // In the middle of the button, and near the edges of its grey pill: a near miss must work too.
                            let dy = [found.height / 2, 4, found.height - 4][tries % 3]
                            tries += 1
                            hand.click(CGPoint(x: strip.minX + found.minX + 12, y: strip.minY + found.minY + dy))
                            return true
                        }) { byButton.append("\(s.name): \(why) at \(found)") }
                    } else { byButton.append("\(s.name): no buttons appeared") }
                }
                // The menu, on the message itself.
                let menu = hand.menu(bubble)
                if let why = await copied(s, { hand.choose(s.title, in: menu) }) { byMenu.append("\(s.name): \(why) menu=\(menu?.items.map(\.title) ?? [])") }
            }
            check("menu_\(network)", byMenu.isEmpty, byMenu.isEmpty ? "\(samples.count - 1) kinds\(atTop ? ", box at the top" : "")" : byMenu.joined(separator: "; "))
            check("button_\(network)", byButton.isEmpty, byButton.joined(separator: "; "))
            if round == 0 {
                // Words under a photo, a deleted message, a file that's gone.
                let both = samples.first { $0.name == "photo_with_words" }!
                let titles = hand.menu(CGPoint(x: 44, y: spots[both.id]?.midY ?? 0))?.items.map(\.title) ?? []
                check("photo_with_words_offers_both", titles.contains("Copy Photo") && titles.contains("Copy Text"), "\(titles)")
                let none = hand.menu(CGPoint(x: 44, y: spots[deleted]?.midY ?? 0))?.items.map(\.title) ?? []
                check("deleted_has_nothing_to_copy", !none.contains { $0.hasPrefix("Copy") }, "\(none)")
                mine.clearContents(); mine.setString("keep me", forType: .string)
                model.notice = nil
                copier.copyFiles(row(samples.first { $0.name == "gone" }!))
                for _ in 0..<40 where model.notice == nil { await pause(0.05) }
                check("a_missing_file_is_said", model.notice?.hasPrefix("Couldn't copy that") == true && mine.string(forType: .string) == "keep me", model.notice ?? "nothing said")
                model.notice = nil
                // A copy that fails right after one that worked: that one's "Copied" still goes away.
                copier.copyText(row(samples[1]))
                copier.copyFiles(row(samples.first { $0.name == "gone" }!))
                for _ in 0..<40 where model.notice == nil { await pause(0.05) }
                await pause(0.4)
                check("copied_goes_away_after_a_failed_one", model.notice != nil && copier.shown == nil)
                model.notice = nil
                // Some words selected: macOS's own menu, so just those can be copied.
                await selecting(hand, spots[samples[0].id])
                hand.picture(folder.appendingPathComponent("shot-selected.png"))
            }
            hand.close()
        }
        MessageBoxPlace.shared.set(usedTop, via: "check", save: false)

        // Back into Frequency's own message box, and several files at once.
        let jpeg = samples.first { $0.name == "photo_jpeg" }!
        _ = await copied(jpeg) { copier.copyFiles(row(jpeg)); return true }
        var got: [URL] = []
        check("pastes_as_a_file_here", ComposerPaste.attach(from: mine) { got = $0 } && got.map(\.lastPathComponent) == ["photo.jpg"], "\(got.map(\.lastPathComponent))")
        _ = await copied(samples[0]) { copier.copyText(row(samples[0])); return true }
        check("words_paste_as_words_here", !ComposerPaste.attach(from: mine) { _ in }, "")
        var many = row(jpeg)
        many.attachments += row(samples.first { $0.name == "video" }!).attachments + row(samples.first { $0.name == "file" }!).attachments
        mine.clearContents()
        copier.copyFiles(many)
        for _ in 0..<60 where files().count != 3 { await pause(0.05) }
        check("several_files_at_once", files().map(\.lastPathComponent) == ["photo.jpg", "clip.mp4", "paper.pdf"], "\(files().map(\.lastPathComponent))")
        copier.secondsShown = 0.8
        copier.copyText(row(samples[1]))
        let said = copier.shown?.message == samples[1].id && copier.shown?.phase == .done
        await pause(1.2)
        check("says_copied_for_a_moment", said && copier.shown == nil)
        // Two quick copies: the last one counts.
        copier.copyFiles(row(jpeg)); copier.copyText(row(samples[1]))
        await pause(0.6)
        check("the_last_copy_counts", mine.string(forType: .string) == "ok" && files().isEmpty, mine.string(forType: .string) ?? "nothing")

        await mail(folder, mine)
        check("your_clipboard_untouched", NSPasteboard.general.changeCount == yours, "\(NSPasteboard.general.changeCount - yours) changes")
    }

    /// Where each message is. The list knows the distances; a short list hangs at the bottom, so the words of one
    /// message (the one under a photo) say where the whole list sits.
    private static func spots(_ hand: OffscreenHand, _ rows: [MessageRow], newestFirst: Bool) -> [Int64: CGRect] {
        guard let place = newestFirst ? NewestAtTop.place : ReadingPlace.lastUsed, let list = hand.all(NSScrollView.self).filter({ !($0.documentView is NSTextView) }).max(by: { $0.frame.height < $1.frame.height }) else { return [:] }
        let area = hand.frame(list)
        var out: [Int64: CGRect] = [:]
        for m in rows { if let s = place.spots[AnyHashable(m.id)] { out[m.id] = CGRect(x: area.minX, y: area.minY + s.top, width: area.width, height: s.height) } }
        let texts = rows.filter { !$0.deleted && !$0.body.isEmpty }.sorted { newestFirst ? $0.ts > $1.ts : $0.ts < $1.ts }
        let places = hand.all(MessageMenuOnText.Catcher.self).map(hand.frame).sorted { $0.minY < $1.minY }
        guard texts.count == places.count, let i = texts.firstIndex(where: { !$0.attachments.isEmpty }), let r = out[texts[i].id] else {
            check("messages_found", false, "\(texts.count) texts, \(places.count) on the screen, \(out.count) places")
            return [:]
        }
        let shift = places[i].maxY - r.maxY
        out = out.mapValues { $0.offsetBy(dx: 0, dy: shift) }
        return out
    }

    private static func selecting(_ hand: OffscreenHand, _ r: CGRect?) async {
        guard let r, let catcher = hand.all(MessageMenuOnText.Catcher.self).min(by: { abs(hand.frame($0).midY - r.midY) < abs(hand.frame($1).midY - r.midY) }) else { return check("select", false, "no words found") }
        let f = hand.frame(catcher), p = CGPoint(x: f.minX + 40, y: f.minY + 14)
        check("nothing_selected_at_first", !catcher.wordsSelected, "\(type(of: hand.win.firstResponder as Any))")
        hand.doubleClick(p)
        await pause(0.3)
        let taken = (hand.win.firstResponder as? NSView).map { "\(type(of: $0)) \(hand.frame($0))" } ?? "\(String(describing: hand.win.firstResponder))"
        let titles = hand.menu(p)?.items.map(\.title) ?? []
        check("selected_words_keep_macos_menu", catcher.wordsSelected && !titles.contains("Reply"), "first=\(taken) selected=\(catcher.wordsSelected) menu=\(titles)")
    }

    private static func mail(_ folder: URL, _ mine: NSPasteboard) async {
        let thread = ChatRow(id: -301, accountID: 1, network: "gmail", kind: "mail_thread", title: "Your invoice", lastTS: 0, lastPreview: "", lastSender: "",
                             lastFromMe: false, unread: 0, markedUnread: false, pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
        func message(_ id: Int64, _ ts: Int64) -> MessageRow {
            MessageRow(id: id, chatID: thread.id, remoteID: nil, senderName: "Craig", isFromMe: false, ts: ts, kind: "text", body: "Short preview",
                       replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: "")
        }
        let long = (1...900).map { "<p>Line \($0) &amp; more</p>" }.joined()
        let bodies: [Int64: [String: Any]] = [
            -11: ["text": "Hello,\n\nthis is the whole email.\n\nCraig", "html": "<p>Hello</p>", "attachments": []],
            -12: ["text": "", "html": "<html><head><style>p{color:red}</style></head><body><img src=\"https://example.com/track.gif\">\(long)</body></html>", "attachments": []],
        ]
        let hand = OffscreenHand(MailThreadContent(chat: thread, messages: [message(-11, 2000), message(-12, 1000)], infos: [:], bodyLoader: { bodies[$0] })
            .frame(width: 900, height: 700), NSSize(width: 900, height: 700))
        await pause(2)
        hand.picture(folder.appendingPathComponent("shot-email.png"))
        func copies() async -> String {
            for _ in 0..<60 where (mine.string(forType: .string) ?? "").isEmpty { await pause(0.05) }
            return mine.string(forType: .string) ?? ""
        }
        func find(_ title: String, from: CGFloat) -> CGFloat? { stride(from: from, to: 690, by: 6).first { y in hand.menu(CGPoint(x: 500, y: y))?.items.contains { $0.title == title } == true } }
        mine.clearContents()
        let header = find("Copy Email", from: 40)
        let chose = header.map { hand.choose("Copy Email", in: hand.menu(CGPoint(x: 500, y: $0))) } ?? false
        check("email_copied", await copies() == "Hello,\n\nthis is the whole email.\n\nCraig", "menu at \(header ?? -1) chosen=\(chose)")
        // The closed one below it, which has no plain text and isn't loaded yet.
        mine.clearContents()
        let closed = header.flatMap { h in
            stride(from: 690, to: h, by: -6).first { y in hand.menu(CGPoint(x: 500, y: y))?.items.contains { $0.title == "Copy Email" } == true }
        }
        if let closed { _ = hand.choose("Copy Email", in: hand.menu(CGPoint(x: 500, y: closed))) }
        let words = await copies()
        check("web_page_email_copied_whole", words.hasPrefix("Line 1 & more\nLine 2 & more") && words.hasSuffix("Line 900 & more"), "\(words.count) letters, menu at \(closed ?? -1)")
        hand.close()
    }
}
