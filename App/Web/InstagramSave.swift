import AVFoundation
import AppKit
import SwiftUI
import WebKit

/// Saves the Instagram video on screen to Downloads, when you press Save Video (toolbar, or right-click on the video).
///
/// Nothing runs on Instagram's page before that press. Then one look at the page's own player, which already has the
/// video's file address, so Instagram is asked for nothing extra. The page itself fetches the file (`startDownload`),
/// so it goes out the way the account's page does: through its own VPN tunnel when it has one, never around it.
///
/// Only for a person's press. An AI task must never call this.
@MainActor
final class InstagramSave: NSObject, WKDownloadDelegate {
    static let shared = InstagramSave()

    /// Checks only (the test app): a made-up page on this Mac counts as Instagram.
    static var checkHost: String?

    /// One file on its way. `part` 0 is the picture (or the whole video), 1 the separate sound.
    private final class Job {
        let item: UUID
        let plan: InstagramVideoPlan
        let folder: URL
        let account: UUID?
        var downloads: [Int: WKDownload] = [:]
        /// Why it was refused, when Frequency itself stopped it.
        var refused: (why: String, log: String)?
        var left: Int
        var watcher: Task<Void, Never>?
        init(item: UUID, plan: InstagramVideoPlan, folder: URL, account: UUID?) {
            self.item = item; self.plan = plan; self.folder = folder; self.account = account
            left = plan.sound == nil ? 1 : 2
        }
        func file(_ part: Int) -> URL { folder.appendingPathComponent(part == 0 ? "picture.mp4" : "sound.m4a") }
    }

    private var jobs: [UUID: Job] = [:]
    private var looking = Set<ObjectIdentifier>()

    static func isInstagram(_ url: URL?) -> Bool {
        guard let url else { return false }
        if let checkHost, AppHome.isTestApp(AppHome.bundleID), url.host == checkHost { return true }
        return AgentJob.isInstagram(url.absoluteString)
    }

    private static func allowed(_ url: URL) -> Bool {
        if let checkHost, AppHome.isTestApp(AppHome.bundleID), url.host == checkHost { return true }
        return InstagramVideoPlan.allowed(url)
    }

    // MARK: the page on screen

    /// The tab on screen is an Instagram page that is open, so Save Video belongs in the toolbar.
    static func isShown(for filter: InboxFilter) -> Bool {
        switch filter {
        case .instagram(let id):
            return InstagramProfiles.shared.isLive(id) && InstagramProfiles.shared.profiles.first(where: { $0.id == id })?.site == "instagram"
        case .webPage(let id):
            guard let tab = BrowserModel.shared.tab(for: id), !tab.unloaded else { return false }
            return isInstagram(URL(string: tab.address))
        default:
            return false
        }
    }

    /// The toolbar's press.
    func save(from filter: InboxFilter) {
        let web: WKWebView?
        switch filter {
        case .instagram(let id): web = InstagramProfiles.shared.webViews[id]
        case .webPage(let id): web = BrowserModel.shared.view(for: id)
        default: web = nil
        }
        guard let web else { return say("The page is still opening. Press Save Video again when you see the video.") }
        save(from: web)
    }

    /// `at`: where the pointer was, as parts of the page's width and height. Without it, the video you see most of.
    func save(from web: WKWebView, at point: CGPoint? = nil) {
        guard Self.isInstagram(web.url) else { return say("This page isn't Instagram, so there is no video to save here.") }
        let key = ObjectIdentifier(web)
        guard looking.insert(key).inserted else { return }
        let account = InstagramProfiles.shared.webViews.first { $0.value === web }?.key
        if let why = blocked(account) { looking.remove(key); return say(why) }
        Task { @MainActor in
            defer { self.looking.remove(key) }
            let answer: [String: Any]
            do {
                let args: [String: Any] = ["fx": point.map { Double($0.x) } ?? -1, "fy": point.map { Double($0.y) } ?? -1]
                // In the page's own world: the player's data isn't visible from Frequency's separate one.
                answer = try await web.callAsyncJavaScript(Self.lookJS, arguments: args, in: nil, contentWorld: .page) as? [String: Any] ?? [:]
            } catch {
                AppLog.write("instagram save: couldn't look at the page: \(error.localizedDescription)")
                return self.say("Frequency couldn't read this page. Reload it, then press Save Video again.")
            }
            guard (answer["videos"] as? NSNumber)?.intValue ?? 0 > 0 else {
                AppLog.write("instagram save: no video on screen")
                return self.say(point == nil ? "No video is open here. Open the reel, post or story first, then press Save Video."
                                             : "There is no video under the pointer. Right-click on the video itself.")
            }
            guard let plan = InstagramVideoPlan(answer: answer, allow: Self.allowed) else {
                AppLog.write("instagram save: the player gave no file (file=\(answer["file"] is String) stream=\(answer["manifest"] is String))")
                return self.say("Instagram didn't give a file for this video. Play it for a second, then press Save Video again.")
            }
            if let why = self.blocked(account) { return self.say(why) } // changed while looking
            self.start(plan, web, account)
        }
    }

