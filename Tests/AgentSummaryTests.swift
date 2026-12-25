import XCTest

final class AgentSummaryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func testIdleBeforeAnyTask() {
        let pill = AgentSummary.pill(AgentHistory(), now: t0)
        XCTAssertEqual(pill, AgentSummary.Pill(text: "No background task", tone: .idle))
    }

    func testRunningShowsLatestStep() {
        var h = AgentHistory()
        h.begin(label: "Fansly 1", host: "fansly.com", at: t0)
        XCTAssertEqual(AgentSummary.pill(h, now: t0).text, "Starting Fansly 1…")
        h.step("Opening Fansly 1…", at: at(1))
        h.step("Fansly 1 · Statistics", at: at(3))
        let pill = AgentSummary.pill(h, now: at(4))
        XCTAssertEqual(pill, AgentSummary.Pill(text: "Fansly 1 · Statistics", tone: .running))
    }

    func testDoneShowsLastAndRelativeTime() {
        var h = AgentHistory()
        h.begin(label: "Fansly 1", host: "fansly.com", at: t0)
        h.step("Reading Fansly 1…", at: at(1))
        h.finish(failure: nil, note: "4,120 characters", at: at(5))
        XCTAssertEqual(AgentSummary.pill(h, now: at(5 + 180)),
                       AgentSummary.Pill(text: "Last: Fansly 1 read · 3 min ago", tone: .done))
        XCTAssertEqual(AgentSummary.headline(h.latest, now: at(5 + 180)),
                       "Fansly 1 was read 3 min ago. 4,120 characters.")
    }

    func testFailedIsOnePlainLine() {
        var h = AgentHistory()
        h.refused(label: "Fansly 1", host: "fansly.com", reason: "needs the VPN", at: t0)
        XCTAssertEqual(AgentSummary.pill(h, now: at(10)),
                       AgentSummary.Pill(text: "Last task failed — Fansly 1 needs the VPN", tone: .failed))
        XCTAssertNil(h.current)
        XCTAssertEqual(h.latest?.steps.count, 1)
    }

    func testRelativeTimeBoundaries() {
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(0)), "just now")
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(44)), "just now")
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(45)), "1 min ago")
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(59 * 60)), "59 min ago")
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(3600)), "1 h ago")
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(23 * 3600)), "23 h ago")
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(24 * 3600)), "yesterday")
        XCTAssertEqual(AgentSummary.relative(from: t0, to: at(4 * 86400)), "4 d ago")
        // A clock that moved backwards never says something odd.
        XCTAssertEqual(AgentSummary.relative(from: at(100), to: t0), "just now")
    }

    func testStepsAreTrimmedToThirtyAndRepeatsMerge() {
        var h = AgentHistory()
        h.begin(label: "Profile 2", host: "youtube.com", at: t0)
        h.step("same", at: at(1))
        h.step("same", at: at(2))
        XCTAssertEqual(h.current?.steps.count, 1)
        for i in 0..<45 { h.step("step \(i)", at: at(TimeInterval(10 + i))) }
        let steps = h.current?.steps ?? []
        XCTAssertEqual(steps.count, 30)
        XCTAssertEqual(steps.last?.text, "step 44")
        XCTAssertEqual(steps.first?.text, "step 15")
    }

    func testOnlyFiveTasksAreKept() {
        var h = AgentHistory()
        for i in 0..<8 {
            h.begin(label: "Job \(i)", host: "", at: at(TimeInterval(i * 10)))
            h.finish(failure: nil, note: nil, at: at(TimeInterval(i * 10 + 1)))
        }
        XCTAssertEqual(h.jobs.count, 5)
        XCTAssertEqual(h.jobs.first?.label, "Job 3")
        XCTAssertEqual(h.latest?.label, "Job 7")
    }

    func testFinishTwiceAndStepAfterFinishDoNothing() {
        var h = AgentHistory()
        h.begin(label: "Fansly 2", host: "", at: t0)
        h.finish(failure: "couldn't find \"Statistics\"", note: nil, at: at(2))
        h.finish(failure: nil, note: "later", at: at(9))
        h.step("late step", at: at(10))
        XCTAssertEqual(h.latest?.outcome, .failed("couldn't find \"Statistics\""))
        XCTAssertEqual(h.latest?.ended, at(2))
        XCTAssertTrue(h.latest?.steps.isEmpty ?? false)
    }

    func testSeveralTasksRunSideBySide() {
        var h = AgentHistory()
        let a = h.begin(label: "Instagram 1", host: "", at: t0)
        let b = h.begin(label: "Profile 2", host: "", at: at(5))
        XCTAssertEqual(h.running.map(\.id), [a, b])
        h.step("Instagram 1 · click", at: at(6), id: a)
        XCTAssertEqual(h.running[0].steps.last?.text, "Instagram 1 · click")
        XCTAssertTrue(h.running[1].steps.isEmpty)
        XCTAssertEqual(AgentSummary.pill(h, now: at(7)).text, "2 AI tasks running")
        h.setPaused(true, id: a)
        XCTAssertEqual(AgentSummary.pill(h, now: at(7)).text, "2 AI tasks · 1 paused")
        h.finish(failure: nil, note: nil, at: at(8), id: b)
        XCTAssertEqual(AgentSummary.pill(h, now: at(9)).text, "Paused · Instagram 1")
        h.finish(failure: nil, note: nil, at: at(10), id: a)
        XCTAssertEqual(h.latest?.id, a, "the one that ended last")
    }

    func testARunningTaskIsNeverTrimmed() {
        var h = AgentHistory()
        let long = h.begin(label: "Long", host: "", at: t0)
        for i in 0..<9 {
            let id = h.begin(label: "Short \(i)", host: "", at: at(TimeInterval(i + 1)))
            h.finish(failure: nil, note: nil, at: at(TimeInterval(i + 1)), id: id)
        }
        XCTAssertEqual(h.jobs.count, 5)
        XCTAssertEqual(h.current?.id, long)
    }

    func testElapsedLabel() {
        XCTAssertEqual(AgentSummary.elapsed(from: t0, to: at(7)), "+7s")
        XCTAssertEqual(AgentSummary.elapsed(from: t0, to: at(125)), "+2m 5s")
    }
}
