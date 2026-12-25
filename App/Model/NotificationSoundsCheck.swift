import AppKit
import AVFoundation
import Foundation
@preconcurrency import UserNotifications

/// Test app only. `--check-sounds`: verifies all 6 bundled sound files exist and load cleanly
/// in AVAudioPlayer, checks network-to-sound resolution and cooldown behavior, and confirms
/// incoming WhatsApp calls start and stop the looping ringtone (muted so speakers stay quiet).
@MainActor
enum NotificationSoundsCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID),
              CommandLine.arguments.contains("--check-sounds") else { return }
        Task { await run() }
    }

    private static func run() async {
        let sounds = NotificationSounds.shared
        let prevPlays = sounds.playsAudio
        let prevEnabled = UserDefaults.standard.object(forKey: NotificationSoundPolicy.userDefaultsKey)
        sounds.playsAudio = false
        UserDefaults.standard.set(true, forKey: NotificationSoundPolicy.userDefaultsKey)
        sounds.resetCooldowns()
        defer {
            sounds.stopCallRingtone()
            WhatsAppCalls.shared.clearIncoming()
            sounds.playsAudio = prevPlays
            if let prevEnabled {
                UserDefaults.standard.set(prevEnabled, forKey: NotificationSoundPolicy.userDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: NotificationSoundPolicy.userDefaultsKey)
            }
        }

        var passed = true
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            if !ok { passed = false }
            AppLog.write("check sounds: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        }

        // 1. All 6 bundled audio files exist and decode cleanly with expected specs.
        for kind in NotificationSoundKind.allCases {
            let file = kind.fileName
            guard let url = NotificationSounds.resourceURL(for: file) else {
                check("bundle \(file)", false, "not found in Bundle.main")
                continue
            }
            do {
                let player = try AVAudioPlayer(contentsOf: url)
                let dur = player.duration
                let ch = player.numberOfChannels
                let okDur = dur > 0.4 && dur < 10.0
                check("bundle \(file)", okDur && ch == 2, String(format: "duration=%.2fs channels=%d path=%@", dur, ch, url.path))
            } catch {
                check("bundle \(file)", false, "AVAudioPlayer failed: \(error.localizedDescription)")
            }
        }

        // 2. Notification sound mapping & cooldown.
        sounds.resetCooldowns()
        let gmail1 = sounds.notificationSound(for: "gmail")
        let gmail2 = sounds.notificationSound(for: "gmail") // cooldown suppresses duplicate
        let imapBypass = sounds.notificationSound(for: "imap", bypassCooldown: true)
        let wa1 = sounds.notificationSound(for: "whatsapp")
        let sig1 = sounds.notificationSound(for: "signal")
        let tg1 = sounds.notificationSound(for: "telegram")
        check("gmail sound", gmail1 != nil, "resolved")
        check("gmail cooldown", gmail2 == nil, "suppressed rapid duplicate")
        check("imap bypass", imapBypass != nil, "resolved with bypassCooldown")
        check("whatsapp sound", wa1 != nil, "resolved")
        check("signal sound", sig1 != nil, "resolved")
        check("telegram sound", tg1 != nil && tg1 != .default, "own sound, not the macOS default")
        let needsYou = sounds.notificationSound(.attention)
        check("needs-you sound", needsYou != nil && needsYou != .default, "own sound, not the macOS default")

        // 3. Muted preference returns nil.
        UserDefaults.standard.set(false, forKey: NotificationSoundPolicy.userDefaultsKey)
        let mutedMail = sounds.notificationSound(for: "gmail", bypassCooldown: true)
        check("muted returns nil", mutedMail == nil, "sounds off")
        UserDefaults.standard.set(true, forKey: NotificationSoundPolicy.userDefaultsKey)

        // 4. WhatsApp incoming call starts looping ringtone, duplicate keeps it, end stops it.
        WhatsAppCalls.shared.handleIncoming([
            "call_id": "test-call-1",
            "account_id": Int64(0),
            "chat_id": Int64(0),
            "from_jid": "1234567890@s.whatsapp.net",
            "caller_name": "Test Caller",
            "phone": "1234567890",
            "is_video": false,
            "is_group": false,
        ])
        check("call starts ringtone", sounds.isRinging && !sounds.isPreviewRinging, "isRinging=\(sounds.isRinging)")

        WhatsAppCalls.shared.handleIncoming([
            "call_id": "test-call-1",
            "account_id": Int64(0),
            "chat_id": Int64(0),
            "from_jid": "1234567890@s.whatsapp.net",
            "caller_name": "Test Caller",
            "phone": "1234567890",
            "is_video": false,
            "is_group": false,
        ])
        check("duplicate call keeps ringtone", sounds.isRinging, "isRinging=\(sounds.isRinging)")

        WhatsAppCalls.shared.handleCallEnded(["call_id": "test-call-1"])
        check("call end stops ringtone", !sounds.isRinging, "isRinging=\(sounds.isRinging)")

        // 5. Preview ringtone starts and stops cleanly.
        sounds.startCallRingtone(callID: "preview", isPreview: true)
        check("preview ringtone starts", sounds.isRinging && sounds.isPreviewRinging, "preview=\(sounds.isPreviewRinging)")
        sounds.stopCallRingtone()
        check("preview ringtone stops", !sounds.isRinging && !sounds.isPreviewRinging, "isRinging=\(sounds.isRinging)")

        AppLog.write("check sounds: \(passed ? "PASS" : "FAIL") summary")
        AppLog.write("check sounds: done")
        AppLog.flush()
        NSApp.terminate(nil)
    }
}
