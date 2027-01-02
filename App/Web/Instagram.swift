import AppKit
import Network
import SwiftUI
import WebKit

/// Instagram, Fansly and WeChat accounts as separate Safari-engine profiles. Each profile has its own cookies and
/// storage, so several accounts stay signed in at once. A loaded profile costs ~150–250 MB;
/// asleep it costs nothing. Sleeping happens on request, after an idle timeout, or automatically
/// under macOS memory pressure (least-recently-used first).
struct IGProfile: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    /// Minutes in the background before auto-sleep (0 = stay live).
    var sleepAfter: Int = 0
    /// "instagram", "fansly" or "wechat" — same browser-profile machinery, different site.
    var site: String = "instagram"
    /// Personal or Work, like every other account (Work Mode only notifies for Work).
    var space: String = "personal"
    /// Only connect while a VPN is on (Fansly signs you out when your internet address changes).
    var requireVPN = false
    /// How this profile gets its VPN: off (direct), system (Mac VPN), or dedicated (isolated WireGuard tunnel).
    var vpnMode: ProfileVPNMode = .dedicated
    /// Saved WireGuard tunnel id when `vpnMode == .dedicated`.
    var tunnelID: String?
    /// WeChat: the server this account signed in on, and whether it was signed in when its page last said so.
    var webHost: String?
    var signedIn: Bool?

    init(id: UUID, name: String, sleepAfter: Int = 0, site: String = "instagram", space: String = "personal") {
        self.id = id; self.name = name; self.sleepAfter = sleepAfter; self.site = site; self.space = space
        self.vpnMode = TunnelPolicy.defaultVPNMode(forSite: site)
        self.requireVPN = vpnMode != .off
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        sleepAfter = try c.decodeIfPresent(Int.self, forKey: .sleepAfter) ?? 0
        site = try c.decodeIfPresent(String.self, forKey: .site) ?? "instagram"
        space = try c.decodeIfPresent(String.self, forKey: .space) ?? "personal"
        let req = try c.decodeIfPresent(Bool.self, forKey: .requireVPN) ?? (site == "fansly")
        let savedMode = try c.decodeIfPresent(ProfileVPNMode.self, forKey: .vpnMode)
        let mode = TunnelPolicy.migratedVPNMode(site: site, requireVPN: req, savedMode: savedMode)
        vpnMode = mode
        requireVPN = mode != .off
        tunnelID = try c.decodeIfPresent(String.self, forKey: .tunnelID)
        webHost = try c.decodeIfPresent(String.self, forKey: .webHost)
        signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn)
    }

    var isFansly: Bool { site == "fansly" }
    var isWeChat: Bool { site == "wechat" }
    var usesDedicatedTunnel: Bool { requireVPN && vpnMode == .dedicated }
    var siteName: String { Networks.name(site) }
    var home: URL { isWeChat ? WeChatPolicy.home(host: webHost) : URL(string: isFansly ? "https://fansly.com/messages" : "https://www.instagram.com/direct/inbox/")! }
}

@MainActor
@Observable
final class InstagramProfiles: NSObject, WKScriptMessageHandler {
    static let shared = InstagramProfiles()

    private(set) var profiles: [IGProfile] = []
    private(set) var unread: [UUID: Int] = [:]
    /// What the sites themselves say, less what was cleared with "Mark Everything as Read" (`unread` is what's left).
    @ObservationIgnored private var siteCounts: [UUID: ClearedCount] = [:]
    private static let clearedKey = "ig.clearedUnread"
    @ObservationIgnored private(set) var webViews: [UUID: WKWebView] = [:]
    @ObservationIgnored private var viewToProfile: [ObjectIdentifier: UUID] = [:]
    @ObservationIgnored private var lastShown: [UUID: Date] = [:]
    private static let maxLiveProfiles = 4
    @ObservationIgnored private var closedForMemory: Set<UUID> = []
    @ObservationIgnored private var lastSend: [UUID: Date] = [:]
    @ObservationIgnored private var lastRich: [UUID: Date] = [:]
    @ObservationIgnored private var countNotice: [UUID: DispatchWorkItem] = [:]
    @ObservationIgnored private var zoomWatchers: [UUID: NSKeyValueObservation] = [:]
    @ObservationIgnored private var pressure: DispatchSourceMemoryPressure?
    @ObservationIgnored private var explicitlySlept: Set<UUID> = []
    @ObservationIgnored private var autoReconnectTasks: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Tabs that open by themselves once the Mac's own address is confirmed and differs from their tunnel's.
    @ObservationIgnored private var waitingForAddress: Set<UUID> = []
    @ObservationIgnored private var sharedUseToNote: Set<UUID> = []
    /// Background pages of accounts on the Mac's own connection that are open right now.
    @ObservationIgnored private var sharedRuns: [UUID: Int] = [:]
    @ObservationIgnored private var needsReconnect: Set<UUID> = []
    @ObservationIgnored private var notifiedDrop: Set<UUID> = []
    var visible: UUID?
    var liveIDs: Set<UUID> = []
    var wakingIDs: Set<UUID> = []
    /// Which account was opened on which address, kept for 30 days (see `AddressUse`).
    private(set) var addressUses: [UUID: [AddressUse]] = InstagramProfiles.savedAddressUses()
    /// Accounts removed in the last 30 days that were opened on some address.
    private(set) var removedAccounts: [RemovedAccount] = InstagramProfiles.savedRemovedAccounts()
    /// Messages held by the send pacing, per profile (shown with a clock over the page).
    var held: [UUID: [HeldMessage]] = [:]

    struct HeldMessage: Identifiable, Hashable { let id = UUID(); let text: String; let thread: String; let at: Date }

