import Foundation

struct ChatRow: Identifiable, Hashable {
    let id: Int64
    let accountID: Int64
    let network: String
    let kind: String
    let title: String
    let lastTS: Int64
    let lastPreview: String
    let lastSender: String
    let lastFromMe: Bool
    let unread: Int64
    let markedUnread: Bool
    let pinned: Bool
    let archived: Bool
    let mutedUntil: Int64
    let lowPriority: Bool
    let space: String
    let draft: String
    var avatarPath: String? = nil

    var isUnread: Bool { unread > 0 || markedUnread }
    var isMuted: Bool { mutedUntil == -1 || mutedUntil > Int64(Date().timeIntervalSince1970 * 1000) }
}

struct Reaction: Hashable, Decodable {
    let key: String
    let sender: String
    let from_me: Bool
}

struct MessageRow: Identifiable, Hashable {
    let id: Int64
    let chatID: Int64
    let remoteID: String?
    let senderName: String
    let isFromMe: Bool
    let ts: Int64
    let kind: String
    let body: String
    let replyTo: String?
    let status: String
    let queuedUntil: Int64
    let reactions: [Reaction]
    let error: String
    var attachments: [AttachmentRow] = []
    var edited = false
    var deleted = false
}

struct AttachmentRow: Hashable {
    var id: Int64 = 0
    let mime: String
    let name: String
    let localPath: String?
    var thumbPath: String? = nil
    var size: Int64 = 0
}

struct SearchHit: Identifiable, Hashable {
    let id: Int64 // message id
    let chatID: Int64
    let chatTitle: String
    let network: String
    let snippet: String
    let ts: Int64
}

/// Which slice of the inbox is showing.
enum InboxFilter: Hashable {
    case all, work, personal, archive, lowPriority, mail, network(String), account(Int64), instagram(UUID), webPage(String), youtube, stream, history, imageStudio
    /// A mail folder like Apple Mail's: DRAFT, SENT, SPAM (Junk), TRASH or ARCHIVE; nil account = all accounts.
    case mailbox(Int64?, String)

    var isChatFilter: Bool {
        switch self {
        case .all, .work, .personal, .archive, .lowPriority, .mail, .network, .account, .mailbox:
            return true
        case .instagram, .webPage, .youtube, .stream, .history, .imageStudio:
            return false
        }
    }
}

private let sharedJSONDecoder = JSONDecoder()

extension Database {
    func accounts() -> [Account] {
        queryLogged("accounts", "SELECT id, network, remote_id, display_name, space, enabled, state, state_detail FROM accounts ORDER BY id") { r in
            Account(id: r.int(0), network: r.string(1), remoteID: r.string(2), displayName: r.string(3),
                    space: r.string(4), enabled: r.bool(5), state: r.string(6), stateDetail: r.string(7))
        }
    }

    /// Standard mail folder bitmask values stored in `chats.mail_flags` (schema v6).
    private static let mailFlagDraft = 1
    private static let mailFlagSent  = 2
    private static let mailFlagSpam  = 4
    private static let mailFlagTrash = 8
    private static let mailFlagInbox = 16
    private static let mailFlagSpamOrTrash = mailFlagSpam | mailFlagTrash

    private static func mailFlagBit(for folder: String) -> Int? {
        switch folder {
        case "DRAFT": return mailFlagDraft
        case "SENT": return mailFlagSent
        case "SPAM": return mailFlagSpam
        case "TRASH": return mailFlagTrash
        case "INBOX": return mailFlagInbox
        default: return nil
        }
    }

    /// "this thread has an email with this Gmail label" (labels are stored as a JSON array).
    static func hasLabel(_ l: String) -> String {
        let escaped = l.replacingOccurrences(of: "'", with: "''")
        return "EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND mm.labels LIKE '%\"\(escaped)\"%')"
    }

    private static func hasAnyLabel(_ labels: [String]) -> String {
        let conds = labels.map {
            let escaped = $0.replacingOccurrences(of: "'", with: "''")
            return "mm.labels LIKE '%\"\(escaped)\"%'"
        }.joined(separator: " OR ")
        return "EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND (\(conds)))"
    }

