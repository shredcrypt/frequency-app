import XCTest

final class SettingsSearchTests: XCTestCase {
    func testEmptyQueryShowsEverythingInPageOrder() {
        XCTAssertEqual(SettingsSearch.matches(""), SettingsIndex.all)
        XCTAssertEqual(SettingsSearch.matches("   "), SettingsIndex.all)
    }

    func testMatchesLabel() {
        let r = SettingsSearch.matches("touch id")
        XCTAssertEqual(r.first, SettingsIndex.lock)
    }

    func testMatchesHelpText() {
        // "watch history" is only in the help under the YouTube tracking switch.
        XCTAssertEqual(SettingsSearch.matches("watch history"), [SettingsIndex.ytTracking])
    }

    func testCaseAccentsAndPunctuationIgnored() {
        XCTAssertTrue(SettingsSearch.matches("h.264").contains(SettingsIndex.ytH264))
        XCTAssertTrue(SettingsSearch.matches("YOUTUBE").contains(SettingsIndex.ytLean))
        XCTAssertTrue(SettingsSearch.matches("snoopér").contains(SettingsIndex.snooper))
    }

    func testEveryWordMustMatch() {
        XCTAssertTrue(SettingsSearch.matches("youtube comments").contains(SettingsIndex.ytComments))
        XCTAssertFalse(SettingsSearch.matches("youtube comments").contains(SettingsIndex.ytQueue))
    }

    func testLabelMatchesRankAboveHelpMatches() {
        // "memory" is in the label of nothing but the help/keywords of several; "keep everything" is a label.
        let r = SettingsSearch.matches("loaded")
        XCTAssertEqual(r.first, SettingsIndex.keepLoaded)
    }

    func testSearchesSectionNamesAndOtherTabs() {
        XCTAssertTrue(SettingsSearch.matches("undo send").contains(SettingsIndex.mailUndo))
        XCTAssertTrue(SettingsSearch.matches("pairing").contains(SettingsIndex.phonePair))
        XCTAssertEqual(Set(SettingsSearch.matches("safety").map(\.section)), ["Safety"])
    }

    func testNoMatch() {
        XCTAssertTrue(SettingsSearch.matches("zzqx").isEmpty)
        XCTAssertEqual(SettingsSearch.noMatchLine("  zzqx "), "No settings match “zzqx”.")
    }

    func testEveryEntryIsOnARealTabAndUnique() {
        for e in SettingsIndex.all { XCTAssertTrue(SettingsSearch.sections.contains(e.section), e.title) }
        XCTAssertEqual(Set(SettingsIndex.all.map(\.id)).count, SettingsIndex.all.count)
        XCTAssertEqual(Set(SettingsSearch.sections).count, SettingsSearch.sections.count)
    }

    func testAIOnWebsitesIsFound() {
        for words in ["take it slow", "ai websites", "click and type"] {
            XCTAssertEqual(SettingsSearch.matches(words).first?.section, "AI on Websites", words)
        }
    }

    func testPlace() {
        XCTAssertEqual(SettingsIndex.ytLean.place, "Browser › YouTube")
    }

    func testStudioModeSectionIsFirstAndSearchable() {
        XCTAssertEqual(SettingsSearch.sections.first, "Studio Mode")
        XCTAssertEqual(SettingsSearch.matches("studio").first, SettingsIndex.studioMode)
    }
}
