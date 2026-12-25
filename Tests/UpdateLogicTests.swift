import XCTest

final class UpdateLogicTests: XCTestCase {
    private func staged(_ build: String, id: String = "local.frequency.app", sha: String = "abc") -> StagedUpdate {
        StagedUpdate(build: build, version: "1.\(build)", sha256: sha, bundleID: id, stagedAt: "", repo: nil)
    }

    private let pending = PendingUpdate(expectedBuild: "202612192000", expectedVersion: "1.261219.2000", expectedSHA: "new",
                                        oldBuild: "202612191900", oldVersion: "1.261219.1900",
                                        appPath: "/Applications/Frequency.app", requestedAt: 0)

    func testOffersOnlyANewerCopyOfThisApp() {
        XCTAssertNotNil(UpdateLogic.offer(staged("202612192000"), runningBuild: "202612191900", bundleID: "local.frequency.app"))
        XCTAssertNil(UpdateLogic.offer(staged("202612191900"), runningBuild: "202612191900", bundleID: "local.frequency.app"), "same build")
        XCTAssertNil(UpdateLogic.offer(staged("202612181900"), runningBuild: "202612191900", bundleID: "local.frequency.app"), "older")
        XCTAssertNil(UpdateLogic.offer(staged("202612192000", id: "local.frequency.testapp"), runningBuild: "202612191900",
                                       bundleID: "local.frequency.app"), "the test app's copy never goes into Frequency")
        XCTAssertNil(UpdateLogic.offer(staged("202612192000", sha: ""), runningBuild: "202612191900", bundleID: "local.frequency.app"))
        XCTAssertNil(UpdateLogic.offer(staged("junk"), runningBuild: "202612191900", bundleID: "local.frequency.app"))
        XCTAssertNil(UpdateLogic.offer(nil, runningBuild: "202612191900", bundleID: "local.frequency.app"))
    }

    func testConfirmedOnlyWhenBuildAndProgramFileMatch() {
        let ok = UpdateScriptResult(ok: true, reason: "", installedBuild: "202612192000")
        XCTAssertEqual(UpdateLogic.outcome(pending: pending, result: ok, runningBuild: "202612192000", runningVersion: "1.261219.2000",
                                           runningSHA: "new", runningPath: "/Applications/Frequency.app",
                                           expectedPath: "/Applications/Frequency.app"),
                       .confirmed(version: "1.261219.2000"))
    }

    func testScriptSayingOKIsNotEnough() {
        let ok = UpdateScriptResult(ok: true, reason: "", installedBuild: "202612192000")
        // The script claimed success but the old copy opened.
        guard case .failed(let why) = UpdateLogic.outcome(pending: pending, result: ok, runningBuild: "202612191900",
                                                          runningVersion: "1.261219.1900", runningSHA: "old",
                                                          runningPath: "/Applications/Frequency.app",
                                                          expectedPath: "/Applications/Frequency.app") else { return XCTFail() }
        XCTAssertTrue(why.contains("1.261219.1900"), why)
        // Right number, different program file.
        guard case .failed = UpdateLogic.outcome(pending: pending, result: ok, runningBuild: "202612192000", runningVersion: "1.261219.2000",
                                                 runningSHA: "other", runningPath: "/Applications/Frequency.app",
                                                 expectedPath: "/Applications/Frequency.app") else { return XCTFail() }
        // Opened from somewhere else (a stale copy).
        guard case .failed = UpdateLogic.outcome(pending: pending, result: ok, runningBuild: "202612192000", runningVersion: "1.261219.2000",
                                                 runningSHA: "new", runningPath: "/tmp/Frequency.app",
                                                 expectedPath: "/Applications/Frequency.app") else { return XCTFail() }
        // Program file unreadable.
        guard case .failed = UpdateLogic.outcome(pending: pending, result: ok, runningBuild: "202612192000", runningVersion: "1.261219.2000",
                                                 runningSHA: nil, runningPath: "/Applications/Frequency.app",
                                                 expectedPath: "/Applications/Frequency.app") else { return XCTFail() }
    }

    func testScriptReasonIsShownInFull() {
        let bad = UpdateScriptResult(ok: false, reason: "macOS didn't let the old copy be moved aside, so nothing was changed.", installedBuild: nil)
        let out = UpdateLogic.outcome(pending: pending, result: bad, runningBuild: "202612191900", runningVersion: "1.261219.1900",
                                      runningSHA: "old", runningPath: "/Applications/Frequency.app",
                                      expectedPath: "/Applications/Frequency.app")
        XCTAssertEqual(out, .failed("The update didn't go in: macOS didn't let the old copy be moved aside, so nothing was changed. You're still on version 1.261219.1900."))
        guard case .failed(let none) = UpdateLogic.outcome(pending: pending, result: nil, runningBuild: "202612191900",
                                                           runningVersion: "1.261219.1900", runningSHA: "old",
                                                           runningPath: "/Applications/Frequency.app",
                                                           expectedPath: "/Applications/Frequency.app") else { return XCTFail() }
        XCTAssertTrue(none.contains("never finished"), none)
    }

    func testStagedNoteFromScriptDecodes() throws {
        let json = #"{"build": "202612192000", "version": "1.261219.2000", "sha256": "ab", "bundle_id": "local.frequency.app", "staged_at": "x", "repo": "/r", "auto_apply": true}"#
        let s = try JSONDecoder().decode(StagedUpdate.self, from: Data(json.utf8))
        XCTAssertEqual(s.bundleID, "local.frequency.app")
        XCTAssertEqual(s.build, "202612192000")
        XCTAssertEqual(s.autoApply, true)
    }

    func testStagedCoreUpdateAndSessionStateDecode() throws {
        let coreJSON = #"{"build": "20261220010101", "sha256": "deadbeef", "bundle_id": "local.frequency.app", "staged_at": "2026-12-20T01:01:01Z"}"#
        let core = try JSONDecoder().decode(StagedCoreUpdate.self, from: Data(coreJSON.utf8))
        XCTAssertEqual(core.bundleID, "local.frequency.app")
        XCTAssertEqual(core.sha256, "deadbeef")

        let session = UpdateSessionState(filterKey: "net:whatsapp", splitFilterKey: "web:t1", selectedChatID: 42)
        let roundTrip = try JSONDecoder().decode(UpdateSessionState.self, from: try JSONEncoder().encode(session))
        XCTAssertEqual(roundTrip, session)
    }
}
