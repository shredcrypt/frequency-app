import Foundation
import os

/// One side's connection to the relay (Mac or iPhone). Both only connect *out*, so it works behind
/// any VPN or network. Every frame is end-to-end encrypted with RelayCrypto.
/// (From Signal Overlay, with its fixes: a fresh cache-free URLSession per connection — reusing one
/// kept every TLS handshake in memory, 1+ GB after a day — and backoff that only resets after a
/// connection stayed up a minute.)
@MainActor
final class RelayClient<Incoming: Codable, Outgoing: Codable> {
    enum Status: Equatable {
        case notConfigured
        case connecting
        case connected
        case offline(String)
    }

    let role: String                       // "mac" or "phone"
    private let sendDir: RelayCrypto.Direction
    private let recvDir: RelayCrypto.Direction
    private let log = Logger(subsystem: "local.frequency", category: "relay")

    private(set) var status: Status = .notConfigured { didSet { if status != oldValue { onStatus?(status) } } }
    /// How many of the other side are connected right now (relay presence hint).
    private(set) var peers = 0 { didSet { if peers != oldValue { onPeers?(peers) } } }

    var onFrame: ((Incoming) -> Void)?
    var onStatus: ((Status) -> Void)?
    var onPeers: ((Int) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var connectedAt: Date?
    private var crypto: RelayCrypto?
    private var url: URL?
    private var generation = 0
    private var reconnectDelay: TimeInterval = 1
    private var reconnectWork: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var lastPong = Date()

    init(role: String) {
        self.role = role
        sendDir = role == "mac" ? .macToPhone : .phoneToMac
        recvDir = role == "mac" ? .phoneToMac : .macToPhone
    }

    func configure(_ pairing: Link.Pairing?) {
        guard let pairing, let crypto = RelayCrypto(base64Key: pairing.key),
              var comps = URLComponents(string: pairing.relay.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            disconnect(); url = nil; status = .notConfigured; return
        }
        self.crypto = crypto
        comps.scheme = (comps.scheme == "http" || comps.scheme == "ws") ? "ws" : "wss"
        comps.path = "/ws"
        comps.queryItems = [URLQueryItem(name: "room", value: pairing.room), URLQueryItem(name: "role", value: role)]
        url = comps.url
        reconnectDelay = 1
        connect()
    }

    @discardableResult
    func send(_ frame: Outgoing) -> Bool {
        guard status == .connected, let t = task, let text = crypto?.seal(frame, direction: sendDir) else { return false }
        if text.utf8.count > 990_000 { log.error("frame too big for the relay, dropped"); return false }
        t.send(.string(text)) { _ in }
        return true
    }

    /// Reconnect now (app came to the foreground, network changed).
    func kick() {
        if case .connected = status, task != nil { return }
        reconnectWork?.cancel()
        reconnectDelay = 1
        connect()
    }

    /// Drop the connection and connect again now, even if it looks fine (after sleep, a dead socket can
    /// still look "connected" for a minute).
    func reconnectNow() {
        guard url != nil else { return }
        reconnectWork?.cancel()
        reconnectDelay = 1
        connect()
    }

    /// Close on purpose (app went to the background). Says so in `status`, so the next `kick()` really
    /// reconnects — before, the status stayed "connected" with no socket and the phone never came back.
    func pause() {
        disconnect()
        if url != nil { status = .offline("Paused in the background") }
    }

    func disconnect() {
        generation += 1
        reconnectWork?.cancel()
        pingTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        connectedAt = nil
        peers = 0
    }

    // MARK: internals

    private func connect() {
        guard let url else { return }
        disconnect()
        let gen = generation
        status = .connecting
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        self.session = session
        let t = session.webSocketTask(with: req)
        t.maximumMessageSize = 2_000_000
        task = t
        t.resume()
        lastPong = Date()
        receive(t, gen: gen)
        startPinging(gen: gen)
    }

    private func receive(_ t: URLSessionWebSocketTask, gen: Int) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .success(let message):
                    if case .string(let text) = message { self.handle(text) }
                    self.receive(t, gen: gen)
                case .failure(let error):
                    self.lost(error.localizedDescription, gen: gen)
                }
            }
        }
    }

    private struct Presence: Codable { let relay: String; let mac: Bool; let phones: Int }

    private func handle(_ text: String) {
        if status != .connected { status = .connected; connectedAt = Date() }
        if text == "pong" { lastPong = Date(); return }
        if let data = text.data(using: .utf8), let p = try? JSONDecoder().decode(Presence.self, from: data), p.relay == "presence" {
            peers = role == "mac" ? p.phones : (p.mac ? 1 : 0)
            return
        }
        guard let crypto else { return }
        switch crypto.open(text, as: Incoming.self, expecting: recvDir) {
        case .success(let frame): onFrame?(frame)
        case .failure(let why): log.error("rejected frame: \(String(describing: why), privacy: .public)")
        }
    }

    private func startPinging(gen: Int) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard let self, gen == self.generation, let t = self.task else { return }
                t.send(.string("ping")) { _ in } // answered by the relay without waking it
                if Date().timeIntervalSince(self.lastPong) > 70 {
                    self.lost("No answer from the relay", gen: gen)
                    return
                }
            }
        }
    }

    private func lost(_ reason: String, gen: Int) {
        guard gen == generation else { return }
        if let since = connectedAt, Date().timeIntervalSince(since) > 60 { reconnectDelay = 1 }
        disconnect()
        status = .offline(reason)
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 30)
        reconnectWork = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }
}
