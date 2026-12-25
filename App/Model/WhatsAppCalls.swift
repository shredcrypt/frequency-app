import AppKit
import Foundation
import Observation

/// Active incoming WhatsApp call surfaced from `frequency-core` so the user can answer or decline
/// directly in Frequency.
struct IncomingWhatsAppCall: Identifiable, Equatable {
    let id: String // WhatsApp call_id
    let accountID: Int64
    let chatID: Int64
    let fromJID: String
    let callerName: String
    let phone: String
    let isVideo: Bool
    let isGroup: Bool
    let receivedAt: Date
}

/// Manages making and taking WhatsApp calls directly inside Frequency via WhatsApp Web (with
/// WebKit mic/camera permissions) plus optional WhatsApp Desktop handoff and native call rejection.
@MainActor
@Observable
final class WhatsAppCalls {
    static let shared = WhatsAppCalls()

    static let webHost = "web.whatsapp.com"

    private(set) var incoming: IncomingWhatsAppCall?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?

    private init() {}

    /// Pure helper: extract digits for a 1:1 WhatsApp JID (`1234567890@s.whatsapp.net` -> `1234567890`).
    static func phoneDigits(from remoteID: String) -> String? {
        let bare = remoteID.split(separator: "@").first.map(String.init) ?? remoteID
        let withoutDevice = bare.split(separator: ":").first.map(String.init) ?? bare
        let digits = withoutDevice.filter(\.isNumber)
        guard digits.count >= 7, !remoteID.hasSuffix("@g.us"), !remoteID.hasSuffix("@lid") else { return nil }
        return digits
    }

    static func webAddress(phone: String?) -> String {
        var c = URLComponents()
        c.scheme = "https"
        c.host = webHost
        if let phone, !phone.isEmpty {
            c.path = "/send"
            c.queryItems = [URLQueryItem(name: "phone", value: phone)]
        }
        return c.string ?? ""
    }

    static func desktopCallURL(phone: String?) -> URL? {
        var c = URLComponents()
        c.scheme = "whatsapp"
        if let phone, !phone.isEmpty {
            c.host = "call"
            c.queryItems = [URLQueryItem(name: "phone", value: phone)]
        }
        return c.url
    }

    static var desktopAppAvailable: Bool {
        var c = URLComponents()
        c.scheme = "whatsapp"
        guard let url = c.url else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
    }

    // MARK: - Incoming calls

