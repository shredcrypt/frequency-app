import AppKit
import UserNotifications

/// Test app only (`--check-notifications`): pretend messages go through the real "new message"
/// path, and app.log says what happened. Nothing is sent anywhere; chats/messages have negative ids
/// and never touch the database. The real Frequency app ignores the flag.
@MainActor
enum NotifyCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID), CommandLine.arguments.contains("--check-notifications") else { return }
        Task { await run() }
    }

    private static func chat(_ id: Int64, _ network: String, _ title: String, kind: String = "dm") -> ChatRow {
        ChatRow(id: id, accountID: -1, network: network, kind: kind, title: title, lastTS: 0, lastPreview: "", lastSender: "",
                lastFromMe: false, unread: 1, markedUnread: false, pinned: false, archived: false, mutedUntil: 0,
                lowPriority: false, space: "personal", draft: "")
    }

    private static func message(_ id: Int64, chat: Int64, _ body: String, kind: String = "text") -> MessageRow {
        MessageRow(id: id, chatID: chat, remoteID: nil, senderName: "Test", isFromMe: false,
                   ts: Int64(Date().timeIntervalSince1970 * 1000), kind: kind, body: body, replyTo: nil, status: "",
                   queuedUntil: 0, reactions: [], error: "")
    }

    private static func delivered() async -> [String] {
        await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.identifier)
    }

    private static func run() async {
        let model = AppModel.shared
        let wasWorkMode = model.workMode
        let prevOverlayWindows = AIOverlay.shared.opensWindows
        let prevPlaysAudio = NotificationSounds.shared.playsAudio
        AIOverlay.shared.opensWindows = false
        NotificationSounds.shared.playsAudio = false
        defer {
            AIOverlay.shared.opensWindows = prevOverlayWindows
            NotificationSounds.shared.playsAudio = prevPlaysAudio
            model.workMode = wasWorkMode
        }

        try? await Task.sleep(for: .seconds(1))
        AppLog.write("check notifications: start (workMode was \(wasWorkMode))")
        model.workMode = false

        // 0. Every app in NotifPrefs must be persistent even if UserDefaults previously stored false.
        var allSticky = true
        for app in NotifPrefs.apps {
            UserDefaults.standard.set(false, forKey: "notif.sticky.\(app.key)")
            for net in app.networks {
                if !NotifPrefs.sticky(net) { allSticky = false }
            }
            UserDefaults.standard.set(true, forKey: "notif.sticky.\(app.key)")
        }
        AppLog.write("check notifications: \(allSticky ? "PASS" : "FAIL") all apps persistent")

        // 1. Gmail mail_thread + WhatsApp, Work Mode off → persistent notifications that stay.
        let mail = chat(-104, "gmail", "[Fansly]: New message", kind: "mail_thread")
        model.routeIncoming(message(-1004, chat: mail.id, "Pretend email notification", kind: "email"), chat: mail)
        let wa = chat(-101, "whatsapp", "Test WhatsApp")
        model.routeIncoming(message(-1001, chat: wa.id, "Pretend WhatsApp message"), chat: wa)
        try? await Task.sleep(for: .seconds(2))
        var ids = await delivered()
        let mailDelivered = ids.contains("msg--1004")
        let waDelivered = ids.contains("msg--1001")
        AppLog.write("check notifications: \(mailDelivered ? "PASS" : "FAIL") gmail delivered=\(mailDelivered) stays=\(NotifPrefs.sticky("gmail"))")
        AppLog.write("check notifications: \(waDelivered ? "PASS" : "FAIL") whatsapp delivered=\(waDelivered) stays=\(NotifPrefs.sticky("whatsapp")) macStyle=\(Notifier.styleName(Notifier.shared.macStyle))")

        // 2. Signal with AI cards set up → the reply card (headless, no window opened).
        let sig = chat(-102, "signal", "Test Signal")
        model.routeIncoming(message(-1002, chat: sig.id, "Pretend Signal message"), chat: sig, aiCards: true)
        let cardOK = AIOverlay.shared.cards.contains { $0.id == sig.id }
        AppLog.write("check notifications: \(cardOK ? "PASS" : "FAIL") signal card tracked=\(cardOK)")

        // 3. Work Mode on → personal WhatsApp is held, and the card in the window says so.
        model.workMode = true
        model.routeIncoming(message(-1003, chat: wa.id, "Pretend WhatsApp message in Work Mode"), chat: wa)
        let problem = NotifyStatus.shared.problem(workMode: true)
        AppLog.write("check notifications: \(problem != nil ? "PASS" : "FAIL") work mode held=\(NotifyStatus.shared.heldCount) card=\(problem?.text ?? "none")")

        // 4. Wait past old 6s fadeAfter to confirm neither Gmail nor WhatsApp auto-dismissed.
        try? await Task.sleep(for: .seconds(7))
        ids = await delivered()
        let stillThere = ids.contains("msg--1004") && ids.contains("msg--1001")
        AppLog.write("check notifications: \(stillThere ? "PASS" : "FAIL") stayed past 6s gmail=\(ids.contains("msg--1004")) whatsapp=\(ids.contains("msg--1001"))")

        AIOverlay.shared.send(sig.id) // test card: removes it, sends nothing
        model.workMode = wasWorkMode
        try? await Task.sleep(for: .milliseconds(500))
        ids = await delivered()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids.filter { $0.hasPrefix("msg--") || $0.hasPrefix("digest-") })
        AppLog.write("check notifications: done (removed \(ids.count) test notifications, workMode back to \(wasWorkMode))")
        NSApp.terminate(nil)
    }
}
