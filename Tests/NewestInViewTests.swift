import XCTest

/// The newest message stays in view while things appear under the chat (AI draft bar, "typing…",
/// a taller text box), but the list never pulls you down while you read older messages.
final class NewestInViewTests: XCTestCase {
    // At the bottom: 1000 pt of messages, 600 pt visible, scrolled to 400.
    private let atBottom = ScrollEdge(offset: 400, visible: 600, content: 1000, gap: 0)

    func testDraftBarShrinkingTheListScrollsBackToTheNewest() {
        // The AI draft bar takes 88 pt from the bottom; the top stays where it was.
        let shrunk = ScrollEdge(offset: 400, visible: 512, content: 1000, gap: 88)
        let s = ScrollEdge.step(old: atBottom, new: shrunk, following: true, person: false)
        XCTAssertTrue(s.following)
        XCTAssertTrue(s.repin)
    }

    func testPhotoLoadingUnderTheNewestScrollsDown() {
        let grown = ScrollEdge(offset: 400, visible: 600, content: 1180, gap: 180)
        XCTAssertTrue(ScrollEdge.step(old: atBottom, new: grown, following: true, person: false).repin)
    }

    func testReadingOlderMessagesIsLeftAlone() {
        // You scrolled up...
        let up = ScrollEdge(offset: 100, visible: 600, content: 1000, gap: 300)
        let s1 = ScrollEdge.step(old: atBottom, new: up, following: true, person: true)
        XCTAssertFalse(s1.following)
        XCTAssertFalse(s1.repin)
        // ...then the draft bar appears: you stay where you are.
        let shrunk = ScrollEdge(offset: 100, visible: 512, content: 1000, gap: 388)
        let s2 = ScrollEdge.step(old: up, new: shrunk, following: s1.following, person: false)
        XCTAssertFalse(s2.following)
        XCTAssertFalse(s2.repin)
    }

    func testScrollingUpWhileRowsGetMeasuredIsNotPulledBack() {
        // The lazy list measures rows as they come into view, so the content height changes in the same step.
        let up = ScrollEdge(offset: 300, visible: 600, content: 1040, gap: 140)
        let s = ScrollEdge.step(old: atBottom, new: up, following: true, person: true)
        XCTAssertFalse(s.repin)
        XCTAssertFalse(s.following)
    }

    func testComingBackDownFollowsAgain() {
        let up = ScrollEdge(offset: 100, visible: 600, content: 1000, gap: 300)
        let down = ScrollEdge(offset: 396, visible: 600, content: 1000, gap: 4)
        XCTAssertTrue(ScrollEdge.step(old: up, new: down, following: false, person: true).following)
    }

    func testStoppingShortOfTheEndDoesNotFollow() {
        let up = ScrollEdge(offset: 100, visible: 600, content: 1000, gap: 300)
        let almost = ScrollEdge(offset: 370, visible: 600, content: 1000, gap: 30)
        XCTAssertFalse(ScrollEdge.step(old: up, new: almost, following: false, person: true).following)
    }

    func testDraftBarGoingAwayKeepsFollowing() {
        // The list grows taller at the end; the scroll view pulls the top up by itself.
        let shrunk = ScrollEdge(offset: 488, visible: 512, content: 1000, gap: 0)
        let grown = ScrollEdge(offset: 400, visible: 600, content: 1000, gap: 0)
        let s = ScrollEdge.step(old: shrunk, new: grown, following: true, person: false)
        XCTAssertTrue(s.following)
        XCTAssertFalse(s.repin)
    }

    func testAlreadyAtTheBottomAfterAResizeNeedsNoScroll() {
        let same = ScrollEdge(offset: 312, visible: 688, content: 1000, gap: 0)
        XCTAssertFalse(ScrollEdge.step(old: atBottom, new: same, following: true, person: false).repin)
    }

    func testTheListMeasuringItsRowsIsNotSomebodyScrolling() {
        // Rows turn out smaller than guessed: the list gets shorter and jumps up by itself.
        let guessed = ScrollEdge(offset: 10_500, visible: 700, content: 11_200, gap: 0)
        let real = ScrollEdge(offset: 3_800, visible: 700, content: 5_900, gap: 1_400)
        let s = ScrollEdge.step(old: guessed, new: real, following: true, person: false)
        XCTAssertTrue(s.following)
        XCTAssertTrue(s.repin)
    }

