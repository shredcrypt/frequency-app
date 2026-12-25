import XCTest

final class NotificationSoundPolicyTests: XCTestCase {
    func testMapsMailWhatsAppAndSignalToDistinctSounds() {
        XCTAssertEqual(NotificationSoundPolicy.kind(for: "gmail"), .mail)
        XCTAssertEqual(NotificationSoundPolicy.kind(for: "imap"), .mail)
        XCTAssertEqual(NotificationSoundPolicy.kind(for: "whatsapp"), .whatsapp)
        XCTAssertEqual(NotificationSoundPolicy.kind(for: "signal"), .signal)

        XCTAssertEqual(NotificationSoundPolicy.fileName(for: "gmail"), "fq-mail.wav")
        XCTAssertEqual(NotificationSoundPolicy.fileName(for: "imap"), "fq-mail.wav")
        XCTAssertEqual(NotificationSoundPolicy.fileName(for: "whatsapp"), "fq-whatsapp.wav")
        XCTAssertEqual(NotificationSoundPolicy.fileName(for: "signal"), "fq-signal.wav")
    }

    func testCaseInsensitiveAndEveryOtherAppSharesOneSound() {
        XCTAssertEqual(NotificationSoundPolicy.kind(for: "Gmail"), .mail)
        XCTAssertEqual(NotificationSoundPolicy.kind(for: "WhatsApp"), .whatsapp)
        XCTAssertEqual(NotificationSoundPolicy.kind(for: "SIGNAL"), .signal)

        for other in ["telegram", "imessage", "fanvue", "messenger", "linkedin", "instagram", "fansly", "frequency", ""] {
            XCTAssertEqual(NotificationSoundPolicy.kind(for: other), .message, other)
            XCTAssertEqual(NotificationSoundPolicy.fileName(for: other), "fq-message.wav", other)
        }
    }

    func testAllSoundFileNamesAreUniqueWavFiles() {
        let names = NotificationSoundKind.allCases.map(\.fileName)
        XCTAssertEqual(names.count, 6)
        XCTAssertEqual(Set(names).count, 6)
        for name in names {
            let parts = NotificationSoundPolicy.resourceParts(for: name)
            XCTAssertFalse(parts.name.isEmpty, name)
            XCTAssertEqual(parts.ext, "wav", name)
        }
    }

    func testCooldownAndMuteBehavior() {
        XCTAssertFalse(NotificationSoundPolicy.shouldPlay(kind: .mail, lastPlayed: nil, now: 10, enabled: false))
        XCTAssertTrue(NotificationSoundPolicy.shouldPlay(kind: .mail, lastPlayed: nil, now: 10, enabled: true))
        XCTAssertFalse(NotificationSoundPolicy.shouldPlay(kind: .mail, lastPlayed: 10, now: 10.5, enabled: true))
        XCTAssertTrue(NotificationSoundPolicy.shouldPlay(kind: .mail, lastPlayed: 10, now: 11.3, enabled: true))

        XCTAssertFalse(NotificationSoundPolicy.shouldPlay(kind: .whatsapp, lastPlayed: 20, now: 20.2, enabled: true))
        XCTAssertTrue(NotificationSoundPolicy.shouldPlay(kind: .whatsapp, lastPlayed: 20, now: 20.5, enabled: true))

        XCTAssertFalse(NotificationSoundPolicy.shouldPlay(kind: .signal, lastPlayed: 30, now: 30.3, enabled: true))
        XCTAssertTrue(NotificationSoundPolicy.shouldPlay(kind: .signal, lastPlayed: 30, now: 30.6, enabled: true))
    }
}
