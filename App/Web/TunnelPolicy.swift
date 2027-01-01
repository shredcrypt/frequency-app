import Foundation

enum ProfileVPNMode: String, Codable, Equatable, Hashable {
    case off
    case system
    case dedicated
}

enum TunnelRunState: String, Codable, Equatable, Hashable {
    case stopped
    case connecting
    case connected
    case reconnecting
    case error
}

/// What is known about the Mac's own public address. Says nothing about whether a tunnel is up.
enum MacPublicIPStatus: Equatable {
    /// Never confirmed yet, being looked up.
    case checking
    case known(String)
    /// The network changed since `last` was confirmed, and the new answer isn't there yet (`failed`: after a few tries).
    case rechecking(last: String, failed: Bool)
    /// Never confirmed, and the lookup failed a few times. It goes on trying.
    case unavailable

    var afterNetworkChange: MacPublicIPStatus {
        switch self {
        case .known(let ip), .rechecking(let ip, _): return .rechecking(last: ip, failed: false)
        case .checking, .unavailable: return .checking
        }
    }

    /// A failed lookup never throws away an address that was confirmed before.
    var afterFailedLookup: MacPublicIPStatus {
        switch self {
        case .checking, .unavailable: return .unavailable
        case .known: return self
        case .rechecking(let ip, _): return .rechecking(last: ip, failed: true)
        }
    }

    var lastKnown: String? {
        switch self {
        case .known(let ip), .rechecking(let ip, _): return ip
        case .checking, .unavailable: return nil
        }
    }
}

struct SavedTunnel: Identifiable, Codable, Equatable, Hashable {
    let id: String
    var name: String
    var endpoint: String
    var hasIPv6: Bool
    var state: TunnelRunState
    var exitIP: String
    var country: String
    var error: String
    /// The tunnel came back on another address: the core lets nothing through until that one was compared and approved.
    var held = false
    var createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, endpoint
        case hasIPv6 = "has_ipv6"
        case state
        case exitIP = "exit_ip"
        case country, error, held
        case createdAt = "created_at"
    }

    init(id: String, name: String, endpoint: String = "", hasIPv6: Bool = false,
         state: TunnelRunState = .stopped, exitIP: String = "", country: String = "",
         error: String = "", held: Bool = false, createdAt: Int64 = 0) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.hasIPv6 = hasIPv6
        self.state = state
        self.exitIP = exitIP
        self.country = country
        self.error = error
        self.held = held
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? ""
        hasIPv6 = try c.decodeIfPresent(Bool.self, forKey: .hasIPv6) ?? false
        let rawState = try c.decodeIfPresent(String.self, forKey: .state) ?? "stopped"
        state = TunnelRunState(rawValue: rawState) ?? .stopped
        exitIP = try c.decodeIfPresent(String.self, forKey: .exitIP) ?? ""
        country = try c.decodeIfPresent(String.self, forKey: .country) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        held = try c.decodeIfPresent(Bool.self, forKey: .held) ?? false
        createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
    }

    var endpointHost: String {
        if endpoint.hasPrefix("["), let end = endpoint.firstIndex(of: "]") {
            return String(endpoint[endpoint.index(after: endpoint.startIndex)..<end])
        }
        if let colon = endpoint.lastIndex(of: ":") {
            return String(endpoint[..<colon])
        }
        return endpoint
    }
}

struct TunnelProfileRef: Equatable {
    var id: UUID
    var name: String
    var mode: ProfileVPNMode
    var tunnelID: String?
    /// The addresses this account opened pages on.
    var uses: [AddressUse] = []
}

/// An account was really opened on this address. Saved, because the site remembers it too: an account that is asleep
/// now, or whose tunnel has moved on, still counts as having been there.
struct AddressUse: Codable, Equatable {
    var ip: String
    var first: Date
    var last: Date

    static let remembered: TimeInterval = 30 * 24 * 3600

    static func noting(_ ip: String, in uses: [AddressUse], now: Date) -> [AddressUse] {
        var kept = uses.filter { now.timeIntervalSince($0.last) < remembered }
        if let i = kept.firstIndex(where: { $0.ip == ip }) { kept[i].last = now } else { kept.append(AddressUse(ip: ip, first: now, last: now)) }
        return kept
    }
}

/// An account that was removed. The site still remembers which addresses it used, so they stay taken for the same 30 days.
struct RemovedAccount: Codable, Equatable {
    var id: UUID
    var name: String
    var uses: [AddressUse]

    /// Never owns a tunnel; only its addresses count.
    var ref: TunnelProfileRef { TunnelProfileRef(id: id, name: "\(name) (removed)", mode: .dedicated, tunnelID: nil, uses: uses) }

    static func remembering(_ account: RemovedAccount?, in list: [RemovedAccount], now: Date) -> [RemovedAccount] {
        (list.filter { $0.id != account?.id } + [account].compactMap { $0 }).compactMap { a in
            let uses = a.uses.filter { now.timeIntervalSince($0.last) < AddressUse.remembered }
            return uses.isEmpty ? nil : RemovedAccount(id: a.id, name: a.name, uses: uses)
        }
    }
}

