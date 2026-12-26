import Foundation

/// An on-demand look at how much memory Frequency's WebKit processes are using.
/// Deliberately expensive: call this only from the memory panel, never while rendering a view.
/// It runs the system's own tools and reports only process sizes — never page addresses or titles.
enum BrowserMemory {
    /// WebKit processes that don't belong to one of our pages land here.
    static let otherKey = "__other"

    static func probe() async -> [String: Int] {
        let stores: [(id: String, uuid: String)] = await MainActor.run {
            BrowserModel.shared.tabs.map { tab in
                (id: tab.id, uuid: UserDefaults.standard.string(forKey: "browser.tab.\(tab.id).store") ?? "")
            }
        }
        let pids = await Task.detached(priority: .utility) { webKitPIDs() }.value
        guard !pids.isEmpty else { return [:] }

        let targetPIDs = Array(pids.prefix(40))
        let maxConcurrent = 6
        var result: [String: Int] = [:]
        // Probe processes with bounded parallelism (up to 6 at once) instead of serially.
        await withTaskGroup(of: (Int, String).self) { group in
            var next = 0
            func enqueue() {
                guard next < targetPIDs.count else { return }
                let pid = targetPIDs[next]
                next += 1
                group.addTask(priority: .utility) {
                    let mb = megabytes(footprint(pid))
                    guard mb > 0 else { return (0, "") }
                    return (mb, openFiles(pid))
                }
            }
            for _ in 0..<min(maxConcurrent, targetPIDs.count) { enqueue() }
            for await (mb, files) in group {
                enqueue()
                guard mb > 0 else { continue }
                var claimed = false
                for store in stores where !store.uuid.isEmpty {
                    if files.contains(store.uuid) {
                        result[store.id, default: 0] += mb
                        claimed = true
                    }
                }
                if !claimed { result[Self.otherKey, default: 0] += mb }
            }
        }
        AppLog.write("browser: memory check looked at \(targetPIDs.count) WebKit process(es)")
        return result
    }

    // MARK: system tools

    private static func webKitPIDs() -> [Int] {
        let lines = run("/bin/ps", ["-ax", "-o", "pid=,comm="]).split(separator: "\n")
        var pids: [Int] = []
        for line in lines {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " })
            guard let pid = parts.first.flatMap({ Int($0) }), let command = parts.last else { continue }
            let name = String(command)
            if name.contains("com.apple.WebKit.WebContent")
                || name.contains("com.apple.WebKit.GPU")
                || name.contains("com.apple.WebKit.Networking") {
                pids.append(pid)
            }
        }
        return pids
    }

    private static func footprint(_ pid: Int) -> String { run("/usr/bin/footprint", ["-p", String(pid)]) }
    private static func openFiles(_ pid: Int) -> String { run("/usr/sbin/lsof", ["-p", String(pid)]) }

    private static func run(_ executable: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static let sizeRegex = try! NSRegularExpression(pattern: #"([0-9]+(?:\.[0-9]+)?)\s*(GB|MB|KB|B)"#, options: [.caseInsensitive])

    /// footprint prints lines like "Footprint: 83.40 MB". Take the first size with a unit.
    private static func megabytes(_ text: String) -> Int {
        guard let match = sizeRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numberRange = Range(match.range(at: 1), in: text),
              let unitRange = Range(match.range(at: 2), in: text),
              let value = Double(text[numberRange]) else { return 0 }
        switch text[unitRange].uppercased() {
        case "GB": return Int(value * 1024)
        case "MB": return Int(value)
        case "KB": return Int(value / 1024)
        default: return Int(value / 1_048_576)
        }
    }
}