    private static func mapChatRow(_ r: Row) -> ChatRow {
        ChatRow(id: r.int(0), accountID: r.int(1), network: r.string(2), kind: r.string(3), title: r.string(4),
                lastTS: r.int(5), lastPreview: r.string(6), lastSender: r.string(7), lastFromMe: r.bool(8),
                unread: r.int(9), markedUnread: r.bool(10), pinned: r.bool(11), archived: r.bool(12),
                mutedUntil: r.int(13), lowPriority: r.bool(14), space: r.string(15), draft: r.string(16), avatarPath: r.optString(17))
    }

    func chats(filter: InboxFilter, mailCategory: MailCategory = .all, limit: Int = 400, unreadOnly: Bool = false) -> [ChatRow] {
        guard filter.isChatFilter else { return [] }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        var whereSQL = "a.enabled = 1 AND c.last_ts > 0 AND c.snooze_until <= ?"
        var args: [Any?] = [now]
        if unreadOnly {
            whereSQL = "a.enabled = 1 AND c.snooze_until <= ? AND (c.unread > 0 OR c.marked_unread = 1)"
            // The numbers of these two count snoozed ones, so they are included: the number has to go to 0.
            if filter == .mail || filter == .lowPriority { args = [Int64.max] }
        }
        // Chat views leave email out (it has its own Mail view); Work shows both.
        let noMail = " AND c.kind != 'mail_thread'"
        let normal = " AND +c.low_priority = 0" // low-priority chats live in their own section; unary + preserves pinned-first index ordering
        var applyMailCategory = false
        switch filter {
        case .all: whereSQL += " AND c.archived = 0" + noMail + normal
        case .lowPriority: whereSQL += " AND c.archived = 0 AND +c.low_priority = 1"
        case .archive:
            if hasMailFlags {
                // Non-mail chats always keep mail_flags = 0 (enforced by v6/v7 triggers + UpsertChat),
                // so this matches the partial index `chats_archive_clean_idx` directly without an OR branch.
                whereSQL += " AND c.archived = 1 AND (c.mail_flags & \(Self.mailFlagSpamOrTrash)) = 0"
            } else {
                noteLegacyMailFallbackIfNeeded()
                whereSQL += " AND c.archived = 1 AND (c.kind != 'mail_thread' OR NOT " + Self.hasAnyLabel(["SPAM", "TRASH"]) + ")"
            }
        case .mail:
            whereSQL += " AND c.archived = 0 AND c.kind = 'mail_thread'"
            applyMailCategory = true
        case .work: whereSQL += " AND c.archived = 0 AND COALESCE(c.space_override, a.space) = 'work'" + normal
        case .personal: whereSQL += " AND c.archived = 0 AND COALESCE(c.space_override, a.space) = 'personal'" + noMail + normal
        case .network(let n): whereSQL += " AND c.archived = 0 AND a.network = ?"; args.append(n)
        case .account(let id):
            whereSQL += " AND c.archived = 0 AND c.account_id = ?"
            args.append(id)
            applyMailCategory = true
        case .mailbox(let acct, let folder):
            whereSQL += " AND c.kind = 'mail_thread'"
            if let acct { whereSQL += " AND c.account_id = ?"; args.append(acct) }
            if folder == "ARCHIVE" {
                if hasMailFlags {
                    whereSQL += " AND c.archived = 1 AND (c.mail_flags & \(Self.mailFlagSpamOrTrash)) = 0"
                } else {
                    noteLegacyMailFallbackIfNeeded()
                    whereSQL += " AND c.archived = 1 AND NOT " + Self.hasAnyLabel(["SPAM", "TRASH"])
                }
            } else if hasMailFlags, let bit = Self.mailFlagBit(for: folder) {
                whereSQL += " AND (c.mail_flags & \(bit)) != 0"
            } else {
                if !hasMailFlags, Self.mailFlagBit(for: folder) != nil { noteLegacyMailFallbackIfNeeded() }
                whereSQL += " AND " + Self.hasLabel(folder)
            }
            if folder == "INBOX" { applyMailCategory = true }
        case .instagram, .webPage(_), .youtube, .stream, .history, .imageStudio: return []
        }
        if applyMailCategory, let catSQL = MailCategory.sqlCondition(for: mailCategory) {
            whereSQL += " AND (c.kind != 'mail_thread' OR \(catSQL))"
        }
        args.append(limit)
        let sql = """
        SELECT c.id, c.account_id, a.network, c.kind, c.title, c.last_ts, c.last_preview, c.last_sender, c.last_from_me,
               c.unread, c.marked_unread, c.pinned, c.archived, c.muted_until, c.low_priority,
               COALESCE(c.space_override, a.space), c.draft, c.avatar_path
        FROM chats c CROSS JOIN accounts a ON a.id = c.account_id
        WHERE \(whereSQL)
        ORDER BY c.pinned DESC, c.low_priority ASC, c.last_ts DESC
        LIMIT ?
        """
        return queryLogged("chats", sql, args, map: Self.mapChatRow)
    }

