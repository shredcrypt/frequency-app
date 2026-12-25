import XCTest

final class TabPlacementTests: XCTestCase {
    private func make(_ order: String, side: String = "") -> TabPlacement {
        TabPlacement(order: order.map(String.init), sidebar: side.map(String.init))
    }
    private func s(_ list: [String]) -> String { list.joined() }

    func testStartsWithEverythingOnTop() {
        let p = make("abcd")
        XCTAssertEqual(s(p.top), "abcd")
        XCTAssertEqual(s(p.sidebar), "")
        XCTAssertEqual(p.zone(of: "a"), .top)
        XCTAssertNil(p.zone(of: "z"))
    }

    func testDuplicatesAndUnknownSidebarIDsAreDropped() {
        let p = TabPlacement(order: ["a", "b", "a", "c"], sidebar: ["c", "zz", "c", "b"])
        XCTAssertEqual(s(p.order), "abc")
        XCTAssertEqual(s(p.sidebar), "cb")
        XCTAssertEqual(s(p.top), "a")
    }

    /// The reported bug: a tab moved to the sidebar could not be dragged back.
    func testTopToSidebarAndBackAgain() {
        var p = make("abcd")
        p.move("b", to: .sidebar, before: nil)
        XCTAssertEqual(s(p.top), "acd"); XCTAssertEqual(s(p.sidebar), "b")
        p.move("b", to: .top, before: "c")
        XCTAssertEqual(s(p.top), "abcd"); XCTAssertEqual(s(p.sidebar), "")
    }

    func testEveryTabCanGoToTheSidebarAndEveryOneCanComeBack() {
        var p = make("abcd")
        for id in ["a", "b", "c", "d"] { p.move(id, to: .sidebar, before: nil) }
        XCTAssertEqual(s(p.top), ""); XCTAssertEqual(s(p.sidebar), "abcd")
        for id in ["d", "a", "c", "b"] { p.move(id, to: .top, before: nil) }
        XCTAssertEqual(s(p.top), "dacb"); XCTAssertEqual(s(p.sidebar), "")
    }

    func testDropInFrontOfATabInEitherPlace() {
        var p = make("abcde", side: "de")
        p.move("a", to: .sidebar, before: "e")
        XCTAssertEqual(s(p.sidebar), "dae"); XCTAssertEqual(s(p.top), "bc")
        p.move("e", to: .top, before: "b")
        XCTAssertEqual(s(p.top), "ebc"); XCTAssertEqual(s(p.sidebar), "da")
        p.move("d", to: .top, before: nil)
        XCTAssertEqual(s(p.top), "ebcd"); XCTAssertEqual(s(p.sidebar), "a")
    }

    func testReorderInsideOnePlace() {
        var p = make("abcde", side: "cde")
        p.move("b", to: .top, before: "a")
        XCTAssertEqual(s(p.top), "ba")
        p.move("e", to: .sidebar, before: "c")
        XCTAssertEqual(s(p.sidebar), "ecd")
        p.move("e", to: .sidebar, before: nil)
        XCTAssertEqual(s(p.sidebar), "cde")
    }

    func testDroppingATabOnItselfChangesNothing() {
        var p = make("abcd", side: "cd")
        let before = p
        p.move("a", to: .top, before: "a")
        p.move("c", to: .sidebar, before: "c")
        XCTAssertEqual(p, before)
        // In front of the tab right after it is also the same place.
        p.move("a", to: .top, before: "b")
        p.move("c", to: .sidebar, before: "d")
        XCTAssertEqual(p, before)
    }

    func testABeforeFromTheOtherPlaceMeansTheEnd() {
        var p = make("abcd", side: "cd")
        p.move("a", to: .sidebar, before: "b")   // b is on top, not in the sidebar
        XCTAssertEqual(s(p.sidebar), "cda")
        p.move("d", to: .top, before: "c")       // c is in the sidebar
        XCTAssertEqual(s(p.top), "bd")
    }

    func testUnknownTabIsIgnored() {
        var p = make("abc", side: "c")
        let before = p
        p.move("z", to: .sidebar, before: nil)
        p.move("z", to: .top, before: "a")
        XCTAssertEqual(p, before)
    }