    func handleIncoming(_ data: [String: Any]) {
        guard let callID = data["call_id"] as? String, !callID.isEmpty else { return }
        let accountID = (data["account_id"] as? NSNumber)?.int64Value ?? 0
        let chatID = (data["chat_id"] as? NSNumber)?.int64Value ?? 0
        let fromJID = data["from_jid"] as? String ?? ""
        let caller = (data["caller_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "WhatsApp"
        let phone = data["phone"] as? String ?? ""
        let isVideo = data["is_video"] as? Bool ?? false
        let isGroup = data["is_group"] as? Bool ?? false

        let call = IncomingWhatsAppCall(
            id: callID,
            accountID: accountID,
            chatID: chatID,
            fromJID: fromJID,
            callerName: caller,
            phone: phone,
            isVideo: isVideo,
            isGroup: isGroup,
            receivedAt: Date()
        )
        incoming = call
        AppLog.write("whatsapp call: incoming \(isVideo ? "video" : "voice") call from \(caller) id=\(callID)")
        NotificationSounds.shared.startCallRingtone(callID: callID)
        Notifier.shared.postWhatsAppCall(call)

        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self, self.incoming?.id == callID else { return }
            self.clearIncoming(callID: callID)
        }
    }

    func handleCallEnded(_ data: [String: Any]) {
        guard let callID = data["call_id"] as? String, !callID.isEmpty else { return }
        clearIncoming(callID: callID)
    }

    func clearIncoming(callID: String? = nil) {
        if let callID, incoming?.id != callID { return }
        if let id = incoming?.id {
            Notifier.shared.clearWhatsAppCall(callID: id)
            NotificationSounds.shared.stopCallRingtone(callID: id)
        } else if callID == nil {
            NotificationSounds.shared.stopCallRingtone()
        }
        incoming = nil
        timeoutTask?.cancel()
        timeoutTask = nil
    }

    /// Opens Frequency's WhatsApp Web tab (with mic/camera granted) so the user can answer right
    /// inside Frequency.
    func answerIncoming(useDesktop: Bool = false) {
        guard let call = incoming else { return }
        let phone = call.phone.isEmpty ? Self.phoneDigits(from: call.fromJID) : call.phone
        clearIncoming(callID: call.id)
        MainWindow.show()
        if useDesktop, Self.desktopAppAvailable, let url = Self.desktopCallURL(phone: nil) {
            NSWorkspace.shared.open(url)
            AppLog.write("whatsapp call: answering in WhatsApp Desktop")
            return
        }
        openWhatsAppWeb(phone: phone)
        AppLog.write("whatsapp call: opened WhatsApp Web in Frequency to answer call")
    }

    /// Rejects the ringing call on WhatsApp via `frequency-core`.
    func declineIncoming() {
        guard let call = incoming else { return }
        clearIncoming(callID: call.id)
        guard call.accountID > 0, !call.fromJID.isEmpty else { return }
        Task {
            do {
                try await AppModel.shared.core.call("whatsapp.rejectCall", [
                    "account_id": call.accountID,
                    "from_jid": call.fromJID,
                    "call_id": call.id,
                ])
                AppLog.write("whatsapp call: declined call id=\(call.id)")
            } catch {
                AppLog.write("whatsapp call: decline failed: \(error.localizedDescription)")
                AppModel.shared.notice = "Couldn't decline the WhatsApp call: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Outgoing calls

    func startCall(chat: ChatRow, video: Bool, useDesktop: Bool = false) {
        let phone = AppModel.shared.db?.chatRemoteID(chat.id).flatMap { Self.phoneDigits(from: $0) }
        if phone == nil { AppLog.write("whatsapp call: no phone number for chat \(chat.id), opening WhatsApp Web without one") }
        if useDesktop, Self.desktopAppAvailable, let url = Self.desktopCallURL(phone: phone) {
            NSWorkspace.shared.open(url)
            AppLog.write("whatsapp call: started \(video ? "video" : "voice") call via WhatsApp Desktop")
            return
        }
        openWhatsAppWeb(phone: phone)
        AppLog.write("whatsapp call: opened WhatsApp Web in Frequency for \(video ? "video" : "voice") call")
    }

    /// Reuses an existing WhatsApp Web tab in Frequency (or opens a new one and adds it to
    /// Keep-loaded hosts so incoming calls can ring in Frequency too).
    func openWhatsAppWeb(phone: String?) {
        let browser = BrowserModel.shared
        let baseAddress = Self.webAddress(phone: nil)
        if !browser.isKept(baseAddress) {
            browser.setKept(true, for: baseAddress)
        }
        let targetURL = Self.webAddress(phone: phone)
        let tabID: String
        if let existing = browser.tabs.first(where: {
            let host = URL(string: $0.address)?.host?.lowercased() ?? ""
            return (host == Self.webHost || host.hasSuffix(".whatsapp.com"))
                && !$0.privatePage && !$0.profile3 && !$0.profile2 && !$0.profile4
        }) {
            tabID = existing.id
            if phone != nil {
                browser.go(tabID, targetURL)
            } else {
                browser.wake(tabID)
            }
        } else {
            tabID = browser.newTab(address: targetURL, activate: true)
        }
        guard !tabID.isEmpty else { return }
        browser.focus(tabID)
        AppModel.shared.filter = .webPage(tabID)
        MainWindow.show()
    }
}
