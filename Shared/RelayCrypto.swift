import CryptoKit
import Foundation

/// End-to-end encryption for frames passing through the relay.
/// AES-256-GCM with a key only the Mac and paired iPhones have (shared via the pairing QR code).
/// (Carried over from Signal Overlay, which it replaces.)
/// Every frame carries a timestamp and a unique id; old or repeated frames are rejected, so someone who
/// can see relay traffic can't read it, change it, or replay an old "send" command.
final class RelayCrypto: @unchecked Sendable {
    enum Direction: String, Codable {
        case macToPhone = "m2p"
        case phoneToMac = "p2m"
    }

    private struct Sealed<T: Codable>: Codable {
        let d: Direction // direction, so a frame can't be bounced back to its sender
        let t: Int64     // sent at (ms since 1970)
        let id: String   // unique per frame
        let f: T
    }

    private struct Envelope: Codable {
        let e: String // base64 AES-GCM combined box (nonce + ciphertext + tag)
    }

    static let maxAge: TimeInterval = 120

    private let key: SymmetricKey
    private var seen: [String: Date] = [:]
    private let lock = NSLock()

    init?(base64Key: String) {
        guard let data = Data(base64URLEncoded: base64Key), data.count == 32 else { return nil }
        key = SymmetricKey(data: data)
    }

    static func newKey() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64URLEncodedString()
    }

    /// Random room id: 24 bytes → 32 URL-safe characters.
    static func newRoomId() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncodedString()
    }

    func seal<T: Codable>(_ frame: T, direction: Direction) -> String? {
        let sealed = Sealed(d: direction, t: Int64(Date().timeIntervalSince1970 * 1000), id: UUID().uuidString, f: frame)
        guard let plain = try? Link.encoder().encode(sealed),
              let box = try? AES.GCM.seal(plain, using: key).combined,
              let json = try? JSONEncoder().encode(Envelope(e: box.base64EncodedString())) else { return nil }
        return String(data: json, encoding: .utf8)
    }

    enum OpenError: Error {
        case notEncrypted   // e.g. a relay presence message
        case badKey         // couldn't decrypt: different pairing
        case rejected       // wrong direction, too old, or replayed
    }

    func open<T: Codable>(_ text: String, as type: T.Type, expecting direction: Direction) -> Result<T, OpenError> {
        guard let data = text.data(using: .utf8),
              let env = try? JSONDecoder().decode(Envelope.self, from: data),
              let boxData = Data(base64Encoded: env.e) else { return .failure(.notEncrypted) }
        guard let box = try? AES.GCM.SealedBox(combined: boxData),
              let plain = try? AES.GCM.open(box, using: key) else { return .failure(.badKey) }
        guard let sealed = try? Link.decoder().decode(Sealed<T>.self, from: plain),
              sealed.d == direction else { return .failure(.rejected) }
        let sentAt = Date(timeIntervalSince1970: Double(sealed.t) / 1000)
        guard abs(sentAt.timeIntervalSinceNow) <= Self.maxAge else { return .failure(.rejected) }

        lock.lock(); defer { lock.unlock() }
        let now = Date()
        seen = seen.filter { now.timeIntervalSince($0.value) < Self.maxAge * 2 }
        guard seen[sealed.id] == nil else { return .failure(.rejected) }
        seen[sealed.id] = now
        return .success(sealed.f)
    }
}

/// Unencrypted presence hint sent by the relay itself (who is connected; no message data).
struct RelayPresence: Codable {
    let relay: String
    let mac: Bool
    let phones: Int
}

extension Data {
    init?(base64URLEncoded s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
