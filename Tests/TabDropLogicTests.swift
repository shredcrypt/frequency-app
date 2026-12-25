import XCTest

final class TabDropLogicTests: XCTestCase {
    // A window 1000 wide, 700 tall, y up. Top bar across the top, sidebar down the left.
    private let topArea = CGRect(x: 220, y: 650, width: 780, height: 42)
    private let sideArea = CGRect(x: 0, y: 0, width: 220, height: 650)
    private var top: [TabDropLogic.Item] {
        [.init(id: "a", frame: CGRect(x: 230, y: 656, width: 100, height: 30)),
         .init(id: "b", frame: CGRect(x: 334, y: 656, width: 100, height: 30)),
         .init(id: "c", frame: CGRect(x: 438, y: 656, width: 100, height: 30))]
    }
    private var side: [TabDropLogic.Item] {
        [.init(id: "x", frame: CGRect(x: 8, y: 600, width: 204, height: 28)),
         .init(id: "y", frame: CGRect(x: 8, y: 570, width: 204, height: 28)),
         .init(id: "z", frame: CGRect(x: 8, y: 540, width: 204, height: 28))]
    }
    private func hit(_ x: CGFloat, _ y: CGFloat, top: [TabDropLogic.Item]? = nil, side: [TabDropLogic.Item]? = nil,
                     sideArea: CGRect?? = nil, showSidebar: CGRect? = nil, ownWindow: CGRect? = nil) -> TabDropTarget? {
        TabDropLogic.target(at: CGPoint(x: x, y: y), top: top ?? self.top, side: side ?? self.side, topArea: topArea,
                            sideArea: sideArea ?? self.sideArea, ownWindow: ownWindow, showSidebar: showSidebar)
    }

    func testAClickIsNotADrag() {
        XCTAssertFalse(TabDropLogic.began(from: .zero, to: CGPoint(x: 3, y: 3)))
        XCTAssertFalse(TabDropLogic.began(from: .zero, to: CGPoint(x: 5, y: 0)))
        XCTAssertTrue(TabDropLogic.began(from: .zero, to: CGPoint(x: 4, y: 4)))
        XCTAssertTrue(TabDropLogic.began(from: .zero, to: CGPoint(x: 0, y: -6)))
    }

    func testTopBarLeftHalfOfATabLandsInFrontOfIt() {
        XCTAssertEqual(hit(340, 670)?.before, "b")
        XCTAssertEqual(hit(340, 670)?.place, .zone(.top))
        XCTAssertEqual(hit(232, 670)?.before, "a")
    }

    func testTopBarRightHalfLandsInFrontOfTheNext() {
        XCTAssertEqual(hit(400, 670)?.before, "c")
    }

    func testTopBarPastTheLastTabIsTheEnd() {
        let t = hit(900, 670)
        XCTAssertEqual(t?.place, .zone(.top)); XCTAssertNil(t?.before)
        XCTAssertEqual(hit(520, 670)?.before, nil)
    }

    /// The case that was impossible before: the top bar has no tabs left, and still takes a drop.
    func testEmptyTopBarStillTakesADrop() {
        let t = hit(600, 670, top: [])
        XCTAssertEqual(t?.place, .zone(.top)); XCTAssertNil(t?.before)
        XCTAssertTrue(topArea.contains(CGPoint(x: t!.line.midX, y: t!.line.midY)))
    }

    func testSidebarUpperHalfOfARowLandsAboveIt() {
        XCTAssertEqual(hit(100, 595)?.before, "y")   // lower half of x → above y
        XCTAssertEqual(hit(100, 620)?.before, "x")   // upper half of x → above x
        XCTAssertEqual(hit(100, 560)?.before, "z")
        XCTAssertEqual(hit(100, 595)?.place, .zone(.sidebar))
    }

    func testSidebarBelowTheLastRowIsTheEnd() {
        let t = hit(100, 300)
        XCTAssertEqual(t?.place, .zone(.sidebar)); XCTAssertNil(t?.before)
        XCTAssertEqual(t?.line.maxY, 540)
    }

    /// Anywhere in the sidebar column takes a tab, even with no tabs there yet.
    func testWholeSidebarColumnTakesADropWhenItHasNoTabs() {
        for y in stride(from: CGFloat(5), to: 650, by: 40) {
            let t = hit(110, y, side: [])
            XCTAssertEqual(t?.place, .zone(.sidebar), "y=\(y)"); XCTAssertNil(t?.before)
        }
    }

    func testOutsideBothPlacesIsNoDrop() {
        XCTAssertNil(hit(600, 300))
        XCTAssertNil(hit(-20, 300))
    }

