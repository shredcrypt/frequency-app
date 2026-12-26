import SwiftUI
import UIKit
import UserNotifications

/// Everything the iPhone app knows. The Mac is the source of truth; this keeps only what's on
/// screen plus a small cache (the chat list, so the app opens instantly), and drops images and
/// open conversations when the app goes to the background.
@MainActor
@Observable
final class PhoneStore {
    static let shared = PhoneStore()

    typealias Client = RelayClient<Link.ToPhone, Link.ToMac>

    private(set) var pairing: Link.Pairing?
    private(set) var status: Client.Status = .notConfigured
    private(set) var macOnline = false
    private(set) var macName = ""
    private(set) var networks: [String] = UserDefaults.standard.stringArray(forKey: "networks") ?? []
    /// Connected to the relay for a while but the Mac never showed up.
    private(set) var macMissing = false
    var pairingTag: String { pairing.map { Link.tag($0.room) } ?? "" }

    enum LinkState { case ok, connecting, noInternet, macAway, notPaired }
    var linkState: LinkState {
        if pairing == nil { return .notPaired }
        if macOnline { return .ok }
        switch status {
        case .connected: return macMissing ? .macAway : .connecting
        case .connecting, .notConfigured: return .connecting
        case .offline(let why): return why.hasPrefix("Paused") ? .connecting : .noInternet
        }
    }

    /// "Try again": reconnect right now.
    func retry() { macMissing = false; if let p = pairing { if case .notConfigured = status { relay.configure(p) } else { relay.reconnectNow() } } }
    /// Chat lists per tab ("" = All).
    private(set) var chats: [String: [Link.Chat]] = [:]
    private(set) var messages: [Int64: [Link.Message]] = [:]
    private(set) var hasMore: [Int64: Bool] = [:]
    private(set) var drafts: [Int64: Link.Draft] = [:]
    var sendErrors: [Int64: String] = [:]
    /// The conversation on screen (no notifications for it, and it's kept fresh).
    var openChat: Int64?

    @ObservationIgnored let images = NSCache<NSNumber, UIImage>()
    @ObservationIgnored private var imageWaiters: [Int64: [(UIImage?) -> Void]] = [:]
    @ObservationIgnored private var sendWaiters: [String: (Bool, String?) -> Void] = [:]
    @ObservationIgnored private let relay = Client(role: "phone")
    @ObservationIgnored private var lastSeenTS: Int64 = Int64(UserDefaults.standard.double(forKey: "since.ts"))
    @ObservationIgnored private var bgDone: (() -> Void)?

    private init() {
        images.countLimit = 40
        images.totalCostLimit = 24 * 1024 * 1024
        relay.onFrame = { [weak self] f in self?.handle(f) }
        relay.onStatus = { [weak self] s in
            guard let self else { return }
            status = s
            if s == .connected {
                relay.send(.hello(device: UIDevice.current.name, version: Link.version))
                // Give the Mac a few seconds to show up before saying it's missing (no flashing warnings).
                Task { try? await Task.sleep(for: .seconds(6)); if case .connected = self.status, !self.macOnline { self.macMissing = true } }
            } else { macMissing = false }
        }
        relay.onPeers = { [weak self] n in
            guard let self else { return }
            let was = macOnline
            macOnline = n > 0
            if macOnline { macMissing = false }
            if macOnline && !was { refresh() }
        }
        if let room = SecretStore.get("room"), let key = SecretStore.get("key"), let r = UserDefaults.standard.string(forKey: "relay") {
            pairing = Link.Pairing(relay: r, room: room, key: key, macName: UserDefaults.standard.string(forKey: "macName") ?? "Mac")
            macName = pairing?.macName ?? ""
        }
        loadCachedChats()
    }

    // MARK: pairing / lifecycle

    func pair(_ p: Link.Pairing) {
        SecretStore.set("room", p.room)
        SecretStore.set("key", p.key)
        UserDefaults.standard.set(p.relay, forKey: "relay")
        UserDefaults.standard.set(p.macName, forKey: "macName")
        pairing = p
        macName = p.macName
        relay.configure(p)
    }