    /// Everything unread in a tab, however far back.
    func unreadChatIDs(in filter: InboxFilter) -> [Int64] {
        chats(filter: filter, limit: Int(Int32.max), unreadOnly: true).map(\.id)
    }

    /// Everything unread in every app, mail and low-priority chats too. Archived and snoozed chats stay as they are.
    func unreadChatIDsEverywhere(workOnly: Bool) -> [Int64] {
        let sql = """
        SELECT c.id FROM chats c JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.archived = 0 AND (c.unread > 0 OR c.marked_unread = 1)
          AND (c.kind = 'mail_thread' OR c.snooze_until <= ?)
          AND (? = 0 OR COALESCE(c.space_override, a.space) = 'work')
        """
        return queryLogged("unreadEverywhere", sql, [Int64(Date().timeIntervalSince1970 * 1000), workOnly ? 1 : 0]) { $0.int(0) }
    }

    func chat(_ id: Int64) -> ChatRow? {
        let sql = """
        SELECT c.id, c.account_id, a.network, c.kind, c.title, c.last_ts, c.last_preview, c.last_sender, c.last_from_me,
               c.unread, c.marked_unread, c.pinned, c.archived, c.muted_until, c.low_priority,
               COALESCE(c.space_override, a.space), c.draft, c.avatar_path
        FROM chats c JOIN accounts a ON a.id = c.account_id WHERE c.id = ?
        """
        return queryLogged("chat", sql, [id], map: Self.mapChatRow).first
    }

    /// The newest `limit` messages before `beforeTS` (exclusive), returned oldest-first.
    func messages(chatID: Int64, limit: Int = 150, beforeTS: Int64 = .max) -> [MessageRow] {
        let sql: String
        let args: [Any?]
        if beforeTS == .max {
            sql = """
            SELECT id, chat_id, remote_id, sender_name, is_from_me, ts, kind, body, reply_to, status, queued_until, reactions, error, edited_ts, deleted
            FROM messages WHERE chat_id = ?
            ORDER BY ts DESC, id DESC LIMIT ?
            """
            args = [chatID, limit]
        } else {
            sql = """
            SELECT id, chat_id, remote_id, sender_name, is_from_me, ts, kind, body, reply_to, status, queued_until, reactions, error, edited_ts, deleted
            FROM messages WHERE chat_id = ? AND ts < ?
            ORDER BY ts DESC, id DESC LIMIT ?
            """
            args = [chatID, beforeTS, limit]
        }
        var rows = (try? query(sql, args) { r -> MessageRow in
            let reactions: [Reaction]
            if let data = r.jsonData(11) {
                reactions = (try? sharedJSONDecoder.decode([Reaction].self, from: data)) ?? []
            } else {
                reactions = []
            }
            return MessageRow(id: r.int(0), chatID: r.int(1), remoteID: r.optString(2), senderName: r.string(3),
                              isFromMe: r.bool(4), ts: r.int(5), kind: r.string(6), body: r.string(7),
                              replyTo: r.optString(8), status: r.string(9), queuedUntil: r.int(10),
                              reactions: reactions, error: r.string(12), edited: r.int(13) > 0, deleted: r.bool(14))
        }) ?? []
        rows.reverse()
        // Batch-load attachments for all media rows in 1 query (chunked safely if > 500 IDs). A message
        // with a file is never filed as "text", with or without a caption (core: kindForFile).
        var mediaIDs: [Int64] = []
        for row in rows where row.kind != "text" {
            mediaIDs.append(row.id)
        }
        if !mediaIDs.isEmpty {
            var byMessage: [Int64: [AttachmentRow]] = [:]
            byMessage.reserveCapacity(mediaIDs.count)
            var start = 0
            while start < mediaIDs.count {
                let end = min(start + 500, mediaIDs.count)
                let chunk = mediaIDs[start..<end]
                start = end
                if chunk.count == 1, let singleID = chunk.first {
                    let fetched = (try? query("SELECT id, mime, name, local_path, thumb_path, size FROM attachments WHERE message_id = ?", [singleID]) { r in
                        AttachmentRow(id: r.int(0), mime: r.string(1), name: r.string(2), localPath: r.optString(3), thumbPath: r.optString(4), size: r.int(5))
                    }) ?? []
                    if !fetched.isEmpty { byMessage[singleID] = fetched }
                } else {
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    let attachSQL = "SELECT message_id, id, mime, name, local_path, thumb_path, size FROM attachments WHERE message_id IN (\(placeholders))"
                    let attachArgs: [Any?] = chunk.map { $0 }
                    let fetched = (try? query(attachSQL, attachArgs, cache: false) { r in
                        (r.int(0), AttachmentRow(id: r.int(1), mime: r.string(2), name: r.string(3), localPath: r.optString(4), thumbPath: r.optString(5), size: r.int(6)))
                    }) ?? []
                    for (mid, att) in fetched {
                        byMessage[mid, default: []].append(att)
                    }
                }
            }
            for i in rows.indices where rows[i].kind != "text" {
                if let atts = byMessage[rows[i].id] {
                    rows[i].attachments = atts
                }
            }
        }
        return rows
    }