    func testSidebarPutAwayOffersTheEdgeStrip() {
        let edge = CGRect(x: 0, y: 0, width: 56, height: 650)
        XCTAssertEqual(hit(20, 300, sideArea: .some(nil), showSidebar: edge)?.place, .showSidebar)
        XCTAssertNil(hit(120, 300, sideArea: .some(nil), showSidebar: edge))
    }

    func testOwnWindowButtonWins() {
        let button = CGRect(x: 950, y: 660, width: 26, height: 22)
        XCTAssertEqual(hit(960, 670, ownWindow: button)?.place, .ownWindow)
    }

    func testLineIsDrawnWhereTheTabLands() {
        XCTAssertEqual(hit(340, 670)?.line.maxX, 334)             // just left of b
        XCTAssertEqual(hit(100, 595)?.line.minY, 598)             // top edge of y
        XCTAssertEqual(hit(100, 595)?.line.minX, 8)
    }

    /// Every point of the top bar and the sidebar gives a landing place: no dead spots.
    func testNoDeadSpotsInsideEitherArea() {
        for x in stride(from: topArea.minX + 1, to: topArea.maxX, by: 13) {
            for y in stride(from: topArea.minY + 1, to: topArea.maxY, by: 7) {
                XCTAssertEqual(hit(x, y)?.place, .zone(.top), "\(x),\(y)")
            }
        }
        for x in stride(from: sideArea.minX + 1, to: sideArea.maxX, by: 17) {
            for y in stride(from: sideArea.minY + 1, to: sideArea.maxY, by: 11) {
                XCTAssertEqual(hit(x, y)?.place, .zone(.sidebar), "\(x),\(y)")
            }
        }
    }

    /// Geometry and rules together: drop each tab at each tab position of the other place.
    func testDropTargetsAppliedToThePlacementMoveTheTab() {
        var p = TabPlacement(order: ["a", "b", "c", "x", "y", "z"], sidebar: ["x", "y", "z"])
        guard let t = hit(100, 595), case .zone(let zone) = t.place else { return XCTFail() }
        p.move("a", to: zone, before: t.before)
        XCTAssertEqual(p.sidebar, ["x", "a", "y", "z"])
        guard let u = hit(340, 670), case .zone(let z2) = u.place else { return XCTFail() }
        p.move("z", to: z2, before: u.before)
        XCTAssertEqual(p.top, ["z", "b", "c"])
    }

    func testDragTabToTopOfMailMovesTabsAboveMail() {
        // Mail is at top (y: 350...650), Tabs below Mail (y: 200...340)
        let mailSec = CGRect(x: 8, y: 350, width: 204, height: 300)
        let sideTabs = [
            TabDropLogic.Item(id: "s1", frame: CGRect(x: 8, y: 300, width: 204, height: 28)),
            TabDropLogic.Item(id: "s2", frame: CGRect(x: 8, y: 260, width: 204, height: 28))
        ]
        let target = TabDropLogic.target(at: CGPoint(x: 100, y: 620), top: top, side: sideTabs,
                                         topArea: topArea, sideArea: sideArea,
                                         mailSection: mailSec, tabsAboveMail: false)
        XCTAssertNotNil(target)
        XCTAssertEqual(target?.place, .zone(.sidebar))
        XCTAssertEqual(target?.before, "s1")
        XCTAssertEqual(target?.moveTabsAboveMail, true)
        XCTAssertEqual(target?.line.minY, min(sideArea.maxY - 3, mailSec.maxY))
    }

    func testDragTabBelowMailMovesTabsBelowMail() {
        // Tabs on top (y: 400...640), Mail below Tabs (y: 50...380)
        let mailSec = CGRect(x: 8, y: 50, width: 204, height: 330)
        let sideTabs = [
            TabDropLogic.Item(id: "s1", frame: CGRect(x: 8, y: 600, width: 204, height: 28)),
            TabDropLogic.Item(id: "s2", frame: CGRect(x: 8, y: 560, width: 204, height: 28))
        ]
        let target = TabDropLogic.target(at: CGPoint(x: 100, y: 150), top: top, side: sideTabs,
                                         topArea: topArea, sideArea: sideArea,
                                         mailSection: mailSec, tabsAboveMail: true)
        XCTAssertNotNil(target)
        XCTAssertEqual(target?.place, .zone(.sidebar))
        XCTAssertEqual(target?.moveTabsAboveMail, false)
        XCTAssertEqual(target?.line.minY, mailSec.minY - 3)
    }

