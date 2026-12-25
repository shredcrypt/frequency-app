import Foundation
import SQLite3

enum ChatDBError: Error { case noAccess, sqlite(String) }

/// The real home directory (inside the sandbox, NSHomeDirectory() points at the container).
let realHome: String = {
    if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return String(cString: dir) }
    return NSHomeDirectory()
}()

/// Apple's chat.db stores dates as nanoseconds since 2001-01-01.
private let appleEpochOffsetMs: Int64 = 978_307_200_000
private func appleDateToUnixMs(_ v: Int64) -> Int64 {
    // Pre-High Sierra rows are in seconds; newer ones in nanoseconds.
    v > 10_000_000_000 ? v / 1_000_000 + appleEpochOffsetMs : v * 1000 + appleEpochOffsetMs
}
private func unixMsToAppleNs(_ ms: Int64) -> Int64 { (ms - appleEpochOffsetMs) * 1_000_000 }

private let tapbackEmoji: [Int: String] = [2000: "❤️", 2001: "👍", 2002: "👎", 2003: "😂", 2004: "‼️", 2005: "❓"]

final class ChatDBReader {
    let path = realHome + "/Library/Messages/chat.db"
    private var db: OpaquePointer?
    private let contacts: ContactsIndex
    private var chatTitleCache: [String: String] = [:]

    init(contacts: ContactsIndex) throws {
        self.contacts = contacts
        let fd = open(path, O_RDONLY)
        if fd < 0 {
            let e = errno
            FileHandle.standardError.write("IMessageAgent: open chat.db failed: errno \(e) (\(String(cString: strerror(e)))) ppid=\(getppid())\n".data(using: .utf8)!)
            throw ChatDBError.noAccess
        }
        close(fd)
        let rc = sqlite3_open_v2("file:\(path)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        if rc != SQLITE_OK {
            sqlite3_close(db); db = nil
            throw rc == SQLITE_CANTOPEN || rc == SQLITE_AUTH ? ChatDBError.noAccess : ChatDBError.sqlite("open \(rc)")
        }
        sqlite3_busy_timeout(db, 2000)
        // Probe: TCC denial shows up on first read, not on open.
        if (try? scalar("SELECT COUNT(*) FROM sqlite_master")) == nil { throw ChatDBError.noAccess }
    }

    deinit { sqlite3_close(db) }

    func maxRowID() -> Int64 { (try? scalar("SELECT IFNULL(MAX(ROWID),0) FROM message")) ?? 0 }

