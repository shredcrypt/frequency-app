import XCTest

/// Per-site choices: the Keep list, "never save a login here", private pages and PDF names.
/// These are the decisions the browser makes, kept here so they can be checked without opening
/// Frequency or taking the screen.
final class BrowserPerSiteTests: XCTestCase {
    // MARK: Keep list

    func testKeepListCoversASiteAndItsSubdomains() {
        let list = ["cloudflare.com"]
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://cloudflare.com/", list: list))
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://www.cloudflare.com/", list: list))
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://developers.cloudflare.com/workers/", list: list))
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://dash.cloudflare.com/abc", list: list))
        XCTAssertFalse(BrowserSitePolicy.keepListMatches(address: "https://notcloudflare.com/", list: list))
        XCTAssertFalse(BrowserSitePolicy.keepListMatches(address: "https://cloudflare.com.evil.example/", list: list))
        XCTAssertFalse(BrowserSitePolicy.keepListMatches(address: "https://example.com/cloudflare.com", list: list))
    }

    func testKeepListIsCaseAndWWWInsensitive() {
        let list = ["Example.COM", "www.docs.example.org"]
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://example.com/a", list: list))
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://WWW.EXAMPLE.COM/a", list: list))
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://docs.example.org/a", list: list))
        XCTAssertTrue(BrowserSitePolicy.keepListMatches(address: "https://www.docs.example.org/a", list: list))
    }

    func testEmptyKeepListKeepsNothing() {
        XCTAssertFalse(BrowserSitePolicy.keepListMatches(address: "https://cloudflare.com/", list: []))
        XCTAssertFalse(BrowserSitePolicy.keepListMatches(address: "not a url", list: ["cloudflare.com"]))
    }

    func testNormalizedHost() {
        XCTAssertEqual(BrowserSitePolicy.normalizedHost("https://WWW.Example.com:443/a?b=1"), "example.com")
        XCTAssertEqual(BrowserSitePolicy.normalizedHost("example.com/path"), "example.com")
        XCTAssertEqual(BrowserSitePolicy.normalizedHost("  WWW.Example.COM  "), "example.com")
        XCTAssertEqual(BrowserSitePolicy.normalizedHost("localhost:3000"), "localhost")
        XCTAssertEqual(BrowserSitePolicy.normalizedHost(""), "")
    }

    // MARK: Never save a login

    func testNeverSaveCoversTheSiteAndSubdomains() {
        let list = ["bank.example"]
        XCTAssertTrue(BrowserSitePolicy.neverSaveMatches(address: "https://bank.example/login", list: list))
        XCTAssertTrue(BrowserSitePolicy.neverSaveMatches(address: "https://secure.bank.example/login", list: list))
        XCTAssertFalse(BrowserSitePolicy.neverSaveMatches(address: "https://notbank.example/login", list: list))
        XCTAssertFalse(BrowserSitePolicy.neverSaveMatches(address: "https://bank.example.evil.test/", list: list))
        XCTAssertFalse(BrowserSitePolicy.neverSaveMatches(address: "https://other.example/", list: list))
    }

    // MARK: Private & Profile 2 isolated pages

    func testAPrivatePageHasItsOwnEmptyStoreAndCannotAffectAnotherTab() {
        XCTAssertEqual(BrowserSitePolicy.dataScope(privatePage: true, separateData: false), .privatePage)
        XCTAssertEqual(BrowserSitePolicy.dataScope(privatePage: true, separateData: true), .privatePage)
        XCTAssertEqual(BrowserSitePolicy.dataScope(privatePage: true, profile2: true, separateData: false), .privatePage)
        XCTAssertEqual(BrowserSitePolicy.dataScope(privatePage: false, profile2: true, separateData: false), .profile2)
        XCTAssertEqual(BrowserSitePolicy.dataScope(privatePage: false, profile2: true, separateData: true), .profile2)
        XCTAssertEqual(BrowserSitePolicy.dataScope(privatePage: false, separateData: true), .separate)
        XCTAssertEqual(BrowserSitePolicy.dataScope(privatePage: false, separateData: false), .shared)
        // The scope is decided from the tab itself, never from a global switch.
        XCTAssertNotEqual(BrowserSitePolicy.dataScope(privatePage: true, separateData: false),
                          BrowserSitePolicy.dataScope(privatePage: false, separateData: false))
        XCTAssertNotEqual(BrowserSitePolicy.dataScope(privatePage: false, profile2: true, separateData: false),
                          BrowserSitePolicy.dataScope(privatePage: false, separateData: false))
    }

