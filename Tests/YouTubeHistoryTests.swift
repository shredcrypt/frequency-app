import JavaScriptCore
import WebKit
import XCTest

/// Watched videos must reach YouTube's watch history. These requests were blocked as "tracking"
/// for weeks, so YouTube kept recommending videos that had already been watched to the end.
final class YouTubeHistoryTests: XCTestCase {
    private let historyPings = [
        "https://www.youtube.com/api/stats/playback?ns=yt&el=detailpage&docid=abc&cpn=x",
        "https://www.youtube.com/api/stats/watchtime?ns=yt&el=detailpage&docid=abc&st=0&et=10",
        "https://s.youtube.com/api/stats/watchtime?docid=abc",
        "https://m.youtube.com/api/stats/playback?docid=abc",
        "https://www.youtube.com/ptracking?pltype=content&video_id=abc",
        "https://www.youtube.com/api/stats/atr?docid=abc",
        "https://www.youtube.com/api/stats/qoe?docid=abc",
        "https://www.youtube.com/youtubei/v1/att/get?prettyPrint=false",
        "https://www.youtube.com/youtubei/v1/att/log_event?alt=json",
    ]
    private let tracking = [
        "https://www.youtube.com/api/stats/ads?ver=2",
        "https://www.youtube.com/pagead/viewthroughconversion/1",
        "https://www.youtube.com/get_midroll_info?docid=abc",
        "https://rr1---sn-abc.googlevideo.com/api/stats/qoe",
        "https://play.google.com/log?format=json",
        "https://www.google-analytics.com/collect",
        "https://www.googletagmanager.com/gtm.js",
        "https://googleads.g.doubleclick.net/pagead/id",
        "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js",
        "https://www.googleadservices.com/pagead/conversion/1",
    ]

    func testHistoryPingsAreRecognised() {
        XCTAssertEqual(Set(BrowserSitePolicy.youTubeHistoryKinds), ["playback", "watchtime", "atr"])
        for u in historyPings { XCTAssertTrue(BrowserSitePolicy.isYouTubeHistoryPing(u), u) }
        for u in tracking { XCTAssertFalse(BrowserSitePolicy.isYouTubeHistoryPing(u), u) }
        XCTAssertFalse(BrowserSitePolicy.isYouTubeHistoryPing("https://evil.example/api/stats/watchtime"))
        XCTAssertFalse(BrowserSitePolicy.isYouTubeHistoryPing("https://notyoutube.com/api/stats/playback"))
        XCTAssertFalse(BrowserSitePolicy.isYouTubeHistoryPing("https://evil.example/youtubei/v1/att/get"))
    }

    /// The page script that answers tracking requests locally must let history and session verification through.
    func testPageScriptLetsHistoryThrough() throws {
        let js = try XCTUnwrap(JSContext())
        js.evaluateScript(BrowserSitePolicy.youTubeTelemetryFilterJS)
        XCTAssertNil(js.exception)
        let blocked = try XCTUnwrap(js.evaluateScript("__frequencyYTBlocked"))
        XCTAssertTrue(blocked.isObject, "the filter function must exist")
        func isBlocked(_ u: String) -> Bool { blocked.call(withArguments: [u])?.toBool() ?? false }
        for u in historyPings { XCTAssertFalse(isBlocked(u), u) }
        // YouTube often sends them as relative addresses.
        XCTAssertFalse(isBlocked("/api/stats/watchtime?docid=abc"))
        XCTAssertFalse(isBlocked("/api/stats/playback?docid=abc"))
        XCTAssertFalse(isBlocked("//www.youtube.com/api/stats/watchtime?docid=abc"))
        XCTAssertFalse(isBlocked("/ptracking?video_id=abc"))
        XCTAssertFalse(isBlocked("/api/stats/atr?docid=abc"))
        XCTAssertFalse(isBlocked("/api/stats/qoe?docid=abc"))
        XCTAssertFalse(isBlocked("/youtubei/v1/att/get?prettyPrint=false"))
        XCTAssertFalse(isBlocked("/youtubei/v1/att/log_event?alt=json"))
        XCTAssertTrue(isBlocked("//evil.example/api/stats/watchtime"))
        XCTAssertTrue(isBlocked("//evil.example/api/stats/atr"))
        XCTAssertTrue(isBlocked("//evil.example/youtubei/v1/att/log_event"))
        // Which videos were on screen and skipped: without it YouTube keeps offering the same ones.
        XCTAssertFalse(isBlocked("/youtubei/v1/log_event?alt=json"))
        XCTAssertFalse(isBlocked("https://www.youtube.com/youtubei/v1/log_event?alt=json"))
        XCTAssertTrue(isBlocked("//evil.example/youtubei/v1/log_event"))
        XCTAssertTrue(isBlocked("/youtubei/v1/log_event_other"))
        XCTAssertTrue(isBlocked("/api/stats/ads?ver=2"))
        for u in tracking { XCTAssertTrue(isBlocked(u), u) }
        XCTAssertFalse(isBlocked("https://www.youtube.com/youtubei/v1/player"))
    }

