import XCTest

final class AppHomeTests: XCTestCase {
    func testRealAppKeepsItsOwnLibrary() {
        let id = "local.frequency.app"
        XCTAssertFalse(AppHome.isTestApp(id))
        XCTAssertEqual(AppHome.supportFolder(bundleID: id), "Frequency")
        XCTAssertEqual(AppHome.logFolder(bundleID: id), "Frequency")
        XCTAssertEqual(AppHome.keychainService(bundleID: id), "Frequency keys")
    }

    func testTestAppDoesNotUseTheRealLibrary() {
        let id = AppHome.testBundleID
        XCTAssertTrue(AppHome.isTestApp(id))
        XCTAssertEqual(AppHome.supportFolder(bundleID: id), "FrequencyTest")
        XCTAssertEqual(AppHome.logFolder(bundleID: id), "FrequencyTest")
        XCTAssertEqual(AppHome.keychainService(bundleID: id), "Frequency test keys")
        XCTAssertNotEqual(AppHome.supportFolder(bundleID: id), AppHome.supportFolder(bundleID: "local.frequency.app"))
        XCTAssertNotEqual(AppHome.keychainService(bundleID: id), AppHome.keychainService(bundleID: "local.frequency.app"))
    }

    func testALinkFromTheTestAppIsNotOpened() {
        XCTAssertFalse(AppHome.shouldOpenLink(fromBundleID: AppHome.testBundleID))
        XCTAssertTrue(AppHome.shouldOpenLink(fromBundleID: "com.apple.Safari"))
        XCTAssertTrue(AppHome.shouldOpenLink(fromBundleID: nil))
    }

    func testPhoneAndOtherAppsAreNotTheTestApp() {
        for id in ["local.frequency.phone", "local.frequency.imessage-agent", ""] {
            XCTAssertFalse(AppHome.isTestApp(id), id)
            XCTAssertEqual(AppHome.supportFolder(bundleID: id), "Frequency", id)
        }
    }

    /// Touching the real Downloads makes macOS ask for permission on screen after every test build.
    func testTheTestAppNeverSavesIntoTheRealDownloads() {
        let real = AppHome.downloadsURL(bundleID: "local.frequency.app")
        let test = AppHome.downloadsURL(bundleID: AppHome.testBundleID)
        XCTAssertEqual(real, FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
        XCTAssertEqual(test.deletingLastPathComponent().lastPathComponent, "FrequencyTest")
        XCTAssertFalse(test.path.hasPrefix(real.path))
    }

    func testEveryAppOwnedFolderIsSeparateForTheTestApp() {
        let real = "local.frequency.app"
        let test = AppHome.testBundleID
        XCTAssertEqual(AppHome.supportURL(bundleID: real).lastPathComponent, "Frequency")
        XCTAssertEqual(AppHome.supportURL(bundleID: test).lastPathComponent, "FrequencyTest")
        XCTAssertEqual(AppHome.logsURL(bundleID: real).lastPathComponent, "Frequency")
        XCTAssertEqual(AppHome.logsURL(bundleID: test).lastPathComponent, "FrequencyTest")
        XCTAssertNotEqual(AppHome.cachesURL(bundleID: real), AppHome.cachesURL(bundleID: test))
        XCTAssertNotEqual(AppHome.streamSupportURL(bundleID: real),
                          AppHome.streamSupportURL(bundleID: test))
        XCTAssertNotEqual(AppHome.streamCachesURL(bundleID: real),
                          AppHome.streamCachesURL(bundleID: test))
        XCTAssertEqual(AppHome.streamDefaultsSuite(bundleID: real), "local.leanstream.app")
        XCTAssertNotEqual(AppHome.streamDefaultsSuite(bundleID: real),
                          AppHome.streamDefaultsSuite(bundleID: test))
    }

    func testTestAppNeverUsesTheRealFavoritesOrHistoryFolder() {
        let real = AppHome.supportURL(bundleID: "local.frequency.app")
        let test = AppHome.supportURL(bundleID: AppHome.testBundleID)
        XCTAssertNotEqual(real, test)
        XCTAssertFalse(test.path.contains("/Application Support/Frequency/"))
        XCTAssertTrue(test.path.hasSuffix("/Application Support/FrequencyTest"))
    }

    func testOnlyTheTestAppKeepsKeysOutOfTheKeychain() {
        // The test app has nothing personal, so a rebuild must never ask for the Mac password.
        XCTAssertFalse(AppHome.keepsKeysInKeychain(bundleID: AppHome.testBundleID))
        for id in ["local.frequency.app", "local.frequency.phone", "local.frequency.imessage-agent", ""] {
            XCTAssertTrue(AppHome.keepsKeysInKeychain(bundleID: id), id)
        }
    }
}
