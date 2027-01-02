import AppKit
import CSQLCipher
import Foundation

/// Frequency Test only: made-up chats, so a chat screen can be tried by hand without any account. They write
/// back after a few seconds, and nothing ever leaves the Mac: everything a chat asks the engine for is answered
/// here (`handle`). They are made new on every start and removed on quit. A start with a `--check-…` flag, or
/// `--no-practice-chats`, has none, so checks still find an empty library.
///
/// Every id is below zero. Real chats always count up from the highest id, so the two can never mix, and the AI
/// drafts, which skip ids below zero, never write about them.
@MainActor
enum PracticeChats {
    private struct Person { let id: Int64; let network: String; let title: String; let kind: String; let members: [String] }

    private static let first: Int64 = -9_000_000
    private static let people: [Person] = [
        Person(id: first + 1, network: "signal", title: "Maya", kind: "dm", members: ["Maya"]),
        Person(id: first + 2, network: "signal", title: "Leo", kind: "dm", members: ["Leo"]),
        Person(id: first + 3, network: "whatsapp", title: "Sunday Surf", kind: "group", members: ["Kai", "Nina", "Tom"]),
        Person(id: first + 4, network: "whatsapp", title: "Nina", kind: "dm", members: ["Nina"]),
        Person(id: first + 5, network: "telegram", title: "Tom", kind: "dm", members: ["Tom"]),
    ]
    /// Leo's chat has an AI draft waiting, so its place can be seen too.
    private static let withDraft = first + 2

    private static var db: OpaquePointer?
    private static var nextMessage: Int64 = first + 1000
    private static var answering: [Int64: Task<Void, Never>] = [:]
    private static var answers: [Int64: Int] = [:]
    private static var drafting: [Int64: Task<Void, Never>] = [:]
    private static var drafted: [Int64: Int] = [:]
    static private(set) var on = false

    private static func wanted(_ args: [String]) -> Bool {
        AppHome.isTestApp(AppHome.bundleID) && !args.dropFirst().contains { $0.hasPrefix("--") }
    }

    // MARK: starting and stopping

    /// Before the engine starts, or it would try to connect the made-up accounts a crash left behind.
    static func beforeEngine() {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        if let gone = AppHome.neverAskForPasswordInTestApp() {
            AppLog.write("keychain: threw away the web page key of an older test build (\(gone))")
        }
        if wanted(CommandLine.arguments) || CommandLine.arguments.contains("--check-box-top") {
            // The layout Frequency is used in, unless another one was picked in the test app.
            UserDefaults.standard.register(defaults: ["layout.mode": LayoutMode.compact.rawValue])
        }
        guard FileManager.default.fileExists(atPath: CoreClient.databaseURL.path), open() else { return }
        remove()
        close()
    }

    static func start() {
        guard wanted(CommandLine.arguments) else { return }
        Task {
            bringWindowBack()
            let model = AppModel.shared
            for _ in 0..<200 where !(model.db != nil && model.core.isReady) { try? await Task.sleep(for: .milliseconds(50)) }
            guard model.db != nil, model.core.isReady, open() else {
                AppLog.write("practice chats: the test library didn't open, so there are none")
                model.notice = "The practice chats couldn't be made. Quit Frequency Test and open it again."
                return
            }
            await seed()
            bringWindowBack()
            model.workMode = false
            model.reloadAccounts(reloadChatsAfter: true)
            for _ in 0..<40 where model.accounts.isEmpty { try? await Task.sleep(for: .milliseconds(50)) }
            model.filter = .network("signal")
            model.selectedChatID = people[0].id
        }
    }

    /// The checks move the window far away, and macOS remembers that place: without this a normal start after a
    /// check would look as if nothing opened.
    private static func bringWindowBack() {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        for w in NSApp.windows where w.styleMask.contains([.titled, .resizable]) && w.frame.width > 700 {
            let seen = NSScreen.screens.map { $0.visibleFrame.intersection(w.frame) }.map { $0.width * $0.height }.reduce(0, +)
            guard seen < w.frame.width * w.frame.height / 2 else { continue }
            w.setFrame(screen, display: true)
            AppLog.write("practice chats: the window was off the screen and is back on it")
        }
    }

