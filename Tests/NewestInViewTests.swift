import XCTest

/// The newest message stays in view while things appear under the chat (AI draft bar, "typing…",
/// a taller text box), but the list never pulls you down while you read older messages.
final class NewestInViewTests: XCTestCase {
    // At the bottom: 1000 pt of messages, 600 pt visible, scrolled to 400.
    private let atBottom = ScrollEdge(offset: 400, visible: 600, content: 1000, gap: 0)

    func testDraftBarShrinkingTheListScrollsBackToTheNewest() {
        // The AI draft bar takes 88 pt from the bottom; the top stays where it was.
        let shrunk = ScrollEdge(offset: 400, visible: 512, content: 1000, gap: 88)
        let s = ScrollEdge.step(old: atBottom, new: shrunk, following: true)
        XCTAssertTrue(s.following)
        XCTAssertTrue(s.repin)
    }

    func testPhotoLoadingUnderTheNewestScrollsDown() {
        let grown = ScrollEdge(offset: 400, visible: 600, content: 1180, gap: 180)
        XCTAssertTrue(ScrollEdge.step(old: atBottom, new: grown, following: true).repin)
    }

    func testReadingOlderMessagesIsLeftAlone() {
        // You scrolled up...
        let up = ScrollEdge(offset: 100, visible: 600, content: 1000, gap: 300)
        let s1 = ScrollEdge.step(old: atBottom, new: up, following: true)
        XCTAssertFalse(s1.following)
        XCTAssertFalse(s1.repin)
        // ...then the draft bar appears: you stay where you are.
        let shrunk = ScrollEdge(offset: 100, visible: 512, content: 1000, gap: 388)
        let s2 = ScrollEdge.step(old: up, new: shrunk, following: s1.following)
        XCTAssertFalse(s2.following)
        XCTAssertFalse(s2.repin)
    }

    func testScrollingUpWhileRowsGetMeasuredIsNotPulledBack() {
        // The lazy list measures rows as they come into view, so the content height changes in the same step.
        let up = ScrollEdge(offset: 300, visible: 600, content: 1040, gap: 140)
        let s = ScrollEdge.step(old: atBottom, new: up, following: true)
        XCTAssertFalse(s.repin)
        XCTAssertFalse(s.following)
    }

    func testComingBackDownFollowsAgain() {
        let up = ScrollEdge(offset: 100, visible: 600, content: 1000, gap: 300)
        let down = ScrollEdge(offset: 396, visible: 600, content: 1000, gap: 4)
        XCTAssertTrue(ScrollEdge.step(old: up, new: down, following: false).following)
    }

    func testStoppingShortOfTheEndDoesNotFollow() {
        let up = ScrollEdge(offset: 100, visible: 600, content: 1000, gap: 300)
        let almost = ScrollEdge(offset: 370, visible: 600, content: 1000, gap: 30)
        XCTAssertFalse(ScrollEdge.step(old: up, new: almost, following: false).following)
    }

    func testDraftBarGoingAwayKeepsFollowing() {
        // The list grows taller at the end; the scroll view pulls the top up by itself.
        let shrunk = ScrollEdge(offset: 488, visible: 512, content: 1000, gap: 0)
        let grown = ScrollEdge(offset: 400, visible: 600, content: 1000, gap: 0)
        let s = ScrollEdge.step(old: shrunk, new: grown, following: true)
        XCTAssertTrue(s.following)
        XCTAssertFalse(s.repin)
    }

    func testAlreadyAtTheBottomAfterAResizeNeedsNoScroll() {
        let same = ScrollEdge(offset: 312, visible: 688, content: 1000, gap: 0)
        XCTAssertFalse(ScrollEdge.step(old: atBottom, new: same, following: true).repin)
    }
}