enum TunnelAccessState: Equatable {
    case ready
    case stopped(name: String)
    case needsSystemVPN
    case needsTunnelSelection
    case tunnelMissing
    case connecting(name: String)
    case reconnecting(name: String)
    /// The tunnel is up, but the Mac's own address isn't confirmed, so it can't be compared yet.
    case confirmingAddress(name: String, failed: Bool)
    case tunnelError(name: String, message: String, canRetry: Bool)
    case duplicateIP(name: String, ip: String, otherAccount: String, otherID: UUID?)
}

/// Pure VPN decision logic shared by the app and unit tests (no AppKit/core process dependencies).
enum TunnelPolicy {
    static func defaultVPNMode(forSite site: String) -> ProfileVPNMode {
        switch site {
        case "fansly": return .system
        case "wechat": return .off
        default: return .dedicated
        }
    }

    /// Fansly's downloads don't go through its page, and WeChat's page needs no address of its own: neither gets a tunnel.
    static func mayUseOwnTunnel(site: String) -> Bool { site != "fansly" && site != "wechat" }

    /// What "only with a VPN" means for this site.
    static func requiredVPNMode(forSite site: String) -> ProfileVPNMode { mayUseOwnTunnel(site: site) ? .dedicated : .system }

    static func migratedVPNMode(site: String, requireVPN: Bool, savedMode: ProfileVPNMode?) -> ProfileVPNMode {
        guard requireVPN else { return .off }
        // Fansly downloads use the Mac's own connection, so a tunnel of its own would not cover the whole account.
        if !mayUseOwnTunnel(site: site) { return .system }
        return savedMode ?? defaultVPNMode(forSite: site)
    }

    static func assignedOwner(of tunnelID: String, excluding profileID: UUID, profiles: [TunnelProfileRef]) -> String? {
        guard !tunnelID.isEmpty else { return nil }
        return profiles.first { $0.id != profileID && $0.mode == .dedicated && $0.tunnelID == tunnelID }?.name
    }

    static func sharedEndpointOwner(for tunnel: SavedTunnel, excluding profileID: UUID,
                                    tunnels: [SavedTunnel], profiles: [TunnelProfileRef]) -> String? {
        let host = tunnel.endpointHost
        guard !host.isEmpty else { return nil }
        for other in profiles where other.id != profileID && other.mode == .dedicated {
            guard let oid = other.tunnelID, oid != tunnel.id,
                  let ot = tunnels.first(where: { $0.id == oid }),
                  ot.endpointHost == host else { continue }
            return other.name
        }
        return nil
    }

    static func accessState(
        profileID: UUID,
        mode: ProfileVPNMode,
        tunnelID: String?,
        tunnels: [SavedTunnel],
        tunnelsLoaded: Bool = true,
        otherProfiles: [TunnelProfileRef],
        systemVPNUp: Bool,
        overriddenPeers: Set<UUID> = [],
        now: Date = Date(),
        macIPStatus: MacPublicIPStatus,
        pageOpen: Bool = false,
        hardeningError: String? = nil
    ) -> TunnelAccessState {
        switch mode {
        case .off:
            return .ready
        case .system:
            return systemVPNUp ? .ready : .needsSystemVPN
        case .dedicated:
            if let hardeningError, !hardeningError.isEmpty {
                let name = tunnels.first(where: { $0.id == tunnelID })?.name ?? "VPN"
                return .tunnelError(name: name, message: hardeningError, canRetry: false)
            }
            guard let tunnelID, !tunnelID.isEmpty else {
                return .needsTunnelSelection
            }
            guard let tunnel = tunnels.first(where: { $0.id == tunnelID }) else {
                return tunnelsLoaded ? .tunnelMissing : .connecting(name: "VPN")
            }
            switch tunnel.state {
            case .stopped:
                return .stopped(name: tunnel.name)
            case .connecting:
                return .connecting(name: tunnel.name)
            case .reconnecting:
                return .reconnecting(name: tunnel.name)
            case .error:
                let msg = tunnel.error.isEmpty ? "The VPN tunnel disconnected." : tunnel.error
                return .tunnelError(name: tunnel.name, message: msg, canRetry: true)
            case .connected:
                guard !ipv4(inReply: tunnel.exitIP).isEmpty else {
                    return .tunnelError(name: tunnel.name, message: "\(tunnel.name) is connected, but its IP address couldn't be read, so it isn't certain that it differs from your Mac's. Try again or pick another tunnel.", canRetry: true)
                }
                do {
                    if let macIP = macIPStatus.lastKnown, !macIP.isEmpty, tunnel.exitIP == macIP {
                        if let shared = otherProfiles.first(where: { $0.id != profileID && (($0.mode == .system && systemVPNUp) || $0.mode == .off) }) {
                            let label = shared.mode == .system ? "\(shared.name) (Mac's VPN)" : "\(shared.name) (Mac)"
                            return .duplicateIP(name: tunnel.name, ip: tunnel.exitIP, otherAccount: label, otherID: nil)
                        }
                        let label = systemVPNUp ? "your Mac's VPN" : "your Mac's connection"
                        return .duplicateIP(name: tunnel.name, ip: tunnel.exitIP, otherAccount: label, otherID: nil)
                    }
                    if let other = earlierUser(of: tunnel.exitIP, than: profileID, among: otherProfiles.filter { !overriddenPeers.contains($0.id) || $0.id == profileID }, now: now) {
                        return .duplicateIP(name: tunnel.name, ip: tunnel.exitIP, otherAccount: other.name, otherID: other.id)
                    }
                }
                // An open page has to wait until the new address was approved.
                if pageOpen && tunnel.held { return .reconnecting(name: tunnel.name) }
                switch macIPStatus {
                case .known: return .ready
                // It was compared when the page opened. The page stays; only a confirmed clash closes it.
                case .rechecking(_, let failed): return pageOpen ? .ready : .confirmingAddress(name: tunnel.name, failed: failed)
                case .checking: return .confirmingAddress(name: tunnel.name, failed: false)
                case .unavailable: return .confirmingAddress(name: tunnel.name, failed: true)
                }
            }
        }
    }