    override init() {
        super.init()
        if let d = UserDefaults.standard.data(forKey: "ig.profiles"), let p = try? JSONDecoder().decode([IGProfile].self, from: d) { profiles = p }
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            if src.data == .normal { self.memoryIsFine() } else { self.handleMemoryPressure(critical: src.data.contains(.critical)) }
        }
        src.resume()
        pressure = src
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleSleep() }
        }
    }

    /// Instagram and WeChat profiles start loading at launch (live with auto-sleep, as chosen). Fansly loads only
    /// when you open it, unless you set it to stay live.
    func startAll() {
        VPNWatch.shared.onChange = { [weak self] up in self?.vpnChanged(up) }
        VPNWatch.shared.onNetworkReturned = { [weak self] in self?.networkDidReturn() }
        // Not at once: WebKit crashes the app when it is asked this before it has fully started (seen 2026-12-17).
        if !erasing.isEmpty {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                for id in erasing.compactMap(UUID.init(uuidString:)) where !profiles.contains(where: { $0.id == id }) { erase(id) }
            }
        }
        for p in profiles where (!p.isFansly || p.sleepAfter == 0) && canConnect(p) {
            if !p.usesDedicatedTunnel { _ = webView(for: p.id) }
        }
    }

    static func tabLease(_ id: UUID) -> String { "tab:" + id.uuidString }

    func profileRefs() -> [TunnelProfileRef] {
        profiles.map { TunnelProfileRef(id: $0.id, name: $0.name, mode: $0.vpnMode, tunnelID: $0.tunnelID, uses: addressUses[$0.id] ?? []) }
            + removedAccounts.map(\.ref)
    }

    /// Called right before a page of this account is loaded through its tunnel: from then on the site has seen it there.
    func noteAddress(_ id: UUID) {
        guard let p = profiles.first(where: { $0.id == id }), p.usesDedicatedTunnel,
              let t = TunnelManager.shared.tunnels.first(where: { $0.id == p.tunnelID }), !t.held else { return }
        note(id, on: t.exitIP)
    }

    /// An account on the Mac's own connection (its VPN, or none) is about to open a page, in its tab or in the background.
    /// Which address that is has to be looked up first; it is noted as soon as the answer is there.
    func noteSharedUse(_ id: UUID) {
        guard let p = profiles.first(where: { $0.id == id }), p.site == "instagram", !p.usesDedicatedTunnel else { return }
        sharedUseToNote.insert(id)
        Task { @MainActor in MacAddressWatch.shared.lookAgainQuietly() } // later, because this can run while `shared` is still being made
    }

    /// Whether the Mac's own address matters now. Without it nothing is looked up.
    var needsMacAddress: Bool {
        if !waitingForAddress.isEmpty || !sharedUseToNote.isEmpty { return true }
        return profiles.contains { $0.site == "instagram" && !$0.usesDedicatedTunnel && hasPageOpen($0.id) }
    }

    private func hasPageOpen(_ id: UUID) -> Bool { webViews[id] != nil || sharedRuns[id] != nil }

    /// From here until `sharedRunEnded` the account counts as open, so a change of the Mac's address is noted for it too.
    func sharedRunStarted(_ id: UUID) {
        sharedRuns[id, default: 0] += 1
        noteSharedUse(id)
    }

    func sharedRunEnded(_ id: UUID) {
        let left = (sharedRuns[id] ?? 1) - 1
        sharedRuns[id] = left > 0 ? left : nil
    }

    /// Pages can stay open for weeks without loading anything anew, and the Mac's address can change under them.
    /// So the address of every open account is noted again about once an hour, and at once when it is a new one.
    private func noteOpenPages() {
        guard case .known(let macIP) = MacAddressWatch.shared.status else { return }
        for p in profiles where p.site == "instagram" && (hasPageOpen(p.id) || sharedUseToNote.contains(p.id)) {
            // It may have got its own tunnel since it was open on the Mac's connection.
            if p.usesDedicatedTunnel, sharedUseToNote.contains(p.id) { note(p.id, on: macIP) }
            let ip = p.usesDedicatedTunnel ? openTunnelIP(p) : macIP
            if let last = addressUses[p.id]?.first(where: { $0.ip == ip })?.last, Date().timeIntervalSince(last) < 3600 { continue }
            note(p.id, on: ip)
            if !p.usesDedicatedTunnel { warnAboutSharedAddress(p, ip) }
        }
        sharedUseToNote.removeAll()
    }

    /// The person chose the Mac's connection for this account, so it opens. But a tunnel account was on that address before.
    private func warnAboutSharedAddress(_ p: IGProfile, _ ip: String) {
        // Other accounts on the Mac's connection share it on purpose; removed ones count like those with a tunnel.
        let others = profileRefs().filter { $0.id == p.id || $0.mode == .dedicated }
        guard let other = TunnelPolicy.earlierUser(of: ip, than: p.id, among: others, now: Date()),
              other.tunnelID == nil || TunnelManager.shared.tunnels.first(where: { $0.id == other.tunnelID })?.exitIP != ip else { return } // that one gets its own card
        AppModel.shared.notice = "\(p.name) uses your Mac's address \(ip) now. \(other.name) was on it in the last 30 days, so Instagram may link them."
        AppLog.write("vpn: \(p.name) is on the Mac's address, where \(other.name) was before")
    }

    private func openTunnelIP(_ p: IGProfile) -> String {
        guard let t = TunnelManager.shared.tunnels.first(where: { $0.id == p.tunnelID }), t.state == .connected, !t.held else { return "" }
        return t.exitIP
    }

    private func note(_ id: UUID, on ip: String) {
        guard !ip.isEmpty else { return }
        addressUses[id] = AddressUse.noting(ip, in: addressUses[id] ?? [], now: Date())
        saveAddressUses()
    }

    private static let addressUsesKey = "vpn.addressUses"
    private static func savedAddressUses() -> [UUID: [AddressUse]] {
        guard let data = UserDefaults.standard.data(forKey: addressUsesKey) else { return [:] }
        return (try? JSONDecoder().decode([UUID: [AddressUse]].self, from: data)) ?? [:]
    }
    private func saveAddressUses() {
        UserDefaults.standard.set(try? JSONEncoder().encode(addressUses), forKey: Self.addressUsesKey)
    }

    private static let removedAccountsKey = "vpn.removedAccounts"
    private static func savedRemovedAccounts() -> [RemovedAccount] {
        guard let data = UserDefaults.standard.data(forKey: removedAccountsKey) else { return [] }
        return RemovedAccount.remembering(nil, in: (try? JSONDecoder().decode([RemovedAccount].self, from: data)) ?? [], now: Date())
    }
    private func saveRemovedAccounts() {
        UserDefaults.standard.set(try? JSONEncoder().encode(removedAccounts), forKey: Self.removedAccountsKey)
    }
    /// Test app only: the next check starts without the accounts this one made.
    func forgetRemovedAccounts() {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        removedAccounts = []
        saveRemovedAccounts()
    }

    /// pageOpen: judge it as a page that is already there (default: what the tab really is). See `TunnelPolicy.accessState`.
    func accessState(for p: IGProfile, pageOpen: Bool? = nil) -> TunnelAccessState {
        let tm = TunnelManager.shared
        let currentIP = p.tunnelID.flatMap { tid in tm.tunnels.first(where: { $0.id == tid })?.exitIP } ?? ""
        let state = TunnelPolicy.accessState(
            profileID: p.id, mode: p.vpnMode, tunnelID: p.tunnelID,
            tunnels: tm.tunnels, tunnelsLoaded: tm.tunnelsLoaded,
            otherProfiles: profileRefs(), systemVPNUp: VPNWatch.shared.up,
            overriddenPeers: tm.overriddenPeers(for: p.id, ip: currentIP),
            macIPStatus: tm.macIPStatus,
            pageOpen: pageOpen ?? isLive(p.id),
            hardeningError: p.usesDedicatedTunnel ? TunnelManager.webKitHardeningError() : nil
        )
        if pageOpen == nil, p.usesDedicatedTunnel, wakingIDs.contains(p.id), !isLive(p.id) {
            switch state {
            case .stopped(let name), .connecting(let name), .confirmingAddress(let name, _):
                return .connecting(name: name)
            case .ready:
                let name = p.tunnelID.flatMap { tid in tm.tunnels.first(where: { $0.id == tid })?.name } ?? "VPN"
                return .connecting(name: name)
            default:
                break
            }
        }
        return state
    }

    func canConnect(_ p: IGProfile) -> Bool {
        switch accessState(for: p) {
        case .ready, .stopped: return true
        default: return false
        }
    }

    func canWake(_ p: IGProfile) -> Bool {
        switch accessState(for: p) {
        case .ready, .stopped, .confirmingAddress: return true
        case .tunnelError(_, _, let canRetry): return canRetry
        default: return false
        }
    }

    func blockReason(for p: IGProfile) -> String {
        switch accessState(for: p) {
        case .ready, .stopped: return ""
        case .needsSystemVPN: return "\(p.name) only connects while your VPN is on. Turn the VPN on, then try again."
        case .needsTunnelSelection, .tunnelMissing: return "Pick a VPN tunnel for \(p.name) first."
        case .connecting(let name): return "\(name) is still connecting."
        case .reconnecting(let name): return "\(name) is reconnecting."
        case .confirmingAddress: return "\(p.name) opens as soon as your Mac's own address has been checked."
        case .tunnelError(let name, let message, _): return "\(name) couldn't connect: \(message)"
        case .duplicateIP(_, let ip, let other, _): return "\(p.name)'s tunnel has the same IP (\(ip)) as \(other)."
        }
    }

    func hasOpenPage(onTunnel tunnelID: String) -> Bool {
        profiles.contains { $0.usesDedicatedTunnel && $0.tunnelID == tunnelID && webViews[$0.id] != nil }
    }

    func onCoreReady() {
        for p in profiles where p.usesDedicatedTunnel && p.tunnelID != nil && !explicitlySlept.contains(p.id) {
            if webViews[p.id] != nil {
                sleep(p.id)
            }
            if p.id == visible || (!p.isFansly && p.sleepAfter == 0) {
                wake(p.id)
            }
        }
    }

    func wake(_ id: UUID, userInitiated: Bool = false) {
        if userInitiated {
            explicitlySlept.remove(id)
            stopAutoReconnect(id)
            notifiedDrop.remove(id)
            if !MacAddressWatch.shared.isConfirmed { MacAddressWatch.shared.tryNow() }
        } else if explicitlySlept.contains(id) { return }
        guard webViews[id] == nil, let p = profiles.first(where: { $0.id == id }) else { return }
        if !p.usesDedicatedTunnel {
            guard canConnect(p) else { return }
            _ = webView(for: id)
            return
        }
        guard TunnelManager.webKitHardeningError() == nil else { return }
        let tm = TunnelManager.shared
        guard tm.tunnelsLoaded, let tid = p.tunnelID, !tid.isEmpty,
              TunnelPolicy.assignedOwner(of: tid, excluding: id, profiles: profileRefs()) == nil,
              !wakingIDs.contains(id) else { return }
        wakingIDs.insert(id)
        Task { @MainActor in
            let acquired = await tm.acquire(tunnelID: tid, lease: Self.tabLease(id))
            if case .success = acquired {
                _ = await MacAddressWatch.shared.confirm(within: 10)
                await self.letThrough(id)
            }
            self.wakingIDs.remove(id)
            self.finishOpening(id, tunnelID: tid)
        }
    }

    /// A tunnel that came back on another address carries nothing until that address was compared. This compares it.
    /// Before that, whatever the account still had open on the Mac's own connection has to be gone.
    func letThrough(_ id: UUID) async {
        guard profiles.first(where: { $0.id == id })?.usesDedicatedTunnel == true,
              await TunnelManager.shared.oldConnectionsClosed(id) else { return }
        guard let p = profiles.first(where: { $0.id == id }), p.usesDedicatedTunnel, let tid = p.tunnelID,
              accessState(for: p, pageOpen: false) == .ready else { return }
        await TunnelManager.shared.approve(tid)
    }

    /// After the tunnel answered: opens the page, or leaves the tab waiting for what is still missing.
    /// True when there is nothing left to retry.
    @discardableResult
    private func finishOpening(_ id: UUID, tunnelID tid: String) -> Bool {
        let tm = TunnelManager.shared
        guard let p = profiles.first(where: { $0.id == id }), p.usesDedicatedTunnel, p.tunnelID == tid,
              !explicitlySlept.contains(id) else {
            tm.release(tunnelID: tid, lease: Self.tabLease(id))
            return true
        }
        switch accessState(for: p) {
        case .ready where tm.stillDirect(id):
            tm.release(tunnelID: tid, lease: Self.tabLease(id))
            AppModel.shared.notice = "\(p.name) still has something open on your Mac's own connection, so it stays closed. Try again in a moment."
            AppLog.write("vpn: \(p.name) stays closed, its old connection is still in use")
            return false
        case .ready where tm.tunnels.first(where: { $0.id == tid })?.held != true:
            _ = webView(for: id)
            waitingForAddress.remove(id)
        case .duplicateIP(_, _, _, let other):
            if other == nil { waitingForAddress.insert(id) }
            if visible != id { tm.release(tunnelID: tid, lease: Self.tabLease(id)) }
        case .confirmingAddress:
            // Keeps its tunnel: the page opens the moment the address is there.
            waitingForAddress.insert(id)
        default:
            tm.release(tunnelID: tid, lease: Self.tabLease(id))
            return false
        }
        needsReconnect.remove(id)
        notifiedDrop.remove(id)
        return true
    }

    private func staysOpen(_ p: IGProfile) -> Bool {
        p.id == visible || (!p.isFansly && p.sleepAfter == 0) || StudioMode.shared.isVisibleOnScreen(.instagram(p.id))
    }

    /// Messages only arrive while WeChat's page is open, so one set to stay open isn't closed to make room for other pages.
    private func keepsReceiving(_ id: UUID) -> Bool {
        profiles.contains { $0.id == id && $0.isWeChat && staysOpen($0) }
    }

    private func stopAutoReconnect(_ id: UUID) {
        autoReconnectTasks.removeValue(forKey: id)?.task.cancel()
    }

    /// The person changed something about this tab's VPN, put it to sleep or removed it: nothing is retried any more.
    private func forgetRetries(_ id: UUID) {
        stopAutoReconnect(id)
        needsReconnect.remove(id)
        notifiedDrop.remove(id)
        waitingForAddress.remove(id)
    }

    /// The Mac's own address is confirmed. Closes tabs that clash with it, and opens the ones that waited for it.
    func macAddressConfirmed(changed: Bool) {
        enforceDuplicateIPProtection()
        noteOpenPages()
        guard changed else { return }
        resumeInterruptedPages()
        for id in waitingForAddress {
            guard let p = profiles.first(where: { $0.id == id }), p.usesDedicatedTunnel, !explicitlySlept.contains(id) else {
                waitingForAddress.remove(id)
                continue
            }
            if wakingIDs.contains(id) { continue }
            if case .duplicateIP = accessState(for: p) { continue }
            waitingForAddress.remove(id)
            if webViews[id] != nil { continue }
            if staysOpen(p) { wake(id) } else if let tid = p.tunnelID {
                TunnelManager.shared.release(tunnelID: tid, lease: Self.tabLease(id))
            }
        }
    }

    func resumeInterruptedPages() {
        for id in webViews.keys { AccountPageLoads.shared.resume(id) }
    }

    /// Mac VPN dropped: profiles on the shared Mac VPN go to sleep at once so the site never sees your real address.
    private func vpnChanged(_ up: Bool) {
        TunnelManager.shared.refreshSystemVPNs()
        guard !up else {
            // Messages only arrive while WeChat's page is open, so one that stays live opens again in the background too.
            for p in profiles where p.isWeChat && p.requireVPN && staysOpen(p) { wake(p.id) }
            return
        }
        for p in profiles where p.requireVPN && p.vpnMode == .system {
            if webViews[p.id] != nil { sleep(p.id) } else { PopupWindows.shared.closeAll(forProfileID: p.id) }
            AgentDesk.shared.abortIsolatedRuns(forProfileID: p.id, reason: "The VPN went off, and \(p.name) only connects while it is on. So this task stopped.")
            if p.isFansly { FanslyDownloads.shared.cancelAll("The VPN went off. Save it again when it is on.") }
        }
    }

    func tunnelDropped(_ tunnelID: String, message: String, isError: Bool) {
        for p in profiles where p.usesDedicatedTunnel && p.tunnelID == tunnelID {
            wakingIDs.remove(p.id)
            PopupWindows.shared.closeAll(forProfileID: p.id)
            let reason = message.isEmpty ? "\(p.name)'s VPN tunnel stopped." : message
            AgentDesk.shared.abortIsolatedRuns(forProfileID: p.id, reason: reason)
            let wasLive = webViews[p.id] != nil
            if wasLive {
                sleep(p.id)
                AppLog.write("vpn: slept \(p.name) because tunnel stopped\(message.isEmpty ? "" : " (\(message))")")
            }
            let shouldStayLive = wasLive || staysOpen(p)
            if isError, !explicitlySlept.contains(p.id), shouldStayLive {
                needsReconnect.insert(p.id)
                scheduleAutoReconnect(p.id, immediateFirst: false)
            }
        }
    }

    func tunnelReconnecting(_ tunnelID: String) {
        for p in profiles where p.usesDedicatedTunnel && p.tunnelID == tunnelID {
            PopupWindows.shared.closeAll(forProfileID: p.id)
            AgentDesk.shared.abortIsolatedRuns(forProfileID: p.id, reason: "\(p.name)'s VPN tunnel is reconnecting.")
            InstagramSave.shared.stop(account: p.id)
            if let wv = webViews[p.id] { AccountPageLoads.shared.pause(p.id, wv) }
        }
    }

    func tunnelExitIPChanged(_ tunnelID: String) {
        for p in profiles where p.usesDedicatedTunnel && p.tunnelID == tunnelID {
            PopupWindows.shared.closeAll(forProfileID: p.id)
            AgentDesk.shared.abortIsolatedRuns(forProfileID: p.id, reason: "\(p.name)'s VPN tunnel changed IP address, so this task stopped.")
            guard webViews[p.id] != nil else {
                if p.id == visible { wake(p.id) } // a clash that kept it closed may be gone with the old address
                continue
            }
            // The old page goes first. It opens again, on the new address, only after that was compared.
            sleepWebViewOnly(p.id)
            switch accessState(for: p, pageOpen: false) {
            case .ready:
                wake(p.id)
            case .duplicateIP(_, _, _, let other):
                if other == nil { waitingForAddress.insert(p.id) }
                if p.id != visible { sleep(p.id) }
            case .confirmingAddress:
                waitingForAddress.insert(p.id)
            default:
                sleep(p.id)
            }
            AppLog.write("vpn: reset \(p.name) because tunnel exit IP changed")
        }
    }

    func enforceDuplicateIPProtection() {
        for p in profiles where p.usesDedicatedTunnel {
            switch accessState(for: p) {
            case .duplicateIP(_, let ip, let other, let otherID):
                if otherID == nil, webViews[p.id] != nil { waitingForAddress.insert(p.id) }
                PopupWindows.shared.closeAll(forProfileID: p.id)
                AgentDesk.shared.abortIsolatedRuns(forProfileID: p.id, reason: "\(p.name)'s VPN tunnel shares IP \(ip) with \(other), so this task stopped.")
                if webViews[p.id] != nil {
                    if p.id == visible {
                        sleepWebViewOnly(p.id)
                    } else {
                        sleep(p.id)
                    }
                    AppLog.write("vpn: closed \(p.name) because its IP (\(ip)) matches \(other)")
                }
            case .tunnelError(_, let message, let canRetry) where !canRetry:
                PopupWindows.shared.closeAll(forProfileID: p.id)
                AgentDesk.shared.abortIsolatedRuns(forProfileID: p.id, reason: message)
                if webViews[p.id] != nil {
                    sleep(p.id)
                    AppLog.write("vpn: closed \(p.name) because leak protection isn't available (\(message))")
                }
            default:
                break
            }
        }
    }

    /// Tries a dropped tunnel again: three times quickly, then (after saying so once) every 5 minutes for as long as
    /// the tab should be open.
    private func scheduleAutoReconnect(_ id: UUID, immediateFirst: Bool) {
        if !immediateFirst, autoReconnectTasks[id] != nil { return }
        stopAutoReconnect(id)
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer { if self?.autoReconnectTasks[id]?.token == token { self?.autoReconnectTasks.removeValue(forKey: id) } }
            let delays = immediateFirst ? [2, 10, 30] : [5, 15, 45]
            var tries = 0
            while !Task.isCancelled {
                if tries == delays.count { self?.sayOffline(id) }
                try? await Task.sleep(for: .seconds(tries < delays.count ? delays[tries] : 300))
                tries += 1
                guard !Task.isCancelled, let self else { return }
                guard let p = self.profiles.first(where: { $0.id == id }),
                      p.usesDedicatedTunnel, let tid = p.tunnelID, !tid.isEmpty,
                      !self.explicitlySlept.contains(id), self.webViews[id] == nil,
                      tries <= delays.count || self.staysOpen(p) else {
                    self.needsReconnect.remove(id)
                    self.notifiedDrop.remove(id)
                    return
                }
                guard TunnelManager.webKitHardeningError() == nil else { return }
                let tm = TunnelManager.shared
                guard tm.tunnelsLoaded,
                      TunnelPolicy.assignedOwner(of: tid, excluding: id, profiles: self.profileRefs()) == nil else { return }
                let res = await tm.acquire(tunnelID: tid, lease: Self.tabLease(id))
                if case .success = res, !Task.isCancelled {
                    _ = await MacAddressWatch.shared.confirm(within: 10)
                    await self.letThrough(id)
                }
                guard !Task.isCancelled else {
                    // Whoever stopped this (a click on Try Again, another tunnel) looks after the tab now.
                    if self.webViews[id] == nil, !self.wakingIDs.contains(id), self.autoReconnectTasks[id] == nil {
                        tm.release(tunnelID: tid, lease: Self.tabLease(id))
                    }
                    return
                }
                if case .success = res, self.finishOpening(id, tunnelID: tid) {
                    if self.webViews[id] != nil { AppLog.write("vpn: reconnected \(p.name) automatically") }
                    return
                }
            }
        }
        autoReconnectTasks[id] = (token, task)
    }

    private func sayOffline(_ id: UUID) {
        guard let p = profiles.first(where: { $0.id == id }), needsReconnect.contains(id),
              notifiedDrop.insert(id).inserted else { return }
        let rawErr = TunnelManager.shared.tunnels.first(where: { $0.id == p.tunnelID })?.error ?? ""
        let msg = (rawErr.isEmpty ? "\(p.name)'s VPN tunnel lost its connection, so the account stays closed." : rawErr)
            + " Frequency keeps trying every 5 minutes."
        AppModel.shared.notice = msg
        Notifier.shared.postSimple(
            title: "\(p.name) is offline",
            body: msg,
            tag: "vpn-drop-\(p.id.uuidString)",
            work: p.space == "work",
            network: p.site,
            profile: p.id
        )
        AppLog.write("vpn: auto-reconnect failed for \(p.name): \(msg)")
    }

    private func networkDidReturn() {
        TunnelManager.shared.refreshSystemVPNs()
        for p in profiles where p.isWeChat { AccountPageLoads.shared.resume(p.id) }
        for p in profiles where p.usesDedicatedTunnel && p.tunnelID != nil && !explicitlySlept.contains(p.id) && webViews[p.id] == nil {
            let st = accessState(for: p)
            let isErrored: Bool = {
                if case .tunnelError(_, _, let canRetry) = st { return canRetry }
                return false
            }()
            if (needsReconnect.contains(p.id) || isErrored) && staysOpen(p) {
                scheduleAutoReconnect(p.id, immediateFirst: true)
            }
        }
    }

    func tunnelDeleted(_ tunnelID: String) {
        var changed = false
        for i in profiles.indices where profiles[i].tunnelID == tunnelID {
            let pid = profiles[i].id
            forgetRetries(pid)
            AgentDesk.shared.abortIsolatedRuns(forProfileID: pid, reason: "The VPN tunnel for \(profiles[i].name) was removed.")
            sleep(pid, immediateTunnelStop: true)
            profiles[i].tunnelID = nil
            changed = true
        }
        if changed { save() }
    }

    func setVPNMode(_ id: UUID, _ mode: ProfileVPNMode) {
        guard let i = profiles.firstIndex(where: { $0.id == id }),
              mode != .dedicated || TunnelPolicy.mayUseOwnTunnel(site: profiles[i].site) else { return }
        let oldTunnel = profiles[i].tunnelID
        let wasLive = webViews[id] != nil
        forgetRetries(id)
        AgentDesk.shared.abortIsolatedRuns(forProfileID: id, reason: "VPN settings changed for \(profiles[i].name).")
        sleep(id, immediateTunnelStop: true)
        explicitlySlept.remove(id)
        TunnelManager.shared.clearDuplicateOverrides(for: id)
        profiles[i].vpnMode = mode
        profiles[i].requireVPN = mode != .off
        if mode != .dedicated { profiles[i].tunnelID = nil }
        save()
        if let oldTunnel, mode != .dedicated {
            TunnelManager.shared.release(tunnelID: oldTunnel, lease: Self.tabLease(id), immediate: true)
        }
        if visible == id || wasLive {
            wake(id, userInitiated: true)
        }
    }

    func setTunnel(_ id: UUID, tunnelID: String?) {
        guard let i = profiles.firstIndex(where: { $0.id == id }),
              TunnelPolicy.mayUseOwnTunnel(site: profiles[i].site) else { return }
        if let tid = tunnelID, TunnelPolicy.assignedOwner(of: tid, excluding: id, profiles: profileRefs()) != nil {
            return
        }
        let oldTunnel = profiles[i].tunnelID
        let wasLive = webViews[id] != nil
        forgetRetries(id)
        AgentDesk.shared.abortIsolatedRuns(forProfileID: id, reason: "VPN tunnel changed for \(profiles[i].name).")
        sleep(id, immediateTunnelStop: true)
        explicitlySlept.remove(id)
        TunnelManager.shared.clearDuplicateOverrides(for: id)
        profiles[i].vpnMode = .dedicated
        profiles[i].requireVPN = true
        profiles[i].tunnelID = tunnelID
        save()
        if let oldTunnel, oldTunnel != tunnelID {
            TunnelManager.shared.release(tunnelID: oldTunnel, lease: Self.tabLease(id), immediate: true)
        }
        if tunnelID != nil, (visible == id || wasLive) {
            wake(id, userInitiated: true)
        }
    }

    func setRequireVPN(_ id: UUID, _ on: Bool) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        setVPNMode(id, on ? TunnelPolicy.requiredVPNMode(forSite: profiles[i].site) : .off)
    }

    func tabHelp(for p: IGProfile) -> String {
        guard p.usesDedicatedTunnel else {
            return p.requireVPN ? "\(p.name) — Mac VPN required" : "\(p.name) — drag to top bar or reorder"
        }
        switch accessState(for: p) {
        case .ready:
            if let t = TunnelManager.shared.tunnels.first(where: { $0.id == p.tunnelID }) {
                let loc = t.country.isEmpty ? "" : " · \(t.country)"
                return "\(p.name) — \(t.name)\(t.exitIP.isEmpty ? "" : " (\(t.exitIP)\(loc))")"
            }
            return p.name
        case .stopped(let name): return "\(p.name) — \(name) (asleep)"
        case .connecting(let name): return "\(p.name) — connecting \(name)…"
        case .reconnecting(let name): return "\(p.name) — reconnecting \(name)…"
        case .confirmingAddress: return "\(p.name) — checking your Mac's own address…"
        case .needsTunnelSelection, .tunnelMissing: return "\(p.name) — pick a VPN tunnel"
        case .tunnelError(let name, _, _): return "\(p.name) — \(name) error"
        case .duplicateIP(_, let ip, let other, _): return "\(p.name) — same IP (\(ip)) as \(other)"
        case .needsSystemVPN: return "\(p.name) — turn on Mac VPN"
        }
    }

    /// The name background tasks use for this account's sign-in.
    nonisolated static func lane(_ id: UUID) -> String { "account:" + id.uuidString }

    func profiles(site: String) -> [IGProfile] { profiles.filter { $0.site == site } }

    private func save() { if let d = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(d, forKey: "ig.profiles") } }

    @discardableResult
    func addProfile(site: String = "instagram") -> UUID {
        let word = Networks.name(site), taken = Set(profiles.map(\.name))
        let n = (1...).first { !taken.contains("\(word) \($0)") } ?? 1   // after a removal, never a name that is still in use
        // Fansly is heavy: by default it sleeps 10 minutes after you leave it.
        // Instagram and Fansly start with a VPN required (see `TunnelPolicy.defaultVPNMode`), so the address the site sees
        // never changes by accident; the tab's menu turns it off.
        let p = IGProfile(id: UUID(), name: "\(word) \(n)", sleepAfter: site == "fansly" ? 10 : 0, site: site)
        profiles.append(p)
        save()
        return p.id
    }

    func setSpace(_ id: UUID, _ space: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].space = space
        save()
    }

    /// Drag-to-reorder in the sidebar.
    func move(_ from: UUID, to: UUID) {
        guard let fi = profiles.firstIndex(where: { $0.id == from }), let ti = profiles.firstIndex(where: { $0.id == to }), fi != ti else { return }
        profiles.move(fromOffsets: IndexSet(integer: fi), toOffset: ti > fi ? ti + 1 : ti)
        save()
    }

    /// The grey text in an empty name field.
    func nameHint(_ id: UUID?) -> LocalizedStringKey { nameHint(site: profiles.first { $0.id == id }?.site) }
    func nameHint(site: String?) -> LocalizedStringKey { site == "wechat" ? "Name" : "Name (e.g. your @handle)" }

    func rename(_ id: UUID, to name: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].name = name
        save()
    }

    func setSleepAfter(_ id: UUID, minutes: Int) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].sleepAfter = minutes
        save()
    }

    func remove(_ id: UUID) {
        let oldTunnel = profiles.first(where: { $0.id == id })?.tunnelID
        if let p = profiles.first(where: { $0.id == id }) {
            removedAccounts = RemovedAccount.remembering(RemovedAccount(id: id, name: p.name, uses: addressUses[id] ?? []), in: removedAccounts, now: Date())
            saveRemovedAccounts()
        }
        AgentDesk.shared.abortIsolatedRuns(forProfileID: id, reason: "The account was removed from Frequency.")
        forgetRetries(id)
        sleep(id, immediateTunnelStop: true)
        explicitlySlept.remove(id)
        wakingIDs.remove(id)
        sharedUseToNote.remove(id)
        profiles.removeAll { $0.id == id }
        unread[id] = nil
        siteCounts[id] = nil
        saveCleared(id, 0)
        lastShown[id] = nil
        lastSend[id] = nil
        lastRich[id] = nil
        held[id] = nil
        addressUses[id] = nil
        saveAddressUses()
        save()
        if let oldTunnel {
            TunnelManager.shared.release(tunnelID: oldTunnel, lease: Self.tabLease(id), immediate: true)
        }
        UserDefaults.standard.set(erasing + [id.uuidString], forKey: Self.erasingKey)
        erase(id)
    }

    // MARK: erasing a removed account's saved login

    private static let erasingKey = "ig.erasing"
    /// Removed accounts whose cookies and storage aren't confirmed gone yet.
    private var erasing: [String] { UserDefaults.standard.stringArray(forKey: Self.erasingKey) ?? [] }

    /// WebKit refuses while a page still holds the store, and a page lets go a moment after it is closed.
    /// So it is tried for a while, and again the next time Frequency opens.
    private func erase(_ id: UUID, tries: Int = 10) {
        _ = WKWebsiteDataStore.default()   // starts WebKit if nothing has yet; `remove` alone doesn't, and crashes
        WKWebsiteDataStore.remove(forIdentifier: id) { error in
            Task { @MainActor in
                let ig = InstagramProfiles.shared
                guard let error else {
                    UserDefaults.standard.set(ig.erasing.filter { $0 != id.uuidString }, forKey: Self.erasingKey)
                    AppLog.write("account: a removed account's saved login is erased")
                    return
                }
                guard tries > 1 else {
                    AppLog.write("account: couldn't erase a removed account's login yet, next start tries again: \(error.localizedDescription)")
                    return
                }
                try? await Task.sleep(for: .seconds(2))
                ig.erase(id, tries: tries - 1)
            }
        }
    }

    /// Checks only (the test app): accounts open this instead of the real site.
    static var checkHome: URL?

    func webView(for id: UUID) -> WKWebView { webView(for: id, opening: nil, lastTry: false) }

    private func webView(for id: UUID, opening: URL?, lastTry: Bool) -> WKWebView {
        if let wv = webViews[id] { return wv }
        let profile = profiles.first { $0.id == id }
        let fansly = profile?.isFansly == true, weChat = profile?.isWeChat == true
        let cfg = WKWebViewConfiguration()
        let store = WKWebsiteDataStore(forIdentifier: id) // fully separate cookies/storage per account
        let isolated = profile?.usesDedicatedTunnel == true
        let proxyOK = profile.map { TunnelManager.shared.applyProxy(for: $0, to: store) } ?? true
        let hardened = TunnelManager.hardenWebConfiguration(cfg, isolatedTunnel: isolated)
        if !hardened {
            TunnelManager.shared.applyClosedProxy(to: store)
        }
        cfg.websiteDataStore = store
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        let world = WKContentWorld.world(name: "frequency") // isolated: the site's own scripts can't see it
        cfg.userContentController.add(self, contentWorld: world, name: "fq")
        cfg.userContentController.addUserScript(WKUserScript(source: fansly ? Self.leanWatcherJS : weChat ? WeChatPolicy.watcherJS : Self.watcherJS,
                                                             injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        if fansly, let rules = LeanRules.shared.list { cfg.userContentController.add(rules) }
        // The site's own notifications ("Sam: hey") become Mac notifications. Runs in the page (that's
        // where the site looks for the browser's notification feature); it only fires a DOM event, which
        // the isolated script above passes on, so the page never gets a line to Frequency.
        cfg.userContentController.addUserScript(WKUserScript(source: Self.notificationShimJS, injectionTime: .atDocumentStart,
                                                             forMainFrameOnly: true, in: .page))
        if weChat {
            cfg.userContentController.addUserScript(WKUserScript(source: WeChatPolicy.pageJS, injectionTime: .atDocumentStart,
                                                                 forMainFrameOnly: true, in: .page))
        }
        if fansly { // download buttons on your Bookmarks page (see FanslyDownloads)
            cfg.userContentController.addUserScript(WKUserScript(source: FanslyDownloads.pageJS, injectionTime: .atDocumentStart,
                                                                 forMainFrameOnly: true, in: .page))
        }
        let wv = FrequencyWebView(frame: .zero, configuration: cfg)
        wv.customUserAgent = SafariIdentity.userAgent
        wv.allowsBackForwardNavigationGestures = true
        WebZoom.configure(wv, key: "ig:" + id.uuidString)
        zoomWatchers[id] = wv.observe(\.magnification) { w, _ in
            MainActor.assumeIsolated { WebZoom.save(w.magnification, for: "ig:" + id.uuidString) }
        }
        wv.uiDelegate = PopupWindows.shared // "Continue with Facebook" etc.
        if isolated { wv.navigationDelegate = AccountPageLoads.shared } else if weChat { wv.navigationDelegate = WeChatPage.shared }
        if proxyOK && hardened {
            let targetURL = opening ?? (AppHome.isTestApp(AppHome.bundleID) ? Self.checkHome : nil) ?? profile?.home ?? URL(string: "https://www.instagram.com/direct/inbox/")!
            if isolated {
                loadChecked(id, wv, targetURL, lastTry: lastTry)
            } else {
                noteSharedUse(id)
                wv.load(URLRequest(url: targetURL))
            }
        } else {
            wv.load(URLRequest(url: URL(string: "about:blank")!))
        }
        webViews[id] = wv
        viewToProfile[ObjectIdentifier(wv)] = id
        liveIDs.insert(id)
        lastShown[id] = Date()
        enforceLiveProfileLimit(excluding: id)
        return wv
    }

    /// Caps concurrent live profile WebViews to keep memory bounded while sparing visible
    /// profiles and any profile with held outgoing messages.
    private func enforceLiveProfileLimit(excluding keepID: UUID?) {
        let counted = webViews.keys.filter { !keepsReceiving($0) }
        guard !FlowMode.shared.on, counted.count > Self.maxLiveProfiles else { return }
        let candidates = counted
            .filter { id in
                id != keepID && id != visible
                    && !StudioMode.shared.isVisibleOnScreen(.instagram(id))
                    && (held[id]?.isEmpty ?? true)
            }
            .sorted { (lastShown[$0] ?? .distantPast) < (lastShown[$1] ?? .distantPast) }
        var excess = counted.count - Self.maxLiveProfiles
        for id in candidates where excess > 0 {
            sleep(id)
            excess -= 1
        }
    }

    /// Loads an address in a page that uses its own tunnel, after the empty page proved that nothing can go around the tunnel.
    func loadChecked(_ id: UUID, _ wv: WKWebView, _ url: URL, lastTry: Bool = false) {
        Task { @MainActor [weak self, weak wv] in
            guard let self, let wv else { return }
            let leaks = await TunnelManager.verifyRuntimeIsolation(on: wv)
            guard self.webViews[id] === wv else { return }
            guard leaks != .exposed, let current = self.profiles.first(where: { $0.id == id }) else {
                self.sleep(id)
                return
            }
            if leaks == .noAnswer {
                if lastTry {
                    AccountPageLoads.shared.say(id, url, "The page stopped before Frequency could check that it stays inside the VPN tunnel, so nothing was loaded. Try again.")
                } else {
                    self.replacePage(id, url)
                }
                return
            }
            switch self.accessState(for: current, pageOpen: false) {
            case .ready where TunnelManager.shared.tunnels.first(where: { $0.id == current.tunnelID })?.held != true:
                // The tunnel may have been started anew since this page was made, with another local port.
                guard TunnelManager.shared.applyProxy(for: current, to: wv.configuration.websiteDataStore) else {
                    self.sleep(id)
                    return
                }
                self.noteAddress(id)
                wv.load(TunnelManager.makeIsolatedRequest(url: url))
            case .ready, .reconnecting, .confirmingAddress:
                // Changed in this very moment. The page opens when it is settled.
                AccountPageLoads.shared.openLater(id, url)
            case .duplicateIP where id == self.visible:
                self.sleepWebViewOnly(id) // keeps its tunnel, so the card can say what is wrong
            default:
                self.sleep(id)
            }
        }
    }

    /// The page's process died: one new page for the same address. The tunnel stays up meanwhile.
    private func replacePage(_ id: UUID, _ url: URL) {
        sleepWebViewOnly(id)
        wakingIDs.insert(id)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard self.wakingIDs.remove(id) != nil, self.webViews[id] == nil, !self.explicitlySlept.contains(id),
                  let p = self.profiles.first(where: { $0.id == id }) else { return }
            if self.accessState(for: p, pageOpen: false) == .ready {
                _ = self.webView(for: id, opening: url, lastTry: true)
            } else {
                self.wake(id)
            }
        }
    }

    /// The page of a WeChat account before it is signed in. The only message it shows then is WeChat's "no".
    func isSignedOutWeChat(_ web: WKWebView) -> Bool {
        profiles.contains { $0.isWeChat && $0.signedIn != true && webViews[$0.id] === web }
    }

    func isLive(_ id: UUID) -> Bool { liveIDs.contains(id) }

    /// Reload the page you're looking at. If it was asleep, waking it loads the same site again.
    func reload(_ id: UUID) {
        if let wv = webViews[id] {
            if AccountPageLoads.shared.slow.contains(id), let p = profiles.first(where: { $0.id == id }) { wv.load(URLRequest(url: p.home)); return } // nothing opened yet to reload
            guard AccountPageLoads.shared.failed[id] != nil else { wv.reload(); return }
            // Not confirmed right now: the page is loaded again as soon as it is.
            if profiles.first(where: { $0.id == id })?.usesDedicatedTunnel == true, !MacAddressWatch.shared.isConfirmed { MacAddressWatch.shared.tryNow() }
            AccountPageLoads.shared.resume(id)
            return
        }
        wake(id, userInitiated: true)
    }

    func sleep(_ id: UUID, userRequested: Bool = false, immediateTunnelStop: Bool = false) {
        if userRequested {
            explicitlySlept.insert(id)
            forgetRetries(id)
        }
        wakingIDs.remove(id)
        countNotice[id]?.cancel()
        countNotice[id] = nil
        if let tid = profiles.first(where: { $0.id == id })?.tunnelID {
            TunnelManager.shared.release(tunnelID: tid, lease: Self.tabLease(id), immediate: immediateTunnelStop)
        }
        sleepWebViewOnly(id)
    }

    private func sleepWebViewOnly(_ id: UUID) {
        PopupWindows.shared.closeAll(forProfileID: id)
        InstagramSave.shared.stop(account: id)
        AccountPageLoads.shared.forget(id)
        guard let wv = webViews.removeValue(forKey: id) else { return }
        viewToProfile.removeValue(forKey: ObjectIdentifier(wv))
        zoomWatchers[id] = nil
        wv.stopLoading()
        wv.setAllMediaPlaybackSuspended(true)
        wv.configuration.userContentController.removeAllUserScripts()
        wv.configuration.userContentController.removeAllScriptMessageHandlers()
        wv.navigationDelegate = nil
        wv.uiDelegate = nil
        wv.removeFromSuperview()
        liveIDs.remove(id)
        MemoryTrim.soon(after: 0.5)
    }

    func shown(_ id: UUID?) {
        let prev = visible
        visible = id
        if let old = prev, old != id, !StudioMode.shared.isVisibleOnScreen(.instagram(old)) {
            lastShown[old] = Date()
            webViews[old]?.lockMediaIfOffScreen() // off screen: no video decoding
            releaseUnusedLeaseIfOffScreen(old)
        }
        if let id {
            lastShown[id] = Date()
            enforceLiveProfileLimit(excluding: id)
            webViews[id]?.unlockPageMedia()
            if let list = held[id], !list.isEmpty { schedule(id) }
        }
    }

    /// Called when a profile's page goes off screen; ignores stale calls after switching profiles.
    func hidden(_ id: UUID) {
        guard !StudioMode.shared.isVisibleOnScreen(.instagram(id)) else { return }
        if visible == id { shown(nil) }
        releaseUnusedLeaseIfOffScreen(id)
    }

    private func releaseUnusedLeaseIfOffScreen(_ id: UUID) {
        guard webViews[id] == nil,
              !wakingIDs.contains(id),
              !StudioMode.shared.isVisibleOnScreen(.instagram(id)),
              id != visible,
              let p = profiles.first(where: { $0.id == id }),
              p.usesDedicatedTunnel,
              let tid = p.tunnelID else { return }
        TunnelManager.shared.release(tunnelID: tid, lease: Self.tabLease(id))
    }

    /// Not private for the check in the test app.
    func handleMemoryPressure(critical: Bool) {
        guard !FlowMode.shared.on else { return } // Keep Everything Loaded: pages stay live
        let candidates = webViews.keys
            .filter {
                $0 != visible
                    && !StudioMode.shared.isVisibleOnScreen(.instagram($0))
                    && (critical || ((held[$0]?.isEmpty ?? true) && !keepsReceiving($0)))
            }
            .sorted { (lastShown[$0] ?? .distantPast) < (lastShown[$1] ?? .distantPast) }
        guard !candidates.isEmpty else { return }
        let count = critical ? candidates.count : max(1, candidates.count / 2)
        for id in candidates.prefix(count) {
            if keepsReceiving(id) {
                closedForMemory.insert(id)
                AppLog.write("wechat: closed a page because the Mac is almost out of memory. It opens again when there is room")
            }
            sleep(id)
        }
    }

    func memoryIsFine() {
        for id in closedForMemory where keepsReceiving(id) { wake(id) }
        closedForMemory = []
    }

    private func idleSleep() {
        guard !FlowMode.shared.on else { return } // Keep Everything Loaded: no idle sleeping
        for p in profiles where p.sleepAfter > 0 && p.id != visible && !StudioMode.shared.isVisibleOnScreen(.instagram(p.id)) && webViews[p.id] != nil {
            if Date().timeIntervalSince(lastShown[p.id] ?? .distantPast) > Double(p.sleepAfter * 60) { sleep(p.id) }
        }
    }

    // MARK: messages from the isolated-world script

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let wv = message.webView,
              let id = viewToProfile[ObjectIdentifier(wv)] else { return }
        if let n = body["unread"] as? Int { gotUnread(id, n) }
        if let d = body["wechat"] as? [String: Any] { weChatSaid(id, d, host: wv.url?.host) }
        if let n = body["notify"] as? [String: Any], let p = profiles.first(where: { $0.id == id }) {
            let title = (n["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let text = (n["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let lookingAtIt = id == visible && NSApp.isActive
            if !lookingAtIt, !(title.isEmpty && text.isEmpty) {
                lastRich[id] = Date()
                countNotice[id]?.cancel()
                let who = title.isEmpty ? p.siteName : title
                Notifier.shared.postSimple(title: who, body: text.isEmpty ? "New \(p.siteName) notification" : text,
                                           tag: "ign-\(id)-\(UUID().uuidString)", work: p.space == "work", network: p.site, profile: id,
                                           subtitle: profiles(site: p.site).count > 1 ? p.name : "", thread: "ig-\(id)-\(who)")
            }
        }
        if let d = body["download"] as? [String: Any], profiles.first(where: { $0.id == id })?.isFansly == true {
            FanslyDownloads.shared.enqueue(d)
        }
        if body["typed"] as? Bool == true { lastSend[id] = Date() }
        if body["sent"] as? Bool == true { InstagramPacing.shared.record(id) }
        if let text = body["held"] as? String, let thread = body["thread"] as? String {
            let wait = InstagramPacing.shared.nextSlot(id)
            held[id, default: []].append(HeldMessage(text: text, thread: thread, at: wait))
            schedule(id)
        }
    }

    /// quiet: the site's own "no notifications" is on, so only the number changes.
    private func gotUnread(_ id: UUID, _ siteSays: Int, quiet: Bool = false) {
        let old = unread[id] ?? 0
        var count = siteCount(id)
        count.report(siteSays)
        keep(count, id)
        let n = count.shown
        let lookingAtIt = id == visible && NSApp.isActive
        let justSent = Date().timeIntervalSince(lastSend[id] ?? .distantPast) < 10
        guard n > old, !quiet, !lookingAtIt, !justSent, let p = profiles.first(where: { $0.id == id }) else { return }
        // Wait a moment: if the site shows its own notification (with who and what), use that instead.
        countNotice[id]?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastRich[id] ?? .distantPast) > 6 else { return }
            Notifier.shared.postSimple(title: p.name, body: n == 1 ? "New \(p.siteName) message" : "\(n) unread \(p.siteName) messages",
                                       tag: "ig-\(id)", work: p.space == "work", network: p.site, profile: id)
        }
        countNotice[id] = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    // MARK: "Mark Everything as Read"

    private func siteCount(_ id: UUID) -> ClearedCount {
        siteCounts[id] ?? ClearedCount(cleared: (UserDefaults.standard.dictionary(forKey: Self.clearedKey) as? [String: Int])?[id.uuidString] ?? 0)
    }

    private func keep(_ count: ClearedCount, _ id: UUID) {
        let was = siteCount(id).cleared
        siteCounts[id] = count
        if unread[id] != count.shown { unread[id] = count.shown }
        if was != count.cleared { saveCleared(id, count.cleared) }
    }

    /// Kept over a restart, or the cleared number would be back when the page loads again.
    private func saveCleared(_ id: UUID, _ n: Int) {
        var all = UserDefaults.standard.dictionary(forKey: Self.clearedKey) as? [String: Int] ?? [:]
        all[id.uuidString] = n > 0 ? n : nil
        UserDefaults.standard.set(all, forKey: Self.clearedKey)
    }

    /// The page is being opened (again): see `ClearedCount`.
    func pageOpening(_ id: UUID) {
        var count = siteCount(id)
        count.pageOpening()
        siteCounts[id] = count
    }

    /// Takes the number away here. Nothing is pressed or read on the site. Returns how many accounts had one.
    @discardableResult
    func clearUnread(_ ids: [UUID]) -> Int {
        let mine = ids.filter { (unread[$0] ?? 0) > 0 }
        for id in mine {
            countNotice[id]?.cancel()
            var count = siteCount(id)
            count.clear()
            keep(count, id)
            Notifier.shared.clear(webAccount: id)
        }
        return mine.count
    }

    /// What a WeChat page says about itself (see `WeChatPolicy.pageJS`). WeChat ends web sign-ins by itself after a while,
    /// and then no message arrives here any more, so that is said out loud.
    private func weChatSaid(_ id: UUID, _ d: [String: Any], host: String?) {
        guard let i = profiles.firstIndex(where: { $0.id == id }), profiles[i].isWeChat, let signedIn = d["signedIn"] as? Bool else { return }
        if let error = d["error"] as? String { AppLog.write("wechat: couldn't read the unread count (\(error))") }
        if let n = d["unread"] as? Int { gotUnread(id, n, quiet: d["quiet"] as? Bool == true) }
        let was = profiles[i].signedIn == true
        guard was != signedIn || (signedIn && WeChatPolicy.isOwnHost(host) && profiles[i].webHost != host) else { return }
        profiles[i].signedIn = signedIn
        if signedIn, WeChatPolicy.isOwnHost(host) { profiles[i].webHost = host } // opens there next time, still signed in
        save()
        AppLog.write("wechat: an account is signed \(signedIn ? "in" : "out")")
        if signedIn, let web = webViews[id] { WeChatPage.shared.signedIn(web) }
        if was, !signedIn, !(id == visible && NSApp.isActive) {
            let p = profiles[i]
            Notifier.shared.postSimple(title: p.name, body: "WeChat signed you out. Open it and sign in again to get messages here.",
                                       tag: "wx-out-\(id)", work: p.space == "work", network: p.site, profile: id)
        }
    }

    /// A page in the background that gave up: nothing else would show that messages stopped. True when the person was told or sees it.
    func tellWeChatIsDown(_ web: WKWebView) -> Bool {
        guard let id = viewToProfile[ObjectIdentifier(web)], let p = profiles.first(where: { $0.id == id }), p.signedIn == true else { return false }
        if id == visible && NSApp.isActive { return true } // the card over the page says it
        Notifier.shared.postSimple(title: p.name, body: "WeChat isn't loading, so no messages arrive here. Frequency keeps trying.",
                                   tag: "wx-down-\(id)", work: p.space == "work", network: p.site, profile: id)
        return true
    }

    /// Tell the page whether the next Enter may go straight through (pacing allowance).
    func pushAllowance(_ id: UUID) {
        guard let wv = webViews[id] else { return }
        let allow = InstagramPacing.shared.canSendNow(id) && (held[id]?.isEmpty ?? true)
        wv.evaluateJavaScript("window.__fqAllow = \(allow);", in: nil, in: .world(name: "frequency"), completionHandler: nil)
    }

    private func schedule(_ id: UUID) {
        guard let next = held[id]?.first else { return }
        let delay = max(0, next.at.timeIntervalSinceNow)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.flush(id) }
    }

    /// False while a card covers the page (tunnel reconnecting, page didn't load): what is typed then would get lost.
    private func canTypeInto(_ id: UUID) -> Bool {
        guard let p = profiles.first(where: { $0.id == id }) else { return false }
        return accessState(for: p) == .ready && AccountPageLoads.shared.failed[id] == nil
    }

    /// Sends the oldest held message by typing it with real keystrokes (trusted input, like you typing).
    private func flush(_ id: UUID) {
        guard let list = held[id], let m = list.first, let wv = webViews[id] else { return }
        guard wv.window != nil, canTypeInto(id) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.flush(id) }
            return
        }
        let current = wv.url?.path ?? ""
        guard current == m.thread else {
            // You left that conversation — wait until you're back in it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.flush(id) }
            return
        }
        wv.evaluateJavaScript("window.__fqFocusComposer && window.__fqFocusComposer();", in: nil, in: .world(name: "frequency")) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, var list = self.held[id], let item = list.first,
                      let wv = self.webViews[id], let win = wv.window else { return }
                guard self.canTypeInto(id) else { // dropped in this very moment: it stays in line
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.flush(id) }
                    return
                }
                win.makeFirstResponder(wv)
                wv.insertText(item.text)
                if let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: win.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                               isARepeat: false, keyCode: 36),
                   let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: win.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                             isARepeat: false, keyCode: 36) {
                    wv.keyDown(with: down)
                    wv.keyUp(with: up)
                }
                InstagramPacing.shared.record(id)
                list.removeFirst()
                self.held[id] = list
                self.pushAllowance(id)
                self.schedule(id)
            }
        }
    }

    /// Stands in for the browser's notification feature (missing or silent in an app's web view): the
    /// site thinks notifications are allowed, and each one it shows is handed over as a DOM event.
    static let notificationShimJS = """
    (() => {
      const send = (title, opts) => {
        try {
          const o = opts || {};
          document.dispatchEvent(new CustomEvent('__fq_n', { detail: JSON.stringify({ title: String(title || ''), body: String(o.body || ''), tag: String(o.tag || '') }) }));
        } catch (e) {}
      };
      const native = (name) => () => 'function ' + name + '() { [native code] }';
      function Notification(title, opts) {
        send(title, opts);
        this.title = title; this.body = (opts && opts.body) || ''; this.tag = (opts && opts.tag) || '';
        this.onclick = null; this.onclose = null; this.onshow = null; this.onerror = null;
      }
      Notification.prototype.close = function () {};
      Notification.prototype.addEventListener = function () {};
      Notification.prototype.removeEventListener = function () {};
      Object.defineProperty(Notification, 'permission', { get: () => 'granted' });
      Notification.requestPermission = (cb) => { if (typeof cb === 'function') cb('granted'); return Promise.resolve('granted'); };
      Notification.maxActions = 0;
      Notification.toString = native('Notification');
      try { Object.defineProperty(window, 'Notification', { value: Notification, writable: true, configurable: true }); } catch (e) {}
      try {
        if (window.ServiceWorkerRegistration) {
          const show = function (title, opts) { send(title, opts); return Promise.resolve(); };
          show.toString = native('showNotification');
          ServiceWorkerRegistration.prototype.showNotification = show;
        }
      } catch (e) {}
    })();
    """

    /// Fansly: unread count from the title, plus memory savers that don't change what the site sees —
    /// videos don't preload or autoplay, and videos scrolled out of view are paused.
    static let leanWatcherJS = """
    (() => {
      const post = (m) => { try { window.webkit.messageHandlers.fq.postMessage(m); } catch (e) {} };
      let last = -1;
      const count = () => {
        const m = (document.title || '').match(/^\\((\\d+)\\)/);
        const n = m ? parseInt(m[1], 10) : 0;
        if (n !== last) { last = n; post({ unread: n }); }
      };
      const titleEl = document.querySelector('title');
      if (titleEl) {
        new MutationObserver(count).observe(titleEl, { subtree: true, childList: true, characterData: true });
      } else if (document.head) {
        new MutationObserver(count).observe(document.head, { subtree: true, childList: true });
      }
      setInterval(() => { if (!document.hidden) count(); }, 30000);
      document.addEventListener('visibilitychange', () => { if (!document.hidden) count(); });
      count();
      document.addEventListener('__fq_n', (e) => { try { const n = JSON.parse(e.detail || '{}'); post({ notify: n }); } catch (x) {} });
      document.addEventListener('__fq_dl', (e) => { try { const d = JSON.parse(e.detail || '{}'); if (d && Array.isArray(d.items)) post({ download: d }); } catch (x) {} });
      const io = new IntersectionObserver((es) => es.forEach((e) => { if (!e.isIntersecting && !e.target.paused) e.target.pause(); }));
      const tame = (v) => { if (v.__fq) return; v.__fq = 1; v.preload = 'none'; v.autoplay = false; v.removeAttribute('autoplay'); io.observe(v); };
      const scan = () => {
        const videos = document.getElementsByTagName('video');
        for (let i = 0; i < videos.length; i++) tame(videos[i]);
      };
      let scanTimer = 0;
      const scheduleScan = () => {
        if (scanTimer) return;
        scanTimer = setTimeout(() => { scanTimer = 0; scan(); }, 200);
      };
      new MutationObserver(scheduleScan).observe(document.documentElement, { subtree: true, childList: true });
      scan();
      document.addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.shiftKey) post({ typed: true }); }, true);
    })();
    """

    /// Runs in an isolated world: counts unread from the title/badge, and paces sends without ever
    /// blocking Enter — an over-limit message is taken out of the box and sent a few seconds later.
    static let watcherJS = """
    (() => {
      const post = (m) => { try { window.webkit.messageHandlers.fq.postMessage(m); } catch (e) {} };
      let last = -1;
      const count = () => {
        const t = document.title || '';
        const m = t.match(/^\\((\\d+)\\)/);
        let n = m ? parseInt(m[1], 10) : 0;
        if (n !== last) { last = n; post({ unread: n }); }
      };
      const titleEl = document.querySelector('title');
      if (titleEl) {
        new MutationObserver(count).observe(titleEl, { subtree: true, childList: true, characterData: true });
      } else if (document.head) {
        new MutationObserver(count).observe(document.head, { subtree: true, childList: true });
      }
      setInterval(() => { if (!document.hidden) count(); }, 30000);
      document.addEventListener('visibilitychange', () => { if (!document.hidden) count(); });
      count();
      document.addEventListener('__fq_n', (e) => { try { const n = JSON.parse(e.detail || '{}'); post({ notify: n }); } catch (x) {} });

      window.__fqAllow = true;
      const composer = () => document.querySelector('div[contenteditable="true"][role="textbox"], textarea[placeholder]');
      window.__fqFocusComposer = () => { const c = composer(); if (c) c.focus(); };
      document.addEventListener('keydown', (e) => {
        if (e.key !== 'Enter' || e.shiftKey || e.isComposing || !location.pathname.startsWith('/direct/t/')) return;
        const c = composer();
        if (!c || !(c === e.target || c.contains(e.target))) return;
        const text = (c.value !== undefined ? c.value : c.innerText || '').trim();
        if (!text) return;
        post({ typed: true });
        if (window.__fqAllow) { post({ sent: true }); return; }
        e.preventDefault(); e.stopImmediatePropagation();
        if (c.value !== undefined) { c.value = ''; } else { document.execCommand('selectAll', false, null); document.execCommand('delete', false, null); }
        post({ held: text, thread: location.pathname });
      }, true);
    })();
    """
}

