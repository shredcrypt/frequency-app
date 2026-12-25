import XCTest

/// Safari-style tabs: expand to fill the full bar width when few tabs are open, and shrink smoothly
/// to share the room as more tabs arrive — never scrolling sideways and never clipping.
final class TabLayoutTests: XCTestCase {
    func testFewTabsExpandToFillTheFullStripWidth() {
        // 3 tabs, 2 gaps of 4 = 8 pt of gaps. (1200 - 8) / 3 = 397.33 pt each.
        let w = TabLayout.width(available: 1200, count: 3, preferred: 140)
        XCTAssertEqual(w, (1200 - 8) / 3, accuracy: 0.01)
        XCTAssertEqual(TabLayout.totalWidth(count: 3, tabWidth: w), 1200, accuracy: 0.5)
    }

    func testSingleTabFillsTheEntireBar() {
        let w = TabLayout.width(available: 1000, count: 1, preferred: 140)
        XCTAssertEqual(w, 1000, accuracy: 0.01)
    }

    func testManyTabsShrinkToShareTheRoom() {
        // 10 tabs, 9 gaps of 4 = 36 pt of gaps. (1000 - 36) / 10 = 96.4.
        let w = TabLayout.width(available: 1000, count: 10, preferred: 180)
        XCTAssertEqual(w, 96.4, accuracy: 0.01)
        XCTAssertLessThan(w, 180)
        XCTAssertEqual(TabLayout.totalWidth(count: 10, tabWidth: w), 1000, accuracy: 0.5)
    }

    func testVeryManyTabsKeepShrinkingInsteadOfBeingClipped() {
        // 40 tabs in 300 pt: they get narrow, but every one of them still fits and can be clicked.
        let w = TabLayout.width(available: 300, count: 40, preferred: 140)
        XCTAssertGreaterThan(w, 0)
        XCTAssertEqual(TabLayout.totalWidth(count: 40, tabWidth: w), 300, accuracy: 0.5)
    }

    func testNoTabsUsesThePreferredWidth() {
        XCTAssertEqual(TabLayout.width(available: 800, count: 0, preferred: 140), 140)
        XCTAssertEqual(TabLayout.width(available: 0, count: 4, preferred: 140), 140)
    }

    func testAFullStripFitsWithoutSideScrolling() {
        // 18 tabs at 60 pt + gaps still fits a 1164 pt window when each tab shrinks.
        XCTAssertTrue(TabLayout.fits(available: 1164, count: 18, preferred: 140))
        XCTAssertEqual(TabLayout.totalWidth(count: 18,
                                            tabWidth: TabLayout.width(available: 1164, count: 18, preferred: 140)),
                       1164, accuracy: 0.5)
    }

    func testEveryTabCountFillsTheStripWithoutClipping() {
        for count in [1, 2, 5, 8, 18, 40, 80] {
            let gap = TabLayout.spacing(available: 1164, count: count, preferred: 140)
            let w = TabLayout.width(available: 1164, count: count, preferred: 140, gap: gap)
            XCTAssertTrue(TabLayout.fits(available: 1164, count: count, preferred: 140, gap: gap),
                          "\(count) tabs must all fit")
            XCTAssertEqual(TabLayout.totalWidth(count: count, tabWidth: w, gap: gap), 1164, accuracy: 0.5,
                           "\(count) tabs must fill the full strip width")
        }
    }

    func testHighTabCountsFitInNormalAndCompactModes() {
        for baseGap in [CGFloat(4), CGFloat(2)] {
            for available in [CGFloat(600), CGFloat(820), CGFloat(1164)] {
                for count in [1, 5, 15, 20, 25, 30, 35, 50] {
                    let gap = TabLayout.spacing(available: available, count: count,
                                                preferred: 140, baseGap: baseGap)
                    let width = TabLayout.width(available: available, count: count,
                                                preferred: 140, gap: gap)
                    XCTAssertGreaterThan(width, 0, "\(count) tabs at \(available)pt must stay positive")
                    XCTAssertEqual(TabLayout.totalWidth(count: count, tabWidth: width, gap: gap),
                                   available, accuracy: 0.5,
                                   "\(count) tabs at \(available)pt (baseGap=\(baseGap)) must fill and fit")
                }
            }
        }
    }

    func testVeryNarrowWidthsShrinkSpacingSoTabsStayClickable() {
        for available in [CGFloat(180), CGFloat(300)] {
            for count in [20, 30, 50] {
                let gap = TabLayout.spacing(available: available, count: count,
                                            preferred: 140, baseGap: 4)
                let width = TabLayout.width(available: available, count: count,
                                            preferred: 140, gap: gap)
                XCTAssertLessThan(gap, 4, "crowded strip should tighten spacing")
                XCTAssertGreaterThan(width, 0, "\(count) tabs in \(available)pt must still have clickable width")
                XCTAssertLessThanOrEqual(TabLayout.totalWidth(count: count, tabWidth: width, gap: gap),
                                         available + 0.5)
            }
        }
    }

    func testSpacingStaysAtBaseGapWhenTabsHaveRoom() {
        XCTAssertEqual(TabLayout.spacing(available: 1000, count: 1, preferred: 140, baseGap: 4), 4)
        XCTAssertEqual(TabLayout.spacing(available: 1000, count: 5, preferred: 140, baseGap: 4), 4)
        XCTAssertEqual(TabLayout.spacing(available: 1000, count: 15, preferred: 140, baseGap: 4), 4)
        XCTAssertEqual(TabLayout.spacing(available: 1000, count: 5, preferred: 140, baseGap: 2), 2)
        XCTAssertEqual(TabLayout.width(available: 1000, count: 5, preferred: 140, gap: 2), (1000 - 8) / 5, accuracy: 0.01)
    }
}
