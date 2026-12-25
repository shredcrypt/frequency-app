import AppKit
import Foundation

/// A one-off A/B memory check for YouTube, used only when Frequency is launched with
/// `--youtube-memory-check`. It plays the same video three times — normal, H.264 only, then lean
/// mode with H.264 — and writes the WebKit footprint of each pass to app.log. The real app never
/// runs this unless that argument is passed.
///
/// Usage (test app only):
///   open -g -a /Applications/FrequencyTest.app --args \
///     --open-youtube --youtube-memory-check \
///     --youtube-url "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
@MainActor
enum YouTubeMemoryCheck {
    /// YouTube's fixed data store (see `YouTubeBrowser.storeID`), so its helper can be identified.
    static let store = "b7c2a5e8-4a3d-4f19-9a6e-60c1f2d4e8b1"
    static let fallbackVideo = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"

    static var requested: Bool { CommandLine.arguments.contains("--youtube-memory-check") }

    static func runIfRequested() {
        guard requested else { return }
        Task { await run() }
    }

    private static func run() async {
        let defaults = UserDefaults.standard
        let savedLean = defaults.object(forKey: "yt.lean") as? Bool ?? true
        let savedH264 = defaults.object(forKey: "yt.forceH264") as? Bool ?? true
        let savedTracking = defaults.object(forKey: "yt.blockTelemetry") as? Bool ?? true
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .idleSystemSleepDisabled],
            reason: "Measuring YouTube memory"
        )
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            defaults.set(savedLean, forKey: "yt.lean")
            defaults.set(savedH264, forKey: "yt.forceH264")
            defaults.set(savedTracking, forKey: "yt.blockTelemetry")
            YouTubeBrowser.reloadAllForSettings()
            AppLog.write("youtube memory check: finished, settings put back")
        }

        let video = argument("--youtube-url") ?? fallbackVideo
        AppModel.shared.filter = .youtube
        try? await Task.sleep(for: .seconds(2))
        AppLog.write("youtube memory check: starting three passes on the same video")

        defaults.set(false, forKey: "yt.lean")
        defaults.set(false, forKey: "yt.forceH264")
        defaults.set(false, forKey: "yt.blockTelemetry")
        let normal = await measure(video: video, label: "normal")

        defaults.set(false, forKey: "yt.lean")
        defaults.set(true, forKey: "yt.forceH264")
        defaults.set(true, forKey: "yt.blockTelemetry")
        let h264 = await measure(video: video, label: "H.264")

        defaults.set(true, forKey: "yt.lean")
        defaults.set(true, forKey: "yt.forceH264")
        defaults.set(true, forKey: "yt.blockTelemetry")
        let lean = await measure(video: video, label: "lean")

        let summary = BrowserSitePolicy.youTubeMemorySummary(normalMB: normal, h264MB: h264, leanMB: lean)
        if normal >= 0, h264 >= 0, lean >= 0 {
            AppLog.write("youtube memory check: \(summary)")
        } else {
            AppLog.write("youtube memory check: incomplete — at least one pass didn't reach YouTube, so no comparison is reported")
        }
    }

    private static func measure(video: String, label: String) async -> Int {
        let browser = YouTubeBrowser.shared
        // `go` releases the old view and makes a fresh one, so the new switches are in place
        // before the first byte of the page loads.
        browser.go(video)
        try? await Task.sleep(for: .seconds(10))
        // Google sometimes answers a repeated automated load with a sign-in or consent page. A
        // measurement of that page would be a made-up number, so the pass is thrown away.
        let host = browser.view?.url?.host?.lowercased() ?? ""
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else {
            AppLog.write("youtube memory check: \(label) pass didn't reach YouTube (landed on \(host.isEmpty ? "nothing" : host)); discarded")
            return -1
        }
        // Start the picture without sound. Autoplay is allowed only for this check (see
        // YouTubeBrowser.webView()), so the measurement includes the decoder, not just the page.
        _ = try? await browser.view?.evaluateJavaScript("""
        (() => {
          const v = document.querySelector('video');
          if (!v) return 'no video';
          v.muted = true;
          const p = v.play();
          if (p && p.catch) p.catch(() => {});
          // Ask the player for the largest picture it has, so the codec comparison is about
          // H.264 versus VP9/AV1 at the same size instead of a tiny 360p stream.
          try {
            const player = document.getElementById('movie_player');
            if (player && player.setPlaybackQualityRange) player.setPlaybackQualityRange('hd1080', 'hd1080');
            if (player && player.setPlaybackQuality) player.setPlaybackQuality('hd1080');
          } catch (e) {}
          return v.paused ? 'paused' : 'playing';
        })();
        """)
        try? await Task.sleep(for: .seconds(30))
        let finalHost = browser.view?.url?.host?.lowercased() ?? ""
        guard finalHost == "youtube.com" || finalHost.hasSuffix(".youtube.com") else {
            AppLog.write("youtube memory check: \(label) pass left YouTube for \(finalHost.isEmpty ? "nothing" : finalHost); discarded")
            return -1
        }
        let mb = await MemorySampler.webMB(forStore: store)
        let total = await MemorySampler.webTotalMB()
        let codec = await codecLabel(browser)
        AppLog.write("youtube memory check: \(label) pass \(mb) MB for YouTube (all pages \(total) MB, codec \(codec))")
        browser.pausePlayback()
        try? await Task.sleep(for: .seconds(2))
        return mb
    }

    private static func codecLabel(_ browser: YouTubeBrowser) async -> String {
        let js = """
        (() => {
          try {
            const es = [...performance.getEntriesByType('resource')]
              .filter(x => /googlevideo\\.com\\/videoplayback/.test(x.name));
            for (let i = es.length - 1; i >= 0; i--) {
              const u = new URL(es[i].name);
              const itag = u.searchParams.get('itag');
              if (itag) return itag + ' ' + (u.searchParams.get('mime') || '');
            }
            return es.length ? 'no itag' : 'none';
          } catch (e) { return 'none'; }
        })()
        """
        let raw = (try? await browser.view?.evaluateJavaScript(js)) as? String ?? "none"
        let itag = Int(raw.split(separator: " ").first.map(String.init) ?? "") ?? 0
        if let name = BrowserSitePolicy.youTubeCodecName(itag: itag) {
            return "\(name) (itag \(itag))"
        }
        return raw
    }

    private static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), args.indices.contains(i + 1) else { return nil }
        return args[i + 1]
    }
}
