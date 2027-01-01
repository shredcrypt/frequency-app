import AppKit
import Foundation
import Observation

/// Value types permitted inside a JSONL telemetry event.
enum TelemetryValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else {
            self = .string(try c.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        }
    }

    var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    var intValue: Int64? {
        switch self {
        case .int(let v): return v
        case .double(let v) where v.isFinite: return Int64(v.rounded())
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }
}

private struct DynamicTelemetryKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// One structured usage event stored as a single compact JSONL line.
struct TelemetryEvent: Codable, Equatable, Sendable {
    let ts: Int64
    let event: String
    let fields: [String: TelemetryValue]

    init(ts: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
         event: String,
         fields: [String: TelemetryValue] = [:]) {
        self.ts = ts
        self.event = event
        self.fields = fields
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicTelemetryKey.self)
        guard let tsKey = DynamicTelemetryKey(stringValue: "ts"),
              let eventKey = DynamicTelemetryKey(stringValue: "event") else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid telemetry key"))
        }
        ts = try container.decode(Int64.self, forKey: tsKey)
        event = try container.decode(String.self, forKey: eventKey)
        var parsed: [String: TelemetryValue] = [:]
        for key in container.allKeys where key.stringValue != "ts" && key.stringValue != "event" {
            if let v = try? container.decode(TelemetryValue.self, forKey: key) {
                parsed[key.stringValue] = v
            }
        }
        fields = parsed
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicTelemetryKey.self)
        if let tsKey = DynamicTelemetryKey(stringValue: "ts") {
            try container.encode(ts, forKey: tsKey)
        }
        if let eventKey = DynamicTelemetryKey(stringValue: "event") {
            try container.encode(event, forKey: eventKey)
        }
        for (k, v) in fields.sorted(by: { $0.key < $1.key }) {
            if let key = DynamicTelemetryKey(stringValue: k) {
                try container.encode(v, forKey: key)
            }
        }
    }
}

/// On-demand rollup computed from `usage-telemetry.jsonl` (only read when Settings opens).
struct TelemetrySummary: Equatable, Sendable {
    var totalEvents: Int = 0
    var aiDraftsReady: Int = 0
    var aiDraftsFailed: Int = 0
    var aiAcceptedCount: Int = 0
    var aiOutcomeCount: Int = 0
    var aiAcceptanceRate: Double?
    var medianAILatencyMs: Int?
    var splitSessions: Int = 0
    var topTabKind: String?
    var fileSizeBytes: Int64 = 0
    var fileURL: URL
}

/// Privacy-preserving extractors so telemetry never writes message text, drafts, names, or paths.
enum TelemetryPrivacy {
    private static let blockedKeys: Set<String> = [
        "body", "text", "draft", "drafted", "sent", "message", "password",
        "secret", "token", "cookie", "email", "sender", "title", "url", "address", "reason"
    ]

    /// Maps arbitrary AI failure text to a fixed privacy-safe code without persisting raw error bodies.
    static func classifyAIErrorCode(_ raw: String) -> String {
        let l = raw.lowercased()
        switch true {
        case l.contains("free-models-per-day") || l.contains("daily limit") || l.contains("per-day") || l.contains("quota"):
            return "daily_limit"
        case l.contains("429") || l.contains("rate limit") || l.contains("rate-limit") || l.contains("too many requests") || l.contains("busy") || l.contains("overloaded"):
            return "rate_limit"
        case l.contains("timeout") || l.contains("timed out") || l.contains("deadline"):
            return "timeout"
        case l.contains("empty reply") || l.contains("cut off"):
            return "empty_reply"
        case l.contains("401") || l.contains("403") || l.contains("key or access") || l.contains("openrouter key"):
            return "auth_error"
        case l.contains("404") || l.contains("no longer free") || l.contains("no endpoints") || l.contains("unavailable for free"):
            return "model_unavailable"
        case l.contains("http 5") || l.contains("500") || l.contains("502") || l.contains("503"):
            return "server_error"
        case l.contains("network") || l.contains("offline") || l.contains("connect") || l.contains("nsurlerror"):
            return "network_error"
        default:
            return "unknown"
        }
    }

