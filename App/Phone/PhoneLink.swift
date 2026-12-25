import AppKit
import AVFoundation
import CoreImage.CIFilterBuiltins
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The Mac end of the iPhone link. The phone asks; the Mac answers from Frequency's own database and
/// pushes new messages / AI drafts while a phone is connected. One small WebSocket to the relay, and
/// only once a phone has been paired.
@MainActor
@Observable
final class PhoneLink {
    static let shared = PhoneLink()
    /// Empty: the iPhone link needs a relay of your own, entered in Settings → iPhone → Advanced.
    static let defaultRelay = ""

    private(set) var status: RelayClient<Link.ToMac, Link.ToPhone>.Status = .notConfigured
    private(set) var phones = 0
    private(set) var pairing: Link.Pairing?
    var lastError: String?

    @ObservationIgnored private let relay = RelayClient<Link.ToMac, Link.ToPhone>(role: "mac")
    @ObservationIgnored private var draftWatch: Set<Int64> = []
    @ObservationIgnored private var noNap: NSObjectProtocol?
    @ObservationIgnored private var wakeWatch: NSObjectProtocol?
    @ObservationIgnored private lazy var macName: String = Host.current().localizedName ?? "Mac"
    private static let isoFormatter = ISO8601DateFormatter()

    /// Short code shown on both the Mac and the iPhone so you can see they're paired with each other.
    var pairingTag: String { pairing.map { Link.tag($0.room) } ?? "" }

    private init() {
        relay.onFrame = { [weak self] f in self?.handle(f) }
        relay.onStatus = { [weak self] s in self?.status = s; AppLog.write("phone link: relay \(s)") }
        relay.onPeers = { [weak self] n in self?.phones = n; AppLog.write("phone link: iPhones connected \(n)") }
    }

    // MARK: pairing

    /// When the iPhone app's 7-day signature runs out (written by the install script).
    /// Shown in Settings → iPhone only, never as a notification.
    var signedUntil: Date? {
        UserDefaults.standard.string(forKey: "phone.signedUntil").flatMap { Self.isoFormatter.date(from: $0) }
    }