    func search(_ text: String, limit: Int = 60) -> [SearchHit] {
        // Quote each term so user input can't use FTS operators; prefix-match the last term.
        let terms = text.split(whereSeparator: \.isWhitespace).map { "\"" + $0.replacingOccurrences(of: "\"", with: "") + "\"" }
        guard !terms.isEmpty else { return [] }
        let match = terms.joined(separator: " ") + "*"
        let sql = """
        SELECT m.id, m.chat_id, c.title, a.network, snippet(messages_fts, 0, '', '', '…', 14), m.ts
        FROM messages_fts JOIN messages m ON m.id = messages_fts.rowid
        JOIN chats c ON c.id = m.chat_id JOIN accounts a ON a.id = c.account_id
        WHERE messages_fts MATCH ? ORDER BY m.ts DESC LIMIT ?
        """
        let inMessages = (try? query(sql, [match, limit]) { r in
            SearchHit(id: r.int(0), chatID: r.int(1), chatTitle: r.string(2), network: r.string(3), snippet: r.string(4), ts: r.int(5))
        }) ?? []
        return chatsNamed(text) + inMessages
    }

    /// Chats whose name contains the text (a person you never exchanged that word with is still
    /// found by name). Ids are negative so they never collide with message hits.
    func chatsNamed(_ text: String, limit: Int = 8) -> [SearchHit] {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2 else { return [] }
        let like = "%" + t.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        let sql = """
        SELECT c.id, c.title, a.network, c.last_preview, c.last_ts
        FROM chats c JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.last_ts > 0 AND c.kind != 'mail_thread' AND c.title LIKE ? ESCAPE '\\'
        ORDER BY c.last_ts DESC LIMIT ?
        """
        return (try? query(sql, [like, limit]) { r in
            SearchHit(id: -r.int(0), chatID: r.int(0), chatTitle: r.string(1), network: r.string(2), snippet: r.string(3), ts: r.int(4))
        }) ?? []
    }

    func message(_ id: Int64) -> (MessageRow, ChatRow)? {
        guard let m = (try? query("SELECT chat_id, sender_name, body, kind, ts, is_from_me FROM messages WHERE id = ?", [id]) { r in
            MessageRow(id: id, chatID: r.int(0), remoteID: nil, senderName: r.string(1), isFromMe: r.bool(5), ts: r.int(4),
                       kind: r.string(3), body: r.string(2), replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: "")
        })?.first, let c = chat(m.chatID) else { return nil }
        return (m, c)
    }

    func unreadCount(workOnly: Bool) -> Int {
        let sql = """
        SELECT COUNT(*) FROM chats c JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.archived = 0 AND (c.unread > 0 OR c.marked_unread = 1) AND c.kind != 'mail_thread'
          AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= ?
          AND (? = 0 OR COALESCE(c.space_override, a.space) = 'work')
        """
        return Int((try? query(sql, [Int64(Date().timeIntervalSince1970 * 1000), workOnly ? 1 : 0]) { $0.int(0) })?.first ?? 0)
    }
}


struct MailInfo: Hashable {
    let subject: String
    let from: String
    let to: [String]
    let cc: [String]
    let labels: [String]
    let hasBody: Bool
}

