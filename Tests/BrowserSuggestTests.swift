import XCTest

final class BrowserSuggestTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func visit(_ url: String, _ title: String = "", minutesAgo: Double = 10, visits: Int = 1) -> BrowserSuggest.Visit {
        BrowserSuggest.Visit(url: url, title: title, date: now.addingTimeInterval(-minutesAgo * 60), visits: visits)
    }

    private var history: [BrowserSuggest.Visit] {
        [
            visit("https://www.youtube.com/watch?v=1", "Cats - YouTube", minutesAgo: 5),
            visit("https://www.youtube.com/watch?v=2", "Dogs - YouTube", minutesAgo: 50),
            visit("https://www.youtube.com/", "YouTube", minutesAgo: 60, visits: 9),
            visit("https://www.yahoo.com/", "Yahoo", minutesAgo: 1),
            visit("https://www.reddit.com/r/AskReddit/", "AskReddit", minutesAgo: 3, visits: 4),
            visit("https://en.wikipedia.org/wiki/Yoga", "Yoga - Wikipedia", minutesAgo: 20),
        ]
    }

    func testOneLetterOpensTheMostVisitedSite() {
        let result = BrowserSuggest.suggestions(for: "y", visits: history)
        XCTAssertTrue(result.enterOpensFirst)
        XCTAssertEqual(result.items.first?.label, "youtube.com")
        XCTAssertEqual(result.items.first?.address, "https://www.youtube.com/")
        XCTAssertEqual(result.items.first?.kind, .site)
        // Yahoo was visited more recently but far less often: it comes second.
        XCTAssertEqual(result.items.dropFirst().first?.label, "yahoo.com")
        // The site row is named by its front page, not by the last video watched.
        XCTAssertEqual(result.items.first?.detail, "YouTube")
    }

    func testASiteSeenOnlyThroughInnerPagesHasNoBorrowedTitle() {
        let result = BrowserSuggest.suggestions(for: "r", visits: history)
        XCTAssertEqual(result.items.first?.label, "reddit.com")
        XCTAssertEqual(result.items.first?.detail, "")
    }

    func testTypingMoreNarrowsIt() {
        XCTAssertEqual(BrowserSuggest.suggestions(for: "yo", visits: history).items.first?.label, "youtube.com")
        XCTAssertEqual(BrowserSuggest.suggestions(for: "ya", visits: history).items.first?.label, "yahoo.com")
        XCTAssertEqual(BrowserSuggest.suggestions(for: "YouTube.c", visits: history).items.first?.label, "youtube.com")
        XCTAssertEqual(BrowserSuggest.suggestions(for: "https://www.you", visits: history).items.first?.label, "youtube.com")
    }

    func testAWordThatIsNoSiteStillSearches() {
        // "yoga" is the start of no site, so Enter keeps searching; the Wikipedia page is offered below.
        let result = BrowserSuggest.suggestions(for: "yoga", visits: history)
        XCTAssertFalse(result.enterOpensFirst)
        XCTAssertEqual(result.items.first?.address, "https://en.wikipedia.org/wiki/Yoga")
        XCTAssertEqual(result.items.first?.kind, .page)
    }

    func testSearchWithSpacesNeverOpensASiteOnEnter() {
        let result = BrowserSuggest.suggestions(for: "you tube", visits: history)
        XCTAssertFalse(result.enterOpensFirst)
    }

    func testNothingTypedOrNothingVisitedShowsNothing() {
        XCTAssertEqual(BrowserSuggest.suggestions(for: "", visits: history), .none)
        XCTAssertEqual(BrowserSuggest.suggestions(for: "   ", visits: history), .none)
        XCTAssertEqual(BrowserSuggest.suggestions(for: "y", visits: []), .none)
        XCTAssertTrue(BrowserSuggest.suggestions(for: "zzz", visits: history).items.isEmpty)
    }

    func testATypedPathMatchesWholePages() {
        let result = BrowserSuggest.suggestions(for: "reddit.com/r/a", visits: history)
        XCTAssertTrue(result.enterOpensFirst)
        XCTAssertEqual(result.items.first?.address, "https://www.reddit.com/r/AskReddit/")
    }

    func testEachSiteAppearsOnce() {
        let result = BrowserSuggest.suggestions(for: "y", visits: history)
        let labels = result.items.map(\.label)
        XCTAssertEqual(labels.filter { $0 == "youtube.com" }.count, 1)
        XCTAssertLessThanOrEqual(result.items.count, 6)
    }

    func testBareAddress() {
        XCTAssertEqual(BrowserSuggest.bare("https://www.youtube.com/"), "youtube.com")
        XCTAssertEqual(BrowserSuggest.bare("http://Example.com/a/"), "example.com/a")
        XCTAssertEqual(BrowserSuggest.normalizeTyped("  HTTPS://WWW.YouTube "), "youtube")
        XCTAssertEqual(BrowserSuggest.normalizeTyped("www."), "www.")
    }

    func testPreparedMatchesUnpreparedAcrossAllQueries() {
        let extra = history + [
            visit("https://localhost:3000/", "Local Dev", minutesAgo: 2, visits: 3),
            visit("HTTPS://WWW.Example.COM/Path", "Example Path", minutesAgo: 7),
            visit("https://en.wikipedia.org/wiki/Caf%C3%A9?a=1", "Café Guide", minutesAgo: 9, visits: 2),
        ]
        let prepared = BrowserSuggest.prepare(visits: extra)
        let queries = [
            "", "   ", "y", "yo", "ya", "YouTube.c", "https://www.you", "r",
            "yoga", "you tube", "reddit.com/r/a", "zzz", "loc", "ex", "caf",
        ]
        for q in queries {
            XCTAssertEqual(
                BrowserSuggest.suggestions(for: q, prepared: prepared),
                BrowserSuggest.suggestions(for: q, visits: extra),
                "Prepared diverged for query \(q)"
            )
        }
        let emptyPrepared = BrowserSuggest.prepare(visits: [])
        XCTAssertEqual(BrowserSuggest.suggestions(for: "y", prepared: emptyPrepared), .none)
    }

    func testAppLogFlushDoesNotDeadlock() {
        AppLog.write("test: flush check")
        AppLog.flush()
        AppLog.flush()
    }
}
