import AppKit
import AVFoundation
import Foundation
import Observation
@preconcurrency import UserNotifications

/// Plays Frequency's bundled notification sounds (email, WhatsApp, Signal, every other app, "needs you"),
/// and continuously loops the ringtone while an incoming WhatsApp call is active.
@MainActor
@Observable
final class NotificationSounds: NSObject, AVAudioPlayerDelegate {
    static let shared = NotificationSounds()

    /// Headless test-app checks set this to false so verification never blasts the speakers.
    @ObservationIgnored var playsAudio: Bool = true

    private(set) var isRinging: Bool = false
    private(set) var isPreviewRinging: Bool = false
    @ObservationIgnored private var ringingCallID: String?
    @ObservationIgnored private var ringPlayer: AVAudioPlayer?
    @ObservationIgnored private var ringActivity: NSObjectProtocol?

    @ObservationIgnored private var oneShotPlayers: [AVAudioPlayer] = []
    @ObservationIgnored private var lastPlayed: [NotificationSoundKind: TimeInterval] = [:]
    @ObservationIgnored private var missingLogged: Set<String> = []

    private override init() {
        super.init()
    }

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: NotificationSoundPolicy.userDefaultsKey) as? Bool ?? true
    }

    nonisolated static func resourceURL(for fileName: String) -> URL? {
        let parts = NotificationSoundPolicy.resourceParts(for: fileName)
        if let url = Bundle.main.url(forResource: parts.name, withExtension: parts.ext) {
            return url
        }
        return Bundle.main.url(forResource: parts.name, withExtension: parts.ext, subdirectory: "Sounds")
    }

    /// Sound to attach to a macOS notification for `network`. Returns nil when sounds are off
    /// or suppressed by burst cooldown; returns `.default` only if a bundled file is missing.
    func notificationSound(for network: String, bypassCooldown: Bool = false) -> UNNotificationSound? {
        notificationSound(NotificationSoundPolicy.kind(for: network), bypassCooldown: bypassCooldown)
    }

    func notificationSound(_ kind: NotificationSoundKind, bypassCooldown: Bool = false) -> UNNotificationSound? {
        guard Self.enabled else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if !bypassCooldown && !NotificationSoundPolicy.shouldPlay(kind: kind, lastPlayed: lastPlayed[kind], now: now, enabled: true) {
            AppLog.write("sound: skipped duplicate \(kind.rawValue) chime (cooldown)")
            return nil
        }
        lastPlayed[kind] = now
        let fileName = kind.fileName
        guard let url = Self.resourceURL(for: fileName) else {
            logMissing(fileName)
            return .default
        }
        // UNNotificationSound looks relative to Contents/Resources/ or Contents/Library/Sounds/.
        let name = url.deletingLastPathComponent().lastPathComponent == "Sounds"
            ? "Sounds/\(fileName)"
            : fileName
        return UNNotificationSound(named: UNNotificationSoundName(name))
    }

    /// Play a notification sound directly (used by AI reply cards that replace macOS banners,
    /// and by the audition buttons in Settings).
    func play(for network: String, bypassCooldown: Bool = false) {
        playKind(NotificationSoundPolicy.kind(for: network), bypassCooldown: bypassCooldown)
    }

    func playKind(_ kind: NotificationSoundKind, bypassCooldown: Bool = true) {
        guard Self.enabled else { return }
        guard kind != .whatsappCall else {
            startCallRingtone(callID: "preview", isPreview: true)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if !bypassCooldown && !NotificationSoundPolicy.shouldPlay(kind: kind, lastPlayed: lastPlayed[kind], now: now, enabled: true) {
            return
        }
        lastPlayed[kind] = now
        let fileName = kind.fileName
        guard let url = Self.resourceURL(for: fileName) else {
            logMissing(fileName)
            if playsAudio { NSSound(named: "Glass")?.play() }
            return
        }
        guard playsAudio else {
            AppLog.write("sound: played \(kind.rawValue) (muted for check)")
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.prepareToPlay()
            oneShotPlayers.append(player)
            if !player.play() {
                oneShotPlayers.removeAll { $0 === player }
                AppLog.write("sound: failed to start \(fileName)")
                NSSound(named: "Glass")?.play()
            }
        } catch {
            AppLog.write("sound: couldn't load \(fileName): \(error.localizedDescription)")
            NSSound(named: "Glass")?.play()
        }
    }

    /// Start looping the WhatsApp call ringtone continuously until `stopCallRingtone` is called.
    func startCallRingtone(callID: String, isPreview: Bool = false) {
        guard Self.enabled else {
            AppLog.write("sound: call ringtone skipped (sounds turned off) id=\(callID)")
            return
        }
        if isRinging && ringingCallID == callID && isPreviewRinging == isPreview {
            return
        }
        stopCallRingtone()
        isRinging = true
        isPreviewRinging = isPreview
        ringingCallID = callID
        ringActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Incoming WhatsApp call ringtone"
        )
        guard playsAudio else {
            AppLog.write("sound: call ringtone started (loop, muted for check) id=\(callID)")
            return
        }
        let fileName = NotificationSoundKind.whatsappCall.fileName
        guard let url = Self.resourceURL(for: fileName) else {
            logMissing(fileName)
            NSSound.beep()
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.prepareToPlay()
            if player.play() {
                ringPlayer = player
                AppLog.write("sound: call ringtone started (looping) id=\(callID)")
            } else {
                AppLog.write("sound: failed to start call ringtone id=\(callID)")
                NSSound.beep()
            }
        } catch {
            AppLog.write("sound: couldn't load \(fileName): \(error.localizedDescription)")
            NSSound.beep()
        }
    }

    /// Stop the looping call ringtone immediately and release its player.
    func stopCallRingtone(callID: String? = nil) {
        if let callID, ringingCallID != callID { return }
        let wasRinging = isRinging || ringPlayer != nil
        ringPlayer?.stop()
        ringPlayer = nil
        if let act = ringActivity {
            ProcessInfo.processInfo.endActivity(act)
            ringActivity = nil
        }
        isRinging = false
        isPreviewRinging = false
        ringingCallID = nil
        if wasRinging {
            AppLog.write("sound: call ringtone stopped")
        }
    }

    private func logMissing(_ fileName: String) {
        guard missingLogged.insert(fileName).inserted else { return }
        AppLog.write("sound: missing bundled sound \(fileName)")
    }

    /// Reset burst cooldowns (used by automated checks).
    func resetCooldowns() {
        lastPlayed.removeAll()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.oneShotPlayers.removeAll { $0 === player }
            }
        }
    }
}