    /// The WebKit rules: the block rules come first, then the ignore-previous-rules exceptions.
    func testWebKitRulesKeepHistory() throws {
        let data = try XCTUnwrap(BrowserSitePolicy.youTubePrivacyRules.data(using: .utf8))
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: [String: String]]])
        let filters = rules.map { ($0["trigger"]?["url-filter"] ?? "", $0["action"]?["type"] ?? "") }
        let statsBlock = try XCTUnwrap(filters.firstIndex { $0.0.hasSuffix("youtube\\.com/api/stats/") && $0.1 == "block" })
        for path in BrowserSitePolicy.youTubeHistoryPaths {
            let kind = path.components(separatedBy: "/").last ?? path
            let allow = try XCTUnwrap(filters.firstIndex { $0.0.hasSuffix(path) && $0.1 == "ignore-previous-rules" }, path)
            XCTAssertGreaterThan(allow, statsBlock, "\(kind) must come after the block it undoes")
            let regex = try NSRegularExpression(pattern: filters[allow].0.replacingOccurrences(of: "\\\\", with: "\\"))
            for u in historyPings where u.contains(kind) {
                XCTAssertNotNil(regex.firstMatch(in: u, range: NSRange(u.startIndex..., in: u)), u)
            }
            for u in tracking {
                XCTAssertNil(regex.firstMatch(in: u, range: NSRange(u.startIndex..., in: u)), u)
            }
        }
        let attAllow = try XCTUnwrap(filters.firstIndex {
            $0.0.hasSuffix(BrowserSitePolicy.youTubeAttestationPrefix) && $0.1 == "ignore-previous-rules"
        })
        XCTAssertGreaterThan(attAllow, statsBlock)
        let attRegex = try NSRegularExpression(pattern: filters[attAllow].0.replacingOccurrences(of: "\\\\", with: "\\"))
        for u in historyPings where u.contains("/youtubei/v1/att/") {
            XCTAssertNotNil(attRegex.firstMatch(in: u, range: NSRange(u.startIndex..., in: u)), u)
        }
        for u in tracking {
            XCTAssertNil(attRegex.firstMatch(in: u, range: NSRange(u.startIndex..., in: u)), u)
        }
    }

    /// Evaluating the full ordered WebKit content rule list must allow history/attestation and block ads/trackers.
    func testWebKitRulesEvaluationAllowsValidationAndBlocksTrackers() throws {
        let data = try XCTUnwrap(BrowserSitePolicy.youTubePrivacyRules.data(using: .utf8))
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: [String: String]]])
        let compiled = try rules.map { rule -> (NSRegularExpression, String) in
            let pattern = try XCTUnwrap(rule["trigger"]?["url-filter"])
            let action = try XCTUnwrap(rule["action"]?["type"])
            let regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
            return (regex, action)
        }
        func isBlockedByRules(_ url: String) -> Bool {
            let range = NSRange(url.startIndex..., in: url)
            var blocked = false
            for (regex, action) in compiled where regex.firstMatch(in: url, range: range) != nil {
                if action == "block" { blocked = true }
                else if action == "ignore-previous-rules" { blocked = false }
            }
            return blocked
        }
        for u in historyPings { XCTAssertFalse(isBlockedByRules(u), u) }
        for u in tracking { XCTAssertTrue(isBlockedByRules(u), u) }
        XCTAssertFalse(isBlockedByRules("https://www.youtube.com\(BrowserSitePolicy.youTubeSeenPath)?alt=json"))
        XCTAssertTrue(isBlockedByRules("https://evil.example\(BrowserSitePolicy.youTubeSeenPath)?alt=json"))
    }

    /// WebKit itself must accept the rules, or nothing at all is blocked (and nothing is said).
    @MainActor
    func testWebKitCompilesTheRules() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yt-rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: dir))
        let list = try await store.compileContentRuleList(forIdentifier: "yt-test", encodedContentRuleList: BrowserSitePolicy.youTubePrivacyRules)
        XCTAssertNotNil(list)
    }

    func testAnswersInPlainWords() {
        XCTAssertEqual(BrowserSitePolicy.youTubeHistoryResult(status: 204), .saved)
        XCTAssertEqual(BrowserSitePolicy.youTubeHistoryResult(status: 200), .saved)
        XCTAssertEqual(BrowserSitePolicy.youTubeHistoryResult(status: -1), .unknown)
        guard case .failed(let why) = BrowserSitePolicy.youTubeHistoryResult(status: 403) else { return XCTFail() }
        XCTAssertTrue(why.contains("403"))
        guard case .failed = BrowserSitePolicy.youTubeHistoryResult(status: 0) else { return XCTFail() }
        guard case .failed = BrowserSitePolicy.youTubeHistoryResult(status: 500) else { return XCTFail() }
    }

    /// One lost report must never put a card on screen: YouTube retries it seconds later.
    func testOneLostReportDoesNotAlarm() {
        var alarm = BrowserSitePolicy.HistoryAlarm()
        XCTAssertEqual(alarm.report(.failed("no answer")), .none)
        XCTAssertEqual(alarm.report(.unknown), .none)
        XCTAssertEqual(alarm.report(.saved), .none)
        XCTAssertEqual(alarm.failures, 0)
        XCTAssertFalse(alarm.showing)
    }

    func testARealRunOfFailuresShowsOneCardAndSuccessClearsIt() {
        var alarm = BrowserSitePolicy.HistoryAlarm()
        XCTAssertEqual(alarm.report(.failed("no answer")), .none)
        XCTAssertEqual(alarm.report(.failed("no answer")), .none)
        XCTAssertEqual(alarm.report(.failed("no answer")), .show)
        XCTAssertTrue(alarm.showing)
        // More failures while the card is up must not show it again.
        XCTAssertEqual(alarm.report(.failed("no answer")), .none)
        XCTAssertEqual(alarm.report(.saved), .clear)
        XCTAssertFalse(alarm.showing)
        XCTAssertEqual(alarm.failures, 0)
    }

    /// A blip in the middle of a run restarts nothing but also doesn't count; three real failures
    /// in a row still add up around unknown answers.
    func testUnknownAnswersDoNotBreakTheRun() {
        var alarm = BrowserSitePolicy.HistoryAlarm()
        XCTAssertEqual(alarm.report(.failed("no answer")), .none)
        XCTAssertEqual(alarm.report(.unknown), .none)
        XCTAssertEqual(alarm.report(.failed("no answer")), .none)
        XCTAssertEqual(alarm.report(.failed("no answer")), .show)
    }
}
