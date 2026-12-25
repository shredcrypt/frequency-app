import Foundation

/// Built-in notification sounds bundled in Frequency. Pure Foundation so FrequencyTests compiles it alone.
enum NotificationSoundKind: String, Equatable, CaseIterable {
    case mail
    case whatsapp
    case signal
    /// Every other app, and Frequency's own notices.
    case message
    /// "Frequency needs you": a background task is waiting for the person.
    case attention
    case whatsappCall

    /// Made by scripts/generate-sounds.py. A sound that changes later needs a new file name: macOS can keep
    /// playing the old recording under a name it already knows.
    var fileName: String {
        switch self {
        case .mail: return "fq-mail.wav"
        case .whatsapp: return "fq-whatsapp.wav"
        case .signal: return "fq-signal.wav"
        case .message: return "fq-message.wav"
        case .attention: return "fq-attention.wav"
        case .whatsappCall: return "fq-call.wav"
        }
    }

    /// Minimum gap between consecutive sounds of this kind so sync bursts stay calm.
    var minInterval: TimeInterval {
        switch self {
        case .mail: return 1.2
        case .whatsapp, .signal, .message: return 0.45
        case .attention, .whatsappCall: return 0
        }
    }
}

enum NotificationSoundPolicy {
    static let userDefaultsKey = "notif.soundsEnabled"

    static func kind(for network: String) -> NotificationSoundKind {
        switch network.lowercased() {
        case "gmail", "imap": return .mail
        case "whatsapp": return .whatsapp
        case "signal": return .signal
        default: return .message
        }
    }

    static func fileName(for network: String) -> String {
        kind(for: network).fileName
    }

    static func resourceParts(for fileName: String) -> (name: String, ext: String) {
        let ns = fileName as NSString
        return (ns.deletingPathExtension, ns.pathExtension)
    }

    static func shouldPlay(kind: NotificationSoundKind, lastPlayed: TimeInterval?, now: TimeInterval, enabled: Bool) -> Bool {
        guard enabled else { return false }
        guard let lastPlayed else { return true }
        return now - lastPlayed >= kind.minInterval
    }
}
