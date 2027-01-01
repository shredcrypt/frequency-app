import AppKit
import Foundation
import Network
import UniformTypeIdentifiers
import WebKit

struct TunnelProxy: Equatable {
    let port: UInt16
    let username: String
    let password: String
    let exitIP: String
    let country: String
}

struct TunnelError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// Manages built-in per-profile WireGuard tunnels backed by frequency-core and binds each isolated
/// profile's WKWebsiteDataStore strictly to its own authenticated loopback SOCKS5 proxy.
@MainActor
@Observable
final class TunnelManager {
    static let shared = TunnelManager()

    private(set) var tunnels: [SavedTunnel] = []
    private(set) var tunnelsLoaded = false
    private(set) var activeSystemVPNs: Set<String> = []
    var macIPStatus: MacPublicIPStatus { MacAddressWatch.shared.status }
    var hasLiveTunnels: Bool { !creds.isEmpty }
    /// "Open Anyway": these two accounts may share this address. Kept until one of them gets another tunnel or address.
    private(set) var duplicatePairOverrides: [String: String] = UserDefaults.standard.dictionary(forKey: "vpn.allowedPairs") as? [String: String] ?? [:] {
        didSet { if oldValue != duplicatePairOverrides { UserDefaults.standard.set(duplicatePairOverrides, forKey: "vpn.allowedPairs") } }
    }

    /// Ephemeral loopback proxy ports & random credentials — kept in memory only, never persisted or logged.
    @ObservationIgnored private var creds: [String: TunnelProxy] = [:]
    @ObservationIgnored private var leases: [String: Set<String>] = [:]
    @ObservationIgnored private var stopTimers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingStops: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var stopGen: [String: UInt64] = [:]
    @ObservationIgnored private var connectingTasks: [String: (gen: UInt64, task: Task<Result<TunnelProxy, TunnelError>, Never>)] = [:]
    @ObservationIgnored private static var loggedHardeningFailure = false
    private struct Held { weak var store: WKWebsiteDataStore? }
    /// Stores that carried pages over the Mac's own connection.
    @ObservationIgnored private var directStores: [UUID: Held] = [:]

    private init() {}

    func coreDidBecomeReady() {
        creds.removeAll()
        leases.removeAll()
        for t in stopTimers.values { t.cancel() }
        stopTimers.removeAll()
        for t in pendingStops.values { t.cancel() }
        pendingStops.removeAll()
        stopGen.removeAll()
        for t in connectingTasks.values { t.task.cancel() }
        connectingTasks.removeAll()
        tunnelsLoaded = false
        refreshSystemVPNs()
        let watch = MacAddressWatch.shared
        watch.isNeeded = { [weak self] in self?.hasLiveTunnels == true || InstagramProfiles.shared.needsMacAddress }
        watch.onConfirmed = { InstagramProfiles.shared.macAddressConfirmed(changed: $0) }
        watch.start()
        Task {
            for pause in [0, 1, 3, 10, 30] where !tunnelsLoaded {
                try? await Task.sleep(for: .seconds(pause))
                await refreshTunnels()
            }
            let known = Set(InstagramProfiles.shared.profileRefs().map(\.id.uuidString))
            duplicatePairOverrides = duplicatePairOverrides.filter { $0.key.split(separator: "|").allSatisfy { known.contains(String($0)) } }
            InstagramProfiles.shared.onCoreReady()
            watch.lookAgainQuietly()
        }
    }

    func refreshTunnels() async {
        do {
            let res = try await AppModel.shared.core.call("vpn.list")
            if let dict = res as? [String: Any],
               let rawList = dict["tunnels"],
               let decoded = Self.decodeJSON(rawList, as: [SavedTunnel].self) {
                tunnels = decoded
            } else {
                tunnels = []
            }
            tunnelsLoaded = true
        } catch {
            AppLog.write("vpn: couldn't read saved tunnels: \(error.localizedDescription)")
        }
    }