    // MARK: new tabs

    func testNewTabGoesToTheTopBarNormally() {
        var p = make("abc", side: "c")
        p.add("n", current: "a", sidebarUsable: true)
        XCTAssertEqual(s(p.top), "abn"); XCTAssertEqual(s(p.sidebar), "c")
    }

    /// New tabs always open on the top bar, even while every tab is in the sidebar
    /// or the tab you are on is a sidebar tab.
    func testNewTabGoesToTheTopBarEvenWhenTheSidebarHoldsTheTabs() {
        var p = make("abc", side: "abc")
        p.add("n", current: nil, sidebarUsable: true)
        XCTAssertEqual(s(p.top), "n"); XCTAssertEqual(s(p.sidebar), "abc")
        XCTAssertFalse(p.hidesTopBar(sidebarUsable: true))
        var q = make("abcd", side: "bcd")
        q.add("m", current: "c", sidebarUsable: true)
        XCTAssertEqual(s(q.top), "am"); XCTAssertEqual(s(q.sidebar), "bcd")
    }

    func testNewTabGoesOnTopWhenTheSidebarIsPutAway() {
        var p = make("abc", side: "abc")
        p.add("n", current: "a", sidebarUsable: false)
        XCTAssertEqual(p.zone(of: "n"), .top)
    }

    func testAddingAKnownTabLeavesItAlone() {
        var p = make("abc", side: "c")
        let before = p
        p.add("c", current: "a", sidebarUsable: true)
        XCTAssertEqual(p, before)
    }

    // MARK: the top bar goes away only when it is safe

    func testTopBarHidesOnlyWhenEverythingIsInAVisibleSidebar() {
        XCTAssertTrue(make("abc", side: "abc").hidesTopBar(sidebarUsable: true))
        XCTAssertFalse(make("abc", side: "ab").hidesTopBar(sidebarUsable: true))
        XCTAssertFalse(make("abc", side: "abc").hidesTopBar(sidebarUsable: false))
        XCTAssertFalse(make("", side: "").hidesTopBar(sidebarUsable: true))
    }

    // MARK: closing

    func testClosingShowsTheNeighbourInTheSamePlace() {
        let p = make("abcdef", side: "def")
        XCTAssertEqual(p.afterClosing("a", sidebarUsable: true), "b")
        XCTAssertEqual(p.afterClosing("c", sidebarUsable: true), "b")
        XCTAssertEqual(p.afterClosing("d", sidebarUsable: true), "e")
        XCTAssertEqual(p.afterClosing("f", sidebarUsable: true), "e")
    }

    func testClosingTheLastTabOfAPlaceGoesToTheOtherPlace() {
        XCTAssertEqual(make("abc", side: "bc").afterClosing("a", sidebarUsable: true), "b")
        XCTAssertEqual(make("abc", side: "c").afterClosing("c", sidebarUsable: true), "b")
        XCTAssertNil(make("a").afterClosing("a", sidebarUsable: true))
        XCTAssertNil(make("a", side: "a").afterClosing("a", sidebarUsable: true))
    }

    func testClosingWithTheSidebarPutAwayUsesTheOneRow() {
        XCTAssertEqual(make("abc", side: "b").afterClosing("b", sidebarUsable: false), "c")
    }

    // MARK: ⌘1–⌘9

    func testNumbersFollowWhatIsDrawn() {
        XCTAssertEqual(s(make("abcd", side: "cd").numbered(sidebarUsable: true)), "ab")
        XCTAssertEqual(s(make("abcd", side: "dcba").numbered(sidebarUsable: true)), "dcba")
        XCTAssertEqual(s(make("abcd", side: "cd").numbered(sidebarUsable: false)), "abcd")
    }

    func testMoveAll() {
        var p = make("abcd", side: "c")
        p.moveAll(to: .sidebar)
        XCTAssertEqual(s(p.sidebar), "cabd"); XCTAssertEqual(s(p.top), "")
        p.moveAll(to: .top)
        XCTAssertEqual(s(p.top), "cabd"); XCTAssertEqual(s(p.sidebar), "")
    }

    // MARK: thousands of random drags

