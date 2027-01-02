import XCTest

final class ClearedCountTests: XCTestCase {
    private let t = Date(timeIntervalSince1970: 1_000_000)

    func testClearedStaysAwayAndNewOnesShow() {
        var c = ClearedCount()
        c.report(5, at: t)
        XCTAssertEqual(c.shown, 5)
        c.clear()
        XCTAssertEqual(c.shown, 0)
        c.report(5, at: t)
        XCTAssertEqual(c.shown, 0, "the site says the same number again")
        c.report(6, at: t)
        XCTAssertEqual(c.shown, 1, "one new message")
    }

    func testReadingOnThePageForgetsWhatWasCleared() {
        var c = ClearedCount()
        c.report(5, at: t); c.clear()
        c.report(0, at: t)
        c.report(2, at: t)
        XCTAssertEqual(c.shown, 2)
    }

    func testReloadKeepsItCleared() {
        var c = ClearedCount()
        c.report(5, at: t); c.clear()
        c.pageOpening(at: t)
        c.report(0, at: t.addingTimeInterval(1))
        XCTAssertEqual(c.shown, 0)
        c.report(5, at: t.addingTimeInterval(4))
        XCTAssertEqual(c.shown, 0, "the same five, counted again by the new page")
        c.report(7, at: t.addingTimeInterval(9))
        XCTAssertEqual(c.shown, 2)
    }

    func testRestartKeepsItCleared() {
        var c = ClearedCount(cleared: 3)
        c.pageOpening(at: t)
        c.report(3, at: t.addingTimeInterval(5))
        XCTAssertEqual(c.shown, 0)
    }

    func testNeverHidesWhatMayBeNew() {
        var fewer = ClearedCount(cleared: 5)
        fewer.pageOpening(at: t)
        fewer.report(2, at: t.addingTimeInterval(3))
        XCTAssertEqual(fewer.shown, 2, "read elsewhere meanwhile, so these may be new")
        var late = ClearedCount(cleared: 1)
        late.pageOpening(at: t)
        late.report(0, at: t.addingTimeInterval(3))
        late.report(1, at: t.addingTimeInterval(600))
        XCTAssertEqual(late.shown, 1, "came long after the page opened")
    }
}