extension Database {
    func mailInfo(messageIDs: [Int64]) -> [Int64: MailInfo] {
        guard !messageIDs.isEmpty else { return [:] }
        var seen = Set<Int64>()
        seen.reserveCapacity(messageIDs.count)
        let uniqueIDs = messageIDs.filter { seen.insert($0).inserted }
        var result: [Int64: MailInfo] = [:]
        result.reserveCapacity(uniqueIDs.count)
        var start = 0
        while start < uniqueIDs.count {
            let end = min(start + 500, uniqueIDs.count)
            let chunk = uniqueIDs[start..<end]
            start = end
            let sql: String
            let cache: Bool
            if chunk.count == 1 {
                sql = "SELECT message_id, subject, from_addr, to_addrs, cc_addrs, labels, body_fetched FROM mail_meta WHERE message_id = ?"
                cache = true
            } else {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                sql = "SELECT message_id, subject, from_addr, to_addrs, cc_addrs, labels, body_fetched FROM mail_meta WHERE message_id IN (\(placeholders))"
                cache = false
            }
            let args: [Any?] = chunk.map { $0 }
            let rows = queryLogged("mailInfo", sql, args, cache: cache) { r -> (Int64, MailInfo) in
                func arr(_ i: Int32) -> [String] {
                    guard let data = r.jsonData(i) else { return [] }
                    return (try? sharedJSONDecoder.decode([String].self, from: data)) ?? []
                }
                return (r.int(0), MailInfo(subject: r.string(1), from: r.string(2), to: arr(3), cc: arr(4), labels: arr(5), hasBody: r.bool(6)))
            }
            for (id, info) in rows {
                result[id] = info
            }
        }
        return result
    }

    func mailUnreadCount(accountID: Int64? = nil) -> Int {
        let sql = """
        SELECT COUNT(*) FROM chats c JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.archived = 0 AND c.kind = 'mail_thread' AND (c.unread > 0 OR c.marked_unread = 1)
          AND (? = 0 OR a.id = ?)
        """
        let id = accountID ?? 0
        return Int((try? query(sql, [id, id]) { $0.int(0) })?.first ?? 0)
    }

    /// Recent incoming non-spam/trash/draft emails for one-click browser OTP autofill.
    /// Drafts are excluded both by `m.is_from_me = 0` (Gmail connector marks DRAFT/SENT as fromMe)
    /// and by `mm.labels NOT LIKE '%"DRAFT"%'`, while allowing `mm.labels IS NULL` for IMAP mail.
    func recentMailOTPSources(sinceMS: Int64, limit: Int = 25) -> [MailOTPSource] {
        let spamExclusion: String
        let msgLabelExclusion = "AND (mm.labels IS NULL OR (mm.labels NOT LIKE '%\"SPAM\"%' AND mm.labels NOT LIKE '%\"TRASH\"%' AND mm.labels NOT LIKE '%\"DRAFT\"%'))"
        if hasMailFlags {
            spamExclusion = "AND (c.mail_flags & \(Self.mailFlagSpamOrTrash)) = 0 \(msgLabelExclusion)"
        } else {
            spamExclusion = msgLabelExclusion
        }
        let sql = """
        SELECT m.id,
               COALESCE(NULLIF(mm.from_addr, ''), m.sender_name, ''),
               COALESCE(NULLIF(mm.subject, ''), c.title, ''),
               SUBSTR(COALESCE(m.body, ''), 1, 200000),
               m.ts
        FROM messages m
        JOIN chats c ON c.id = m.chat_id
        JOIN accounts a ON a.id = c.account_id
        LEFT JOIN mail_meta mm ON mm.message_id = m.id
        WHERE a.enabled = 1
          AND c.kind = 'mail_thread'
          AND m.kind = 'email'
          AND m.is_from_me = 0
          AND m.deleted = 0
          AND m.ts >= ?
          \(spamExclusion)
        ORDER BY m.ts DESC
        LIMIT ?
        """
        return queryLogged("recentMailOTPSources", sql, [sinceMS, limit]) { r in
            MailOTPSource(messageID: r.int(0), sender: r.string(1), subject: r.string(2), body: r.string(3), tsMS: r.int(4))
        }
    }