    /// Extracts only the lowercase hostname from a URL or host string, stripping credentials, ports,
    /// `www.`, paths, queries, and fragments. Returns `""` on invalid or non-host input.
    static func hostOnly(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return "" }

        if let colon = trimmed.firstIndex(of: ":"), !trimmed.contains("://") {
            let beforeColon = trimmed[..<colon]
            let afterColon = trimmed[trimmed.index(after: colon)...]
            let portDigits = afterColon.prefix(while: \.isNumber)
            let charAfterPort = afterColon.dropFirst(portDigits.count).first
            let isHostPort = !portDigits.isEmpty && (charAfterPort == nil || charAfterPort == "/" || charAfterPort == "?" || charAfterPort == "#")
            if !isHostPort || beforeColon.contains("/") || beforeColon.contains("@") {
                return ""
            }
        }

        let candidate = trimmed.contains("://") ? trimmed : ("https://" + trimmed)

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return ""
        }

        let normalized = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        guard normalized.contains(".") || normalized == "localhost" else { return "" }
        return normalized
    }

    /// Computes normalized difference ratio from `0.0` (exact match) to `1.0` (completely rewritten),
    /// without persisting either string.
    static func editRatio(drafted: String, sent: String) -> Double {
        let a = drafted.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = sent.trimmingCharacters(in: .whitespacesAndNewlines)
        if a == b { return 0.0 }
        if a.isEmpty || b.isEmpty { return 1.0 }

        let aWords = normalizedWords(a)
        let bWords = normalizedWords(b)
        if !aWords.isEmpty && !bWords.isEmpty && Set(aWords).isDisjoint(with: Set(bWords)) {
            return 1.0
        }

        // Bound lengths so pathological pastes stay instant.
        let aChars = Array(a.prefix(500))
        let bChars = Array(b.prefix(500))
        let m = aChars.count
        let n = bChars.count
        if m == 0 || n == 0 { return 1.0 }

        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            let ac = aChars[i - 1]
            for j in 1...n {
                let cost = (ac == bChars[j - 1]) ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
            }
            swap(&prev, &curr)
        }
        let dist = prev[n]
        return min(1.0, max(0.0, Double(dist) / Double(max(m, n))))
    }

    static func sanitize(fields: [String: Any]) -> [String: TelemetryValue] {
        var out: [String: TelemetryValue] = [:]
        out.reserveCapacity(fields.count)
        for (rawKey, rawValue) in fields {
            let key = rawKey.lowercased()
            guard !blockedKeys.contains(key) else { continue }
            if let v = rawValue as? TelemetryValue {
                out[rawKey] = v
            } else if let b = rawValue as? Bool {
                out[rawKey] = .bool(b)
            } else if let i = rawValue as? Int {
                out[rawKey] = .int(Int64(i))
            } else if let i = rawValue as? Int64 {
                out[rawKey] = .int(i)
            } else if let n = rawValue as? NSNumber {
                // CFBoolean bridges as NSNumber as well; check typeID to preserve Bool.
                if CFGetTypeID(n) == CFBooleanGetTypeID() {
                    out[rawKey] = .bool(n.boolValue)
                } else {
                    let d = n.doubleValue
                    if d.rounded() == d && d >= Double(Int64.min / 2) && d <= Double(Int64.max / 2) {
                        out[rawKey] = .int(Int64(d))
                    } else if d.isFinite {
                        out[rawKey] = .double((d * 1000).rounded() / 1000)
                    }
                }
            } else if let d = rawValue as? Double, d.isFinite {
                out[rawKey] = .double((d * 1000).rounded() / 1000)
            } else if let s = rawValue as? String {
                let clean = (key == "host") ? hostOnly(s) : String(s.prefix(120))
                if !clean.isEmpty {
                    out[rawKey] = .string(clean)
                }
            }
        }
        return out
    }

    private static func normalizedWords(_ s: String) -> [String] {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

/// Serial-queue JSONL writer with automatic rotation and on-demand aggregation.
final class TelemetryStorage: @unchecked Sendable {
    let fileURL: URL
    let backupURL: URL
    let maxBytes: Int64
    private let queue = DispatchQueue(label: "local.frequency.telemetry", qos: .utility)
    private let generationLock = NSLock()
    private var generation: UInt64 = 0
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    init(fileURL: URL, maxBytes: Int64 = 15 * 1024 * 1024) {
        self.fileURL = fileURL
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        let backupName = ext.isEmpty ? "\(stem).prev" : "\(stem).prev.\(ext)"
        self.backupURL = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)
        self.maxBytes = maxBytes
    }

    private func currentGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        return generation
    }

    @discardableResult
    private func advanceGeneration() -> UInt64 {
        generationLock.lock()
        defer { generationLock.unlock() }
        generation &+= 1
        return generation
    }

    func append(events: [TelemetryEvent]) {
        guard !events.isEmpty else { return }
        var lines = Data()
        lines.reserveCapacity(events.count * 96)
        for event in events {
            if let encoded = try? encoder.encode(event) {
                lines.append(encoded)
                lines.append(0x0A)
            }
        }
        guard !lines.isEmpty else { return }
        let expectedGen = currentGeneration()
        queue.async { [self, fileURL, backupURL, maxBytes] in
            guard self.currentGeneration() == expectedGen else { return }
            Self.writeSync(data: lines, to: fileURL, backupURL: backupURL, maxBytes: maxBytes)
        }
    }

    func flushSync(events: [TelemetryEvent]) {
        if !events.isEmpty {
            var lines = Data()
            for event in events {
                if let encoded = try? encoder.encode(event) {
                    lines.append(encoded)
                    lines.append(0x0A)
                }
            }
            if !lines.isEmpty {
                let expectedGen = currentGeneration()
                queue.sync { [self, fileURL, backupURL, maxBytes] in
                    guard self.currentGeneration() == expectedGen else { return }
                    Self.writeSync(data: lines, to: fileURL, backupURL: backupURL, maxBytes: maxBytes)
                }
                return
            }
        }
        queue.sync {}
    }

    func clearSync() {
        _ = advanceGeneration()
        queue.sync { [fileURL, backupURL] in
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: backupURL)
        }
    }

    func clearAsync(completion: @escaping @Sendable () -> Void) {
        _ = advanceGeneration()
        queue.async { [fileURL, backupURL] in
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: backupURL)
            completion()
        }
    }

    func flushAndSummarize(events: [TelemetryEvent], completion: @escaping @Sendable (TelemetrySummary) -> Void) {
        var lines = Data()
        if !events.isEmpty {
            lines.reserveCapacity(events.count * 96)
            for event in events {
                if let encoded = try? encoder.encode(event) {
                    lines.append(encoded)
                    lines.append(0x0A)
                }
            }
        }
        let expectedGen = currentGeneration()
        queue.async { [self, fileURL, backupURL, maxBytes] in
            if !lines.isEmpty, self.currentGeneration() == expectedGen {
                Self.writeSync(data: lines, to: fileURL, backupURL: backupURL, maxBytes: maxBytes)
            }
            completion(Self.summarize(fileURL: fileURL))
        }
    }

    func loadSummarySync() -> TelemetrySummary {
        queue.sync { [fileURL] in
            Self.summarize(fileURL: fileURL)
        }
    }

    private static func writeSync(data: Data, to fileURL: URL, backupURL: URL, maxBytes: Int64) {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size + Int64(data.count) > maxBytes {
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: fileURL, to: backupURL)
        }

        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else {
            try? data.write(to: fileURL, options: .atomic)
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            AppLog.write("telemetry: append failed: \(error.localizedDescription)")
        }
    }

    static func summarize(fileURL: URL) -> TelemetrySummary {
        let fm = FileManager.default
        let size = ((try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty,
              let content = String(data: data, encoding: .utf8) else {
            return TelemetrySummary(fileSizeBytes: size, fileURL: fileURL)
        }
        var summary = summarize(jsonlString: content, fileURL: fileURL)
        summary.fileSizeBytes = size
        return summary
    }

    static func summarize(jsonlString: String, fileURL: URL) -> TelemetrySummary {
        var summary = TelemetrySummary(fileSizeBytes: Int64(jsonlString.utf8.count), fileURL: fileURL)
        let decoder = JSONDecoder()
        var latencies: [Int] = []
        var tabDwellByKind: [String: Int64] = [:]
        var tabCountByKind: [String: Int] = [:]

        for rawLine in jsonlString.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let ev = try? decoder.decode(TelemetryEvent.self, from: lineData) else { continue }
            summary.totalEvents += 1
            switch ev.event {
            case "ai_draft_ready":
                summary.aiDraftsReady += 1
                if let ms = ev.fields["latency_ms"]?.intValue, ms > 0 {
                    latencies.append(Int(ms))
                }
            case "ai_draft_failed":
                summary.aiDraftsFailed += 1
            case "ai_draft_outcome":
                summary.aiOutcomeCount += 1
                let outcome = ev.fields["outcome"]?.stringValue ?? ""
                if outcome == "sent_as_is" || outcome == "sent_edited" {
                    summary.aiAcceptedCount += 1
                }
            case "split_opened":
                summary.splitSessions += 1
            case "tab_switch":
                if let to = ev.fields["to"]?.stringValue, !to.isEmpty {
                    tabCountByKind[to, default: 0] += 1
                }
                if let from = ev.fields["from"]?.stringValue,
                   !from.isEmpty,
                   let dwell = ev.fields["dwell_ms"]?.intValue,
                   dwell > 0 {
                    tabDwellByKind[from, default: 0] += dwell
                }
            default:
                break
            }
        }

        if summary.aiOutcomeCount > 0 {
            summary.aiAcceptanceRate = Double(summary.aiAcceptedCount) / Double(summary.aiOutcomeCount)
        }
        if !latencies.isEmpty {
            latencies.sort()
            summary.medianAILatencyMs = latencies[latencies.count / 2]
        }
        if let topByDwell = tabDwellByKind.max(by: { $0.value < $1.value })?.key {
            summary.topTabKind = topByDwell
        } else if let topByCount = tabCountByKind.max(by: { $0.value < $1.value })?.key {
            summary.topTabKind = topByCount
        }
        return summary
    }
}

