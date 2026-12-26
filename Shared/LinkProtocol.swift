import Foundation

/// What the Mac and the iPhone app say to each other through the relay. Every frame is end-to-end
/// encrypted (RelayCrypto); the relay only passes ciphertext along. This file is compiled into both apps.
///
/// The Mac is the hub: it holds the accounts, the database and the AI key, and the phone asks it for
/// what it shows. The phone keeps only what's on screen (plus a small cache), so it stays light.
enum Link {
    static let version = 1
    static let urlScheme = "frequency"

    static func encoder() -> JSONEncoder { JSONEncoder() }

    /// 4-character code from the pairing room, shown on both devices ("Pairing code 7F3K").
    static func tag(_ room: String) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var h: UInt32 = 2166136261
        for b in room.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return String((0..<4).map { i in alphabet[Int((h >> (i * 5)) & 31)] })
    }
    static func decoder() -> JSONDecoder { JSONDecoder() }

    /// In the pairing QR code (Mac Settings → iPhone). Secret: whoever has it can talk to this Mac.
    struct Pairing: Codable, Equatable {
        var relay: String   // https://… (your own relay)
        var room: String    // unguessable room id on the relay
        var key: String     // base64url AES-256 key
        var macName: String

        var qrString: String {
            let json = (try? JSONEncoder().encode(self)) ?? Data()
            return "\(Link.urlScheme)://pair?d=\(json.base64URLEncodedString())"
        }

        init(relay: String, room: String, key: String, macName: String) {
            self.relay = relay; self.room = room; self.key = key; self.macName = macName
        }

        init?(qr: String) {
            guard let comps = URLComponents(string: qr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  comps.scheme == Link.urlScheme, comps.host == "pair",
                  let d = comps.queryItems?.first(where: { $0.name == "d" })?.value,
                  let data = Data(base64URLEncoded: d),
                  let p = try? JSONDecoder().decode(Pairing.self, from: data) else { return nil }
            self = p
        }
    }

    // MARK: - Data

    struct Chat: Codable, Identifiable, Hashable {
        let id: Int64
        let network: String
        let title: String
        let preview: String
        let ts: Int64
        let unread: Int
        let isGroup: Bool
        let fromMe: Bool
        let work: Bool
        let pinned: Bool
        /// The Mac has an AI draft waiting for this chat.
        let hasDraft: Bool
    }

    struct Attachment: Codable, Hashable {
        let id: Int64
        let kind: String   // image, video, audio, file
        let name: String
    }

    struct Message: Codable, Identifiable, Hashable {
        let id: Int64
        let chatID: Int64
        let sender: String
        let text: String
        let ts: Int64
        let fromMe: Bool
        let kind: String
        let status: String  // sent, delivered, read, queued, failed, …
        let attachments: [Attachment]
        let deleted: Bool
    }

    struct Draft: Codable, Hashable {
        let chatID: Int64
        let text: String
        let state: String   // drafting, ready, failed, none
        let detail: String  // model name, or the error
        /// When the draft was written (seconds since 1970; nil: not known). The phone, like the Mac,
        /// lets an untouched AI draft stand in its box for an hour at most.
        var writtenAt: Double? = nil
    }

    struct Account: Codable, Hashable {
        let id: Int64
        let network: String
        let name: String
        let state: String
    }

    /// Fanvue login for the phone's own use while the Mac is asleep: a second, separate sign-in, so the
    /// two never refresh the same token (reusing one token in two places gets a Fanvue login revoked).
    struct FanvueBackup: Codable, Hashable {
        let clientID: String
        let clientSecret: String
        let accessToken: String
        let refreshToken: String
        let expiry: Int64        // ms since 1970
        let accountName: String
        let me: String           // your Fanvue user id (tells your messages from theirs)
        let ai: AIConfig?
    }

    /// Enough to write Fanvue drafts on the phone exactly like the Mac does.
    struct AIConfig: Codable, Hashable {
        let key: String
        let models: [String]
        let system: String
        let noPeriods: Bool
        let oneParagraph: Bool
        let context: Int
    }

    // MARK: - Frames

    /// iPhone → Mac.
    enum ToMac: Codable {
        case hello(device: String, version: Int)
        case accounts
        case chats(network: String?, limit: Int)
        case messages(chatID: Int64, beforeTS: Int64?, limit: Int)
        case send(chatID: Int64, text: String, replyTo: Int64?, clientID: String)
        case markRead(chatID: Int64)
        case draft(chatID: Int64, regenerate: Bool)
        case image(attachmentID: Int64, maxPixel: Int)
        case fanvueBackup
        case since(ts: Int64)   // background check: anything new for notifications?
    }

    /// Mac → iPhone.
    enum ToPhone: Codable {
        case hello(macName: String, version: Int, networks: [String])
        case accounts([Account])
        case chats(network: String?, [Chat])
        case messages(chatID: Int64, [Message], hasMore: Bool, older: Bool)
        /// Something changed in these chats (new message, read, edit): refresh what's on screen.
        case changed(chatIDs: [Int64])
        /// A new incoming message, for a notification on the phone.
        case incoming(Chat, Message)
        case draft(Draft)
        case sent(clientID: String, ok: Bool, error: String?)
        case image(attachmentID: Int64, jpeg: Data?)
        case fanvueBackup(FanvueBackup?, error: String?)
        case since([Chat])
        case error(String)
    }

    /// Frames larger than this would be dropped by the relay (1 MB, base64 + encryption included).
    static let maxImageBytes = 600_000
}