    func agentMailAccounts() -> [AgentMailAccount] {
        let sql = """
        SELECT id, COALESCE(remote_id, ''), COALESCE(display_name, ''), network, COALESCE(state, '')
        FROM accounts
        WHERE enabled = 1 AND network IN ('gmail', 'imap')
        ORDER BY id
        """
        return queryLogged("agentMailAccounts", sql) { r in
            AgentMailAccount(id: r.int(0), email: r.string(1), displayName: r.string(2), network: r.string(3), state: r.string(4))
        }
    }

    /// Read-only mail search for Frequency's background agent (`op: "mail"`).
    /// Excludes SPAM, TRASH, and DRAFT messages, matching `recentMailOTPSources`.
    /// Note: `query` scans up to 12 KB of synced plain-text `m.body` per token; callers searching large mailboxes
    /// should pass `account` or `sinceMS` when possible.
    func agentMailMessages(account: String, query: String, sinceMS: Int64, untilMS: Int64, limit: Int, messageID: Int64, includeBody: Bool = true) -> [AgentMailMessage] {
        func escapeLike(_ raw: String) -> String {
            raw.lowercased()
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
        }
        let msgLabelExclusion = "AND (mm.labels IS NULL OR (mm.labels NOT LIKE '%\"SPAM\"%' AND mm.labels NOT LIKE '%\"TRASH\"%' AND mm.labels NOT LIKE '%\"DRAFT\"%'))"
        let spamExclusion = hasMailFlags
            ? "AND (c.mail_flags & \(Self.mailFlagSpamOrTrash)) = 0 \(msgLabelExclusion)"
            : msgLabelExclusion

        var whereParts = [
            "a.enabled = 1",
            "c.kind = 'mail_thread'",
            "m.kind = 'email'",
            "m.deleted = 0"
        ]
        var args: [Any?] = []

        if messageID > 0 {
            whereParts.append("m.id = ?")
            args.append(messageID)
        } else {
            let trimmedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedAccount.isEmpty {
                let pat = "%" + escapeLike(trimmedAccount) + "%"
                whereParts.append("(LOWER(COALESCE(a.remote_id, '')) LIKE ? ESCAPE '\\' OR LOWER(COALESCE(a.display_name, '')) LIKE ? ESCAPE '\\')")
                args.append(pat)
                args.append(pat)
            }
            if sinceMS > 0 {
                whereParts.append("m.ts >= ?")
                args.append(sinceMS)
            }
            if untilMS > 0 {
                whereParts.append("m.ts <= ?")
                args.append(untilMS)
            }
            let tokens = query.split(whereSeparator: \.isWhitespace).prefix(8)
            for tok in tokens {
                let pat = "%" + escapeLike(String(tok)) + "%"
                whereParts.append("""
                (LOWER(COALESCE(mm.subject, '')) LIKE ? ESCAPE '\\'
                 OR LOWER(COALESCE(mm.from_addr, '')) LIKE ? ESCAPE '\\'
                 OR LOWER(COALESCE(c.title, '')) LIKE ? ESCAPE '\\'
                 OR LOWER(COALESCE(m.sender_name, '')) LIKE ? ESCAPE '\\'
                 OR LOWER(SUBSTR(COALESCE(m.body, ''), 1, 12000)) LIKE ? ESCAPE '\\')
                """)
                args.append(pat); args.append(pat); args.append(pat); args.append(pat); args.append(pat)
            }
        }

        let clampedLimit = min(max(limit, 1), 100)
        args.append(clampedLimit)

        let bodyExpr = includeBody ? "SUBSTR(COALESCE(m.body, ''), 1, 6001)" : "''"
        let sql = """
        SELECT m.id,
               m.chat_id,
               a.id,
               COALESCE(a.remote_id, ''),
               a.network,
               COALESCE(NULLIF(mm.from_addr, ''), m.sender_name, ''),
               COALESCE(NULLIF(mm.subject, ''), c.title, ''),
               \(bodyExpr),
               m.ts,
               m.is_from_me,
               COALESCE(mm.body_fetched, 0)
        FROM messages m
        JOIN chats c ON c.id = m.chat_id
        JOIN accounts a ON a.id = c.account_id
        LEFT JOIN mail_meta mm ON mm.message_id = m.id
        WHERE \(whereParts.joined(separator: " AND "))
          \(spamExclusion)
        ORDER BY m.ts DESC, m.id DESC
        LIMIT ?
        """
        return queryLogged("agentMailMessages", sql, args, cache: false) { r in
            AgentMailMessage(
                id: r.int(0),
                chatID: r.int(1),
                accountID: r.int(2),
                accountEmail: r.string(3),
                network: r.string(4),
                from: r.string(5),
                subject: r.string(6),
                body: r.string(7),
                tsMS: r.int(8),
                isFromMe: r.bool(9),
                hasBody: r.bool(10)
            )
        }
    }
}

