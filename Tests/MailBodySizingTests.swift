import XCTest

/// The email body gets a real height in the conversation: measured from the page itself, never
/// zero, and capped so one long email can't bury the rest of the thread.
final class MailBodySizingTests: XCTestCase {
    func testUnmeasuredPageGetsAUsableBoxNotZero() {
        XCTAssertEqual(MailBodySizing.height(measured: 0), MailBodySizing.minimum)
        XCTAssertEqual(MailBodySizing.height(measured: -5), MailBodySizing.minimum)
        XCTAssertEqual(MailBodySizing.height(measured: .nan), MailBodySizing.minimum)
        XCTAssertGreaterThan(MailBodySizing.minimum, 0)
    }

    func testAFullyRenderedPageGetsItsOwnHeight() {
        XCTAssertEqual(MailBodySizing.height(measured: 260), 261)
        XCTAssertEqual(MailBodySizing.height(measured: 260.4), 262)
        XCTAssertEqual(MailBodySizing.height(measured: 700), 701)
    }

    func testAShortPageStillGetsTheMinimum() {
        XCTAssertEqual(MailBodySizing.height(measured: 12), MailBodySizing.minimum)
        XCTAssertEqual(MailBodySizing.height(measured: 40), MailBodySizing.minimum)
    }

    func testAVeryLongEmailStopsAtTheCap() {
        XCTAssertEqual(MailBodySizing.height(measured: 1_000_000), MailBodySizing.maximum)
        XCTAssertEqual(MailBodySizing.height(measured: MailBodySizing.maximum), MailBodySizing.maximum)
        XCTAssertEqual(MailBodySizing.height(measured: 5_000), 5_001)
    }
}