    func unpair() {
        SecretStore.set("room", nil); SecretStore.set("key", nil)
        UserDefaults.standard.removeObject(forKey: "relay")
        pairing = nil
        relay.configure(nil)
        chats = [:]; messages = [:]; drafts = [:]
        try? FileManager.default.removeItem(at: Self.cacheURL)
    }

    func foreground() {
        guard let pairing else { return }
        if case .notConfigured = status { relay.configure(pairing) } else { relay.kick() }
        if macOnline { refresh() }
    }

    /// In the background: let go of everything big. The connection closes too (iOS would freeze it anyway).
    func background() {
        images.removeAllObjects()
        messages = messages.filter { $0.key == openChat }
        relay.pause()
        UserDefaults.standard.set(Double(Int64(Date().timeIntervalSince1970 * 1000)), forKey: "since.ts")
    }

    func refresh() {
        relay.send(.accounts)
        loadChats(tab: "")
        for n in networks { loadChats(tab: n) }
        if let c = openChat { loadMessages(c) }
    }

    // MARK: requests

    func loadChats(tab: String) { relay.send(.chats(network: tab.isEmpty ? nil : tab, limit: 120)) }

    func loadMessages(_ chatID: Int64) { relay.send(.messages(chatID: chatID, beforeTS: nil, limit: 40)) }

    func loadOlder(_ chatID: Int64) {
        guard let first = messages[chatID]?.first else { return }
        relay.send(.messages(chatID: chatID, beforeTS: first.ts, limit: 40))
    }