    private func scalar(_ sql: String) throws -> Int64 {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw ChatDBError.sqlite(errmsg) }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW else { throw ChatDBError.sqlite(errmsg) }
        return sqlite3_column_int64(st, 0)
    }

    private var errmsg: String { String(cString: sqlite3_errmsg(db)) }

    /// Initial import: the last `days` of history, oldest first, in batches. Returns the max ROWID seen.
    func backfill(days: Int, emit: ([[String: Any]]) -> Void) -> Int64 {
        let since = unixMsToAppleNs(Int64(Date().timeIntervalSince1970 * 1000) - Int64(days) * 86_400_000)
        // Start just before the first ROWID inside the window (or at the end if the window is empty).
        var cursor = maxRowID()
        var st: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT MIN(ROWID) FROM message WHERE date > ?", -1, &st, nil) == SQLITE_OK {
            sqlite3_bind_int64(st, 1, since)
            if sqlite3_step(st) == SQLITE_ROW, sqlite3_column_type(st, 0) != SQLITE_NULL {
                cursor = max(0, sqlite3_column_int64(st, 0) - 1)
            }
        }
        sqlite3_finalize(st)
        while true {
            let (batch, last) = rows(after: cursor, limit: 400, live: false)
            if !batch.isEmpty { emit(batch) }
            if last == cursor { break }
            cursor = last
        }
        return max(cursor, maxRowID())
    }

    /// Delivered / Read state of your recent messages (last 3 days, newest 60).
    func receipts() -> [String: String] {
        let since = (Date().timeIntervalSince1970 - 3 * 86400 - 978_307_200) * 1_000_000_000
        let sql = """
        SELECT guid, is_delivered, is_read, date_read FROM message
        WHERE is_from_me = 1 AND date > ? ORDER BY ROWID DESC LIMIT 60
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, Int64(since))
        var out: [String: String] = [:]
        while sqlite3_step(st) == SQLITE_ROW {
            let read = sqlite3_column_int(st, 2) != 0 || sqlite3_column_int64(st, 3) > 0
            let delivered = sqlite3_column_int(st, 1) != 0
            out[text(st, 0)] = read ? "read" : (delivered ? "delivered" : "sent")
        }
        return out
    }

    /// Messages edited or unsent in the last 3 days: guid → ["text": latest, "edited_ts": ms] or ["deleted": true].
    func edits() -> [String: [String: Any]] {
        let since = Int64((Date().timeIntervalSince1970 - 3 * 86400 - 978_307_200) * 1_000_000_000)
        let sql = """
        SELECT guid, text, attributedBody, IFNULL(date_edited, 0), IFNULL(date_retracted, 0) FROM message
        WHERE date > ? AND (IFNULL(date_edited, 0) > 0 OR IFNULL(date_retracted, 0) > 0)
        ORDER BY ROWID DESC LIMIT 200
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [:] } // older macOS: no such columns
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, since)
        var out: [String: [String: Any]] = [:]
        while sqlite3_step(st) == SQLITE_ROW {
            let guid = text(st, 0)
            if sqlite3_column_int64(st, 4) > 0 {
                out[guid] = ["deleted": true]
                continue
            }
            var body = text(st, 1)
            if body.isEmpty, let b = blob(st, 2) { body = AttributedBody.decode(b) ?? "" }
            body = body.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            out[guid] = ["text": body, "edited_ts": appleDateToUnixMs(sqlite3_column_int64(st, 3))]
        }
        return out
    }

    /// Reads up to `limit` messages with ROWID > cursor. Returns the batch and the new cursor.
    func rows(after cursor: Int64, limit: Int, live: Bool) -> ([[String: Any]], Int64) {
        let sql = """
        SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.is_from_me, m.date, m.cache_has_attachments,
               m.associated_message_type, m.associated_message_guid, m.thread_originator_guid, m.item_type,
               IFNULL(h.id, ''), c.guid, IFNULL(c.display_name, ''), c.style, IFNULL(c.chat_identifier, ''), c.ROWID
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        JOIN chat c ON c.ROWID = cmj.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE m.ROWID > ? ORDER BY m.ROWID LIMIT ?
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return ([], cursor) }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, cursor)
        sqlite3_bind_int(st, 2, Int32(limit))
        var out: [[String: Any]] = []
        var last = cursor
        while sqlite3_step(st) == SQLITE_ROW {
            let rowid = sqlite3_column_int64(st, 0)
            last = max(last, rowid)
            let itemType = sqlite3_column_int(st, 10)
            guard itemType == 0 else { continue } // group renames, member changes: later
            let guid = text(st, 1)
            var body = text(st, 2)
            if body.isEmpty, let blob = blob(st, 3) { body = AttributedBody.decode(blob) ?? "" }
            body = body.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            let fromMe = sqlite3_column_int(st, 4) != 0
            let ts = appleDateToUnixMs(sqlite3_column_int64(st, 5))
            let hasAttach = sqlite3_column_int(st, 6) != 0
            let assocType = Int(sqlite3_column_int(st, 7))
            let assocGUID = text(st, 8)
            let threadGUID = text(st, 9)
            let handle = text(st, 11)
            let chatGUID = text(st, 12)
            let displayName = text(st, 13)
            let isGroup = sqlite3_column_int(st, 14) == 43
            let chatIdent = text(st, 15)
            let chatRow = sqlite3_column_int64(st, 16)

            var m: [String: Any] = [
                "rowid": rowid, "guid": guid, "chat_guid": chatGUID, "is_group": isGroup,
                "chat_title": chatTitle(guid: chatGUID, rowid: chatRow, display: displayName, ident: chatIdent, isGroup: isGroup),
                "sender": fromMe ? "" : handle, "sender_name": fromMe ? "" : contacts.name(for: handle),
                "is_from_me": fromMe, "ts": ts, "text": body, "live": live,
            ]
            if (2000...2006).contains(assocType) || (3000...3006).contains(assocType) {
                // Tapback: attach to the target message rather than showing as a bubble.
                m["kind"] = assocType >= 3000 ? "reaction_remove" : "reaction"
                m["text"] = tapbackEmoji[assocType % 1000 + 2000] ?? body
                m["reply_to"] = assocGUID.components(separatedBy: "/").last ?? assocGUID
            } else {
                if !threadGUID.isEmpty { m["reply_to"] = threadGUID }
                if hasAttach {
                    let atts = attachments(rowid)
                    if !atts.isEmpty {
                        m["attachments"] = atts
                        if body.isEmpty { m["kind"] = kind(forMime: atts[0]["mime"] as? String ?? "") }
                    }
                }
                if body.isEmpty && m["attachments"] == nil { continue }
            }
            out.append(m)
        }
        return (out, last)
    }

    private func attachments(_ rowid: Int64) -> [[String: Any]] {
        let sql = """
        SELECT IFNULL(a.filename,''), IFNULL(a.mime_type,''), IFNULL(a.transfer_name,''), a.total_bytes
        FROM attachment a JOIN message_attachment_join j ON j.attachment_id = a.ROWID WHERE j.message_id = ?
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, rowid)
        var out: [[String: Any]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var path = text(st, 0)
            if path.hasPrefix("~") { path = realHome + path.dropFirst() }
            out.append(["path": path, "mime": text(st, 1), "name": text(st, 2), "size": sqlite3_column_int64(st, 3)])
        }
        return out
    }

    private func chatTitle(guid: String, rowid: Int64, display: String, ident: String, isGroup: Bool) -> String {
        if !display.isEmpty { return display }
        if let t = chatTitleCache[guid] { return t }
        var title = contacts.name(for: ident)
        if isGroup {
            var st: OpaquePointer?
            var names: [String] = []
            if sqlite3_prepare_v2(db, "SELECT h.id FROM chat_handle_join j JOIN handle h ON h.ROWID = j.handle_id WHERE j.chat_id = ?", -1, &st, nil) == SQLITE_OK {
                sqlite3_bind_int64(st, 1, rowid)
                while sqlite3_step(st) == SQLITE_ROW { names.append(contacts.shortName(for: text(st, 0))) }
            }
            sqlite3_finalize(st)
            title = names.isEmpty ? "Group" : names.prefix(4).joined(separator: ", ") + (names.count > 4 ? " +\(names.count - 4)" : "")
        }
        chatTitleCache[guid] = title
        return title
    }

    private func kind(forMime mime: String) -> String {
        if mime.hasPrefix("image/") { return "image" }
        if mime.hasPrefix("video/") { return "video" }
        if mime.hasPrefix("audio/") { return "audio" }
        return "file"
    }

    private func text(_ st: OpaquePointer?, _ i: Int32) -> String {
        guard let c = sqlite3_column_text(st, i) else { return "" }
        return String(cString: c)
    }

    private func blob(_ st: OpaquePointer?, _ i: Int32) -> Data? {
        let n = sqlite3_column_bytes(st, i)
        guard n > 0, let p = sqlite3_column_blob(st, i) else { return nil }
        return Data(bytes: p, count: Int(n))
    }
}