/// Instagram limits (Settings → Safety): 1 message / 3 s per chat, 15 / min — already half of
/// Instagram's own thresholds. Mirrors the engine's limiter for the web profiles.
@MainActor
final class InstagramPacing {
    static let shared = InstagramPacing()
    private var sends: [UUID: [Date]] = [:]
    var enabled: Bool { UserDefaults.standard.object(forKey: "ig.pacing") as? Bool ?? true }

    func record(_ id: UUID) {
        let now = Date()
        var list = sends[id, default: []]
        list.append(now)
        sends[id] = list.filter { now.timeIntervalSince($0) < 60 }
    }

    func canSendNow(_ id: UUID) -> Bool { !enabled || nextSlot(id) <= Date() }

    func nextSlot(_ id: UUID) -> Date {
        let now = Date()
        let s = (sends[id] ?? []).filter { now.timeIntervalSince($0) < 60 }.sorted()
        var t = now
        if let last = s.last { t = max(t, last.addingTimeInterval(3)) }
        if s.count >= 15 { t = max(t, s[s.count - 15].addingTimeInterval(60)) }
        return t
    }
}

// MARK: - Views

struct InstagramPane: View {
    let profileID: UUID
    @State private var ig = InstagramProfiles.shared
    @State private var loads = AccountPageLoads.shared
    @State private var focus = PageFocus.shared

