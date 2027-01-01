import AVFoundation
import AppKit
import Network
import SwiftUI
import WebKit

/// Test app only. `--check-instagram-save <folder> [public reel address]`: a small server inside the app is "Instagram",
/// with a page whose player is filled in the way Instagram's is, and the real Save Video code runs on it.
/// With an address, one public reel is also opened signed out, in a throwaway store, and saved for real.
/// Saved files are moved from Downloads into the folder. The folder needs three files first:
///   ffmpeg -f lavfi -i testsrc=s=720x1280:d=4 -f lavfi -i sine=d=4 -pix_fmt yuv420p whole.mp4
///   ffmpeg -f lavfi -i testsrc=s=1080x1920:d=4 -pix_fmt yuv420p picture.mp4
///   ffmpeg -f lavfi -i sine=d=4 sound.mp4
@MainActor
enum InstagramSaveCheck {
    private static var failures = 0

    static func runIfAsked() {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), let i = args.firstIndex(of: "--check-instagram-save"),
              args.indices.contains(i + 1) else { return }
        let real = args.indices.contains(i + 2) ? URL(string: args[i + 2]).flatMap { $0.scheme == "https" ? $0 : nil } : nil
        Task { await run(URL(fileURLWithPath: args[i + 1]), real) }
    }

    private static func check(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check instagram-save: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
        if !ok { failures += 1 }
    }

    private nonisolated static func page(_ path: String) -> String {
        let manifest = """
        <?xml version=\\"1.0\\"?><MPD mediaPresentationDuration=\\"PT4.0S\\"><Period><AdaptationSet><Representation bandwidth=\\"9\\" codecs=\\"avc1.640028\\" mimeType=\\"video/mp4\\" width=\\"1080\\" height=\\"1920\\"><BaseURL>ORIGIN/picture.mp4</BaseURL></Representation></AdaptationSet><AdaptationSet><Representation bandwidth=\\"9\\" codecs=\\"mp4a.40.2\\" mimeType=\\"audio/mp4\\"><BaseURL>ORIGIN/sound.mp4</BaseURL></Representation></AdaptationSet></Period></MPD>
        """
        let data: String
        switch path {
        case "/reel/WHOLE/": data = "{ hdSrc: ORIGIN + '/whole.mp4', manifest: null }"
        case "/reel/JOIN/": data = "{ hdSrc: ORIGIN + '/whole.mp4', manifest: \"\(manifest)\".replaceAll('ORIGIN', ORIGIN) }"
        case "/reel/SILENT/": data = "{ hdSrc: ORIGIN + '/picture.mp4' }"
        case "/reel/EXPIRED/": data = "{ hdSrc: ORIGIN + '/expired.mp4' }"
        case "/reel/SLOW/": data = "{ hdSrc: ORIGIN + '/slow.mp4' }"
        case "/reel/NOFILE/": data = "{}"
        default: return "<body><h1>No video here</h1></body>"
        }
        // The small one is another reel further down. The player's data sits a few levels above the <video>, as on Instagram.
        return """
        <body style="margin:0"><article><a href="/check.person/">check.person</a>
        <video id=v muted playsinline src="/whole.mp4" style="display:block;width:300px;height:400px"></video></article>
        <article><a href="/someone.else/">x</a><video id=w muted playsinline style="display:block;width:100px;height:100px"></video></article>
        <script>const ORIGIN = location.origin;
        const chain = (d) => ({ memoizedProps: {}, return: { memoizedProps: null, return: { memoizedProps: { implementations: [{ data: d }] }, return: null } } });
        document.getElementById('v')['__reactFiber$check'] = chain(\(data));
        document.getElementById('w')['__reactFiber$check'] = chain({ hdSrc: ORIGIN + '/wrong.mp4' });
        </script></body>
        """
    }

    private nonisolated static func serve(_ c: NWConnection, _ folder: URL) {
        c.start(queue: .global())
        c.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
            let path = String(decoding: data ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            func answer(_ code: String, _ kind: String, _ body: Data, length: Int? = nil, close: Bool = true) {
                let head = "HTTP/1.1 \(code)\r\nContent-Type: \(kind)\r\nContent-Length: \(length ?? body.count)\r\nConnection: close\r\n\r\n"
                c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in if close { c.cancel() } })
            }
            switch path {
            case "/whole.mp4", "/picture.mp4", "/sound.mp4":
                answer("200 OK", "video/mp4", (try? Data(contentsOf: folder.appendingPathComponent(String(path.dropFirst())))) ?? Data())
            case "/expired.mp4": answer("403 Forbidden", "text/plain", Data("URL signature expired".utf8))
            case "/slow.mp4": answer("200 OK", "video/mp4", Data(repeating: 7, count: 100_000), length: 10_000_000, close: false)
            default: answer("200 OK", "text/html; charset=utf-8", Data(page(path).utf8))
            }
        }
    }

    private static func tracks(_ file: URL) async -> String {
        let asset = AVURLAsset(url: file)
        let size = try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        let sounds = (try? await asset.loadTracks(withMediaType: .audio).count) ?? 0
        let seconds = (try? await asset.load(.duration).seconds) ?? 0
        return "\(Int(size?.width ?? 0))x\(Int(size?.height ?? 0)) sound=\(sounds) seconds=\(Int(seconds.rounded()))"
    }

    private static func leftovers() -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
            .filter { $0.hasPrefix("FrequencyInstagram-") }.count
    }

    private static func run(_ folder: URL, _ real: URL?) async {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
        let downloads = BrowserDownloads.shared, model = AppModel.shared
        guard let listener = try? NWListener(using: .tcp) else {
            check("server", false, "couldn't start")
            return await finish()
        }
        listener.newConnectionHandler = { serve($0, folder) }
        listener.start(queue: .global())
        for _ in 0..<50 where (listener.port?.rawValue ?? 0) == 0 { try? await Task.sleep(for: .milliseconds(50)) }
        let origin = "http://127.0.0.1:\(listener.port?.rawValue ?? 0)"
        InstagramSave.checkHost = "127.0.0.1"
        let before = leftovers()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = FrequencyWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: config)
        let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 1000, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = web
        window.orderFront(nil)

        func open(_ url: URL, ready: String) async -> Bool {
            web.load(URLRequest(url: url))
            for _ in 0..<80 {
                try? await Task.sleep(for: .milliseconds(250))
                if web.url?.path == url.path, (try? await web.evaluateJavaScript(ready)) as? Bool == true { return true }
            }
            return false
        }
        /// Presses save and waits for the download to end. nil: it never became a download.
        func save(_ at: CGPoint? = nil, until: (BrowserDownloadItem) -> Bool = { $0.state != .downloading }) async -> BrowserDownloadItem? {
            let old = Set(downloads.items.map(\.id))
            model.notice = nil
            InstagramSave.shared.save(from: web, at: at)
            for _ in 0..<600 {
                try? await Task.sleep(for: .milliseconds(100))
                if let item = downloads.items.first(where: { !old.contains($0.id) }) { if until(item) { return item } } else if model.notice != nil { return nil }
            }
            return downloads.items.first { !old.contains($0.id) }
        }
        func keep(_ item: BrowserDownloadItem?, as name: String) async -> String {
            guard let item, let file = item.destination, item.state == .done else { return "state=\(item.map { "\($0.state)" } ?? "none") notice=\(model.notice ?? "none")" }
            let to = folder.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: to)
            try? FileManager.default.moveItem(at: file, to: to)
            downloads.dismiss(item.id)
            return await "\(file.lastPathComponent) \(tracks(to))"
        }
        let loaded = "!!document.getElementById('v') && document.getElementById('v').readyState > 0"

        check("page_opens", await open(URL(string: origin + "/reel/WHOLE/")!, ready: loaded), origin)
        // A page that keeps a key makes WebKit use its Keychain entry: it must work, and never ask for the Mac password.
        let kept = try? await web.callAsyncJavaScript("""
            const key = await crypto.subtle.generateKey({ name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
            const db = await new Promise((ok, no) => { const r = indexedDB.open('k', 1); r.onupgradeneeded = () => r.result.createObjectStore('s'); r.onsuccess = () => ok(r.result); r.onerror = () => no(r.error); });
            await new Promise((ok, no) => { const t = db.transaction('s', 'readwrite'); t.objectStore('s').put(key, 1); t.oncomplete = ok; t.onerror = t.onabort = () => no(t.error); });
            const back = await new Promise((ok, no) => { const r = db.transaction('s').objectStore('s').get(1); r.onsuccess = () => ok(r.result); r.onerror = () => no(r.error); });
            return back ? back.type : 'nothing';
            """, in: nil, contentWorld: .page)
        check("page_keeps_a_key_without_asking", kept as? String == "secret", "\(kept ?? "failed")")
        var got = await keep(await save(), as: "saved-whole.mp4")
        check("saves_the_ready_file", got == "check.person WHOLE.mp4 720x1280 sound=1 seconds=4", got)
        got = await keep(await save(CGPoint(x: 0.1, y: 0.2)), as: "saved-pointer.mp4")
        check("saves_the_one_under_the_pointer", got == "check.person WHOLE.mp4 720x1280 sound=1 seconds=4", got)
        _ = await save(CGPoint(x: 0.9, y: 0.9))
        check("pointer_beside_the_video_says_so", model.notice?.contains("under the pointer") == true, model.notice ?? "none")

        _ = await open(URL(string: origin + "/reel/JOIN/")!, ready: loaded)
        got = await keep(await save(), as: "saved-joined.mp4")
        check("joins_picture_and_sound", got == "check.person JOIN.mp4 1080x1920 sound=1 seconds=4", got)

        _ = await open(URL(string: origin + "/reel/SILENT/")!, ready: loaded)
        var item = await save()
        try? await Task.sleep(for: .milliseconds(300))
        let said = model.notice
        got = await keep(item, as: "saved-silent.mp4")
        check("silent_video_says_so", got.hasSuffix("sound=0 seconds=4") && said?.contains("no sound") == true, "\(got) \(said ?? "none")")

        _ = await open(URL(string: origin + "/reel/EXPIRED/")!, ready: loaded)
        item = await save()
        check("old_link_says_reload", item?.state == .failed && model.notice?.contains("Reload the page") == true, "\(item.map { "\($0.state)" } ?? "none") \(model.notice ?? "none")")
        if let item { downloads.dismiss(item.id) }

        _ = await open(URL(string: origin + "/reel/SLOW/")!, ready: loaded)
        item = await save { $0.received > 0 }
        if let item { downloads.stop(item.id) }
        try? await Task.sleep(for: .milliseconds(500))
        let state = downloads.items.first { $0.id == item?.id }?.state
        check("stop_works", state == .stopped && downloads.activeCount == 0 && model.notice == nil, "\(state.map { "\($0)" } ?? "none") \(item?.received ?? 0) bytes")
        if let item { downloads.dismiss(item.id) }

        _ = await open(URL(string: origin + "/reel/NOFILE/")!, ready: loaded)
        item = await save()
        // The player's own data is empty, so the address the <video> itself plays is used.
        got = await keep(item, as: "saved-direct.mp4")
        check("uses_the_playing_address", got == "check.person NOFILE.mp4 720x1280 sound=1 seconds=4", got)

        _ = await open(URL(string: origin + "/nothing/")!, ready: "document.readyState === 'complete'")
        item = await save()
        check("no_video_says_so", item == nil && model.notice?.contains("No video is open here") == true, model.notice ?? "none")
        check("temporary_files_gone", leftovers() == before, "\(leftovers()) left, \(before) before")

        await picture(folder, origin)
        if let real {
            InstagramSave.checkHost = nil
            check("real_page_opens", await open(real, ready: "[...document.querySelectorAll('video')].some((v) => v.readyState > 0)"), web.url?.path ?? "none")
            try? await Task.sleep(for: .seconds(1))
            got = await keep(await save(), as: "saved-real.mp4")
            check("real_reel_saved", got.contains("x") && got.contains("seconds=") && !got.contains("state=") && !got.contains("seconds=0"), got)
        }
        InstagramSave.checkHost = nil
        listener.cancel()
        window.close()
        await finish()
    }

    /// The button as it looks in the toolbar, on an Instagram page and on another one.
    private static func picture(_ folder: URL, _ origin: String) async {
        let model = AppModel.shared, old = model.filter
        let id = BrowserModel.shared.newTab(address: origin + "/reel/WHOLE/")
        try? await Task.sleep(for: .seconds(2))
        model.filter = .webPage(id)
        try? await Task.sleep(for: .milliseconds(300))
        check("button_on_instagram", InstagramSave.isShown(for: model.filter), "tab")
        let host = NSHostingView(rootView: StudioToolbarContextual().environment(model).padding(10).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("button.png"))
        }
        InstagramSave.checkHost = nil
        check("no_button_elsewhere", !InstagramSave.isShown(for: model.filter), "same tab, not Instagram")
        InstagramSave.checkHost = "127.0.0.1"
        model.filter = old
        BrowserModel.shared.close(id)
    }

    private static func finish() async {
        AppLog.write("check instagram-save: done failures=\(failures)")
        AppLog.flush()
        try? await Task.sleep(for: .milliseconds(300))
        exit(0)
    }
}