    /// Another account that was on this address before this one, awake or not. Whoever was there first keeps it.
    static func earlierUser(of ip: String, than profileID: UUID, among profiles: [TunnelProfileRef], now: Date) -> TunnelProfileRef? {
        func firstUse(_ p: TunnelProfileRef) -> Date? {
            p.uses.first { $0.ip == ip && now.timeIntervalSince($0.last) < AddressUse.remembered }?.first
        }
        let mine = profiles.first { $0.id == profileID }.flatMap(firstUse)
        return profiles.filter { $0.id != profileID }
            .compactMap { p in firstUse(p).map { (p, $0) } }
            .filter { other, since in
                guard let mine else { return true }
                return since < mine || (since == mine && other.id.uuidString < profileID.uuidString)
            }
            .min { $0.1 < $1.1 }?.0
    }

    /// The IPv4 address in a lookup's answer: either the bare address or Cloudflare's "ip=…" line. "" for anything else.
    static func ipv4(inReply text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let candidate = lines.first { $0.hasPrefix("ip=") }.map { String($0.dropFirst(3)) } ?? (lines.count == 1 ? lines[0] : "")
        let parts = candidate.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && UInt8($0) != nil }) else { return "" }
        return candidate
    }

    static func loadFailure(site: String, tunnel: String, code: Int) -> String {
        switch code {
        case NSURLErrorTimedOut:
            return "\(site) didn't answer through \(tunnel) in time. Try again, or pick another tunnel if it keeps happening."
        case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorSecureConnectionFailed:
            return "A secure connection to \(site) couldn't be made through \(tunnel), so nothing was loaded. Try again, or pick another tunnel."
        default:
            return "\(site) couldn't be reached through \(tunnel). Try again, or pick another tunnel if it keeps happening."
        }
    }

    /// Files in iCloud Drive are never moved or deleted.
    static func mayTrashOriginal(path: String, inICloud: Bool) -> Bool {
        !inICloud && !path.contains("/Library/Mobile Documents/")
    }

    static func parseConnectedSystemVPNs(scutilOutput: String) -> Set<String> {
        var result: Set<String> = []
        for rawLine in scutilOutput.split(separator: "\n") {
            let line = String(rawLine)
            guard line.range(of: "(Connected)", options: .caseInsensitive) != nil,
                  let firstQuote = line.firstIndex(of: "\""),
                  let lastQuote = line.lastIndex(of: "\""),
                  firstQuote < lastQuote else { continue }
            let name = String(line[line.index(after: firstQuote)..<lastQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { result.insert(name) }
        }
        return result
    }

    static func tunnelDisplayName(from fileURL: URL) -> String {
        let name = fileURL.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fileURL.lastPathComponent : name
    }

    static func extractConfFiles(from urls: [URL], isDirectory: (URL) -> Bool, listDir: (URL) -> [URL]) -> [URL] {
        var seen: Set<String> = []
        var found: [URL] = []
        func add(_ url: URL) {
            guard url.pathExtension.lowercased() == "conf" else { return }
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted { found.append(url) }
        }
        for url in urls {
            if isDirectory(url) {
                for item in listDir(url) where !isDirectory(item) {
                    add(item)
                }
            } else {
                add(url)
            }
        }
        return found.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func isAllowedOverride(allowedIP: String?, currentIP: String) -> Bool {
        !currentIP.isEmpty && allowedIP == currentIP
    }

    static func defaultImportDirectory(home: String = NSHomeDirectory(), exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        let wireguard = (home as NSString).appendingPathComponent("Downloads/WireGuard")
        if exists(wireguard) { return wireguard }
        return (home as NSString).appendingPathComponent("Downloads")
    }
}