    var body: some View {
        let profile = ig.profiles.first { $0.id == profileID }
        VStack(spacing: 0) {
            AgentAccountBar(profileID: profileID, label: profile?.name ?? "this account")
            if profile == nil {   // removed while a window still showed it: nothing here may open its page again
                Text("This account was removed from Frequency").font(.app(15, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let p = profile {
                let access = ig.accessState(for: p)
                switch access {
                case .needsTunnelSelection:
                    TunnelPickerCard(profile: p, missing: false)
                case .tunnelMissing:
                    TunnelPickerCard(profile: p, missing: true)
                case .connecting(let name):
                    if ig.isLive(profileID) {
                        ZStack {
                            IGWebHost(profileID: profileID, focusToken: focus.token)
                                .overlay(alignment: .bottomTrailing) { HeldOverlay(profileID: profileID) }
                                .overlay(alignment: .bottomLeading) { if profile?.isFansly == true { FanslyDownloadsOverlay() } }
                            TunnelConnectingCard(profile: p, tunnelName: name)
                        }
                    } else {
                        TunnelConnectingCard(profile: p, tunnelName: name)
                    }
                case .confirmingAddress(let name, let failed):
                    AddressCheckCard(profile: p, tunnelName: name, failed: failed)
                case .tunnelError(let name, let message, let canRetry):
                    TunnelErrorCard(profile: p, tunnelName: name, message: message, canRetry: canRetry)
                case .duplicateIP(let name, let ip, let other, let otherID):
                    DuplicateIPCard(profile: p, tunnelName: name, ip: ip, otherAccount: other, otherID: otherID)
                case .needsSystemVPN:
                    VStack(spacing: 12) {
                        Image(systemName: "lock.shield").font(.app(40)).foregroundStyle(.secondary)
                        Text("Turn on your VPN to open \(p.name)").font(.app(15, weight: .semibold))
                        Text(p.isFansly ? "Fansly signs you out when your internet address changes, so Frequency only connects while your VPN is on. It opens by itself when the VPN connects."
                             : "This account only connects while your VPN is on, so your internet address doesn't change under it. It opens by itself when the VPN connects. To change that, right-click its tab.")
                            .font(.app(12)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onChange(of: VPNWatch.shared.up) { _, up in if up { ig.wake(profileID) } }
                case .ready, .stopped, .reconnecting:
                    let reconnectingName: String? = {
                        if case .reconnecting(let n) = access { return n }
                        return nil
                    }()
                    if ig.isLive(profileID), (access == .ready || reconnectingName != nil) {
                        ZStack {
                            IGWebHost(profileID: profileID, focusToken: focus.token)
                                .overlay(alignment: .bottomTrailing) { HeldOverlay(profileID: profileID) }
                                .overlay(alignment: .bottomLeading) { if profile?.isFansly == true { FanslyDownloadsOverlay() } }
                            if let reconnectingName {
                                TunnelReconnectingCard(profile: p, tunnelName: reconnectingName)
                            } else if let failure = loads.failed[profileID] {
                                PageLoadErrorCard(profile: p, message: failure.message)
                            } else if loads.slow.contains(profileID) {
                                PageSlowCard(profile: p)
                            }
                        }
                    } else if let reconnectingName {
                        TunnelReconnectingCard(profile: p, tunnelName: reconnectingName)
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "moon.zzz.fill").font(.app(40)).foregroundStyle(.secondary)
                            Text("\(p.name) is asleep").font(.app(15, weight: .semibold))
                            Text("Asleep profiles use no memory. Wake it to see messages.").font(.app(12)).foregroundStyle(.secondary)
                            Button("Wake") { ig.wake(profileID, userInitiated: true) }.buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .navigationTitle(Snooper.windowTitle(profile?.name ?? "Instagram"))
        .onAppear {
            // Opening a sleeping profile wakes it (it goes back to sleep by itself when idle).
            if !ig.isLive(profileID) { ig.wake(profileID) }
            ig.shown(profileID)
        }
        .onDisappear { ig.hidden(profileID) }
    }
}

struct IGWebHost: NSViewRepresentable {
    let profileID: UUID
    let focusToken: Int
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        PageMount.applyDarkSafeBackground(to: v)
        return v
    }
    func updateNSView(_ container: NSView, context: Context) {
        // Asleep or removed: drawing this view one last time must not open the page again.
        guard MainActor.assumeIsolated({ InstagramProfiles.shared.isLive(profileID) }) else { return }
        let wv = MainActor.assumeIsolated { InstagramProfiles.shared.webView(for: profileID) }
        PageMount.place(wv, in: container)
        if PageFocus.shared.isCurrent(PageFocus.key(for: .instagram(profileID)), token: focusToken) {
            (wv as? FrequencyWebView)?.focusInWindow()
        }
        MainActor.assumeIsolated { InstagramProfiles.shared.pushAllowance(profileID) }
    }
}

/// Over-limit messages wait here with the small clock, then go out by themselves.
struct HeldOverlay: View {
    let profileID: UUID
    @State private var ig = InstagramProfiles.shared
    var body: some View {
        if let list = ig.held[profileID], !list.isEmpty {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(list) { m in
                    HStack(spacing: 6) {
                        Text(m.text).font(.app(12)).lineLimit(1)
                        QueuedClock(until: Int64(m.at.timeIntervalSince1970 * 1000))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Networks.color("instagram").opacity(0.9), in: Capsule())
                    .foregroundStyle(.white)
                }
            }
            .padding(16)
            .allowsHitTesting(false)
        }
    }
}

struct InstagramSidebarSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Binding var dragging: String?
    var site = "instagram"
    @State private var ig = InstagramProfiles.shared
    @State private var renaming: UUID?
    @State private var newName = ""

    var body: some View {
        let list = ig.profiles(site: site)
        if !list.isEmpty {
          VStack(alignment: .leading, spacing: 2) {
            HStack {
                SidebarHeader(Networks.name(site))
                Spacer()
                Button { model.addWebAccount(site: site) } label: { Image(systemName: "plus").font(.app(11)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).padding(.trailing, 10).padding(.top, 10)
                    .help("Add another \(Networks.name(site)) account")
            }
            ForEach(list) { p in
                let selected = model.filter == .instagram(p.id)
                Button { model.filter = .instagram(p.id) } label: {
                    HStack(spacing: 8) {
                        NetworkBadge(network: p.site, size: 16).fixedSize()
                        Text(p.name).font(.app(13)).lineLimit(1).truncationMode(.tail).frame(minWidth: 0, alignment: .leading)
                        if p.space == "work" { Image(systemName: "briefcase.fill").font(.app(9)).foregroundStyle(selected ? .white : .secondary).fixedSize().help("Work") }
                        Spacer(minLength: 4)
                        if model.workMode && p.space != "work" { EmptyView() }
                        else if !ig.isLive(p.id) { Image(systemName: "moon.zzz.fill").font(.app(10)).foregroundStyle(selected ? .white : .secondary).fixedSize() }
                        else if let n = ig.unread[p.id], n > 0 {
                            Text("\(n)").font(.app(11, weight: .medium)).monospacedDigit().lineLimit(1).fixedSize().layoutPriority(1)
                                .foregroundStyle(selected ? .white : .secondary)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .foregroundStyle(selected ? .white : .primary)
                    .padding(.horizontal, CGFloat(10).z).padding(.vertical, CGFloat(6).z)
                    .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(ig.tabHelp(for: p))
                .reorderable("ig:\(p.id)", dragging: $dragging) { from, to in
                    if let f = UUID(uuidString: String(from.dropFirst(3))), let t = UUID(uuidString: String(to.dropFirst(3))) { ig.move(f, to: t) }
                }
                .contextMenu {
                    MarkAllReadItems(filter: .instagram(p.id), via: "sidebar_menu", everyApp: true)
                    Divider()
                    Button("Rename…") { renaming = p.id; newName = p.name }
                    Picker("Space", selection: Binding(get: { p.space }, set: { ig.setSpace(p.id, $0) })) {
                        Text("Personal").tag("personal")
                        Text("Work").tag("work")
                    }
                    Menu("Auto-sleep") {
                        Button("Stay live (notifications, more memory)") { ig.setSleepAfter(p.id, minutes: 0) }
                        Button("After 10 min in the background") { ig.setSleepAfter(p.id, minutes: 10) }
                        Button("After 15 min in the background") { ig.setSleepAfter(p.id, minutes: 15) }
                        Button("After 1 hour in the background") { ig.setSleepAfter(p.id, minutes: 60) }
                    }
                    if p.isWeChat { // background AI tasks can't open WeChat at all
                    } else if AgentActivity.shared.pauses[InstagramProfiles.lane(p.id)] == nil {
                        Button("Pause AI on This Account") {
                            AgentActivity.shared.pause(lane: InstagramProfiles.lane(p.id), label: p.name)
                            model.filter = .instagram(p.id)
                        }
                    } else {
                        Button("Let AI Use This Account Again") { AgentActivity.shared.resume(lane: InstagramProfiles.lane(p.id)) }
                    }
                    ProfileVPNMenu(profile: p)
                    Button(ig.isLive(p.id) ? "Sleep now" : "Wake") {
                        if ig.isLive(p.id) { ig.sleep(p.id, userRequested: true) }
                        else { ig.wake(p.id, userInitiated: true) }
                    }
                    if let id = model.sidebarTabID(for: .instagram(p.id)) {
                        Button("Move to Top Bar") { model.moveTabToTop(id) }
                    }
                    Button("Open in Separate Window") {
                        model.popoutFilter = .instagram(p.id)
                        openWindow(id: "tab-popout")
                        AppLog.write("window: tab opened separately")
                    }
                    Divider()
                    Button("Remove…", role: .destructive) { model.askToRemoveWebAccount(p.id) }
                }
            }
            .alert("Rename profile", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField(ig.nameHint(site: site), text: $newName)
                Button("Save") { if let id = renaming { ig.rename(id, to: newName) }; renaming = nil }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
          }
        }
    }
}


/// Blocks third-party analytics/ad trackers on Fansly (they cost memory and do nothing for you).
/// Only well-known tracker hosts — nothing the site needs to work.
@MainActor
final class LeanRules {
    static let shared = LeanRules()
    private(set) var list: WKContentRuleList?
    private init() {
        let hosts = ["google-analytics\\\\.com", "googletagmanager\\\\.com", "doubleclick\\\\.net", "googlesyndication\\\\.com",
                     "connect\\\\.facebook\\\\.net", "hotjar\\\\.com", "clarity\\\\.ms", "segment\\\\.io", "mixpanel\\\\.com",
                     "amplitude\\\\.com", "sentry\\\\.io", "tiktok\\\\.com/i18n/pixel", "analytics\\\\.twitter\\\\.com"]
        let rules = hosts.map { #"{"trigger":{"url-filter":"https?://([^/]+\\.)?\#($0)","load-type":["third-party"]},"action":{"type":"block"}}"# }
        let json = "[" + rules.joined(separator: ",") + "]"
        Task { @MainActor [weak self] in
            self?.list = try? await ContentRuleCache.load(baseIdentifier: "frequency-lean-v1", json: json)
        }
    }
}


/// Watches for a VPN tunnel (Proton's WireGuard shows up as a utun interface with an IPv4 address).
@MainActor
@Observable
final class VPNWatch {
    static let shared = VPNWatch()
    private(set) var up = VPNWatch.tunnelUp()
    private(set) var online = true
    @ObservationIgnored var onChange: ((Bool) -> Void)?
    @ObservationIgnored var onNetworkReturned: (() -> Void)?
    @ObservationIgnored private var hasFirstPath = false
    @ObservationIgnored private var lastInterfaces: [String] = []
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var wakeObserver: Any?

    private nonisolated(unsafe) static var pretended: Bool?
    /// Test app only: as if the Mac's VPN went on or off, until it is called with nil.
    func pretend(up state: Bool?) {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        Self.pretended = state
        let now = Self.tunnelUp()
        guard up != now else { return }
        up = now
        onChange?(now)
    }

    private init() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let v = self else { return }
                let now = VPNWatch.tunnelUp()
                if v.up != now { v.up = now; v.onChange?(now) }
                Task { _ = try? await AppModel.shared.core.call("network.changed") }
                MacAddressWatch.shared.networkChanged()
                PhoneLink.shared.networkChanged()
                v.onNetworkReturned?()
            }
        }
        monitor.pathUpdateHandler = { path in
            let now = VPNWatch.tunnelUp()
            let isOnline = path.status == .satisfied
            let ifaces = path.availableInterfaces.map(\.name)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let v = VPNWatch.shared
                    if !v.hasFirstPath {
                        v.hasFirstPath = true
                        v.up = now
                        v.online = isOnline
                        v.lastInterfaces = ifaces
                        return
                    }
                    let vpnChanged = v.up != now
                    let cameOnline = isOnline && !v.online
                    let ifacesChanged = v.lastInterfaces != ifaces
                    v.lastInterfaces = ifaces
                    v.online = isOnline
                    if vpnChanged {
                        v.up = now
                        v.onChange?(now)
                    }
                    if isOnline && (vpnChanged || cameOnline || ifacesChanged) {
                        Task { _ = try? await AppModel.shared.core.call("network.changed") }
                        MacAddressWatch.shared.networkChanged()
                        PhoneLink.shared.networkChanged()
                        v.onNetworkReturned?()
                    } else if isOnline {
                        MacAddressWatch.shared.lookAgainQuietly()
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "vpn-watch"))
    }

    nonisolated static func tunnelUp() -> Bool {
        if let pretended { return pretended }
        var ifs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifs) == 0, let first = ifs else { return false }
        defer { freeifaddrs(ifs) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let i = p {
            let name = String(cString: i.pointee.ifa_name)
            if (name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")),
               let a = i.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
               (i.pointee.ifa_flags & UInt32(IFF_UP)) != 0 { return true }
            p = i.pointee.ifa_next
        }
        return false
    }
}