    static func stop() {
        guard on else { return }
        on = false
        answering.values.forEach { $0.cancel() }
        drafting.values.forEach { $0.cancel() }
        remove()
        close()
    }

    /// For a check: the same chats without a normal start.
    static func startForCheck() async -> Bool {
        guard AppHome.isTestApp(AppHome.bundleID), open() else { return false }
        remove()
        await seed()
        return on
    }

    /// For a check that needs a library in a state of its own (unread messages, a mail account).
    static func prepare(_ statements: String) -> Bool { on && sql(statements) }

    // MARK: the made-up engine

    /// The answer to a request about a practice chat; nil: not about one (or only about this Mac's own list, like
    /// pinning and drafts), so the engine gets it as usual.
    static func handle(_ method: String, _ p: [String: Any]) -> Result<[String: Any], Error>? {
        guard on else { return nil }
        let chat = (p["chat_id"] as? NSNumber)?.int64Value ?? 0, message = (p["message_id"] as? NSNumber)?.int64Value ?? 0
        guard isMine(chat) || isMine(message) else { return nil }
        switch method {
        case "chat.setFlags", "chat.markRead", "chat.setPrivateReading": return nil
        case "chat.send": return .success(["message_id": NSNumber(value: sent(chat, p))])
        case "message.react": react(message, p["emoji"] as? String ?? "")
        case "message.edit": change(message, "body = \(quoted(p["text"] as? String ?? "")), edited_ts = \(now())")
        case "message.unsend": change(message, "deleted = 1")
        case "chat.avatar": break
        case "ai.dismiss": drafting[chat]?.cancel()
        default:
            guard method.hasPrefix("chat.") || method.hasPrefix("message.") || method.hasPrefix("ai.") else {
                return .failure(CoreError.remote("This is a practice chat, so that doesn't work here."))
            }
        }
        return .success([:])
    }

    static func isMine(_ id: Int64) -> Bool { id < -8_000_000 && id >= first }

    private static func sent(_ chat: Int64, _ p: [String: Any]) -> Int64 {
        let files = (p["files"] as? [String] ?? []).compactMap(keepCopy)
        let mime = ((p["media"] as? [[String: Any]])?.first?["mime"] as? String) ?? (files.isEmpty ? "" : "image/jpeg")
        let id = add(chat, from: nil, p["text"] as? String ?? "", ts: now(), replyTo: p["reply_to"] as? String,
                     file: files.first.map { ($0, mime) }, status: "sending")
        drafting[chat]?.cancel()
        AIDrafts.shared.working.remove(chat)
        AIDrafts.shared.drafts[chat] = nil // it answered a message you have answered now
        changed(chat)
        answer(chat, after: id)
        return id
    }

    /// Delivered, read, "typing…", then an answer: what happens in a real chat, in a real chat's order.
    private static func answer(_ chat: Int64, after id: Int64) {
        guard let who = people.first(where: { $0.id == chat }) else { return }
        answering[chat]?.cancel()
        let n = answers[chat, default: 0]
        answers[chat] = n + 1
        let name = who.members[n % who.members.count]
        answering[chat] = Task {
            @MainActor func wait(_ s: Double) async -> Bool { try? await Task.sleep(for: .seconds(s)); return on ? !Task.isCancelled : false }
            defer { if on { sql("UPDATE messages SET status = 'read' WHERE chat_id = \(chat) AND is_from_me = 1 AND status != 'read'") } }
            guard await wait(0.4) else { return }
            change(id, "status = 'delivered'")
            guard await wait(0.8) else { return }
            change(id, "status = 'read'")
            AppModel.shared.handle(event: "typing", data: ["chat_id": NSNumber(value: chat), "on": true, "name": name])
            guard await wait(2.2) else { return }
            AppModel.shared.handle(event: "typing", data: ["chat_id": NSNumber(value: chat), "on": false])
            let reply = add(chat, from: name, replies[n % replies.count], ts: now())
            if AppModel.shared.selectedChatID != chat { sql("UPDATE chats SET unread = unread + 1 WHERE id = \(chat)") }
            changed(chat)
            if chat == withDraft, await wait(1.2) { draft("Haha okay, see you there then", for: reply) }
        }
    }

