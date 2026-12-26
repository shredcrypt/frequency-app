import Foundation

/// Launches frequency-core and speaks JSON-lines RPC over its stdin/stdout.
/// There's no socket: only this process holds the pipe ends.
@MainActor
final class CoreClient {
    var onEvent: ((String, [String: Any]) -> Void)?
    /// Requests the core makes of the app (things only the app may do, like driving Messages).
    var onRequest: ((String, [String: Any]) async throws -> Any?)?
    var onReady: (() -> Void)?

    private var process: Process?
    private var stdin: FileHandle?
    private var stdout: FileHandle?
    private var launchGen: UInt64 = 0
    private let decodeQueue = DispatchQueue(label: "frequency.core.decode", qos: .userInitiated)
    private var nextID: Int64 = 0
    private var pending: [Int64: CheckedContinuation<Any?, Error>] = [:]
    private var restartDelay: TimeInterval = 0.5
    private var restartWork: DispatchWorkItem?
    private var stopped = false
    private var key: Data?
    private(set) var isReady = false

    static var helpersURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers") }
    static var dataDir: URL { AppHome.supportURL(bundleID: AppHome.bundleID) }
    static var databaseURL: URL { dataDir.appendingPathComponent("frequency.db") }
    static var liveCoreURL: URL { dataDir.appendingPathComponent("Update.noindex/frequency-core-live") }