/// Watches chat.db's WAL for writes (kqueue, ~instant) with a 2 s safety poll, and emits new rows.
final class ChatDBWatcher {
    private let reader: ChatDBReader
    private var cursor: Int64
    private let emit: ([[String: Any]]) -> Void
    private var source: DispatchSourceFileSystemObject?
    private var timer: DispatchSourceTimer?
    private var pending = false
    /// Called with receipts that changed: [guid: "delivered" | "read"].
    var onReceipts: (([String: String]) -> Void)?
    private var lastReceipts: [String: String] = [:]
    private var lastEdits: [String: String] = [:]
    var onEdits: (([String: [String: Any]]) -> Void)?

    init(reader: ChatDBReader, from cursor: Int64, emit: @escaping ([[String: Any]]) -> Void) {
        self.reader = reader; self.cursor = cursor; self.emit = emit
    }

    func start() {
        watchWAL()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }

    private func watchWAL() {
        source?.cancel()
        let fd = open(reader.path + "-wal", O_EVTONLY)
        guard fd >= 0 else { return }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename], queue: .main)
        s.setEventHandler { [weak self, weak s] in
            guard let self else { return }
            if let ev = s?.data, ev.contains(.delete) || ev.contains(.rename) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.watchWAL() }
            }
            self.schedule()
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
    }

    /// Coalesce bursts of WAL writes into one read ~30 ms later.
    private func schedule() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
            self?.pending = false
            self?.check()
            self?.checkReceipts() // only when Messages actually wrote something
            self?.checkEdits()
        }
    }

    private func checkReceipts() {
        guard let onReceipts else { return }
        let now = reader.receipts()
        let changed = now.filter { lastReceipts[$0.key] != $0.value && $0.value != "sent" }
        lastReceipts = now
        if !changed.isEmpty { onReceipts(changed) }
    }

    private func checkEdits() {
        guard let onEdits else { return }
        let now = reader.edits()
        var changed: [String: [String: Any]] = [:]
        var sig: [String: String] = [:]
        for (g, v) in now {
            let k = (v["deleted"] != nil) ? "x" : "\(v["edited_ts"] ?? 0)|\(v["text"] ?? "")"
            sig[g] = k
            if lastEdits[g] != k { changed[g] = v }
        }
        lastEdits = sig
        if !changed.isEmpty { onEdits(changed) }
    }

    private func check() {
        while true {
            let (batch, last) = reader.rows(after: cursor, limit: 200, live: true)
            if !batch.isEmpty { emit(batch) }
            if last == cursor { return }
            cursor = last
        }
    }
}