    func testSectionTargetDraggingTabsAboveMail() {
        let mailSec = CGRect(x: 8, y: 300, width: 204, height: 340)
        let tabsSec = CGRect(x: 8, y: 50, width: 204, height: 230)
        let res = TabDropLogic.sectionTarget(dragging: .tabs, at: CGPoint(x: 100, y: 550), sideArea: sideArea,
                                            mailSection: mailSec, tabsSection: tabsSec, tabsAboveMail: false)
        XCTAssertNotNil(res)
        XCTAssertEqual(res?.tabsAboveMail, true)
        XCTAssertEqual(res?.line.minY, mailSec.maxY)
    }

    func testSectionTargetDraggingTabsBelowMail() {
        let mailSec = CGRect(x: 8, y: 300, width: 204, height: 340)
        let tabsSec = CGRect(x: 8, y: 50, width: 204, height: 230)
        let res = TabDropLogic.sectionTarget(dragging: .tabs, at: CGPoint(x: 100, y: 350), sideArea: sideArea,
                                            mailSection: mailSec, tabsSection: tabsSec, tabsAboveMail: false)
        XCTAssertNotNil(res)
        XCTAssertEqual(res?.tabsAboveMail, false)
        XCTAssertEqual(res?.line.minY, mailSec.minY - 3)
    }

    func testSectionTargetDraggingMailBelowTabs() {
        let tabsSec = CGRect(x: 8, y: 400, width: 204, height: 240)
        let mailSec = CGRect(x: 8, y: 50, width: 204, height: 330)
        // Dragging Mail below Tabs (pointer below tabsSec.midY = 520) puts Mail below Tabs (tabsAboveMail = true)
        let res = TabDropLogic.sectionTarget(dragging: .mail, at: CGPoint(x: 100, y: 450), sideArea: sideArea,
                                            mailSection: mailSec, tabsSection: tabsSec, tabsAboveMail: true)
        XCTAssertNotNil(res)
        XCTAssertEqual(res?.tabsAboveMail, true)
        XCTAssertEqual(res?.line.minY, tabsSec.minY - 3)
    }

    func testSectionTargetDraggingMailAboveTabs() {
        let tabsSec = CGRect(x: 8, y: 400, width: 204, height: 240)
        let mailSec = CGRect(x: 8, y: 50, width: 204, height: 330)
        // Dragging Mail above Tabs (pointer above tabsSec.midY = 520) puts Mail above Tabs (tabsAboveMail = false)
        let res = TabDropLogic.sectionTarget(dragging: .mail, at: CGPoint(x: 100, y: 580), sideArea: sideArea,
                                            mailSection: mailSec, tabsSection: tabsSec, tabsAboveMail: true)
        XCTAssertNotNil(res)
        XCTAssertEqual(res?.tabsAboveMail, false)
        XCTAssertEqual(res?.line.minY, tabsSec.maxY)
    }

    func testTopOfMailGoesInFrontOfAFirstTabThatIsScrolledAway() {
        let t = TabDropLogic.target(at: CGPoint(x: 100, y: 600), top: top, side: [], topArea: topArea, sideArea: sideArea,
                                    mailSection: CGRect(x: 8, y: 20, width: 204, height: 620), tabsAboveMail: false, firstSide: "s1")
        XCTAssertEqual(t?.before, "s1")
        XCTAssertEqual(t?.moveTabsAboveMail, true)
    }

    func testReorderingRowsWithMailScrolledAwayLeavesTheSectionsAlone() {
        let rows = [TabDropLogic.Item(id: "s1", frame: CGRect(x: 8, y: 610, width: 204, height: 28)),
                    TabDropLogic.Item(id: "s2", frame: CGRect(x: 8, y: 570, width: 204, height: 28))]
        let t = TabDropLogic.target(at: CGPoint(x: 100, y: 630), top: top, side: rows, topArea: topArea, sideArea: sideArea,
                                    mailSection: nil, tabsAboveMail: false)
        XCTAssertEqual(t?.before, "s1")
        XCTAssertNil(t?.moveTabsAboveMail)
    }

    func testDroppingOnTheNearHalfOfMailKeepsTheSectionsInPlace() {
        let mail = CGRect(x: 8, y: 350, width: 204, height: 290)
        let rows = [TabDropLogic.Item(id: "s1", frame: CGRect(x: 8, y: 300, width: 204, height: 28))]
        let t = TabDropLogic.target(at: CGPoint(x: 100, y: 370), top: top, side: rows, topArea: topArea, sideArea: sideArea,
                                    mailSection: mail, tabsAboveMail: false)
        XCTAssertEqual(t?.before, "s1")
        XCTAssertNil(t?.moveTabsAboveMail)
    }
}