    /// Prefers a live-reloaded frequency-core binary if it is newer than the bundled helper.
    private static func resolvedCoreURL() -> URL {
        let bundled = helpersURL.appendingPathComponent("frequency-core")
        let live = liveCoreURL
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: live.path),
           let liveDate = (try? fm.attributesOfItem(atPath: live.path)[.modificationDate]) as? Date,
           let bundledDate = (try? fm.attributesOfItem(atPath: bundled.path)[.modificationDate]) as? Date,
           liveDate > bundledDate {
            return live
        }
        return bundled
    }

    func start(key: Data) {
        stopped = false
        self.key = key
        if process == nil {
            launch()
        }
    }

    /// Swaps `frequency-core` in place and restarts only the background engine — Frequency stays open.
    func hotReload(from stagedURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.liveCoreURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = Self.liveCoreURL.deletingLastPathComponent().appendingPathComponent("frequency-core-live.tmp")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: stagedURL, to: tmp)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
        try? fm.removeItem(at: Self.liveCoreURL)
        try fm.moveItem(at: tmp, to: Self.liveCoreURL)
        AppLog.write("core: hot-reloading frequency-core without restarting Frequency")
        restartDelay = 0.2
        if let p = process {
            p.terminate()
        } else if !stopped {
            launch()
        }
    }

    private func launch() {
        guard !stopped, process == nil, let key else { return }
        restartWork?.cancel()
        restartWork = nil
        let p = Process()
        p.executableURL = Self.resolvedCoreURL()
        p.arguments = ["--data-dir", Self.dataDir.path]
        // The empty test app has no iMessage: it never reads your Messages history, and nothing
        // in it asks macOS for Contacts access.
        if AppHome.isTestApp(AppHome.bundleID) {
            p.arguments?.append("--no-imessage")
            AppLog.write("test app: started without iMessage")
        }
        let inPipe = Pipe(), outPipe = Pipe()
        let outHandle = outPipe.fileHandleForReading
        let inHandle = inPipe.fileHandleForWriting
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = Self.logHandle()
        launchGen &+= 1
        let gen = launchGen
        let decoder = LineDecoder()
        let queue = decodeQueue
        outHandle.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                return
            }
            // Offload framing and JSON decoding from MainActor, preserving FIFO arrival order via serial queues.
            queue.async {
                let batch = decoder.feed(chunk)
                guard !batch.objects.isEmpty else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.dispatch(batch.objects, generation: gen) } }
            }
        }
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in self?.terminated(status: proc.terminationStatus) }
        }
        do {
            try p.run()
        } catch {
            outHandle.readabilityHandler = nil
            try? outHandle.close()
            try? inHandle.close()
            NSLog("Frequency: core failed to launch: \(error)")
            scheduleRestart()
            return
        }
        process = p
        stdin = inHandle
        stdout = outHandle
        // Key handshake: first line on stdin.
        try? stdin?.write(contentsOf: (key.hex + "\n").data(using: .utf8)!)
    }

    private static func logHandle() -> FileHandle? {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/\(AppHome.logFolder(bundleID: AppHome.bundleID))")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("core.log")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: url)
        _ = try? h?.seekToEnd()
        return h
    }

    private func terminated(status: Int32) {
        launchGen &+= 1
        isReady = false
        stdout?.readabilityHandler = nil
        try? stdout?.close()
        stdout = nil
        try? stdin?.close()
        stdin = nil
        process = nil
        let stale = pending
        pending.removeAll()
        for (_, c) in stale { c.resume(throwing: CoreError.disconnected) }
        guard !stopped else { return }
        NSLog("Frequency: core exited with \(status); restarting")
        scheduleRestart()
    }

    private func scheduleRestart() {
        guard !stopped else { return }
        restartWork?.cancel()
        let d = restartDelay
        restartDelay = min(restartDelay * 2, 30)
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restartWork = nil
            self.launch()
        }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + d, execute: w)
    }

    func stop() {
        stopped = true
        launchGen &+= 1
        restartWork?.cancel()
        restartWork = nil
        isReady = false
        process?.terminationHandler = nil
        stdout?.readabilityHandler = nil
        try? stdout?.close()
        stdout = nil
        try? stdin?.close()
        stdin = nil
        process?.terminate()
        process = nil
        let stale = pending
        pending.removeAll()
        for (_, c) in stale { c.resume(throwing: CoreError.disconnected) }
    }

    private func dispatch(_ batch: [[String: Any]], generation: UInt64) {
        guard generation == launchGen else { return }
        for obj in batch {
            if let event = obj["event"] as? String {
                let data = obj["data"] as? [String: Any] ?? [:]
                if event == "ready" {
                    isReady = true
                    restartDelay = 0.5
                    onReady?()
                }
                onEvent?(event, data)
            } else if let method = obj["method"] as? String, let id = obj["id"] as? NSNumber {
                let params = obj["params"] as? [String: Any] ?? [:]
                Task { @MainActor in
                    var reply: [String: Any] = ["id": id]
                    do {
                        let r = try await self.onRequest?(method, params)
                        reply["result"] = r ?? NSNull()
                    } catch {
                        reply["error"] = "\(error)"
                    }
                    if var d = try? JSONSerialization.data(withJSONObject: reply) {
                        d.append(0x0A)
                        try? self.stdin?.write(contentsOf: d)
                    }
                }
            } else if let id = (obj["id"] as? NSNumber)?.int64Value, let c = pending.removeValue(forKey: id) {
                if let err = obj["error"] as? String {
                    c.resume(throwing: CoreError.remote(err))
                } else {
                    c.resume(returning: obj["result"])
                }
            }
        }
    }

    @discardableResult
    func call(_ method: String, _ params: [String: Any] = [:]) async throws -> Any? {
        if let practice = PracticeChats.handle(method, params) { return try practice.get() } // Frequency Test's made-up chats
        guard let stdin else { throw CoreError.disconnected }
        nextID += 1
        let id = nextID
        var d = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        d.append(0x0A)
        return try await withCheckedThrowingContinuation { c in
            pending[id] = c
            do {
                try stdin.write(contentsOf: d)
            } catch {
                if let removed = pending.removeValue(forKey: id) {
                    removed.resume(throwing: CoreError.disconnected)
                }
            }
        }
    }
}

private final class DecodedBatch: @unchecked Sendable {
    let objects: [[String: Any]]
    init(_ objects: [[String: Any]]) { self.objects = objects }
}

private final class LineDecoder: @unchecked Sendable {
    private var buffer = Data()

    func feed(_ chunk: Data) -> DecodedBatch {
        guard !chunk.isEmpty else { return DecodedBatch([]) }
        var data: Data
        if buffer.isEmpty {
            data = chunk
        } else {
            data = Data()
            swap(&data, &buffer)
            data.append(chunk)
        }
        var objects: [[String: Any]] = []
        var offset = data.startIndex
        while let nl = data[offset...].firstIndex(of: 0x0A) {
            let line = data[offset..<nl]
            offset = nl + 1
            guard !line.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            objects.append(obj)
        }
        if offset < data.endIndex {
            buffer = Data(data[offset...])
        }
        return DecodedBatch(objects)
    }
}

enum CoreError: LocalizedError {
    case disconnected
    case remote(String)
    var errorDescription: String? {
        switch self {
        case .disconnected: return "The Frequency engine is restarting."
        case .remote(let s): return s
        }
    }
}
