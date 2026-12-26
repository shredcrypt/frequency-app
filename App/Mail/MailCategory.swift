import Foundation

/// Gmail-style inbox category tabs for Frequency Mail.
/// Defaults to `.primary` for clean inboxes while preserving IMAP / uncategorized messages.
enum MailCategory: String, CaseIterable, Identifiable, Sendable {
    case primary
    case promotions
    case social
    case updates
    case forums
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .primary: return "Primary"
        case .promotions: return "Promotions"
        case .social: return "Social"
        case .updates: return "Updates"
        case .forums: return "Forums"
        case .all: return "All Mail"
        }
    }

    var shortTitle: String {
        switch self {
        case .primary: return "Primary"
        case .promotions: return "Promotions"
        case .social: return "Social"
        case .updates: return "Updates"
        case .forums: return "Forums"
        case .all: return "All"
        }
    }

    var symbol: String {
        switch self {
        case .primary: return "tray"
        case .promotions: return "tag"
        case .social: return "person.2"
        case .updates: return "info.circle"
        case .forums: return "bubble.left.and.bubble.right"
        case .all: return "tray.full"
        }
    }

    /// Gmail label strings for non-primary categories.
    static let nonPrimaryLabels: [String] = [
        "CATEGORY_PROMOTIONS",
        "CATEGORY_SOCIAL",
        "CATEGORY_UPDATES",
        "CATEGORY_FORUMS",
    ]

    var gmailLabel: String? {
        switch self {
        case .primary: return "CATEGORY_PERSONAL"
        case .promotions: return "CATEGORY_PROMOTIONS"
        case .social: return "CATEGORY_SOCIAL"
        case .updates: return "CATEGORY_UPDATES"
        case .forums: return "CATEGORY_FORUMS"
        case .all: return nil
        }
    }

    /// Pure Swift check matching the SQLite filter semantics for unit tests.
    static func matches(labels: [String], category: MailCategory) -> Bool {
        switch category {
        case .all:
            return true
        case .primary:
            if labels.contains("CATEGORY_PERSONAL") { return true }
            return !labels.contains(where: { nonPrimaryLabels.contains($0) })
        case .promotions, .social, .updates, .forums:
            guard let target = category.gmailLabel else { return true }
            return labels.contains(target)
        }
    }

    /// SQLite predicate against outer table alias `c` (`chats`), or nil for `.all`.
    static func sqlCondition(for category: MailCategory) -> String? {
        switch category {
        case .all:
            return nil
        case .primary:
            let nonPrimary = nonPrimaryLabels.map { "mm.labels LIKE '%\"\($0)\"%'" }.joined(separator: " OR ")
            return """
            (EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND m.deleted = 0 AND mm.labels LIKE '%"CATEGORY_PERSONAL"%') \
            OR NOT EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND m.deleted = 0 AND (\(nonPrimary))))
            """
        case .promotions, .social, .updates, .forums:
            guard let label = category.gmailLabel else { return nil }
            return "EXISTS (SELECT 1 FROM messages m JOIN mail_meta mm ON mm.message_id = m.id WHERE m.chat_id = c.id AND m.deleted = 0 AND mm.labels LIKE '%\"\(label)\"%')"
        }
    }
}
