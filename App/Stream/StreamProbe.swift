import AppKit

/// Developer-only test hook, off by default (`defaults write local.leanstream.app debugProbe -bool YES`).
/// Lets background tests drive the Stream tab without touching the screen: write a command to
/// `~/Library/Caches/local.leanstream.app/probe.cmd` (the test app uses its own Stream folder),
/// and read the StreamJSON answer from `probe.out`.
/// Frequency owns the app and the window, so this only drives the Stream pane.
@MainActor
final class StreamProbe {
    private var timer: Timer?
    private let dir = StreamPaths.caches
    private let main: StreamMainWindow

    init(main: StreamMainWindow) {
        self.main = main
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    deinit { timer?.invalidate() }

    private func write(_ any: Any) {
        let s: String
        if JSONSerialization.isValidJSONObject(any), let d = try? JSONSerialization.data(withJSONObject: any, options: [.sortedKeys, .prettyPrinted]) {
            s = String(decoding: d, as: UTF8.self)
        } else { s = "\(any)" }
        do {
            try s.write(to: dir.appendingPathComponent("probe.out"), atomically: true, encoding: .utf8)
        } catch {
            AppLog.write("stream: could not write the developer probe answer: \(error.localizedDescription)")
        }
    }

    private func tick() {
        let file = dir.appendingPathComponent("probe.cmd")
        guard let raw = try? String(contentsOf: file, encoding: .utf8) else { return }
        do { try FileManager.default.removeItem(at: file) } catch {
            AppLog.write("stream: could not clear the developer probe command: \(error.localizedDescription)")
        }
        let main = self.main
        let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cmd.split(separator: " ", maxSplits: 3).map(String.init)
        guard let verb = parts.first else { return }
        let arg = { (i: Int) in parts.count > i ? parts[i] : "" }
        let player = main.player

        switch verb {
        case "state":
            var s: StreamJSON = ["mode": "\(StreamAccount.shared.mode)", "addons": StreamAccount.shared.addons.map(\.name),
                           "library": StreamAccount.shared.libraryCount, "continueWatching": StreamAccount.shared.continueWatching.map(\.name),
                           "route": main.stack.map { "\($0.route)".prefix(80) }, "footprintMB": StreamMem.footprintMB(),
                           "status": StreamAccount.shared.status ?? ""]
            if let p = player { s["player"] = p.debugState }
            write(s)
        case "mem":
            write(["footprintMB": StreamMem.footprintMB()])
        case "addlib":
            // addlib <type> <id> <name…>
            StreamAccount.shared.setInLibrary(StreamMetaRef(id: arg(2), type: arg(1), name: parts.count > 3 ? parts[3] : arg(2), poster: nil, background: nil, shape: .poster), true)
            write("ok")
        case "usekey": StreamAccount.shared.debugUseKey(arg(1)); write("ok")
        case "guest": StreamAccount.shared.startGuest(); write("ok")
        case "signout": StreamAccount.shared.signOut(); write("ok")
        case "home": main.goRoot(.home); write("ok")
        case "library": main.goRoot(.library); write("ok")
        case "back": main.goBack(nil); write("ok")
        case "search": main.push(.search(parts.dropFirst().joined(separator: " "))); write("ok")
        case "detail":
            // detail <type> <id> [videoId]
            let ref = StreamMetaRef(id: arg(2), type: arg(1), name: arg(2), poster: nil, background: nil, shape: .poster)
            main.push(.detail(ref, focus: parts.count > 3 ? arg(3) : nil, openStreams: parts.count > 3)); write("ok")
        case "playurl":
            // playurl <url> [type:id[:videoId]]  — plays a direct link as if an add-on had offered it
            guard let u = URL(string: arg(1)) else { write("bad url"); return }
            let tid = arg(2).split(separator: "|").map(String.init)
            let type = tid.count > 0 ? tid[0] : "movie", id = tid.count > 1 ? tid[1] : "test:local", vid = tid.count > 2 ? tid[2] : id
            let stream = StreamItem(["url": u.absoluteString, "name": "Test", "title": u.lastPathComponent], addon: "Test")
            let ref = StreamMetaRef(id: id, type: type, name: "Test video", poster: nil, background: nil, shape: .poster)
            let start = StreamAccount.shared.item(id).flatMap { $0.videoId == vid ? $0.offset : nil } ?? 0
            main.push(.player(StreamPlayRequest(ref: ref, videoId: vid, video: nil, stream: stream, start: start, next: nil, fromSaved: false)))
            write("ok")
        case "pause": player?.togglePause(); write("ok")
        case "seek": player?.seek(to: Double(arg(1)) ?? 0); write("ok")
        case "sleep": player?.debugSleep(); write("ok")
        case "wake": player?.debugWake(); write("ok")
        case "sub": player?.debugSubtitle(Int(arg(1)) ?? -1); write("ok")
        case "set": player?.debugSet(arg(1), arg(2)); write("ok")
        case "videoframe": write(player?.debugVideoFrame(arg(1)) == true ? "ok" : "no frame")
        case "frame": player?.debugFrame(arg(1)); write("ok")
        case "snap":
            // Picture of the Stream pane's views (not the video surface) for checking layout.
            let v = main.view
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { write("no view"); return }
            v.cacheDisplay(in: v.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { write("no picture"); return }
            do { try png.write(to: URL(fileURLWithPath: arg(1))) } catch {
                AppLog.write("stream: could not save the developer snapshot: \(error.localizedDescription)")
            }
            write("ok")
        case "relieve":
            let before = StreamMem.footprintMB()
            let n = malloc_zone_pressure_relief(nil, 0)
            let m = malloc_zone_pressure_relief(malloc_default_zone(), 0)
            write(["released": n, "releasedDefault": m, "before": before, "after": StreamMem.footprintMB()])
        case "pressure": main.memoryPressure(); write("ok")
        case "close": main.hidden(); write("ok")
        case "reopen": main.shown(); write("ok")
        case "click":
            // click <x> <y> on the Stream pane (no real mouse involved)
            let v = main.view
            let pt = NSPoint(x: Double(arg(1)) ?? 0, y: Double(arg(2)) ?? 0)
            let hit = v.hitTest(pt)
            write("hit \(hit.map { String(describing: type(of: $0)) } ?? "nil")")
        default:
            write("unknown command")
        }
    }
}