    private static let replies = [
        "Haha yes, exactly",
        "Wait, really? Tell me everything",
        "Okay so I was thinking about it and I'd say we go a bit earlier, before it gets busy. There's that small place next to the parking, they open at seven, and the coffee is actually good. If that's too early for you just say so, eight also works for me.",
        "👍",
        "Give me ten minutes, I'm just finishing something here",
        "That's the best thing I've heard all day",
    ]

    private static func draft(_ text: String, in chat: Int64 = withDraft, tone: AITone? = nil, for message: Int64) {
        AIDrafts.shared.drafts[chat] = AIDraft(chatID: chat, text: text, model: "practice", tone: tone?.rawValue ?? "", checked: true, forMessage: message)
    }

    /// "New draft", the sparkle and the tone buttons: a ready-made text after a moment, no AI is asked.
    static func redraft(_ chat: Int64, tone: AITone?) {
        guard on, let message = AppModel.shared.messages.last(where: { $0.chatID == chat })?.id ?? AIDrafts.shared.drafts[chat]?.forMessage else {
            AppLog.write("practice chats: no new draft, the chat isn't open")
            return
        }
        let n = drafted[chat, default: 0]
        drafted[chat] = n + 1
        let text = tone.map(words) ?? newDrafts[n % newDrafts.count]
        drafting[chat]?.cancel()
        AIDrafts.shared.working.insert(chat)
        drafting[chat] = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return } // a newer press goes on from here
            AIDrafts.shared.working.remove(chat)
            if on { draft(text, in: chat, tone: tone, for: message) }
        }
    }

    private static let newDrafts = ["Sounds good, count me in", "Yes! Tell me when and I'll be there", "I'd love that, let me just check my evening first"]

    private static func words(_ tone: AITone) -> String {
        switch tone {
        case .shorter: "Count me in"
        case .playful: "Only if there are snacks. I have standards"
        case .direct: "Yes, that works for me."
        case .question: "What time were you thinking?"
        case .warmer: "That sounds really lovely, I'm looking forward to seeing you"
        case .spicy: "Careful, I might actually say yes to that"
        }
    }

    // MARK: the library

    private static func open() -> Bool {
        guard db == nil else { return true }
        guard let key = try? KeychainKey.databaseKey(),
              sqlite3_open_v2(CoreClient.databaseURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { close(); return false }
        sql("PRAGMA hexkey = '\(key.map { String(format: "%02x", $0) }.joined())'")
        sql("PRAGMA busy_timeout = 3000")
        return true
    }

    private static func close() { sqlite3_close(db); db = nil }

    @discardableResult
    private static func sql(_ s: String) -> Bool {
        guard let db else { return false }
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, s, nil, nil, &err) != SQLITE_OK else { return true }
        AppLog.write("practice chats: the library said no: \(err.map { String(cString: $0) } ?? "?")")
        sqlite3_free(err)
        return false
    }

    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static func remove() {
        let mine = "BETWEEN \(first) AND -8000001"
        sql("""
        BEGIN;
        DELETE FROM attachments WHERE message_id \(mine);
        DELETE FROM messages WHERE id \(mine);
        DELETE FROM chats WHERE id \(mine);
        DELETE FROM accounts WHERE id \(mine);
        COMMIT;
        """)
        try? FileManager.default.removeItem(at: folder)
    }

    private static var folder: URL { AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("Practice", isDirectory: true) }

    /// The app removes its own prepared copy after sending, so the chat keeps one.
    private static func keepCopy(_ path: String) -> String? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let to = folder.appendingPathComponent(UUID().uuidString + "-" + (path as NSString).lastPathComponent)
        do { try FileManager.default.copyItem(atPath: path, toPath: to.path); return to.path }
        catch { AppLog.write("practice chats: couldn't keep the file: \(error.localizedDescription)"); return nil }
    }

    private static func changed(_ chat: Int64) {
        AppModel.shared.handle(event: "chats_changed", data: ["chat_ids": [NSNumber(value: chat)]])
    }

    private static func change(_ message: Int64, _ set: String) {
        sql("UPDATE messages SET \(set) WHERE id = \(message)")
        changed(chat(of: message))
    }

    private static func one(_ query: String) -> String? {
        var s: OpaquePointer?
        defer { sqlite3_finalize(s) }
        guard sqlite3_prepare_v2(db, query, -1, &s, nil) == SQLITE_OK, sqlite3_step(s) == SQLITE_ROW, let t = sqlite3_column_text(s, 0) else { return nil }
        return String(cString: t)
    }

    private static func chat(of message: Int64) -> Int64 { one("SELECT chat_id FROM messages WHERE id = \(message)").flatMap { Int64($0) } ?? 0 }

    private static func react(_ message: Int64, _ emoji: String) {
        let data = Data((one("SELECT reactions FROM messages WHERE id = \(message)") ?? "[]").utf8)
        var all = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        let had = all.contains { $0["from_me"] as? Bool == true && $0["key"] as? String == emoji }
        all.removeAll { $0["from_me"] as? Bool == true }
        if !had, !emoji.isEmpty { all.append(["key": emoji, "sender": "", "from_me": true]) }
        guard let out = try? JSONSerialization.data(withJSONObject: all) else { return }
        change(message, "reactions = \(quoted(String(decoding: out, as: UTF8.self)))")
    }

    /// `from` nil: yours.
    @discardableResult
    static func add(_ chat: Int64, from: String?, _ body: String, ts: Int64, replyTo: String? = nil,
                    file: (path: String, mime: String)? = nil, reaction: String? = nil, status: String = "read") -> Int64 {
        nextMessage += 1
        let id = nextMessage, mine = from == nil ? 1 : 0
        let kind = file.map { f in ["image", "video", "audio"].first { f.mime.hasPrefix($0) } ?? "file" } ?? "text"
        let reactions = reaction.map { "[{\"key\":\"\($0)\",\"sender\":\"\",\"from_me\":false}]" } ?? "[]"
        sql("""
        INSERT INTO messages (id, chat_id, remote_id, sender_name, is_from_me, ts, kind, body, reply_to, status, reactions)
        VALUES (\(id), \(chat), 'practice\(id)', \(quoted(from ?? "")), \(mine), \(ts), '\(kind)', \(quoted(body)), \(replyTo.map(quoted) ?? "NULL"), '\(status)', \(quoted(reactions)));
        UPDATE chats SET last_ts = \(ts), last_from_me = \(mine), last_sender = \(quoted(from ?? "")), last_preview = \(quoted(body.isEmpty ? "Photo" : body)) WHERE id = \(chat);
        """)
        if let file {
            let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
            sql("INSERT INTO attachments (message_id, mime, name, size, local_path) VALUES (\(id), \(quoted(file.mime)), \(quoted((file.path as NSString).lastPathComponent)), \(size), \(quoted(file.path)))")
        }
        return id
    }

    // MARK: what they say

    private static func seed() async {
        nextMessage = first + 1000
        let photo = picture()
        sql("BEGIN")
        for (i, n) in ["signal", "whatsapp", "telegram"].enumerated() {
            sql("INSERT INTO accounts (id, network, remote_id, display_name, enabled, state, created_at) VALUES (\(first + 100 + Int64(i)), '\(n)', 'practice', 'Practice', 1, 'connected', \(now()))")
            for p in people where p.network == n {
                sql("INSERT INTO chats (id, account_id, remote_id, kind, title) VALUES (\(p.id), \(first + 100 + Int64(i)), 'practice-\(p.title)', '\(p.kind)', \(quoted(p.title)))")
            }
        }
        let minute: Int64 = 60_000, t = now()
        // Maya: far more messages than fit in one page, so reading back and loading older ones can be tried.
        for n in 0..<360 {
            let line = smallTalk[n % smallTalk.count]
            add(people[0].id, from: n % 5 < 3 ? "Maya" : nil, line, ts: t - Int64(362 - n) * 47 * minute - 90 * minute)
        }
        var q: Int64 = 0
        let maya: [(Int64, String?, String)] = [
            (62, "Maya", "Morning! Did you sleep at all?"), (60, nil, "A bit. The rain was so loud"),
            (58, "Maya", "Same here, I ended up reading until three"),
            (57, "Maya", "It's a book about a lighthouse keeper who starts getting letters from someone who lived there a hundred years earlier. Sounds strange, but I couldn't put it down. I'll lend it to you when I'm done, probably tomorrow at this speed."),
            (55, nil, "Yes please"), (12, "Maya", "Are we still on for dinner?"), (11, nil, "Yes! Seven?"),
            (4, "Maya", "Seven is perfect"), (3, "Maya", "I'll book the table outside"),
        ]
        for m in maya { q = add(people[0].id, from: m.1, m.2, ts: t - m.0 * minute, replyTo: m.0 == 4 ? "practice\(q)" : nil, reaction: m.0 == 55 ? "❤️" : nil) }
        let leo: [(Int64, String?, String)] = [
            (190, nil, "Did you find your keys?"), (188, "Leo", "In the fridge. Don't ask"), (187, nil, "I have so many questions"),
            (25, "Leo", "Are you coming to the thing on Friday?"), (24, "Leo", "Everyone's going, even Tom"),
        ]
        for m in leo { q = add(people[1].id, from: m.1, m.2, ts: t - m.0 * minute) }
        draft("Yeah I'll be there, what time does it start?", for: q)
        let surf: [(Int64, String?, String)] = [
            (300, "Kai", "Waves look good for Sunday"), (299, "Tom", "How big?"), (298, "Kai", "Chest high, no wind before ten"),
            (297, "Nina", "I'm in"), (296, nil, "Me too, can somebody bring a spare leash?"), (290, "Tom", "Got one"),
            (45, "Kai", ""), (44, "Kai", "This was this morning"), (43, "Nina", "Okay that settles it"), (40, "Tom", "Six at the parking?"),
        ]
        for m in surf {
            add(people[2].id, from: m.1, m.2, ts: t - m.0 * minute, file: m.2.isEmpty ? photo.map { ($0, "image/png") } : nil, reaction: m.0 == 44 ? "🔥" : nil)
        }
        for m in [(500, "Nina", "Can you send me the address again?"), (499, nil, "The blue house after the bridge"), (498, "Nina", "Found it, thank you!")] as [(Int64, String?, String)] {
            add(people[3].id, from: m.1, m.2, ts: t - m.0 * minute)
        }
        add(people[4].id, from: "Tom", "Hey, is this still your number?", ts: t - 900 * minute)
        guard sql("COMMIT") else { sql("ROLLBACK"); return }
        on = true
        AppLog.write("practice chats: \(people.count) made-up chats are ready; nothing you send in them leaves this Mac")
    }

    private static let smallTalk = [
        "Haha", "I just saw a dog wearing sunglasses", "How was it?", "Long story, tell you later", "Okay",
        "The new place on the corner is open now. We should go before everybody finds out about it, the last one was full after a week.",
        "Good idea", "Did you eat already?", "Not yet", "On my way",
    ]

    /// A drawn sea and sun, so a photo in a chat can be tried.
    private static func picture() -> String? {
        let size = NSSize(width: 900, height: 600)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 600, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGradient(colors: [.systemOrange, .systemPink, .systemIndigo])?.draw(in: NSRect(origin: .zero, size: size), angle: 90)
        NSColor.systemYellow.setFill()
        NSBezierPath(ovalIn: NSRect(x: 380, y: 210, width: 140, height: 140)).fill()
        NSColor.systemTeal.blended(withFraction: 0.4, of: .black)?.setFill()
        NSRect(x: 0, y: 0, width: 900, height: 270).fill()
        NSGraphicsContext.restoreGraphicsState()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let to = folder.appendingPathComponent("waves.png")
        guard let data = rep.representation(using: .png, properties: [:]), (try? data.write(to: to)) != nil else { return nil }
        return to.path
    }
}
