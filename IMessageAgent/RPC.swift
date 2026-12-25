import Foundation

/// JSON-lines RPC over stdin/stdout (mirror of core/internal/ipc). Requests come from the core;
/// the agent replies and emits events.
final class RPC {
    typealias Reply = (Any?, String?) -> Void
    var handler: ((String, [String: Any], @escaping Reply) -> Void)?
    private let out = FileHandle.standardOutput
    private let lock = NSLock()
    private var buffer = Data()

    func start() {
        let input = FileHandle.standardInput
        input.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self else { return }
            if chunk.isEmpty { exit(0) } // core went away
            self.buffer.append(chunk)
            while let nl = self.buffer.firstIndex(of: 0x0A) {
                let line = self.buffer[self.buffer.startIndex..<nl]
                self.buffer.removeSubrange(self.buffer.startIndex...nl)
                self.handle(Data(line))
            }
        }
    }

    private func handle(_ line: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let method = obj["method"] as? String else { return }
        let id = obj["id"] as? NSNumber ?? 0
        let params = obj["params"] as? [String: Any] ?? [:]
        handler?(method, params) { [weak self] result, error in
            var f: [String: Any] = ["id": id]
            if let error { f["error"] = error } else { f["result"] = result ?? NSNull() }
            self?.write(f)
        }
    }

    func emit(_ event: String, _ data: Any) {
        write(["event": event, "data": data])
    }

    private func write(_ obj: [String: Any]) {
        guard var d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        d.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        out.write(d)
    }
}
