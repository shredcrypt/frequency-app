import Foundation

/// Knows the Mac's own public address, so an account's tunnel can be proven to be a different one.
///
/// This is kept apart from "is the tunnel up?": a lookup that fails or is still running says nothing about the
/// tunnel. A page that is already open stays open meanwhile, and only a confirmed clash closes it. Nothing new
/// opens, and nothing is sent, until the address is confirmed.
@MainActor
@Observable
final class MacAddressWatch {
    static let shared = MacAddressWatch()

    private(set) var status: MacPublicIPStatus = .checking

    /// False when no tunnel is running and no tab is waiting: then there is nothing to compare, so nothing is asked.
    @ObservationIgnored var isNeeded: () -> Bool = { false }
    /// Called after every confirmed answer; `changed` is false when it is the same confirmed address as before.
    @ObservationIgnored var onConfirmed: (_ changed: Bool) -> Void = { _ in }

    @ObservationIgnored private var lookup: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var waiters = 0
    @ObservationIgnored private var confirmedAt = Date.distantPast
    /// Nobody looks while nothing needs it, so an answer older than this is no proof any more.
    private static let freshFor: TimeInterval = 120
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// Test app only: answers instead of the internet ("" = the lookup failed).
    @ObservationIgnored private var testAnswer: (() -> String)?

    private static let pauses: [Double] = [2, 5, 10, 20, 30]
    /// Failed rounds before a card says the address couldn't be checked.
    private static let roundsBeforeSayingSo = 2

    private init() {}

    var isConfirmed: Bool {
        if case .known = status { return true }
        return false
    }

    /// One quiet look every 90 seconds while a tunnel runs, in case the Mac's VPN moved to another server.
    func start() {
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(90))
                guard let self else { return }
                if self.isNeeded() { self.look(restart: false) }
            }
        }
    }

    /// The network or the Mac's VPN changed: the last answer is no longer proof, and a running lookup may be about the old network.
    func networkChanged() {
        status = status.afterNetworkChange
        if isNeeded() || waiters > 0 { look(restart: true) }
    }

    /// Something about the network moved, but not enough to doubt the last answer.
    func lookAgainQuietly() {
        if isNeeded() { look(restart: false) } else { status = status.afterNetworkChange }
    }

    /// The person pressed Try Again: don't wait for the next pause to end.
    func tryNow() { look(restart: true) }

    /// Waits for a confirmed address. False when it didn't come in time (the lookup goes on while it is needed).
    func confirm(within seconds: TimeInterval) async -> Bool {
        if isConfirmed, Date().timeIntervalSince(confirmedAt) > Self.freshFor { status = status.afterNetworkChange }
        if isConfirmed { return true }
        waiters += 1
        defer { waiters -= 1 }
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !Task.isCancelled {
            if isConfirmed { return true }
            look(restart: false)
            try? await Task.sleep(for: .milliseconds(100))
        }
        return isConfirmed
    }

    private func look(restart: Bool) {
        if lookup != nil {
            guard restart else { return }
            lookup?.cancel()
        }
        generation &+= 1
        let mine = generation
        lookup = Task { @MainActor [weak self] in
            defer { if let self, self.generation == mine { self.lookup = nil } }
            var failedRounds = 0
            while !Task.isCancelled {
                let ip = await self?.ask() ?? ""
                guard let self, !Task.isCancelled, self.generation == mine else { return }
                if !ip.isEmpty {
                    let changed = self.status != .known(ip)
                    self.status = .known(ip)
                    self.confirmedAt = Date()
                    self.onConfirmed(changed)
                    return
                }
                failedRounds += 1
                if failedRounds == Self.roundsBeforeSayingSo {
                    self.status = self.status.afterFailedLookup
                    AppLog.write("vpn: couldn't check the Mac's own address yet, trying on")
                }
                guard self.isNeeded() || self.waiters > 0 else { return }
                try? await Task.sleep(for: .seconds(Self.pauses[min(failedRounds, Self.pauses.count) - 1]))
            }
        }
    }

    private func ask() async -> String {
        if let testAnswer { return testAnswer() }
        return await Self.directPublicIP()
    }

    /// Three places at once, on the Mac's own connection; the first good answer counts. All of them answer over IPv4,
    /// because the tunnels are compared by their IPv4 address.
    private nonisolated static func directPublicIP() async -> String {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 6
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: String.self) { group in
            for address in ["https://1.1.1.1/cdn-cgi/trace", "https://api.ipify.org", "https://ipv4.icanhazip.com"] {
                group.addTask {
                    guard let url = URL(string: address),
                          let (data, reply) = try? await session.data(from: url),
                          (reply as? HTTPURLResponse)?.statusCode == 200,
                          let text = String(data: data, encoding: .utf8) else { return "" }
                    return TunnelPolicy.ipv4(inReply: text)
                }
            }
            for await ip in group where !ip.isEmpty {
                group.cancelAll()
                return ip
            }
            return ""
        }
    }

    /// Test app only: from now on lookups get this answer. nil goes back to the internet.
    func testAnswer(_ answer: (() -> String)?) {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        testAnswer = answer
    }
}
