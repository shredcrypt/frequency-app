import AppKit
import Foundation
import SwiftUI
@preconcurrency import UserNotifications

/// Native notifications with inline reply. In Work Mode, personal notifications are held
/// and summarized when Work Mode ends.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private let center = UNUserNotificationCenter.current()
    private let deliveryQueue = DispatchQueue(label: "frequency.notifier", qos: .utility)
    private var held: [String] = [] // chat titles held during Work Mode

    var hideContent: Bool { UserDefaults.standard.bool(forKey: "hideNotificationContent") }

    func setUp() {
        NotifPrefs.ensureAllPersistent()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [], textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let read = UNNotificationAction(identifier: "read", title: "Mark as Read", options: [])
        let answerCall = UNNotificationAction(identifier: "answer_call", title: "Answer", options: [.foreground])
        let declineCall = UNNotificationAction(identifier: "decline_call", title: "Decline", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "message", actions: [reply, read], intentIdentifiers: []),
            UNNotificationCategory(identifier: "whatsapp_call", actions: [answerCall, declineCall], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        refreshMacStyle()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            self.refreshMacStyle()
        }
    }

    /// macOS's style for Frequency (None / Banners / Alerts), read at launch and whenever Frequency comes
    /// forward. With Alerts, everything stays on screen and Frequency itself takes the "Disappears" apps'
    /// notifications away after a few seconds, so each app can stay or go like you chose.
    private(set) var macStyle: UNAlertStyle = .alert
    private var styleLogged = false

    static func styleName(_ s: UNAlertStyle) -> String {
        switch s {
        case .alert: return "Persistent"
        case .banner: return "Temporary"
        default: return "Off"
        }
    }

    func refreshMacStyle() {
        center.getNotificationSettings { s in
            let style = s.alertStyle
            let allowed = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
            let ts = s.timeSensitiveSetting
            DispatchQueue.main.async {
                let shown: UNAlertStyle = allowed ? style : .none
                if shown != self.macStyle || !self.styleLogged {
                    self.styleLogged = true
                    AppLog.write("notify: macOS style for this app = \(Self.styleName(shown)) (allowed=\(allowed), timeSensitive=\(ts.rawValue))")
                }
                self.macStyle = shown
                MainActor.assumeIsolated { NotifyStatus.shared.macStyleRaw = shown.rawValue }
            }
        }
    }

    /// Work Mode: a personal message is held for the digest, and the one card says so.
    @MainActor
    func hold(chat: ChatRow) {
        held.append(chat.title)
        NotifyStatus.shared.held(app: Networks.name(chat.network))
    }

    /// Show one message as a macOS notification. Whether it should show at all is decided by
    /// `NotifyRoute` (AppModel's "notify" handler) and logged there.
    @MainActor
    func post(message m: MessageRow, chat: ChatRow) {
        let mail = chat.kind == "mail_thread"
        let title = mail ? m.senderName : chat.title
        let subtitle: String
        if mail {
            subtitle = chat.title
        } else if chat.kind == "group" && !m.senderName.isEmpty {
            subtitle = m.senderName
        } else {
            subtitle = ""
        }
        let hide = hideContent || AppLock.shared.locked
        let body = hide ? "New message" : (m.body.isEmpty ? Self.attachmentText(m.kind) : m.body)
        let threadIdentifier: String
        let summaryArgument: String
        if NotifPrefs.grouping(chat.network) == "app" {
            threadIdentifier = mail ? "acct-\(chat.accountID)" : "app-\(chat.network)"
            summaryArgument = mail ? (AppModel.shared.account(chat.accountID)?.remoteID ?? "Email") : Networks.name(chat.network)
        } else if mail {
            let sender = (try? AppModel.shared.db?.query("SELECT sender_id FROM messages WHERE id = ?", [m.id]) { $0.string(0) })?.first ?? ""
            threadIdentifier = "mail-\(chat.accountID)-\(sender.isEmpty ? m.senderName : sender.lowercased())"
            summaryArgument = m.senderName
        } else {
            threadIdentifier = "chat-\(chat.id)"
            summaryArgument = chat.title
        }
        let avatarPath = chat.avatarPath
        let logoURL = NotificationPicture.logo(chat.network)
        let network = chat.network
        let chatID = chat.id
        let sticky = NotifPrefs.sticky(network)
        let currentStyle = macStyle
        let sound = NotificationSounds.shared.notificationSound(for: network)
        let id = "msg-\(m.id)"

        deliveryQueue.async { [center] in
            let c = UNMutableNotificationContent()
            c.title = title
            if !subtitle.isEmpty { c.subtitle = subtitle }
            c.body = body
            c.sound = sound
            c.categoryIdentifier = "message"
            c.interruptionLevel = .timeSensitive
            c.threadIdentifier = threadIdentifier
            c.summaryArgument = summaryArgument
            c.userInfo = ["chat_id": chatID]
            if let a = NotificationPicture.makeAttachment(avatarPath: avatarPath, logoURL: logoURL) {
                c.attachments = [a]
            }
            Self.deliver(id, c, network: network, sticky: sticky, macStyle: currentStyle, center: center)
        }
    }

    private static func attachmentText(_ kind: String) -> String {
        switch kind {
        case "image": return "📷 Photo"
        case "video": return "🎥 Video"
        case "audio", "voice": return "🎤 Voice message"
        case "gif": return "GIF"
        case "sticker": return "Sticker"
        default: return "📎 Attachment"
        }
    }

    /// Hand it to macOS. All notifications stay on screen until closed or read (no auto-dismiss timer).
    nonisolated private static func deliver(
        _ id: String,
        _ c: UNMutableNotificationContent,
        network: String,
        sticky: Bool,
        macStyle: UNAlertStyle,
        center: UNUserNotificationCenter
    ) {
        center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { error in
            if let error {
                AppLog.write("notify: macOS refused the notification network=\(network): \(error.localizedDescription)")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { AppModel.shared.notice = "A notification couldn't be shown: \(error.localizedDescription)" }
                }
            } else {
                AppLog.write("notify: posted network=\(network) stays=\(sticky) macStyle=\(Self.styleName(macStyle))")
            }
        }
    }

    /// A plain notification (used by Instagram/Fansly profiles, which aren't stored chats).
    @MainActor
    func postSimple(title: String, body: String, tag: String, work: Bool = false, network: String? = nil, profile: UUID? = nil,
                    subtitle: String = "", thread: String? = nil) {
        if AppModel.shared.workMode && !work {
            AppLog.write("notify: \(network ?? "frequency") held (Work Mode is on)")
            held.append(title)
            NotifyStatus.shared.held(app: network.map(Networks.name) ?? title)
            return
        }
        let hide = hideContent || AppLock.shared.locked
        let finalBody = hide ? "New message" : body
        let threadIdentifier = thread ?? tag
        let profileString = profile?.uuidString
        let logoURL = network.flatMap { NotificationPicture.logo($0) }
        let net = network ?? "frequency"
        let sticky = NotifPrefs.sticky(net)
        let currentStyle = macStyle
        let sound = NotificationSounds.shared.notificationSound(for: net, bypassCooldown: tag.hasPrefix("test-"))

        deliveryQueue.async { [center] in
            let c = UNMutableNotificationContent()
            c.title = title
            c.subtitle = subtitle
            c.body = finalBody
            c.sound = sound
            c.interruptionLevel = .timeSensitive
            c.threadIdentifier = threadIdentifier
            c.summaryArgument = title
            if let profileString { c.userInfo = ["profile": profileString] }
            if let logoURL, let a = NotificationPicture.makeAttachment(avatarPath: nil, logoURL: logoURL) {
                c.attachments = [a]
            }
            Self.deliver(tag, c, network: net, sticky: sticky, macStyle: currentStyle, center: center)
        }
    }

    @MainActor
    func flushHeldDigest() {
        NotifyStatus.shared.workCardHidden = false
        guard !held.isEmpty else { NotifyStatus.shared.clearHeld(); return }
        let people = Array(NSOrderedSet(array: held)) as? [String] ?? held
        let c = UNMutableNotificationContent()
        c.title = "While you were in Work Mode"
        c.body = "\(held.count) personal message\(held.count == 1 ? "" : "s") from " + people.prefix(4).joined(separator: ", ") + (people.count > 4 ? " and others" : "")
        c.interruptionLevel = .timeSensitive
        held.removeAll()
        NotifyStatus.shared.clearHeld()
        center.add(UNNotificationRequest(identifier: "digest-\(Date().timeIntervalSince1970)", content: c, trigger: nil))
    }

    /// A background task stopped and needs the person (sign-in, captcha, code).
    @MainActor
    func agentNeedsYou(_ message: String) {
        let c = UNMutableNotificationContent()
        c.title = "Frequency needs you"
        c.body = hideContent || AppLock.shared.locked ? "A background task is waiting for you." : message
        c.sound = NotificationSounds.shared.notificationSound(.attention)
        c.interruptionLevel = .timeSensitive
        c.userInfo = ["agent_handoff": true]
        center.add(UNNotificationRequest(identifier: "agent-handoff", content: c, trigger: nil)) { error in
            if let error { AppLog.write("notify: couldn't show \"needs you\": \(error.localizedDescription)") }
        }
    }

    func clearAgentNeedsYou() {
        center.removeDeliveredNotifications(withIdentifiers: ["agent-handoff"])
        center.removePendingNotificationRequests(withIdentifiers: ["agent-handoff"])
    }

    /// Incoming WhatsApp call notification with Answer / Decline actions.
    @MainActor
    func postWhatsAppCall(_ call: IncomingWhatsAppCall) {
        let id = "wa-call-\(call.id)"
        let logoURL = NotificationPicture.logo("whatsapp")
        let caller = call.callerName
        let kind = call.isVideo ? "WhatsApp video call" : "WhatsApp voice call"
        let callID = call.id
        deliveryQueue.async { [center] in
            let c = UNMutableNotificationContent()
            c.title = caller
            c.body = "Incoming \(kind)"
            // Ringtone loops continuously via NotificationSounds while the call is active.
            c.sound = nil
            c.categoryIdentifier = "whatsapp_call"
            c.interruptionLevel = .timeSensitive
            c.threadIdentifier = "wa-call"
            c.userInfo = ["whatsapp_call_id": callID]
            if let logoURL, let a = NotificationPicture.makeAttachment(avatarPath: nil, logoURL: logoURL) {
                c.attachments = [a]
            }
            center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { error in
                if let error {
                    AppLog.write("notify: couldn't show WhatsApp call notification: \(error.localizedDescription)")
                }
            }
        }
    }

    func clearWhatsAppCall(callID: String) {
        let id = "wa-call-\(callID)"
        center.removeDeliveredNotifications(withIdentifiers: [id])
        center.removePendingNotificationRequests(withIdentifiers: [id])
    }

    /// The same for a web account, when its number is cleared here.
    @MainActor
    func clear(webAccount id: UUID) {
        let mine = id.uuidString
        center.getDeliveredNotifications { [center] list in
            let ids = list.filter { $0.request.content.userInfo["profile"] as? String == mine }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// Read on any device, or opened here: remove its notifications, like the phone apps do.
    @MainActor
    func clear(chatID: Int64) {
        center.getDeliveredNotifications { [center] list in
            let ids: [String] = list.compactMap { note in
                guard (note.request.content.userInfo["chat_id"] as? NSNumber)?.int64Value == chatID else { return nil }
                return note.request.identifier
            }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        if info["whatsapp_call_id"] != nil {
            await MainActor.run {
                switch response.actionIdentifier {
                case "decline_call":
                    WhatsAppCalls.shared.declineIncoming()
                default:
                    WhatsAppCalls.shared.answerIncoming()
                }
            }
            return
        }
        if info["agent_handoff"] != nil {
            await MainActor.run { AgentWindowController.shared.showWhereNeeded() }
            return
        }
        if let p = (info["profile"] as? String).flatMap(UUID.init(uuidString:)) {
            await MainActor.run { MainWindow.show(instagram: p) }
            return
        }
        guard let chatID = (info["chat_id"] as? NSNumber)?.int64Value else { return }
        await MainActor.run {
            let model = AppModel.shared
            switch response.actionIdentifier {
            case "reply":
                if let text = (response as? UNTextInputNotificationResponse)?.userText { model.send(text, to: chatID, surface: "notification") }
            case "read":
                Task { try? await model.core.call("chat.markRead", ["chat_id": chatID]) }
            default:
                MainWindow.show(chat: chatID) // one click: straight to the chat, window brought forward
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}


/// The picture shown in a notification: the person's photo if we have one, otherwise the app's logo
/// (WhatsApp green, Signal blue…). Logos are drawn once and kept on disk.
@MainActor
enum NotificationPicture {
    private static var logoURLCache: [String: URL] = [:]

    nonisolated static func makeAttachment(avatarPath: String?, logoURL: URL?) -> UNNotificationAttachment? {
        let src: URL
        if let p = avatarPath, !p.isEmpty, FileManager.default.fileExists(atPath: p) {
            src = URL(fileURLWithPath: p)
        } else if let logoURL {
            src = logoURL
        } else {
            return nil
        }
        // The system moves attached files into its own store, so hand it a copy.
        let ext = src.pathExtension.isEmpty ? "jpg" : src.pathExtension
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("n-\(UUID().uuidString).\(ext)")
        guard (try? FileManager.default.copyItem(at: src, to: tmp)) != nil else { return nil }
        if let attachment = try? UNNotificationAttachment(identifier: "pic", url: tmp, options: nil) {
            return attachment
        }
        try? FileManager.default.removeItem(at: tmp)
        return nil
    }

    static func logo(_ network: String) -> URL? {
        if let cached = logoURLCache[network] { return cached }
        let dir = AppHome.cachesURL(bundleID: AppHome.bundleID).appendingPathComponent("logos", isDirectory: true)
        let url = dir.appendingPathComponent("\(network)-v1.png")
        if FileManager.default.fileExists(atPath: url.path) {
            logoURLCache[network] = url
            return url
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let view = Image(systemName: Networks.symbol(network))
            .font(.system(size: 70, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 160, height: 160)
            .background(Networks.color(network), in: Circle())
        let r = ImageRenderer(content: view)
        r.scale = 1
        guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return nil }
        guard (try? png.write(to: url)) != nil else { return nil }
        logoURLCache[network] = url
        return url
    }
}
