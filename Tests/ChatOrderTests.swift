import XCTest

final class ChatOrderTests: XCTestCase {
    func testNewestFirstOnlyWithTheBoxAtTheTop() {
        XCTAssertEqual(ChatOrder.drawn([1, 2, 3], newestFirst: false), [1, 2, 3])
        XCTAssertEqual(ChatOrder.drawn([1, 2, 3], newestFirst: true), [3, 2, 1])
    }

    func testTimeLineAtTheStartAndAfterHalfAnHourEitherWay() {
        let m: Int64 = 60_000
        XCTAssertTrue(ChatOrder.startsBlock(0, above: nil))
        XCTAssertFalse(ChatOrder.startsBlock(30 * m, above: 0))
        XCTAssertTrue(ChatOrder.startsBlock(31 * m, above: 0))
        XCTAssertFalse(ChatOrder.startsBlock(0, above: 30 * m))
        XCTAssertTrue(ChatOrder.startsBlock(0, above: 31 * m))
    }

    func testTheCommandBarFindsTheBoxByItsOwnWordsOnly() {
        for q in ["mov", "message box", "box", "Bottom", "top", "move message box to the bottom", "Move Message Box to the B", "move message box to the top"] {
            XCTAssertTrue(BoxPlaceSearch.matches(q), q)
        }
        for q in ["", "tom", "Tom", "to", "t", "the", "maya", "box maya", "tab"] { XCTAssertFalse(BoxPlaceSearch.matches(q), q) }
    }

    private func move(_ y: CGFloat, old: CGFloat, new: CGFloat, end: CGFloat = 5000, window: Bool = false) -> CGFloat? {
        TopEdge.offset(y, start: 0, end: end, old: old, new: new, windowResized: window)
    }

    func testAtTheNewestMessageItStaysThere() {
        XCTAssertNil(move(0, old: 700, new: 600))
        XCTAssertEqual(move(5, old: 700, new: 600), 0)
        XCTAssertEqual(move(5, old: 700, new: 600, window: true), 0)
    }

    func testReadingOlderTheTextStaysOnItsSpot() {
        XCTAssertEqual(move(1000, old: 700, new: 600), 1100) // the box grew 100: the list starts 100 lower
        XCTAssertEqual(move(1100, old: 600, new: 700), 1000)
        XCTAssertNil(move(1000, old: 700, new: 700))
    }

    func testNeverPastEitherEnd() {
        XCTAssertEqual(move(60, old: 600, new: 700), 0)
        XCTAssertEqual(move(4950, old: 700, new: 600), 5000)
    }

    func testAWindowGettingTallerDoesNotMoveIt() {
        XCTAssertNil(move(1000, old: 700, new: 900, window: true))
    }
}