    private struct LCG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    /// 20,000 random moves, new tabs and closes. After every single one: no tab lost, none twice,
    /// each in exactly one place, and the tab that moved is where it was dropped.
    func testRandomDragsNeverLoseDuplicateOrStrandATab() {
        var rng = LCG(state: 20261214)
        var p = make("abcdefgh")
        var alive = Set(p.order)
        var next = 0
        for step in 0..<20_000 {
            let roll = Int.random(in: 0..<100, using: &rng)
            if roll < 6, alive.count < 14 {
                let id = "n\(next)"; next += 1
                let usable = Bool.random(using: &rng)
                let current = alive.randomElement(using: &rng)
                let expected = p.placeForNew(current: current, sidebarUsable: usable).zone
                p.add(id, current: current, sidebarUsable: usable)
                alive.insert(id)
                XCTAssertEqual(p.zone(of: id), expected, "step \(step)")
            } else if roll < 10, alive.count > 1, let id = alive.randomElement(using: &rng) {
                let after = p.afterClosing(id, sidebarUsable: true)
                XCTAssertNotNil(after, "step \(step)")
                XCTAssertNotEqual(after, id)
                XCTAssertTrue(after.map(alive.contains) ?? false)
                p.remove(id)
                alive.remove(id)
            } else if let id = alive.randomElement(using: &rng) {
                let zone: TabZone = Bool.random(using: &rng) ? .top : .sidebar
                let pool = (zone == .top ? p.top : p.sidebar)
                let before = Int.random(in: 0..<4, using: &rng) == 0 ? nil : pool.randomElement(using: &rng)
                let others = p.order.filter { $0 != id }
                let othersTop = p.top.filter { $0 != id }, othersSide = p.sidebar.filter { $0 != id }
                p.move(id, to: zone, before: before)
                XCTAssertEqual(p.zone(of: id), zone, "step \(step)")
                // Nobody else changed place or order.
                XCTAssertEqual(p.top.filter { $0 != id }, othersTop, "step \(step)")
                XCTAssertEqual(p.sidebar.filter { $0 != id }, othersSide, "step \(step)")
                XCTAssertEqual(Set(p.order.filter { $0 != id }), Set(others))
                // It landed in front of the tab it was dropped on.
                if let before, before != id {
                    let list = zone == .top ? p.top : p.sidebar
                    if let at = list.firstIndex(of: id) {
                        XCTAssertEqual(list.indices.contains(at + 1) ? list[at + 1] : nil, before, "step \(step)")
                    }
                } else if before == nil {
                    XCTAssertEqual((zone == .top ? p.top : p.sidebar).last, id, "step \(step)")
                }
            }
            // The invariants.
            XCTAssertEqual(Set(p.order), alive, "step \(step)")
            XCTAssertEqual(p.order.count, alive.count, "a tab appears twice at step \(step)")
            XCTAssertEqual(Set(p.top).union(p.sidebar), alive, "step \(step)")
            XCTAssertTrue(Set(p.top).isDisjoint(with: p.sidebar), "step \(step)")
            XCTAssertEqual(p.top.count + p.sidebar.count, alive.count, "step \(step)")
            // Saving and loading gives the same thing back.
            XCTAssertEqual(TabPlacement(order: p.order, sidebar: p.sidebar), p, "step \(step)")
        }
    }

    /// From any mix, every tab can always be brought to either place: nothing is ever stuck.
    func testFromAnyStateEveryTabCanReachBothPlaces() {
        var rng = LCG(state: 7)
        for _ in 0..<500 {
            let ids = (0..<Int.random(in: 1...9, using: &rng)).map { "t\($0)" }
            let side = ids.filter { _ in Bool.random(using: &rng) }.shuffled(using: &rng)
            var p = TabPlacement(order: ids.shuffled(using: &rng), sidebar: side)
            for id in ids {
                p.move(id, to: .sidebar, before: nil); XCTAssertEqual(p.zone(of: id), .sidebar)
                p.move(id, to: .top, before: nil); XCTAssertEqual(p.zone(of: id), .top)
            }
            XCTAssertEqual(p.sidebar, [])
            XCTAssertEqual(Set(p.top), Set(ids))
        }
    }
}