/// Zero-overhead, buffered local telemetry capturing how Frequency is used across sessions.
@MainActor
@Observable
final class UsageTelemetry {
    static let shared = UsageTelemetry()

    private static let enabledKey = "telemetry.enabled"
    private static let flushBatchSize = 20

    var enabled: Bool {
        didSet {
            guard oldValue != enabled else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            if !enabled {
                pending.removeAll(keepingCapacity: false)
                splitOpenedAt = nil
                lastTabEnteredAt = nil
            }
        }
    }

    var fileURL: URL { storage.fileURL }

    @ObservationIgnored private let storage: TelemetryStorage
    @ObservationIgnored private var pending: [TelemetryEvent] = []
    @ObservationIgnored private var lastTabKind: String?
    @ObservationIgnored private var lastTabEnteredAt: Date?
    @ObservationIgnored private var splitOpenedAt: Date?
    @ObservationIgnored private var splitPrimaryKind: String?
    @ObservationIgnored private var splitSecondaryKind: String?
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []

    private init() {
        // Off until the person turns it on. The file stays on this Mac either way: nothing sends it anywhere.
        enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        let url = AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("usage-telemetry.jsonl")
        storage = TelemetryStorage(fileURL: url)

        let nc = NotificationCenter.default
        lifecycleObservers.append(
            nc.addObserver(forName: NSApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        )
        lifecycleObservers.append(
            nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.finalizeOpenSessionMetrics()
                    self?.flushSync()
                }
            }
        )
    }

    func record(_ event: String, fields: [String: Any] = [:]) {
        guard enabled, !event.isEmpty else { return }
        let clean = TelemetryPrivacy.sanitize(fields: fields)
        pending.append(TelemetryEvent(event: event, fields: clean))
        if pending.count >= Self.flushBatchSize {
            flush()
        }
    }

    func noteTabSwitch(to kind: String, via: String) {
        guard enabled, !kind.isEmpty else { return }
        let now = Date()
        var fields: [String: Any] = ["to": kind, "via": via]
        if let prev = lastTabKind, prev != kind {
            fields["from"] = prev
            if let entered = lastTabEnteredAt {
                fields["dwell_ms"] = max(0, Int(now.timeIntervalSince(entered) * 1000))
            }
        } else if lastTabKind == kind {
            return
        }
        lastTabKind = kind
        lastTabEnteredAt = now
        record("tab_switch", fields: fields)
    }

    func noteSplitOpened(primary: String, secondary: String, via: String) {
        guard enabled else { return }
        splitOpenedAt = Date()
        splitPrimaryKind = primary
        splitSecondaryKind = secondary
        record("split_opened", fields: [
            "primary": primary,
            "secondary": secondary,
            "via": via,
        ])
    }

    func noteSplitClosed() {
        guard enabled else { return }
        var fields: [String: Any] = [:]
        if let p = splitPrimaryKind { fields["primary"] = p }
        if let s = splitSecondaryKind { fields["secondary"] = s }
        if let opened = splitOpenedAt {
            fields["duration_ms"] = max(0, Int(Date().timeIntervalSince(opened) * 1000))
        }
        splitOpenedAt = nil
        splitPrimaryKind = nil
        splitSecondaryKind = nil
        record("split_closed", fields: fields)
    }

    func noteSplitSwapped() {
        guard enabled else { return }
        swap(&splitPrimaryKind, &splitSecondaryKind)
        var fields: [String: Any] = [:]
        if let p = splitPrimaryKind { fields["primary"] = p }
        if let s = splitSecondaryKind { fields["secondary"] = s }
        record("split_swapped", fields: fields)
    }

    func noteSplitPrimaryChanged(primary: String, secondary: String) {
        guard enabled, splitOpenedAt != nil else { return }
        splitPrimaryKind = primary
        splitSecondaryKind = secondary
    }

    func noteAIDraftReady(network: String, model: String, latencyMs: Int, contextMsgs: Int, tone: String, feedbackCount: Int) {
        var fields: [String: Any] = [
            "network": network,
            "model": model,
            "latency_ms": max(0, latencyMs),
            "context_msgs": max(0, contextMsgs),
            "feedback_count": max(0, feedbackCount),
        ]
        if !tone.isEmpty { fields["tone"] = tone }
        record("ai_draft_ready", fields: fields)
    }

    func noteAIDraftFailed(network: String, reason: String, latencyMs: Int) {
        record("ai_draft_failed", fields: [
            "network": network,
            "error_code": TelemetryPrivacy.classifyAIErrorCode(reason),
            "latency_ms": max(0, latencyMs),
        ])
    }

    func noteAIDraftOutcome(network: String, outcome: String, model: String, editRatio: Double?, tone: String?, surface: String) {
        var fields: [String: Any] = [
            "network": network,
            "outcome": outcome,
            "model": model,
            "surface": surface,
        ]
        if let editRatio { fields["edit_ratio"] = editRatio }
        if let tone, !tone.isEmpty { fields["tone"] = tone }
        record("ai_draft_outcome", fields: fields)
    }

    func noteChatSend(network: String, usedSnippet: Bool, hadAttachment: Bool, inSplit: Bool) {
        record("chat_send", fields: [
            "network": network,
            "used_snippet": usedSnippet,
            "had_attachment": hadAttachment,
            "in_split": inSplit,
        ])
    }

    func noteAction(_ event: String, detail: String, extra: [String: Any] = [:]) {
        var fields = extra
        fields["detail"] = detail
        record(event, fields: fields)
    }

    func flush() {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        storage.append(events: batch)
    }

    func flushSync() {
        let batch = pending
        pending.removeAll(keepingCapacity: false)
        storage.flushSync(events: batch)
    }

    func loadSummary() async -> TelemetrySummary {
        let batch = pending
        pending.removeAll(keepingCapacity: false)
        let storage = self.storage
        return await withCheckedContinuation { continuation in
            storage.flushAndSummarize(events: batch) { summary in
                continuation.resume(returning: summary)
            }
        }
    }

    func clearAll() async {
        pending.removeAll(keepingCapacity: false)
        let storage = self.storage
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            storage.clearAsync {
                continuation.resume()
            }
        }
    }

    private func finalizeOpenSessionMetrics() {
        if splitOpenedAt != nil {
            noteSplitClosed()
        }
        if let prev = lastTabKind, let entered = lastTabEnteredAt {
            record("tab_dwell_end", fields: [
                "from": prev,
                "dwell_ms": max(0, Int(Date().timeIntervalSince(entered) * 1000)),
            ])
            lastTabEnteredAt = nil
        }
    }
}
