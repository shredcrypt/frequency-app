import XCTest

/// What the YouTube player actually chose, and the plain-words memory summary.
final class YouTubeCodecTests: XCTestCase {
    func testH264ItagsAreNamed() {
        XCTAssertEqual(BrowserSitePolicy.youTubeCodecName(itag: 137), "H.264 1080p")
        XCTAssertEqual(BrowserSitePolicy.youTubeCodecName(itag: 136), "H.264 720p")
        XCTAssertEqual(BrowserSitePolicy.youTubeCodecName(itag: 18), "H.264 360p")
    }

    func testSoftwareCodecsAreNamedToo() {
        XCTAssertEqual(BrowserSitePolicy.youTubeCodecName(itag: 248), "VP9 1080p")
        XCTAssertEqual(BrowserSitePolicy.youTubeCodecName(itag: 271), "VP9 1440p")
        XCTAssertEqual(BrowserSitePolicy.youTubeCodecName(itag: 399), "AV1 1080p")
        XCTAssertEqual(BrowserSitePolicy.youTubeCodecName(itag: 401), "AV1 2160p")
    }

    func testUnknownItagIsNotGuessed() {
        XCTAssertNil(BrowserSitePolicy.youTubeCodecName(itag: 0))
        XCTAssertNil(BrowserSitePolicy.youTubeCodecName(itag: 9999))
    }

    func testThumbnailRulesKillStoryboardsAndAnimatedWebP() {
        let rules = BrowserSitePolicy.youTubeThumbnailRules
        XCTAssertTrue(rules.contains("/sb/"))
        XCTAssertTrue(rules.contains("/an_webp/"))
        XCTAssertTrue(rules.contains("storyboard"))
        XCTAssertFalse(rules.contains("/vi_webp/"), "static WebP thumbnails are not animated previews")
        XCTAssertFalse(rules.contains("googlevideo"), "the video stream itself is never blocked")
    }

    func testPDFFileNameIsSafeAndReadable() {
        XCTAssertEqual(BrowserSitePolicy.pdfFileName(for: "Hello: world/page"), "Hello world page.pdf")
        XCTAssertEqual(BrowserSitePolicy.pdfFileName(for: "Already.pdf"), "Already.pdf")
        XCTAssertEqual(BrowserSitePolicy.pdfFileName(for: "   "), "Page.pdf")
        XCTAssertFalse(BrowserSitePolicy.pdfFileName(for: "a/b").contains("/"))
        XCTAssertLessThanOrEqual(BrowserSitePolicy.pdfFileName(for: String(repeating: "x", count: 200)).count, 84)
    }

    func testHostValidationRejectsTypos() {
        XCTAssertTrue(BrowserSitePolicy.isUsableHost("cloudflare.com"))
        XCTAssertTrue(BrowserSitePolicy.isUsableHost("https://developers.cloudflare.com/path"))
        XCTAssertTrue(BrowserSitePolicy.isUsableHost("localhost"))
        XCTAssertFalse(BrowserSitePolicy.isUsableHost(""))
        XCTAssertFalse(BrowserSitePolicy.isUsableHost("not a site"))
        XCTAssertFalse(BrowserSitePolicy.isUsableHost("cloudflare"))
        XCTAssertFalse(BrowserSitePolicy.isUsableHost(".com"))
        XCTAssertFalse(BrowserSitePolicy.isUsableHost("cloudflare..com"))
    }

    func testMemorySummaryShowsWhatEachStepSaved() {
        let text = BrowserSitePolicy.youTubeMemorySummary(normalMB: 900, h264MB: 700, leanMB: 500)
        XCTAssertTrue(text.contains("normal 900 MB"))
        XCTAssertTrue(text.contains("H.264 700 MB"))
        XCTAssertTrue(text.contains("lean 500 MB"))
        XCTAssertTrue(text.contains("H.264 saved 200 MB"))
        XCTAssertTrue(text.contains("lean mode saved 200 MB"))
    }

    func testMemorySummarySaysWhenAPassUsedMore() {
        let text = BrowserSitePolicy.youTubeMemorySummary(normalMB: 406, h264MB: 423, leanMB: 426)
        XCTAssertTrue(text.contains("H.264 used 17 MB more"))
        XCTAssertTrue(text.contains("lean mode used 3 MB more"))
    }

    func testMemorySummarySaysWhenNothingChanged() {
        let text = BrowserSitePolicy.youTubeMemorySummary(normalMB: 500, h264MB: 500, leanMB: 500)
        XCTAssertTrue(text.contains("H.264 changed nothing"))
        XCTAssertTrue(text.contains("lean mode changed nothing"))
    }
}
