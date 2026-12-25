import XCTest

/// ⌘W must close Settings, not the browser tab behind it.
final class WindowShortcutsTests: XCTestCase {
    func testCommandWClosesSettingsWhenItIsInFront() {
        XCTAssertEqual(WindowShortcuts.commandW(keyWindowIsMain: false, sideWindowInFront: true),
                       .closeSideWindow)
        // Even if the main window is technically key, a closable side window in front wins.
        XCTAssertEqual(WindowShortcuts.commandW(keyWindowIsMain: true, sideWindowInFront: true),
                       .closeSideWindow)
    }

    func testCommandWClosesTheTabOnlyInTheMainWindow() {
        XCTAssertEqual(WindowShortcuts.commandW(keyWindowIsMain: true, sideWindowInFront: false),
                       .closeTab)
    }

    func testCommandWLeavesOtherWindowsAlone() {
        XCTAssertEqual(WindowShortcuts.commandW(keyWindowIsMain: false, sideWindowInFront: false),
                       .leaveToAppKit)
    }

    func testCommandWClosesTheEmailWindowAndNotTheTabBehindIt() {
        // A composer can be both key and main; ⌘W must reach its own Save/Discard prompt.
        XCTAssertEqual(WindowShortcuts.commandW(keyWindowIsMain: true, sideWindowInFront: false,
                                                 composerInFront: true),
                       .leaveToAppKit)
        XCTAssertEqual(WindowShortcuts.commandW(keyWindowIsMain: false, sideWindowInFront: false,
                                                 composerInFront: true),
                       .leaveToAppKit)
    }

    func testCommandLFocusesAddressBarOnlyWhenUnlockedAndAvailable() {
        XCTAssertTrue(WindowShortcuts.commandL(hasAddressBar: true, locked: false))
        XCTAssertFalse(WindowShortcuts.commandL(hasAddressBar: true, locked: true))
        XCTAssertFalse(WindowShortcuts.commandL(hasAddressBar: false, locked: false))
        XCTAssertFalse(WindowShortcuts.commandL(hasAddressBar: false, locked: true))
    }
}