    func start() {
        let r = SecretStore.read("room"), k = SecretStore.read("key")
        guard let room = r.value, let key = k.value else {
            AppLog.write("phone link: not started (pairing room status \(r.status), key status \(k.status))")
            if r.status != errSecItemNotFound || k.status != errSecItemNotFound { lastError = "Can't read the pairing key (\(r.status)). Reset the pairing." }
            return
        }
        let relayURL = UserDefaults.standard.string(forKey: "phone.relay") ?? Self.defaultRelay
        pairing = Link.Pairing(relay: relayURL, room: room, key: key, macName: macName)
        relay.configure(pairing)
        AppLog.write("phone link: started, pairing \(pairingTag)")
        // macOS's App Nap would pause this app's timers in the background, so the link's keep-alive and
        // reconnects stall and the phone sees "Mac offline". Opting out costs almost nothing; the Mac
        // can still sleep normally.
        if noNap == nil {
            noNap = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
                                                          reason: "Keeps the iPhone link connected")
        }
        if wakeWatch == nil {
            wakeWatch = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    AppLog.write("phone link: Mac woke, reconnecting")
                    PhoneLink.shared.relay.reconnectNow()
                }
            }
        }
    }

    /// New room + key: any phone paired before is cut off.
    func newPairing() {
        SecretStore.set("room", RelayCrypto.newRoomId())
        SecretStore.set("key", RelayCrypto.newKey())
        start()
    }

    func unpair() {
        SecretStore.set("room", nil)
        SecretStore.set("key", nil)
        pairing = nil
        relay.configure(nil)
        if let n = noNap { ProcessInfo.processInfo.endActivity(n); noNap = nil }
        if let w = wakeWatch { NSWorkspace.shared.notificationCenter.removeObserver(w); wakeWatch = nil }
    }

    func networkChanged() { relay.reconnectNow() }

    // MARK: from the Mac app (only sent while a phone is connected)

    func chatsChanged(_ ids: [Int64]) {
        guard phones > 0, !ids.isEmpty else { return }
        relay.send(.changed(chatIDs: ids))
        // A saved draft the phone was given (one this Mac isn't holding) stops fitting when the chat
        // moves on: the phone is told, so it never keeps it in its box.
        for id in ids where savedServed.contains(id) && AIDrafts.shared.drafts[id] == nil && AIDrafts.shared.savedDraft(id) == nil {
            savedServed.remove(id)
            draftUpdated(id)
        }
    }

    /// Chats whose saved draft (not one held in AIDrafts) was given to the phone.
    @ObservationIgnored private var savedServed: Set<Int64> = []

    func incoming(messageID: Int64) {
        guard phones > 0, let db = AppModel.shared.db, let (m, chat) = db.message(messageID), !m.isFromMe else { return }
        relay.send(.incoming(dto(chat, drafts: draftChats([chat.id])), dto(m)))
    }

    func draftUpdated(_ chatID: Int64) {
        guard phones > 0 else { return }
        relay.send(.draft(draft(chatID)))
    }

    // MARK: requests from the phone

    private func handle(_ frame: Link.ToMac) {
        let model = AppModel.shared
        guard let db = model.db else { relay.send(.error("Frequency is still starting")); return }
        switch frame {
        case .hello:
            let nets = Array(Set(model.accounts.filter(\.enabled).map(\.network))).sorted()
            relay.send(.hello(macName: macName, version: Link.version, networks: nets))

        case .accounts:
            relay.send(.accounts(model.accounts.filter(\.enabled).map {
                Link.Account(id: $0.id, network: $0.network, name: $0.displayName, state: $0.state)
            }))

        case .chats(let network, let limit):
            let rows = db.chats(filter: network.map { .network($0) } ?? .all, limit: min(max(limit, 1), 200))
            let withDrafts = draftChats(rows.map(\.id))
            relay.send(.chats(network: network, rows.map { dto($0, drafts: withDrafts) }))

        case .messages(let chatID, let before, let limit):
            let n = min(max(limit, 1), 80)
            let rows = db.messages(chatID: chatID, limit: n, beforeTS: before ?? .max)
            relay.send(.messages(chatID: chatID, rows.map(dto), hasMore: rows.count == n, older: before != nil))

        case .send(let chatID, let text, let replyTo, let clientID):
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, db.chat(chatID) != nil else { relay.send(.sent(clientID: clientID, ok: false, error: "Nothing to send")); return }
            let remote = replyTo.flatMap { db.message($0)?.0.remoteID }
            Task {
                // Like replying on the phone's own app: their messages count as read.
                _ = try? await model.core.call("chat.markRead", ["chat_id": chatID])
                do {
                    try await model.sendText(t, to: chatID, replyTo: remote, surface: "iphone", editedInCard: false)
                    AIDrafts.shared.sent(chatID)
                    relay.send(.sent(clientID: clientID, ok: true, error: nil))
                } catch { // logged by sendText; the phone keeps the text and says why
                    relay.send(.sent(clientID: clientID, ok: false, error: error.localizedDescription))
                }
            }

        case .markRead(let chatID):
            Task { _ = try? await model.core.call("chat.markRead", ["chat_id": chatID]) }

        case .draft(let chatID, let regenerate):
            guard db.chat(chatID) != nil else {
                relay.send(.draft(Link.Draft(chatID: chatID, text: "", state: "failed", detail: "That chat isn't here any more")))
                return
            }
            if regenerate {
                // The sparkles button is an explicit request: it works for every chat, with the same
                // settings (context, style, models) the Mac uses for automatic drafts. If no key is
                // saved yet, the engine's error comes back to the phone in plain words.
                AIDrafts.shared.regenerate(chatID, force: true)
            }
            relay.send(.draft(draft(chatID)))

        case .image(let attachmentID, let maxPixel):
            Task {
                let jpeg = await Self.jpeg(attachmentID: attachmentID, maxPixel: min(max(maxPixel, 64), 2000))
                relay.send(.image(attachmentID: attachmentID, jpeg: jpeg))
            }

        case .since(let ts):
            let rows = db.chats(filter: .all, limit: 60).filter { $0.lastTS > ts && $0.isUnread && !$0.lastFromMe && !$0.isMuted }
            relay.send(.since(rows.map { dto($0, drafts: []) }))

        case .fanvueBackup:
            FanvueBackup.shared.requested { [weak self] f in self?.relay.send(f) }
        }
    }

    // MARK: mapping

    /// Which of these chats have a draft that still fits: the same rule as opening the chat on the Mac
    /// (not written hours ago, nothing came after what it answers), so the list never promises one
    /// that isn't there.
    private func draftChats(_ ids: [Int64]) -> Set<Int64> {
        let ai = AIDrafts.shared
        var s = Set(ids.filter { id in ai.drafts[id].map { AIDraft.ageWarning($0.writtenAt) == nil } ?? false })
        let saved: [Int64]
        do { saved = try AppModel.shared.db?.query("SELECT chat_id FROM ai_drafts", []) { r in r.int(0) } ?? [] } catch {
            AppLog.write("phone link: saved drafts couldn't be read: \(error.localizedDescription)")
            return s
        }
        for id in Set(saved).intersection(ids) where !s.contains(id) && ai.savedDraft(id) != nil { s.insert(id) }
        return s
    }

    private func dto(_ c: ChatRow, drafts: Set<Int64>) -> Link.Chat {
        let preview = c.kind == "group" && !c.lastFromMe && !c.lastSender.isEmpty ? "\(c.lastSender): \(c.lastPreview)" : c.lastPreview
        return Link.Chat(id: c.id, network: c.network, title: c.title, preview: preview, ts: c.lastTS,
                         unread: c.markedUnread ? max(1, Int(c.unread)) : Int(c.unread), isGroup: c.kind == "group",
                         fromMe: c.lastFromMe, work: c.space == "work", pinned: c.pinned, hasDraft: drafts.contains(c.id))
    }

    private func dto(_ m: MessageRow) -> Link.Message {
        Link.Message(id: m.id, chatID: m.chatID, sender: m.senderName, text: m.deleted ? "" : m.body, ts: m.ts, fromMe: m.isFromMe,
                     kind: m.kind, status: m.status,
                     attachments: m.attachments.map { a in
                         let kind = a.mime.hasPrefix("image/") ? "image" : a.mime.hasPrefix("video/") ? "video" : a.mime.hasPrefix("audio/") ? "audio" : "file"
                         return Link.Attachment(id: a.id, kind: kind, name: a.name)
                     },
                     deleted: m.deleted)
    }

    private func draft(_ chatID: Int64) -> Link.Draft {
        let ai = AIDrafts.shared
        func detail(_ model: String, _ checked: Bool, _ problem: String) -> String {
            (backupWords(model).map { "from the \($0) · " } ?? "") + (checked ? "checked" : problem.isEmpty ? "not checked" : problem.hasPrefix("not checked") ? problem : "may not fit: \(problem)")
        }
        if ai.working.contains(chatID) {
            let d = ai.drafts[chatID] // still fits; what the check said about it stays with it
            return Link.Draft(chatID: chatID, text: d?.text ?? "", state: "drafting", detail: d.map { detail($0.model, $0.checked, $0.checkProblem) } ?? "")
        }
        // A failure never hides a draft that still fits: that one shows, and says the new one failed.
        if let e = ai.errors[chatID], ai.drafts[chatID] == nil { return Link.Draft(chatID: chatID, text: "", state: "failed", detail: e) }
        // One written a while ago never goes into the phone's box (the Mac doesn't put it in its own):
        // a new one is written for now.
        if let d = ai.drafts[chatID], AIDraft.ageWarning(d.writtenAt) != nil {
            if let e = ai.errors[chatID] { return Link.Draft(chatID: chatID, text: "", state: "failed", detail: e) } // (asked already)
            AppLog.write("phone link: chat=\(chatID) its draft is old; a new one is written for the phone")
            ai.regenerate(chatID, force: false, trigger: "opened")
            return Link.Draft(chatID: chatID, text: "", state: "drafting", detail: "")
        }
        if let d = ai.drafts[chatID] { return Link.Draft(chatID: chatID, text: d.text, state: "ready",
                                                              detail: (AIDraft.ageWarning(d.writtenAt).map { (backupWords(d.model).map { "from the \($0) · " } ?? "") + $0 } ?? detail(d.model, d.checked, d.checkProblem)) + (ai.errors[chatID].map { " · no new draft: \($0)" } ?? ""),
                                                              writtenAt: d.writtenAt?.timeIntervalSince1970) }
        // The saved copy only while it still fits (nothing came after what it was written against, and
        // not written hours ago): the same rule as the Mac's.
        if let d = ai.savedDraft(chatID) {
            savedServed.insert(chatID)
            return Link.Draft(chatID: chatID, text: d.text, state: "ready", detail: detail(d.model, d.checked, d.checkProblem),
                              writtenAt: d.writtenAt?.timeIntervalSince1970)
        }
        return Link.Draft(chatID: chatID, text: "", state: "none", detail: "")
    }

    // MARK: pictures (sent small: the phone only ever gets a JPEG sized for its screen)

    private static func jpeg(attachmentID: Int64, maxPixel: Int) async -> Data? {
        guard let db = AppModel.shared.db,
              let row = (try? db.query("SELECT mime, local_path, thumb_path FROM attachments WHERE id = ?", [attachmentID]) { r in
                  (r.string(0), r.optString(1), r.optString(2)) })?.first else { return nil }
        let (mime, local, thumb) = row
        var path = local.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        if mime.hasPrefix("video/") {
            if let t = thumb, FileManager.default.fileExists(atPath: t) { path = t }
            else if let p = path { return await videoFrame(p, maxPixel: maxPixel) }
            else { return nil } // don't download a whole video just for a preview
        } else if path == nil, mime.hasPrefix("image/") {
            let r = try? await AppModel.shared.core.call("attachment.open", ["attachment_id": attachmentID]) as? [String: Any]
            path = r?["path"] as? String
        }
        guard let path else { return nil }
        return await Task.detached(priority: .utility) { encode(path: path, maxPixel: maxPixel) }.value
    }

    nonisolated private static func encode(path: String, maxPixel: Int) -> Data? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var px = maxPixel
        while px >= 160 {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceShouldCache: false, kCGImageSourceThumbnailMaxPixelSize: px]
            guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            if out.length <= Link.maxImageBytes { return out as Data }
            px = px * 3 / 4
        }
        return nil
    }

    nonisolated private static func videoFrame(_ path: String, maxPixel: Int) async -> Data? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: path)))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let (img, _) = try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (out as Data) : nil
    }

    // MARK: QR

    static func qrImage(_ text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
