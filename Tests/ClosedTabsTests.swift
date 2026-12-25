import XCTest

final class ClosedTabsTests: XCTestCase {
    private func page(_ a: String) -> ClosedTab {
        ClosedTab(kind: .page(address: a, title: a, pinned: false, separateData: false))
    }

    func testReopensNewestFirstThenEarlierOnes() {
        var s = ClosedTabs()
        s.push(page("https://a.example"))
        s.push(ClosedTab(kind: .youtube))
        s.push(page("https://www.youtube.com/watch?v=abc"))
        XCTAssertEqual(s.pop(), page("https://www.youtube.com/watch?v=abc"))
        XCTAssertEqual(s.pop(), ClosedTab(kind: .youtube))
        XCTAssertEqual(s.pop(), page("https://a.example"))
        XCTAssertNil(s.pop(), "nothing left: a calm no-op, not a crash")
    }

    func testBlankPageIsNotKept() {
        var s = ClosedTabs()
        XCTAssertFalse(s.push(page("")))
        XCTAssertFalse(s.push(page("  ")))
        XCTAssertTrue(s.isEmpty)
    }

    func testKeepsOnlyTheNewestTwenty() {
        var s = ClosedTabs()
        for i in 0..<30 { s.push(page("https://site\(i).example")) }
        XCTAssertEqual(s.items.count, ClosedTabs.limit)
        XCTAssertEqual(s.pop(), page("https://site29.example"))
        XCTAssertEqual(s.items.first, page("https://site10.example"))
    }

    func testPreservesProfile2FlagAcrossCloseAndReopen() {
        var s = ClosedTabs()
        let tab = ClosedTab(kind: .page(address: "https://studio.youtube.com/", title: "Studio",
                                        pinned: true, separateData: false, profile2: true))
        XCTAssertTrue(s.push(tab))
        XCTAssertEqual(s.pop(), tab)
    }
}