    func markRead(_ chatID: Int64) {
        relay.send(.markRead(chatID: chatID))
        for k in chats.keys { if let i = chats[k]?.firstIndex(where: { $0.id == chatID }) { chats[k]![i] = chats[k]![i].read() } }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["chat-\(chatID)"])
    }

    func requestFanvueBackup() { relay.send(.fanvueBackup) }

    func requestDraft(_ chatID: Int64, regenerate: Bool) { relay.send(.draft(chatID: chatID, regenerate: regenerate)) }

    func send(_ text: String, chatID: Int64, replyTo: Int64?, done: @escaping (Bool, String?) -> Void) {
        let id = UUID().uuidString
        guard relay.send(.send(chatID: chatID, text: text, replyTo: replyTo, clientID: id)) else {
            done(false, macOnline ? "Not connected — try again" : "\(macName.isEmpty ? "Your Mac" : macName) is offline")
            return
        }
        sendWaiters[id] = done
        Task { // no answer in 20 s: say so, so a reply never silently vanishes
            try? await Task.sleep(for: .seconds(20))
            if let w = sendWaiters.removeValue(forKey: id) { w(false, "No answer from the Mac — check it's awake") }
        }
    }

    func image(_ attachmentID: Int64, maxPixel: Int, done: @escaping (UIImage?) -> Void) {
        let key = NSNumber(value: attachmentID * 10_000 + Int64(maxPixel))
        if let img = images.object(forKey: key) { done(img); return }
        let waitKey = attachmentID * 10_000 + Int64(maxPixel)
        if imageWaiters[waitKey] != nil { imageWaiters[waitKey]!.append(done); return }
        imageWaiters[waitKey] = [done]
        pendingPixel[attachmentID] = maxPixel
        if !relay.send(.image(attachmentID: attachmentID, maxPixel: maxPixel)) {
            imageWaiters.removeValue(forKey: waitKey)?.forEach { $0(nil) }
        }
    }
    @ObservationIgnored private var pendingPixel: [Int64: Int] = [:]

    // MARK: background check (iOS wakes the app now and then; best effort)

    func backgroundCheck(done: @escaping () -> Void) {
        guard let pairing else { done(); return }
        bgDone = done
        relay.configure(pairing)
        Task {
            for _ in 0..<20 { // up to ~10 s to connect
                if case .connected = status, macOnline { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            if case .connected = status, macOnline { relay.send(.since(ts: lastSeenTS)) }
            try? await Task.sleep(for: .seconds(4))
            finishBackground()
        }
    }

    private func finishBackground() {
        guard let d = bgDone else { return }
        bgDone = nil
        // You opened the app while iOS was running a background check: keep the connection.
        if UIApplication.shared.applicationState != .active { relay.pause() }
        d()
    }

    // MARK: frames from the Mac

    private func handle(_ f: Link.ToPhone) {
        switch f {
        case .hello(let name, _, let nets):
            macName = name
            UserDefaults.standard.set(name, forKey: "macName")
            networks = nets.filter { $0 != "gmail" && $0 != "imap" }
            UserDefaults.standard.set(networks, forKey: "networks")
            refresh()
        case .accounts:
            break
        case .chats(let network, let list):
            chats[network ?? ""] = list
            if network == nil { saveCachedChats(list) }
        case .messages(let chatID, let list, let more, let older):
            if older { messages[chatID] = list + (messages[chatID] ?? []).filter { m in !list.contains { $0.id == m.id } } }
            // Any change to the open chat reads its latest page again: the older pages you loaded stay.
            else if let kept = LoadedPages.older(than: list, in: messages[chatID] ?? [], ts: \.ts) { messages[chatID] = kept + list; break }
            else { messages[chatID] = list }
            hasMore[chatID] = more
            // Only the open chat (and a couple of recent ones) stay in memory.
            if messages.count > 3 { for k in messages.keys where k != chatID && k != openChat { messages[k] = nil; if messages.count <= 3 { break } } }
        case .changed(let ids):
            loadChats(tab: "")
            if let sel = selectedTab, !sel.isEmpty { loadChats(tab: sel) }
            if let c = openChat, ids.contains(c) { loadMessages(c) }
        case .incoming(let chat, let m):
            if chat.id != openChat || UIApplication.shared.applicationState != .active { notify(chat, m) }
        case .draft(let d):
            drafts[d.chatID] = d
        case .sent(let id, let ok, let err):
            sendWaiters.removeValue(forKey: id)?(ok, err)
        case .image(let attachmentID, let jpeg):
            let px = pendingPixel.removeValue(forKey: attachmentID) ?? 0
            let img = jpeg.flatMap(UIImage.init(data:))
            let waitKey = attachmentID * 10_000 + Int64(px)
            if let img { images.setObject(img, forKey: NSNumber(value: waitKey), cost: jpeg?.count ?? 0) }
            imageWaiters.removeValue(forKey: waitKey)?.forEach { $0(img) }
        case .fanvueBackup(let b, let err):
            FanvueDirect.shared.received(b, error: err)
        case .since(let list):
            for c in list { notify(c, nil) }
            lastSeenTS = Int64(Date().timeIntervalSince1970 * 1000)
            UserDefaults.standard.set(Double(lastSeenTS), forKey: "since.ts")
            finishBackground()
        case .error(let e):
            sendErrors[-1] = e
        }
    }

    /// The tab on screen (set by the UI) so changes refresh it.
    var selectedTab: String?

    private func notify(_ chat: Link.Chat, _ m: Link.Message?) {
        let c = UNMutableNotificationContent()
        c.title = chat.title
        if chat.isGroup, let m, !m.sender.isEmpty { c.subtitle = m.sender }
        c.body = m.map { $0.text.isEmpty ? (($0.attachments.first?.kind).map { "📎 " + $0.capitalized } ?? "New message") : $0.text } ?? chat.preview
        c.threadIdentifier = "chat-\(chat.id)"
        c.userInfo = ["chat_id": chat.id]
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "chat-\(chat.id)", content: c, trigger: nil))
    }

    // MARK: small on-disk cache (chat list only — opens instantly, even while the Mac is offline)

    private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chats.json")
    }

    private func saveCachedChats(_ list: [Link.Chat]) {
        let small = Array(list.prefix(80))
        Task.detached(priority: .utility) { try? JSONEncoder().encode(small).write(to: PhoneStore.cacheURLDetached, options: .atomic) }
    }
    nonisolated private static var cacheURLDetached: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chats.json")
    }

    private func loadCachedChats() {
        if let d = try? Data(contentsOf: Self.cacheURL), let list = try? JSONDecoder().decode([Link.Chat].self, from: d) { chats[""] = list }
    }
}

extension Link.Chat {
    func read() -> Link.Chat {
        Link.Chat(id: id, network: network, title: title, preview: preview, ts: ts, unread: 0, isGroup: isGroup,
                  fromMe: fromMe, work: work, pinned: pinned, hasDraft: hasDraft)
    }
}