    // MARK: In-app link routing (no LaunchServices blink when Frequency is the default browser)

    func testInAppWebLinksOpenDirectlyWhenFrequencyIsDefaultBrowser() {
        XCTAssertEqual(BrowserSitePolicy.linkOpenTarget(scheme: "https", isDefaultBrowser: true), .inAppBrowser)
        XCTAssertEqual(BrowserSitePolicy.linkOpenTarget(scheme: "http", isDefaultBrowser: true), .inAppBrowser)
        XCTAssertEqual(BrowserSitePolicy.linkOpenTarget(scheme: "HTTPS", isDefaultBrowser: true), .inAppBrowser)
        // Non-web schemes and non-default setups still hand off to macOS Workspace.
        XCTAssertEqual(BrowserSitePolicy.linkOpenTarget(scheme: "mailto", isDefaultBrowser: true), .externalWorkspace)
        XCTAssertEqual(BrowserSitePolicy.linkOpenTarget(scheme: "file", isDefaultBrowser: true), .externalWorkspace)
        XCTAssertEqual(BrowserSitePolicy.linkOpenTarget(scheme: "https", isDefaultBrowser: false), .externalWorkspace)
        XCTAssertEqual(BrowserSitePolicy.linkOpenTarget(scheme: nil, isDefaultBrowser: true), .externalWorkspace)
    }

    // MARK: Download page as PDF

    func testPDFFileNameIsSafeAndReadable() {
        XCTAssertEqual(BrowserSitePolicy.pdfFileName(for: "Example Domain"), "Example Domain.pdf")
        XCTAssertEqual(BrowserSitePolicy.pdfFileName(for: "a/b:c?d"), "a b c d.pdf")
        XCTAssertEqual(BrowserSitePolicy.pdfFileName(for: "  "), "Page.pdf")
        XCTAssertEqual(BrowserSitePolicy.pdfFileName(for: "Line\nBreak"), "Line Break.pdf")
        let long = String(repeating: "x", count: 300)
        let name = BrowserSitePolicy.pdfFileName(for: long)
        XCTAssertTrue(name.hasSuffix(".pdf"))
        XCTAssertLessThanOrEqual(name.count, 84)
    }

    // MARK: Reddit's click-first player

    /// Reddit's player starts from a click and then asks the video to play a moment later, after a
    /// fetch. By then WebKit no longer sees the click, and the video carries sound, so a "quiet
    /// only" choice made WebKit refuse the play and the player snapped back to paused. Reddit is
    /// therefore allowed to start picture *and* sound; it still only starts from its own controls.
    func testRedditVideosAreAllowedSoundBecauseTheirClickArrivesTooLate() {
        for address in ["https://www.reddit.com/r/videos/", "https://reddit.com/", "https://old.reddit.com/",
                        "https://v.redd.it/abc"] {
            XCTAssertTrue(BrowserSitePolicy.isClickFirstSoundSite(address), address)
            XCTAssertEqual(BrowserSitePolicy.autoplayPolicy(for: address), BrowserSitePolicy.autoplayAllow, address)
        }
        for address in ["https://notreddit.com/", "https://reddit.com.evil.example/", "https://redd.it.evil.example/"] {
            XCTAssertFalse(BrowserSitePolicy.isClickFirstSoundSite(address), address)
        }
    }

    /// X autoplays muted videos on its own, so it keeps the quiet choice: picture may start, sound
    /// waits for a click.
    func testXStillWaitsForAClickForSound() {
        XCTAssertEqual(BrowserSitePolicy.autoplayPolicy(for: "https://x.com/home"), BrowserSitePolicy.autoplayQuiet)
        XCTAssertEqual(BrowserSitePolicy.autoplayPolicy(for: "https://twitter.com/home"), BrowserSitePolicy.autoplayQuiet)
    }
}