struct AgentMailAccount: Sendable, Hashable {
    let id: Int64
    let email: String
    let displayName: String
    let network: String
    let state: String
}

struct AgentMailMessage: Sendable, Hashable {
    let id: Int64
    let chatID: Int64
    let accountID: Int64
    let accountEmail: String
    let network: String
    let from: String
    let subject: String
    let body: String
    let tsMS: Int64
    let isFromMe: Bool
    let hasBody: Bool
}

extension Database {
    /// The network's own id for a chat (a WhatsApp JID, a phone number, an email address).
    func chatRemoteID(_ chatID: Int64) -> String? {
        (try? query("SELECT remote_id FROM chats WHERE id = ?", [chatID]) { $0.string(0) })?.first
    }

    func messageByRemote(chatID: Int64, remoteID: String) -> MessageRow? {
        (try? query("SELECT id, sender_name, is_from_me, ts, kind, body FROM messages WHERE chat_id = ? AND remote_id = ?", [chatID, remoteID]) { r in
            MessageRow(id: r.int(0), chatID: chatID, remoteID: remoteID, senderName: r.string(1), isFromMe: r.bool(2), ts: r.int(3),
                       kind: r.string(4), body: r.string(5), replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: "")
        })?.first
    }

    func messagesByRemote(chatID: Int64, remoteIDs: [String]) -> [String: MessageRow] {
        guard !remoteIDs.isEmpty else { return [:] }
        var seen = Set<String>()
        seen.reserveCapacity(remoteIDs.count)
        let uniqueIDs = remoteIDs.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !uniqueIDs.isEmpty else { return [:] }
        var result: [String: MessageRow] = [:]
        result.reserveCapacity(uniqueIDs.count)
        var start = 0
        while start < uniqueIDs.count {
            let end = min(start + 500, uniqueIDs.count)
            let chunk = uniqueIDs[start..<end]
            start = end
            let sql: String
            let cache: Bool
            if chunk.count == 1 {
                sql = "SELECT id, remote_id, sender_name, is_from_me, ts, kind, body FROM messages WHERE chat_id = ? AND remote_id = ?"
                cache = true
            } else {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                sql = "SELECT id, remote_id, sender_name, is_from_me, ts, kind, body FROM messages WHERE chat_id = ? AND remote_id IN (\(placeholders))"
                cache = false
            }
            var args: [Any?] = [chatID]
            args.reserveCapacity(1 + chunk.count)
            for rid in chunk { args.append(rid) }
            let rows = queryLogged("messagesByRemote", sql, args, cache: cache) { r -> (String, MessageRow) in
                let rid = r.string(1)
                return (rid, MessageRow(id: r.int(0), chatID: chatID, remoteID: rid, senderName: r.string(2), isFromMe: r.bool(3), ts: r.int(4),
                                        kind: r.string(5), body: r.string(6), replyTo: nil, status: "", queuedUntil: 0, reactions: [], error: ""))
            }
            for (rid, msg) in rows {
                result[rid] = msg
            }
        }
        return result
    }
}