    func testReachingTheEndByItselfFollowsButAShorterListDoesNot() {
        let up = ScrollEdge(offset: 100, visible: 600, content: 1000, gap: 300)
        XCTAssertTrue(ScrollEdge.step(old: up, new: atBottom, following: false, person: false).following)
        // You are reading older messages and the list below you got shorter: still reading.
        let shorter = ScrollEdge(offset: 100, visible: 600, content: 700, gap: 0)
        XCTAssertFalse(ScrollEdge.step(old: up, new: shorter, following: false, person: false).following)
    }

    func testGlidingToTheTopWithoutAFingerIsNotPulledBack() {
        // Tapping the top of the iPhone's screen: the first steps are tiny and iOS doesn't say somebody is scrolling.
        let first = ScrollEdge(offset: 397, visible: 600, content: 1000, gap: 3)
        let second = ScrollEdge(offset: 393, visible: 600, content: 1000, gap: 7)
        XCTAssertTrue(ScrollEdge.wentUp(atBottom, first))
        // From there on it isn't following any more, and gliding on (also while rows get measured) doesn't restart it.
        let s = ScrollEdge.step(old: first, new: second, following: false, person: false)
        XCTAssertFalse(s.following)
        XCTAssertFalse(s.repin)
        let measured = ScrollEdge(offset: 380, visible: 600, content: 1040, gap: 60)
        XCTAssertFalse(ScrollEdge.step(old: second, new: measured, following: false, person: false).repin)
        // Rows measured, the draft bar and the keyboard are resizes, not somebody going up.
        XCTAssertFalse(ScrollEdge.wentUp(atBottom, ScrollEdge(offset: 300, visible: 600, content: 1040, gap: 140)))
        XCTAssertFalse(ScrollEdge.wentUp(atBottom, ScrollEdge(offset: 400, visible: 512, content: 1000, gap: 88)))
    }

    // MARK: older messages arriving above the ones you read

    @MainActor func testTheMessageAtTheTopOfTheScreenIsTheOneKeptInPlace() {
        let p = ReadingPlace()
        p.spots = [1: .init(top: -90, height: 80, visible: 600), 2: .init(top: -10, height: 60, visible: 600),
                   3: .init(top: 52, height: 30, visible: 600), 4: .init(top: 84, height: 30, visible: 600), 5: .init(top: 640, height: 30, visible: 600)]
        XCTAssertEqual(p.top?.id, 3)
        // One very long message fills the screen.
        p.spots = [2: .init(top: -700, height: 100, visible: 600), 3: .init(top: -300, height: 1400, visible: 600)]
        XCTAssertEqual(p.top?.id, 3)
        p.spots = [:]
        XCTAssertNil(p.top)
    }

    func testTheAnchorPutsTheMessageBackWhereItWas() {
        for s in [ReadingPlace.Spot(top: 74, height: 32, visible: 680), .init(top: -21, height: 32, visible: 680), .init(top: -300, height: 1400, visible: 680)] {
            // scrollTo lines up the point y of the way down the message with the point y of the way down the visible area.
            XCTAssertEqual(s.anchor.y * s.visible - s.anchor.y * s.height, s.top, accuracy: 0.01)
        }
        XCTAssertEqual(ReadingPlace.Spot(top: 5, height: 680, visible: 680).anchor, .top)
    }

    private struct M: Identifiable, Equatable { let id: Int; var ts: Int64 { Int64(id) } }

    func testLoadedOlderPagesStayWhenTheChatIsReadAgain() {
        let loaded = (1...80).map(M.init), latest = (42...81).map(M.init)
        XCTAssertEqual(LoadedPages.older(than: latest, in: loaded, ts: \.ts).map { $0 + latest }, (1...81).map(M.init))
        // Only the latest page was loaded before; nothing to keep.
        XCTAssertNil(LoadedPages.older(than: latest, in: (42...80).map(M.init), ts: \.ts))
        // So many new messages that the pages no longer touch: keeping both would hide a hole.
        XCTAssertNil(LoadedPages.older(than: (200...239).map(M.init), in: loaded, ts: \.ts))
        XCTAssertNil(LoadedPages.older(than: [], in: loaded, ts: \.ts))
    }
}
