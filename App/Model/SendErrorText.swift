import Foundation

/// The reason shown under a message that didn't go out. New failures arrive from the core as one
/// plain line; messages that failed before that still hold raw library text (a stack trace ending
/// in a code such as PEER_ID_INVALID), which is put into words here.
enum SendErrorText {
    static func plain(_ raw: String, network: String) -> String {
        let name = networkName(network)
        let lines = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return "This message wasn't sent." }
        for code in ["PEER_ID_INVALID", "CHANNEL_INVALID", "CHAT_ID_INVALID", "USER_ID_INVALID"] where last.contains(code) {
            return "\(name) wouldn't accept this chat from Frequency. Try Again looks the chat up again and sends it."
        }
        if let r = last.range(of: #"rpc error code \d+: "#, options: .regularExpression) {
            let code = last[r.upperBound...].trimmingCharacters(in: .whitespaces)
            return "\(name) refused this message (its reason: \(code))."
        }
        // Go libraries prefix errors with the function that failed ("send text: …"): keep the reason.
        if lines.count > 1 || last.count > 300 { return String(last.prefix(300)) }
        return last
    }

    private static func networkName(_ n: String) -> String {
        switch n {
        case "telegram": "Telegram"
        case "whatsapp": "WhatsApp"
        case "signal": "Signal"
        case "fanvue": "Fanvue"
        case "instagram": "Instagram"
        case "imessage": "Messages"
        case "wechat": "WeChat"
        case "": "The service"
        default: n.prefix(1).uppercased() + n.dropFirst()
        }
    }
}
