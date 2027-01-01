import SwiftUI

/// Display name, SF Symbol and accent per network. Symbols are generic (no brand logos).
enum Networks {
    static let all = ["imessage", "whatsapp", "signal", "telegram", "messenger", "wechat", "instagram", "linkedin", "fanvue", "fansly", "gmail", "imap"]

    static func name(_ n: String) -> String {
        switch n {
        case "imessage": return "iMessage"
        case "whatsapp": return "WhatsApp"
        case "signal": return "Signal"
        case "telegram": return "Telegram"
        case "messenger": return "Messenger"
        case "wechat": return "WeChat"
        case "instagram": return "Instagram"
        case "linkedin": return "LinkedIn"
        case "fanvue": return "Fanvue"
        case "fansly": return "Fansly"
        case "gmail": return "Gmail"
        case "imap": return "Email"
        case "web": return "Browser"
        case "youtube": return "YouTube"
        case "history": return "History"
        case "imagestudio": return "Image Studio"
        default: return n.capitalized
        }
    }

    static func symbol(_ n: String) -> String {
        switch n {
        case "imessage": return "message.fill"
        case "whatsapp": return "phone.bubble.fill"
        case "signal": return "lock.shield.fill"
        case "telegram": return "paperplane.fill"
        case "messenger": return "bubble.left.and.bubble.right.fill"
        case "wechat": return "ellipsis.bubble.fill"
        case "instagram": return "camera.fill"
        case "linkedin": return "briefcase.fill"
        case "fanvue": return "heart.fill"
        case "fansly": return "star.fill"
        case "gmail", "imap": return "envelope.fill"
        case "web": return "globe"
        case "youtube": return "play.rectangle.fill"
        case "history": return "clock.arrow.circlepath"
        case "imagestudio": return "sparkles.rectangle.stack"
        default: return "bubble.fill"
        }
    }

    static func color(_ n: String) -> Color {
        switch n {
        case "imessage": return Color(red: 0.20, green: 0.78, blue: 0.35)
        case "whatsapp": return Color(red: 0.15, green: 0.68, blue: 0.38)
        case "signal": return Color(red: 0.23, green: 0.45, blue: 0.95)
        case "telegram": return Color(red: 0.16, green: 0.63, blue: 0.89)
        case "messenger": return Color(red: 0.45, green: 0.35, blue: 0.98)
        case "wechat": return Color(red: 0.03, green: 0.76, blue: 0.38)
        case "instagram": return Color(red: 0.86, green: 0.20, blue: 0.50)
        case "linkedin": return Color(red: 0.04, green: 0.40, blue: 0.76)
        case "fanvue": return Color(red: 0.16, green: 0.72, blue: 0.42)
        case "fansly": return Color(red: 0.11, green: 0.63, blue: 0.95)
        case "gmail", "imap": return Color(red: 0.85, green: 0.25, blue: 0.20)
        case "web": return Color(red: 0.35, green: 0.40, blue: 0.50)
        case "youtube": return Color(red: 0.85, green: 0.10, blue: 0.10)
        case "history": return Color(red: 0.42, green: 0.36, blue: 0.86)
        case "imagestudio": return Color(red: 0.35, green: 0.34, blue: 0.84)
        default: return .gray
        }
    }
}