extension Database {
    /// Fetches all sidebar/dock badge stats in a single SQLite pass over unread unarchived chats.
    func badgeSummary(workOnly: Bool) -> (unreadTotal: Int, mailUnread: Int, lowPriorityUnread: Int, unreadByAccount: [Int64: Int]) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let workFlag = workOnly ? 1 : 0
        let sql = """
        SELECT c.account_id,
               SUM(CASE WHEN a.enabled = 1 AND c.kind != 'mail_thread' AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= ? AND (? = 0 OR COALESCE(c.space_override, a.space) = 'work') THEN 1 ELSE 0 END),
               SUM(CASE WHEN a.enabled = 1 AND c.kind = 'mail_thread' THEN 1 ELSE 0 END),
               SUM(CASE WHEN c.low_priority = 1 THEN 1 ELSE 0 END),
               SUM(CASE WHEN a.enabled = 1 AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= ? THEN 1 ELSE 0 END)
        FROM chats c
        LEFT JOIN accounts a ON a.id = c.account_id
        WHERE c.archived = 0 AND (c.unread > 0 OR c.marked_unread = 1)
        GROUP BY c.account_id
        """
        let rows = queryLogged("badgeSummary", sql, [now, workFlag, now]) { r in
            (r.int(0), Int(r.int(1)), Int(r.int(2)), Int(r.int(3)), Int(r.int(4)))
        }
        var unreadTotal = 0
        var mailUnread = 0
        var lowPriorityUnread = 0
        var unreadByAccount: [Int64: Int] = [:]
        unreadByAccount.reserveCapacity(rows.count)
        for (accountID, chatUnread, mailCount, lowPrioCount, accountUnread) in rows {
            unreadTotal += chatUnread
            mailUnread += mailCount
            lowPriorityUnread += lowPrioCount
            if accountUnread > 0 {
                unreadByAccount[accountID, default: 0] += accountUnread
            }
        }
        return (unreadTotal, mailUnread, lowPriorityUnread, unreadByAccount)
    }

    /// Unread conversations per account (mail: threads; chats: chats). Muted, low-priority and snoozed don't count.
    func unreadByAccount() -> [Int64: Int] {
        let sql = """
        SELECT c.account_id, COUNT(*) FROM chats c JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.archived = 0 AND (c.unread > 0 OR c.marked_unread = 1)
          AND c.muted_until = 0 AND c.low_priority = 0 AND c.snooze_until <= ?
        GROUP BY c.account_id
        """
        let rows = (try? query(sql, [Int64(Date().timeIntervalSince1970 * 1000)]) { ($0.int(0), Int($0.int(1))) }) ?? []
        return Dictionary(rows, uniquingKeysWith: +)
    }

    func lowPriorityUnread() -> Int {
        Int((try? query("SELECT COUNT(*) FROM chats WHERE archived = 0 AND low_priority = 1 AND (unread > 0 OR marked_unread = 1)") { $0.int(0) })?.first ?? 0)
    }

    /// On-demand unread candidates for Studio Mode's Jump-to-Next-Unread (zero polling).
    func unreadCandidates(limit: Int = 200) -> [UnreadCandidate] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let sqlWithAI = """
        SELECT c.id, a.network, c.kind, COALESCE(c.space_override, a.space),
               c.last_ts, c.unread, c.marked_unread, c.muted_until,
               c.archived, c.low_priority, CASE WHEN d.chat_id IS NOT NULL THEN 1 ELSE 0 END
        FROM chats c
        JOIN accounts a ON a.id = c.account_id
        LEFT JOIN ai_drafts d ON d.chat_id = c.id
        WHERE a.enabled = 1 AND c.archived = 0 AND c.low_priority = 0
          AND c.snooze_until <= ? AND (c.unread > 0 OR c.marked_unread = 1)
        ORDER BY c.last_ts DESC
        LIMIT ?
        """
        if let rows = try? query(sqlWithAI, [now, limit], map: { r in
            let mutedUntil = r.int(7)
            let isMuted = mutedUntil == -1 || mutedUntil > now
            return UnreadCandidate(
                id: r.int(0), network: r.string(1), kind: r.string(2), space: r.string(3),
                lastTS: r.int(4), unread: r.int(5), markedUnread: r.bool(6), muted: isMuted,
                archived: r.bool(8), lowPriority: r.bool(9), hasAIDraft: r.bool(10)
            )
        }) {
            return rows
        }
        let sqlFallback = """
        SELECT c.id, a.network, c.kind, COALESCE(c.space_override, a.space),
               c.last_ts, c.unread, c.marked_unread, c.muted_until,
               c.archived, c.low_priority
        FROM chats c
        JOIN accounts a ON a.id = c.account_id
        WHERE a.enabled = 1 AND c.archived = 0 AND c.low_priority = 0
          AND c.snooze_until <= ? AND (c.unread > 0 OR c.marked_unread = 1)
        ORDER BY c.last_ts DESC
        LIMIT ?
        """
        return queryLogged("unreadCandidates.fallback", sqlFallback, [now, limit], map: { r in
            let mutedUntil = r.int(7)
            let isMuted = mutedUntil == -1 || mutedUntil > now
            return UnreadCandidate(
                id: r.int(0), network: r.string(1), kind: r.string(2), space: r.string(3),
                lastTS: r.int(4), unread: r.int(5), markedUnread: r.bool(6), muted: isMuted,
                archived: r.bool(8), lowPriority: r.bool(9), hasAIDraft: false
            )
        })
    }
}
