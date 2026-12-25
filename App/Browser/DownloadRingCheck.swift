import AppKit
import Network
import SwiftUI
import WebKit

/// Test app only. `--check-download-ring <folder>`: a small server inside the app sends files slowly, a
/// page off screen downloads them the way a browser tab does, and the real Downloads button is
/// drawn while the ring moves. Nothing is left in Downloads.
@MainActor
enum DownloadRingCheck {
    private static var failures = 0

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-download-ring"),
              args.indices.contains(i + 1) else { return }
        Task { await run(URL(fileURLWithPath: args[i + 1])) }
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check download-ring: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        if !ok { failures += 1 }
    }

    /// `/sized` says how big it is, `/unsized` doesn't, `/broken` hangs up half way.
    private nonisolated static func serve(_ c: NWConnection) {
        c.start(queue: .global())
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let chunk = Data(repeating: 7, count: 200_000)
            let length = path == "/unsized" ? "" : "Content-Length: \(chunk.count * 10)\r\n"
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n" +
                "Content-Disposition: attachment; filename=\"frequency-ring-check\(path.dropFirst()).bin\"\r\n\(length)Connection: close\r\n\r\n"
            c.send(content: Data(head.utf8), completion: .idempotent)
            send(c, chunk, left: path == "/broken" ? 4 : 10)
        }
    }

    private nonisolated static func send(_ c: NWConnection, _ chunk: Data, left: Int) {
        guard left > 0 else {
            c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            return
        }
        c.send(content: chunk, completion: .contentProcessed { _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { send(c, chunk, left: left - 1) }
        })
    }

    private static func run(_ folder: URL) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let downloads = BrowserDownloads.shared
        guard let listener = try? NWListener(using: .tcp) else {
            check("server", false, "couldn't start")
            return await finish()
        }
        listener.newConnectionHandler = { serve($0) }
        listener.start(queue: .global())
        for _ in 0..<50 where (listener.port?.rawValue ?? 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
        let port = listener.port?.rawValue ?? 0

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        web.navigationDelegate = BrowserModel.shared

        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 60, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: BrowserDownloadsMenu().frame(width: 60, height: 40)
            .background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = host
        window.orderFront(nil)
        func shot(_ name: String) {
            host.layoutSubtreeIfNeeded()
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 160, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
            rep.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: rep)
            let ok = (try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("ring-\(name).png"))) != nil
            if !ok { check("picture_\(name)", false, "not saved") }
        }
        try? await Task.sleep(for: .milliseconds(300))
        shot("idle")
        check("idle_before", downloads.ring == .idle, "\(downloads.ring)")

        for kind in ["sized", "unsized", "broken"] {
            let before = Set(downloads.items.map(\.id))
            web.load(URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(kind)")!))
            var seen: [BrowserDownloadRing.Phase] = []
            var drawn = false
            for _ in 0..<150 {
                try? await Task.sleep(for: .milliseconds(100))
                let started = downloads.items.contains { !before.contains($0.id) }
                let phase = downloads.ring
                if started, seen.last != phase { seen.append(phase) }
                if !drawn, started {
                    var now = phase == .waiting && kind == "unsized"
                    if case .moving(let part) = phase, part >= 0.35 { now = true }
                    if now { try? await Task.sleep(for: .milliseconds(250)); shot(kind); drawn = true }
                }
                if started, downloads.activeCount == 0 { break }
            }
            try? await Task.sleep(for: .milliseconds(250))
            shot("\(kind)-end")
            let parts = seen.compactMap { if case .moving(let p) = $0 { return p } else { return nil } }
            let new = downloads.items.filter { !before.contains($0.id) }
            let detail = "steps=\(parts.map { Int($0 * 100) }) end=\(downloads.ring) text=\(new.first?.text ?? "none")"
            switch kind {
            case "sized":
                check("ring_fills", parts.count >= 4 && parts == parts.sorted() && downloads.ring == .done, detail)
                try? await Task.sleep(for: .seconds(5))
                check("tick_goes_away", downloads.ring == .idle, "\(downloads.ring)")
            case "unsized":
                check("goes_round_without_a_size", parts.isEmpty && seen.contains(.waiting) && downloads.ring == .done, detail)
            default:
                check("cut_off_shows_failed", downloads.ring == .failed, detail)
            }
            for item in new {
                if let file = item.destination, file.lastPathComponent.hasPrefix("frequency-ring-check") {
                    try? FileManager.default.removeItem(at: file)
                }
                downloads.dismiss(item.id)
            }
        }
        check("idle_after", downloads.activeCount == 0, "\(downloads.ring)")
        web.navigationDelegate = nil
        listener.cancel()
        window.close()
        await finish()
    }

    private static func finish() async {
        AppLog.write("check download-ring: done failures=\(failures)")
        AppLog.flush()
        try? await Task.sleep(for: .milliseconds(300))
        exit(0)
    }
}