    /// An account whose tunnel or VPN isn't ready right now must not load anything.
    private func blocked(_ account: UUID?) -> String? {
        guard let account, let p = InstagramProfiles.shared.profiles.first(where: { $0.id == account }) else { return nil }
        guard InstagramProfiles.shared.accessState(for: p) == .ready, AccountPageLoads.shared.failed[account] == nil else {
            return "\(p.name) isn't connected right now. Save the video when its page is back."
        }
        return nil
    }

    private func say(_ text: String) { AppModel.shared.notice = text }

    // MARK: fetching

    private func start(_ plan: InstagramVideoPlan, _ web: WKWebView, _ account: UUID?) {
        guard !jobs.values.contains(where: { $0.plan.name == plan.name }) else { return } // pressed twice
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FrequencyInstagram-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            AppLog.write("instagram save: no temporary folder: \(error.localizedDescription)")
            return say("Couldn't save the video: this Mac has no room for it or won't allow a new folder.")
        }
        let item = BrowserDownloads.shared.begin(name: plan.name) { [weak self] in self?.end($0) }
        let job = Job(item: item, plan: plan, folder: folder, account: account)
        jobs[item] = job
        AppLog.write("instagram save: started (\(plan.sound == nil ? "one file" : "picture and sound"))")
        for (part, url) in [plan.video, plan.sound].compactMap({ $0 }).enumerated() {
            var request = TunnelManager.makeIsolatedRequest(url: url)
            request.setValue("https://www.instagram.com/", forHTTPHeaderField: "Referer")
            // The delegate must be there before this handler returns, or WebKit drops the download.
            web.startDownload(using: request) { [weak self] download in
                guard let self, self.jobs[item] === job else { return download.cancel { _ in _ = download } } // stopped meanwhile
                job.downloads[part] = download
                download.delegate = self
            }
        }
        job.watcher = Task { @MainActor [weak job] in
            while let job, !Task.isCancelled {
                let all = job.downloads.values.map(\.progress)
                let known = all.count == (job.plan.sound == nil ? 1 : 2) && all.allSatisfy { $0.totalUnitCount > 0 }
                BrowserDownloads.shared.progress(job.item, received: all.reduce(0) { $0 + max(0, $1.completedUnitCount) },
                                                 expected: known ? all.reduce(0) { $0 + $1.totalUnitCount } : 0)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func job(of download: WKDownload) -> (Job, Int)? {
        for job in jobs.values { if let part = job.downloads.first(where: { $0.value === download })?.key { return (job, part) } }
        return nil
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let (job, part) = job(of: download) else { return nil }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 200
        let kind = response.mimeType ?? ""
        guard (200..<300).contains(code), kind.hasPrefix("video/") || kind.hasPrefix("audio/") || kind == "application/octet-stream" else {
            let refused = (why: code == 403 || code == 410 ? "Instagram's link had run out. Reload the page, then press Save Video again."
                                : "Instagram didn't send the video (answer \(code)). Reload the page, then press Save Video again.",
                           log: "answer \(code) \(kind)")
            job.refused = refused
            DispatchQueue.main.async { self.fail(job, refused.why, log: refused.log) } // after WebKit has its answer
            return nil
        }
        return job.file(part)
    }

    func download(_ download: WKDownload, decidedPolicyForHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> WKDownload.RedirectPolicy {
        request.url.map(Self.allowed) == true ? .allow : .cancel
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let (job, _) = job(of: download) else { return }
        job.left -= 1
        guard job.left == 0 else { return }
        Task { @MainActor in
            do {
                var ready = job.file(0)
                if job.plan.sound != nil {
                    ready = job.folder.appendingPathComponent("joined.mp4")
                    try await Self.join(picture: job.file(0), sound: job.file(1), into: ready)
                }
                guard self.jobs[job.item] === job else { return } // stopped while joining
                let silent = (try? await AVURLAsset(url: ready).loadTracks(withMediaType: .audio).isEmpty) ?? false
                guard self.jobs[job.item] === job else { return }
                let saved = BrowserDownloads.availableFile(named: job.plan.name, in: try BrowserDownloads.downloadDirectory())
                try FileManager.default.moveItem(at: ready, to: saved)
                self.end(job.item)
                BrowserDownloads.shared.finish(job.item, file: saved)
                AppLog.write("instagram save: saved\(silent ? ", no sound" : "")")
                if silent { self.say("Saved to Downloads, but it has no sound: Instagram gave none for this video.") }
            } catch {
                self.fail(job, "Couldn't put the video in Downloads: \(error.localizedDescription)", log: error.localizedDescription)
            }
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let (job, _) = job(of: download) else { return }
        fail(job, job.refused?.why ?? "The connection stopped before it was done. Press Save Video again.", log: job.refused?.log ?? error.localizedDescription)
    }

    /// Puts picture and sound in one file as they are: nothing is converted, so it is quick and loses nothing.
    nonisolated static func join(picture: URL, sound: URL, into out: URL) async throws {
        let whole = AVMutableComposition()
        for (file, kind) in [(picture, AVMediaType.video), (sound, .audio)] {
            let asset = AVURLAsset(url: file)
            guard let from = try await asset.loadTracks(withMediaType: kind).first,
                  let to = whole.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let (range, turn) = try await from.load(.timeRange, .preferredTransform)
            try to.insertTimeRange(range, of: from, at: .zero)
            if kind == .video { to.preferredTransform = turn }
        }
        guard let export = AVAssetExportSession(asset: whole, presetName: AVAssetExportPresetPassthrough) else { throw CocoaError(.fileWriteUnknown) }
        export.outputURL = out
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        await export.export()
        if export.status != .completed { throw export.error ?? CocoaError(.fileWriteUnknown) }
    }

    // MARK: ending

    private func fail(_ job: Job, _ why: String, log: String) {
        guard jobs[job.item] === job else { return }
        end(job.item)
        BrowserDownloads.shared.fail(job.item, because: why)
        say("\(job.plan.name) wasn't saved. \(why)")
        AppLog.write("instagram save: FAILED \(log)")
    }

    /// Stops what still runs and clears the temporary files. Also what the Downloads menu's Stop does.
    private func end(_ item: UUID) {
        guard let job = jobs.removeValue(forKey: item) else { return }
        job.watcher?.cancel()
        // WebKit may be calling us from one of these right now: let go of them only afterwards.
        DispatchQueue.main.async { _ = job }
        for d in job.downloads.values {
            d.delegate = nil
            if !d.progress.isFinished { d.cancel { _ in _ = d } }
        }
        try? FileManager.default.removeItem(at: job.folder)
    }

    /// The account's page was closed (asleep, VPN off, removed): its downloads stop with it, so nothing of that account
    /// stays on the network without its page.
    func stop(account: UUID) {
        for job in jobs.values where job.account == account {
            fail(job, "Its page closed before it was done. Open the page and press Save Video again.", log: "the account's page closed")
        }
    }
}

extension InstagramSave {
    /// Finds the video that is meant and reads what its player was given. Changes nothing on the page and asks for nothing.
    static let lookJS = #"""
    const vv = window.visualViewport || { offsetLeft: 0, offsetTop: 0, width: innerWidth, height: innerHeight };
    const seen = (v) => {
      const r = v.getBoundingClientRect();
      const w = Math.min(r.right, innerWidth) - Math.max(r.left, 0), h = Math.min(r.bottom, innerHeight) - Math.max(r.top, 0);
      return w > 40 && h > 40 && getComputedStyle(v).visibility !== 'hidden' ? w * h : 0;
    };
    let list = [...document.querySelectorAll('video')].filter((v) => seen(v) > 0);
    if (fx >= 0) {
      const x = vv.offsetLeft + fx * vv.width, y = vv.offsetTop + fy * vv.height;
      const hit = list.filter((v) => { const r = v.getBoundingClientRect(); return x >= r.left && x <= r.right && y >= r.top && y <= r.bottom; });
      const stack = document.elementsFromPoint(x, y);
      const depth = (v) => { const i = stack.indexOf(v); return i < 0 ? 999 : i; };
      list = hit.sort((a, b) => depth(a) - depth(b));
    } else {
      // A story or a playing video wins over a bigger one that stands still only when they are close in size.
      list.sort((a, b) => seen(b) * (b.paused ? 0.7 : 1) - seen(a) * (a.paused ? 0.7 : 1));
    }
    const v = list[0];
    if (!v) return { videos: 0 };

    const link = (s) => typeof s === 'string' && /^https?:/.test(s) ? s : null;
    const look = (fiber) => {
      const got = { file: null, manifest: null };
      for (let f = fiber, n = 0; f && n < 30 && !(got.file && got.manifest); f = f.return, n++) {
        const p = f.memoizedProps;
        if (!p || typeof p !== 'object') continue;
        const parts = [p];
        if (Array.isArray(p.implementations)) for (const i of p.implementations) if (i && i.data) parts.push(i.data);
        for (const d of parts) {
          got.file = got.file || link(d.hdSrc) || link(d.sdSrc);
          if (!got.file && Array.isArray(d.video_versions) && d.video_versions[0]) got.file = link(d.video_versions[0].url);
          if (!got.manifest && typeof d.manifest === 'string' && d.manifest.includes('<MPD')) got.manifest = d.manifest;
        }
      }
      return got;
    };
    // React keeps two copies of its data and one can still be about the video before. The length tells them apart.
    const fits = (g) => {
      const m = g.manifest && g.manifest.match(/mediaPresentationDuration="PT(?:(\d+)H)?(?:(\d+)M)?([\d.]+)S"/);
      if (!m || !isFinite(v.duration) || !v.duration) return true;
      return Math.abs((+m[1] || 0) * 3600 + (+m[2] || 0) * 60 + +m[3] - v.duration) < 2;
    };
    const key = Object.keys(v).find((k) => k.startsWith('__reactFiber$'));
    const fiber = key && v[key];
    const tries = [fiber, fiber && fiber.alternate].filter(Boolean).map(look).filter((g) => g.file || g.manifest);
    const got = tries.find(fits) || { file: null, manifest: null };
    const file = got.file || (got.manifest ? null : link(v.currentSrc || v.src));

    // Whose video it is, for the file's name.
    const notPeople = new Set(['explore', 'reels', 'reel', 'direct', 'accounts', 'stories', 'p', 'tv', 'about', 'legal', 'developer', 'web']);
    let who = null, code = null, m = location.pathname.match(/^\/stories\/([\w.]+)\/(\d+)/);
    if (m) { who = m[1]; code = m[2]; }
    else if ((m = location.pathname.match(/^\/(?:([\w.]+)\/)?(?:p|reel|reels|tv)\/([\w-]+)/))) { who = m[1] || null; code = m[2]; }
    for (let el = v.parentElement, n = 0; el && n < 40 && !(who && code); el = el.parentElement, n++) {
      if (el.querySelectorAll('video').length > 1 || el === document.body) break;
      for (const a of el.querySelectorAll('a[href^="/"]')) {
        const h = a.getAttribute('href');
        const post = h.match(/^\/(?:([\w.]+)\/)?(?:p|reel|tv)\/([\w-]+)/);
        if (post) { if (!code) code = post[2]; if (!who && post[1] && code === post[2]) who = post[1]; }
        const person = h.match(/^\/([\w.]+)\/(?:\?.*)?$/);
        if (!who && person && !notPeople.has(person[1])) who = person[1];
      }
      if (el.matches('article,main,[role="main"],[role="dialog"]')) break;
    }
    return { videos: list.length, file, manifest: got.manifest, who, code };
    """#
}