    func refreshSystemVPNs() {
        Task.detached(priority: .utility) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
            p.arguments = ["--nc", "list"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var out = ""
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                out = String(data: data, encoding: .utf8) ?? ""
            }
            let active = TunnelPolicy.parseConnectedSystemVPNs(scutilOutput: out)
            await MainActor.run {
                TunnelManager.shared.activeSystemVPNs = active
            }
        }
    }

    func allowDuplicate(profileID: UUID, otherID: UUID, ip: String) {
        guard !ip.isEmpty else { return }
        let key = Self.pairKey(profileID, otherID)
        duplicatePairOverrides[key] = ip
    }

    func clearDuplicateOverrides(for profileID: UUID) {
        let idStr = profileID.uuidString
        duplicatePairOverrides = duplicatePairOverrides.filter { !$0.key.contains(idStr) }
    }

    func overriddenPeers(for profileID: UUID, ip: String) -> Set<UUID> {
        guard !ip.isEmpty else { return [] }
        let idStr = profileID.uuidString
        var peers: Set<UUID> = []
        for (key, allowedIP) in duplicatePairOverrides where TunnelPolicy.isAllowedOverride(allowedIP: allowedIP, currentIP: ip) {
            let parts = key.split(separator: "|")
            guard parts.count == 2 else { continue }
            if String(parts[0]) == idStr, let other = UUID(uuidString: String(parts[1])) {
                peers.insert(other)
            } else if String(parts[1]) == idStr, let other = UUID(uuidString: String(parts[0])) {
                peers.insert(other)
            }
        }
        return peers
    }

    private func pruneOverridesForTunnelIPChange(tunnelID: String, previousIP: String?, newIP: String) {
        guard !newIP.isEmpty, previousIP != newIP else { return }
        for p in InstagramProfiles.shared.profiles where p.tunnelID == tunnelID {
            let pidStr = p.id.uuidString
            duplicatePairOverrides = duplicatePairOverrides.filter { !($0.key.contains(pidStr) && $0.value != newIP) }
        }
    }

    private static func pairKey(_ a: UUID, _ b: UUID) -> String {
        let s1 = a.uuidString, s2 = b.uuidString
        return s1 <= s2 ? "\(s1)|\(s2)" : "\(s2)|\(s1)"
    }

    func handleEvent(_ data: [String: Any]) {
        guard let status = Self.decodeJSON(data, as: SavedTunnel.self) else { return }
        let idx = tunnels.firstIndex(where: { $0.id == status.id })
        let previous = idx.map { tunnels[$0] }
        if let idx {
            tunnels[idx] = status
        } else {
            tunnels.append(status)
        }
        pruneOverridesForTunnelIPChange(tunnelID: status.id, previousIP: previous?.exitIP, newIP: status.exitIP)
        if status.state == .error || status.state == .stopped {
            creds.removeValue(forKey: status.id)
            if status.state == .error {
                leases.removeValue(forKey: status.id)
            }
            InstagramProfiles.shared.tunnelDropped(status.id, message: status.error, isError: status.state == .error)
        } else if status.state == .reconnecting {
            InstagramProfiles.shared.tunnelReconnecting(status.id)
        } else if status.state == .connected {
            let moved = previous.map { !$0.exitIP.isEmpty && !status.exitIP.isEmpty && $0.exitIP != status.exitIP } ?? false
            if moved || (status.held && previous?.held != true) {
                InstagramProfiles.shared.tunnelExitIPChanged(status.id)
            }
            InstagramProfiles.shared.enforceDuplicateIPProtection()
            InstagramProfiles.shared.resumeInterruptedPages()
        }
    }

    func importFiles(_ urls: [URL]) async -> (imported: [SavedTunnel], skipped: Int, errors: [String]) {
        let fm = FileManager.default
        let confURLs = confFiles(in: urls)
        guard !confURLs.isEmpty else {
            return ([], 0, ["No VPN files (.conf) were found there."])
        }

        var items: [[String: String]] = []
        var readErrors: [String] = []
        for url in confURLs {
            do {
                let attrs = try fm.attributesOfItem(atPath: url.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                if size <= 0 || size > 64 * 1024 {
                    readErrors.append("\(url.lastPathComponent): file is empty or too large.")
                    continue
                }
                let text = try String(contentsOf: url, encoding: .utf8)
                items.append(["name": TunnelPolicy.tunnelDisplayName(from: url), "config": text])
            } catch {
                readErrors.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        guard !items.isEmpty else {
            return ([], 0, readErrors)
        }

        do {
            let res = try await AppModel.shared.core.call("vpn.import", ["items": items])
            await refreshTunnels()
            guard let dict = res as? [String: Any] else {
                return ([], 0, readErrors)
            }
            struct ImportOutcomePayload: Decodable {
                let tunnel: SavedTunnel
                let already_existed: Bool
            }
            let outcomes = Self.decodeJSON(dict["items"], as: [ImportOutcomePayload].self) ?? []
            let serverErrors = (dict["errors"] as? [String]) ?? []
            let imported = outcomes.filter { !$0.already_existed }.map(\.tunnel)
            let skipped = outcomes.filter(\.already_existed).count
            let allErrors = readErrors + serverErrors
            AppLog.write("vpn: imported \(imported.count) tunnel(s), skipped \(skipped) duplicate(s), errors=\(allErrors.count)")
            return (imported, skipped, allErrors)
        } catch {
            AppLog.write("vpn: import failed: \(error.localizedDescription)")
            return ([], 0, readErrors + [error.localizedDescription])
        }
    }

    func deleteTunnel(_ id: String) async -> String? {
        stopTimers[id]?.cancel()
        stopTimers.removeValue(forKey: id)
        if let pending = pendingStops[id] { await pending.value }
        creds.removeValue(forKey: id)
        leases.removeValue(forKey: id)
        stopGen[id, default: 0] &+= 1
        do {
            _ = try await AppModel.shared.core.call("vpn.delete", ["id": id])
            InstagramProfiles.shared.tunnelDeleted(id)
            await refreshTunnels()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func acquire(tunnelID: String, lease: String) async -> Result<TunnelProxy, TunnelError> {
        stopTimers[tunnelID]?.cancel()
        stopTimers.removeValue(forKey: tunnelID)
        leases[tunnelID, default: []].insert(lease)

        // Every stop asked for so far has to be through, or it would end the start below.
        while let pending = pendingStops[tunnelID] { await pending.value }
        guard leases[tunnelID]?.contains(lease) == true else {
            return .failure(TunnelError(message: "The VPN tunnel was stopped before it finished connecting."))
        }

        if !AppModel.shared.core.isReady {
            for _ in 0..<60 where !AppModel.shared.core.isReady {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        // A tunnel that is coming back keeps its open page. Starting it anew would cut that page off from it.
        if creds[tunnelID] != nil, InstagramProfiles.shared.hasOpenPage(onTunnel: tunnelID) {
            let end = Date().addingTimeInterval(30)
            while tunnels.first(where: { $0.id == tunnelID })?.state == .reconnecting, Date() < end, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
            }
            if let t = tunnels.first(where: { $0.id == tunnelID }), t.state == .reconnecting || leases[tunnelID]?.contains(lease) != true {
                release(tunnelID: tunnelID, lease: lease)
                return .failure(TunnelError(message: t.error.isEmpty ? "\(t.name) is reconnecting. Try again in a moment." : t.error))
            }
        }

        if let existing = creds[tunnelID],
           tunnels.first(where: { $0.id == tunnelID })?.state == .connected {
            return .success(existing)
        }

        if let running = connectingTasks[tunnelID] {
            if running.gen == stopGen[tunnelID, default: 0] { return await running.task.value }
            // That start was stopped (you switched away and back). Let it end, then start again.
            _ = await running.task.value
            if let newer = connectingTasks[tunnelID] { return await newer.task.value }
        }
        let gen = stopGen[tunnelID, default: 0]

        if let idx = tunnels.firstIndex(where: { $0.id == tunnelID }) {
            tunnels[idx].state = .connecting
            tunnels[idx].error = ""
        }

        let task = Task<Result<TunnelProxy, TunnelError>, Never> { @MainActor in
            defer { if self.connectingTasks[tunnelID]?.gen == gen { self.connectingTasks.removeValue(forKey: tunnelID) } }
            let stopped = TunnelError(message: "The VPN tunnel was stopped before it finished connecting.")
            do {
                let raw = try await AppModel.shared.core.call("vpn.start", ["id": tunnelID])
                guard self.stopGen[tunnelID, default: 0] == gen else { return .failure(stopped) }
                guard let dict = raw as? [String: Any],
                      let status = Self.decodeJSON(dict, as: SavedTunnel.self),
                      let portNum = (dict["port"] as? NSNumber)?.intValue,
                      let port = UInt16(exactly: portNum), port > 0,
                      let username = dict["username"] as? String, !username.isEmpty,
                      let password = dict["password"] as? String, !password.isEmpty else {
                    let msg = "Tunnel started without valid local proxy settings."
                    self.markError(tunnelID, message: msg)
                    return .failure(TunnelError(message: msg))
                }
                let proxy = TunnelProxy(port: port, username: username, password: password,
                                        exitIP: status.exitIP, country: status.country)
                self.creds[tunnelID] = proxy
                let idx = self.tunnels.firstIndex(where: { $0.id == tunnelID })
                let previous = idx.map { self.tunnels[$0] }
                if let idx {
                    self.tunnels[idx] = status
                } else {
                    self.tunnels.append(status)
                }
                self.pruneOverridesForTunnelIPChange(tunnelID: tunnelID, previousIP: previous?.exitIP, newIP: status.exitIP)
                if self.leases[tunnelID]?.isEmpty ?? true {
                    self.stopNow(tunnelID)
                }
                return .success(proxy)
            } catch {
                // Stopped on purpose is not a failure of the tunnel, so it isn't marked as one.
                guard self.stopGen[tunnelID, default: 0] == gen else { return .failure(stopped) }
                let msg = error.localizedDescription
                self.creds.removeValue(forKey: tunnelID)
                self.markError(tunnelID, message: msg)
                return .failure(TunnelError(message: msg))
            }
        }
        connectingTasks[tunnelID] = (gen, task)
        return await task.value
    }

    func release(tunnelID: String, lease: String, immediate: Bool = false) {
        guard leases[tunnelID]?.remove(lease) != nil else { return }
        guard leases[tunnelID]?.isEmpty ?? true else { return }
        leases.removeValue(forKey: tunnelID)
        stopTimers[tunnelID]?.cancel()
        stopTimers.removeValue(forKey: tunnelID)
        if tunnels.first(where: { $0.id == tunnelID })?.state == .error {
            creds.removeValue(forKey: tunnelID)
            return
        }
        if immediate {
            stopNow(tunnelID)
        } else {
            scheduleStop(tunnelID)
        }
    }

    private func scheduleStop(_ tunnelID: String) {
        stopTimers[tunnelID]?.cancel()
        stopTimers[tunnelID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, self.leases[tunnelID]?.isEmpty ?? true else { return }
            self.stopTimers.removeValue(forKey: tunnelID)
            self.stopNow(tunnelID)
        }
    }

    private func stopNow(_ tunnelID: String) {
        creds.removeValue(forKey: tunnelID)
        if let idx = tunnels.firstIndex(where: { $0.id == tunnelID }) {
            tunnels[idx].state = .stopped
            tunnels[idx].exitIP = ""
            tunnels[idx].country = ""
            tunnels[idx].error = ""
        }
        stopGen[tunnelID, default: 0] &+= 1
        let gen = stopGen[tunnelID]!
        let prev = pendingStops[tunnelID]
        pendingStops[tunnelID] = Task { @MainActor [weak self] in
            if let prev { await prev.value }
            _ = try? await AppModel.shared.core.call("vpn.stop", ["id": tunnelID])
            guard let self, self.stopGen[tunnelID] == gen else { return }
            self.pendingStops.removeValue(forKey: tunnelID)
        }
    }

    func checkTunnel(_ id: String) async -> Result<(ip: String, country: String, latencyMS: Int), TunnelError> {
        do {
            let raw = try await AppModel.shared.core.call("vpn.check", ["id": id])
            guard let dict = raw as? [String: Any],
                  let status = Self.decodeJSON(dict, as: SavedTunnel.self) else {
                return .failure(TunnelError(message: "Couldn't read tunnel status."))
            }
            // The list itself is only changed by `handleEvent`, which also acts on a changed address.
            let latency = (dict["latency_ms"] as? NSNumber)?.intValue ?? 0
            return .success((status.exitIP, status.country, latency))
        } catch {
            return .failure(TunnelError(message: error.localizedDescription))
        }
    }

    /// Lets a tunnel that came back on another address carry traffic again. Only call it after that address was compared.
    func approve(_ id: String) async {
        guard let t = tunnels.first(where: { $0.id == id }), t.held, !t.exitIP.isEmpty else { return }
        do {
            _ = try await AppModel.shared.core.call("vpn.approve", ["id": id, "ip": t.exitIP])
            if let i = tunnels.firstIndex(where: { $0.id == id }), tunnels[i].exitIP == t.exitIP { tunnels[i].held = false }
        } catch {
            AppLog.write("vpn: \(t.name)'s new address wasn't let through: \(error.localizedDescription)")
        }
    }

    /// WebKit goes on using a store's open connections after it gets a proxy, even with `allowFailover` off. They only
    /// close with the store itself. So an account that was on the Mac's own connection waits here until everything
    /// that holds its old store (a page, a background task) is gone, before its tunnel gets a new one.
    func oldConnectionsClosed(_ id: UUID, within seconds: TimeInterval = 45) async -> Bool {
        guard directStores[id] != nil else { return true }
        let end = Date().addingTimeInterval(seconds)
        while stillDirect(id) {
            guard Date() < end, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(500)) // WebKit's network process closes them a moment later
        guard !stillDirect(id) else { return false }
        directStores[id] = nil
        return true
    }

    func stillDirect(_ id: UUID) -> Bool { directStores[id]?.store != nil }

    /// Configures `store.proxyConfigurations` for `profile`.
    /// Dedicated profiles are ALWAYS fail-closed: if no live tunnel proxy is available, a dead loopback
    /// proxy is attached and `false` is returned so WebKit can never fall back to the Mac's network.
    func applyProxy(for profile: IGProfile, to store: WKWebsiteDataStore) -> Bool {
        guard profile.usesDedicatedTunnel else {
            if !store.proxyConfigurations.isEmpty {
                store.proxyConfigurations = []
            }
            directStores[profile.id] = Held(store: store)
            return true
        }
        if directStores[profile.id] == nil,
           let tid = profile.tunnelID,
           let proxy = creds[tid],
           let nwPort = NWEndpoint.Port(rawValue: proxy.port),
           tunnels.first(where: { $0.id == tid })?.state == .connected {
            var cfg = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: nwPort))
            cfg.allowFailover = false
            cfg.applyCredential(username: proxy.username, password: proxy.password)
            store.proxyConfigurations = [cfg]
            return true
        }
        applyClosedProxy(to: store)
        AppLog.write("vpn: refused unproxied load for \(profile.name)")
        return false
    }

    func applyClosedProxy(to store: WKWebsiteDataStore) {
        var closed = ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: 1))
        closed.allowFailover = false
        closed.applyCredential(username: "closed", password: UUID().uuidString)
        store.proxyConfigurations = [closed]
    }

    static let requiredHardeningTogglePairs: [(setter: String, getter: String)] = [
        ("_setPeerConnectionEnabled:", "_peerConnectionEnabled"),
        ("_setDNSPrefetchingEnabled:", "_dnsPrefetchingEnabled"),
        ("_setEnumeratingAllNetworkInterfacesEnabled:", "_enumeratingAllNetworkInterfacesEnabled"),
    ]
    private static let webTransportFeatureKey = "WebTransportEnabled"
    private static let featuresSelector = NSSelectorFromString("_features")
    private static let setFeatureSelector = NSSelectorFromString("_setEnabled:forFeature:")
    private static let isFeatureSelector = NSSelectorFromString("_isEnabledForFeature:")
    enum LeakCheck { case safe, exposed, noAnswer }
    /// Test app only: answers for the next leak checks, instead of asking the page.
    static var testLeakChecks: [LeakCheck] = []
    private(set) static var runtimeHardeningVerified = false
    private(set) static var runtimeHardeningError: String?

    /// Looked up once per launch: what WebKit offers doesn't change while the app runs, and tabs ask on every draw.
    private static let webTransportFeature: NSObject? = {
        guard WKPreferences.responds(to: featuresSelector),
              let list = WKPreferences.perform(featuresSelector)?.takeUnretainedValue() as? [NSObject] else {
            return nil
        }
        return list.first { ($0.value(forKey: "key") as? String) == webTransportFeatureKey }
    }()
    private static let missingToggles: [String] = {
        let prefs = WKPreferences()
        var missing: [String] = []
        for pair in requiredHardeningTogglePairs {
            if !prefs.responds(to: NSSelectorFromString(pair.setter)) { missing.append(pair.setter) }
            if !prefs.responds(to: NSSelectorFromString(pair.getter)) { missing.append(pair.getter) }
        }
        if webTransportFeature == nil
            || !prefs.responds(to: setFeatureSelector)
            || !prefs.responds(to: isFeatureSelector) {
            missing.append(webTransportFeatureKey)
        }
        return missing
    }()

    /// Fails closed if any private WebKit leak-protection toggle or runtime probe is unavailable.
    static func webKitHardeningError() -> String? {
        if let runtimeHardeningError { return runtimeHardeningError }
        let missing = missingToggles
        guard !missing.isEmpty else { return nil }
        if !loggedHardeningFailure {
            loggedHardeningFailure = true
            AppLog.write("vpn: leak protection unavailable (missing: \(missing.joined(separator: ", ")))")
        }
        return "Frequency can't switch off the parts of web pages that could show your Mac's address on this macOS version, so accounts with their own VPN tunnel stay closed."
    }

    /// Hardens isolated-tunnel WebViews against UDP WebRTC STUN leaks, WebTransport UDP leaks, and local DNS prefetch leaks.
    /// Returns `false` if any required toggle is unavailable or fails to read back disabled (caller must refuse to load).
    static func hardenWebConfiguration(_ cfg: WKWebViewConfiguration, isolatedTunnel: Bool) -> Bool {
        guard isolatedTunnel else { return true }
        if runtimeHardeningError != nil { return false }
        let prefs = cfg.preferences
        typealias BoolSetter = @convention(c) (AnyObject, Selector, Bool) -> Void
        typealias BoolGetter = @convention(c) (AnyObject, Selector) -> Bool
        typealias FeatSetter = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        typealias FeatGetter = @convention(c) (AnyObject, Selector, AnyObject) -> Bool

        for pair in requiredHardeningTogglePairs {
            let sSel = NSSelectorFromString(pair.setter)
            let gSel = NSSelectorFromString(pair.getter)
            guard prefs.responds(to: sSel), prefs.responds(to: gSel) else {
                AppLog.write("vpn: refused isolated page load — missing hardening toggle \(pair.setter)")
                return false
            }
            let setFn = unsafeBitCast(prefs.method(for: sSel), to: BoolSetter.self)
            let getFn = unsafeBitCast(prefs.method(for: gSel), to: BoolGetter.self)
            setFn(prefs, sSel, false)
            if getFn(prefs, gSel) {
                AppLog.write("vpn: refused isolated page load — \(pair.getter) stayed enabled")
                return false
            }
        }

        guard let wtFeat = webTransportFeature,
              prefs.responds(to: setFeatureSelector),
              prefs.responds(to: isFeatureSelector) else {
            AppLog.write("vpn: refused isolated page load — missing WebTransport toggle")
            return false
        }
        let setFeat = unsafeBitCast(prefs.method(for: setFeatureSelector), to: FeatSetter.self)
        let getFeat = unsafeBitCast(prefs.method(for: isFeatureSelector), to: FeatGetter.self)
        setFeat(prefs, setFeatureSelector, false, wtFeat)
        if getFeat(prefs, isFeatureSelector, wtFeat) {
            AppLog.write("vpn: refused isolated page load — WebTransport stayed enabled")
            return false
        }
        return true
    }

    /// Asks the still empty page whether the switches really worked. Only a clear "no" closes all these accounts:
    /// a page that died before it answered says nothing about WebKit, so the caller tries again with a new one.
    static func verifyRuntimeIsolation(on webView: WKWebView) async -> LeakCheck {
        let probe = """
        typeof window.RTCPeerConnection === 'undefined'
          && typeof window.webkitRTCPeerConnection === 'undefined'
          && typeof window.WebTransport === 'undefined'
        """
        var answer: Bool?
        if AppHome.isTestApp(AppHome.bundleID), !testLeakChecks.isEmpty {
            switch testLeakChecks.removeFirst() {
            case .safe: answer = true
            case .exposed: answer = false
            case .noAnswer: answer = nil
            }
        } else {
            // In a world of its own: names that the site's own scripts define can't be mistaken for WebKit's.
            answer = (try? await webView.evaluateJavaScript(probe, in: nil, contentWorld: .world(name: "vpnLeakCheck"))) as? Bool
        }
        guard let safe = answer else {
            AppLog.write("vpn: a page stopped before its leak check answered, nothing was loaded")
            return .noAnswer
        }
        if safe {
            runtimeHardeningVerified = true
            return .safe
        }
        let msg = "Frequency can't switch off the parts of web pages that could show your Mac's address on this macOS version, so accounts with their own VPN tunnel stay closed."
        runtimeHardeningError = msg
        if !loggedHardeningFailure {
            loggedHardeningFailure = true
            AppLog.write("vpn: refused isolated load — runtime WebRTC/WebTransport check failed")
        }
        TunnelManager.shared.applyClosedProxy(to: webView.configuration.websiteDataStore)
        InstagramProfiles.shared.enforceDuplicateIPProtection()
        return .exposed
    }

    static func makeIsolatedRequest(url: URL, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: cachePolicy)
        req.assumesHTTP3Capable = false
        return req
    }

    func presentImportPanel(completion: @escaping ([SavedTunnel], Int, [String]) -> Void = { _, _, _ in }) {
        let panel = NSOpenPanel()
        panel.title = "Import VPN Files"
        panel.message = "Choose VPN (.conf) files or a folder containing them (for example Downloads/WireGuard)."
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if let confType = UTType(filenameExtension: "conf") {
            panel.allowedContentTypes = [confType]
        }
        panel.directoryURL = AppHome.isTestApp(AppHome.bundleID)
            ? AppHome.downloadsURL : URL(fileURLWithPath: TunnelPolicy.defaultImportDirectory())
        let finish: (NSApplication.ModalResponse) -> Void = { resp in
            guard resp == .OK, !panel.urls.isEmpty else { return }
            let urls = panel.urls
            Task { @MainActor in
                let result = await self.importFiles(urls)
                completion(result.imported, result.skipped, result.errors)
                if result.errors.isEmpty { self.offerToTrashOriginals(self.confFiles(in: urls)) }
            }
        }
        if let win = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: win, completionHandler: finish)
        } else {
            panel.begin(completionHandler: finish)
        }
    }

    private func confFiles(in urls: [URL]) -> [URL] {
        TunnelPolicy.extractConfFiles(
            from: urls,
            isDirectory: { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            },
            listDir: { dir in
                (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            }
        )
    }

    /// Frequency's copy is encrypted, but the files it came from still hold the keys for anyone who opens them.
    private func offerToTrashOriginals(_ files: [URL]) {
        let movable = files.filter {
            TunnelPolicy.mayTrashOriginal(path: $0.path, inICloud: FileManager.default.isUbiquitousItem(at: $0))
        }
        guard !files.isEmpty else { return }
        let one = files.count == 1
        let folder = files[0].deletingLastPathComponent().lastPathComponent
        let box = NSAlert()
        box.messageText = one ? "The original VPN file still holds its key" : "The original VPN files still hold their keys"
        let saved = "Frequency saved its own encrypted copy. \(one ? "The file" : "The \(files.count) files") in “\(folder)” can still be read by anyone who can open your files."
        guard movable.count == files.count else {
            box.informativeText = saved + " They are in iCloud Drive, so Frequency leaves them where they are."
            box.addButton(withTitle: "OK")
            box.runModal()
            return
        }
        box.informativeText = saved + " Keep \(one ? "it" : "them") if you also need \(one ? "it" : "them") for another VPN app."
        box.addButton(withTitle: one ? "Keep File" : "Keep Files")
        box.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        guard box.runModal() == .alertSecondButtonReturn else { return }
        var left: [String] = []
        for file in movable {
            do { try FileManager.default.trashItem(at: file, resultingItemURL: nil) } catch {
                left.append(file.lastPathComponent)
                AppLog.write("vpn: couldn't move an original VPN file to the Trash: \(error.localizedDescription)")
            }
        }
        AppLog.write("vpn: moved \(movable.count - left.count) original VPN file(s) to the Trash")
        AppModel.shared.notice = left.isEmpty ? (one ? "The original file is in the Trash." : "The \(movable.count) original files are in the Trash.")
            : "Couldn't move to the Trash: \(left.joined(separator: ", "))."
    }

    private func markError(_ id: String, message: String) {
        if let idx = tunnels.firstIndex(where: { $0.id == id }) {
            tunnels[idx].state = .error
            tunnels[idx].exitIP = ""
            tunnels[idx].country = ""
            tunnels[idx].error = message
        }
    }

    private static func decodeJSON<T: Decodable>(_ obj: Any, as type: T.Type) -> T? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
