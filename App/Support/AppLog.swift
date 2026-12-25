import Foundation

/// One line per event in ~/Library/Logs/Frequency/app.log (for things that must never fail silently,
/// like the iPhone link). Small: trimmed to the last 2,000 lines on launch.
enum AppLog {
    private static let queue = DispatchQueue(label: "frequency.applog", qos: .utility)
    private nonisolated(unsafe) static var initialized = false
    private nonisolated(unsafe) static var logURL: URL!
    private nonisolated(unsafe) static var logPath = ""
    private nonisolated(unsafe) static var handle: FileHandle?
    private nonisolated(unsafe) static var openInode: UInt64 = 0
    private nonisolated(unsafe) static var openSize: UInt64 = 0
    private nonisolated(unsafe) static var isoFormatter: ISO8601DateFormatter?

    static func write(_ msg: String) {
        let now = Date()
        queue.async {
            append(msg, at: now)
        }
    }

    static func flush() {
        queue.sync {
            try? handle?.synchronize()
        }
    }

    private static func ensureInitialized() {
        guard !initialized else { return }
        initialized = true
        let dir = AppHome.logsURL(bundleID: AppHome.bundleID)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent("app.log")
        if let s = try? String(contentsOf: u, encoding: .utf8) {
            let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count > 2000 { try? lines.suffix(2000).joined(separator: "\n").write(to: u, atomically: true, encoding: .utf8) }
        }
        logURL = u
        logPath = u.path
        isoFormatter = ISO8601DateFormatter()
    }

    private static func reopenHandle() {
        try? handle?.close()
        handle = nil
        openInode = 0
        openSize = 0
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        guard let h = try? FileHandle(forWritingTo: logURL) else { return }
        do {
            try h.seekToEnd()
        } catch {
            try? h.close()
            return
        }
        var st = stat()
        if lstat(logPath, &st) == 0 {
            openInode = UInt64(st.st_ino)
            openSize = UInt64(st.st_size)
        }
        handle = h
    }

    private static func append(_ msg: String, at now: Date) {
        ensureInitialized()
        let formatter = isoFormatter ?? {
            let f = ISO8601DateFormatter()
            isoFormatter = f
            return f
        }()
        let line = formatter.string(from: now) + " " + msg + "\n"
        let data = Data(line.utf8)

        var st = stat()
        if handle == nil || lstat(logPath, &st) != 0 || UInt64(st.st_ino) != openInode || UInt64(st.st_size) < openSize {
            reopenHandle()
        }
        if let h = handle {
            do {
                try h.write(contentsOf: data)
                openSize += UInt64(data.count)
                return
            } catch {
                reopenHandle()
                if let h2 = handle {
                    try? h2.write(contentsOf: data)
                    openSize += UInt64(data.count)
                    return
                }
            }
        }
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}
