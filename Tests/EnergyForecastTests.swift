import XCTest

final class EnergyForecastTests: XCTestCase {
    /// Feeds `watts` every two seconds from `from` to `to`, and returns the joules so far.
    private func feed(_ f: inout EnergyForecast, _ joules: Double, watts: Double, _ from: Double, _ to: Double) -> Double {
        var j = joules
        for t in stride(from: from + 2, through: to, by: 2) { j += watts * 2; f.add(j, at: t) }
        return j
    }

    func testNothingUsedYetNeverSaves() {
        var f = EnergyForecast()
        XCTAssertEqual(f.saving(was: .nothing), .nothing)
        f.add(300, at: 0) // joules from long before the first look don't count
        XCTAssertEqual(f.used, 0)
        XCTAssertEqual(f.saving(was: .nothing), .nothing)
    }

    func testBigFilesGetHoursToBeSent() {
        XCTAssertEqual(EnergyForecast.fileTime(bytes: 300_000), 20 * 60)
        XCTAssertEqual(EnergyForecast.fileTime(bytes: 20_000_000), 3 * 3600)
    }

    func testCalmVideoStaysAtFullSpeedForHours() {
        var f = EnergyForecast(), j = 0.0
        f.add(0, at: 0)
        for n in 0..<60 {
            j = feed(&f, j, watts: 0.08, Double(n) * 120, Double(n + 1) * 120)
            XCTAssertEqual(f.saving(was: .nothing), .nothing)
        }
    }

    func testSavingStartsBeforeTheLineAndThenStaysUnderIt() {
        var f = EnergyForecast(), j = 0.0, t = 0.0, saving = EnergyForecast.Saving.nothing, most = 0.0, all = [(0.0, 0.0)]
        f.add(0, at: 0)
        // Ten minutes of the hardest browsing: 1.3 watts at full speed, the saving rate when slowed.
        while t < 600 {
            t += saving == .everything ? 0.5 : 2
            j += (saving == .everything ? EnergyForecast.savingWatts * 0.5 : 1.3 * 2)
            f.add(j, at: t)
            all.append((t, j))
            saving = f.saving(was: saving)
            let start = all.last { $0.0 <= t - 120 } ?? all[0]
            most = max(most, j - start.1)
        }
        XCTAssertLessThan(most, EnergyForecast.limit)
        XCTAssertGreaterThan(most, 30) // it isn't slow all the time for nothing
    }

    func testFullSpeedComesBackAfterACalmSpell() {
        var f = EnergyForecast()
        f.add(0, at: 0)
        let j = feed(&f, 0, watts: 1.5, 0, 30)
        XCTAssertEqual(f.saving(was: .nothing), .everything)
        _ = feed(&f, j, watts: 0.05, 30, 160)
        XCTAssertEqual(f.saving(was: .everything), .nothing)
    }

    func testBackgroundTasksSaveBeforeYourPages() {
        var f = EnergyForecast()
        f.add(0, at: 0); f.add(5, at: 2)
        XCTAssertEqual(f.saving(was: .nothing), .tasks)
        XCTAssertFalse(f.holds(waited: 0))
        f.add(16, at: 4)
        XCTAssertEqual(f.saving(was: .tasks), .everything)
        XCTAssertTrue(f.holds(waited: 0))
        XCTAssertFalse(f.holds(waited: EnergyForecast.longestHold)) // never for ever
    }

    func testAHurryOnlyWhileThereIsRoom() {
        var f = EnergyForecast()
        f.add(0, at: 0); f.add(15, at: 2)
        XCTAssertTrue(f.mayHurry)
        f.add(70, at: 4)
        XCTAssertFalse(f.mayHurry)
    }

    func testACounterThatStartsOverIsNotNegativeUse() {
        var f = EnergyForecast()
        f.add(500, at: 0); f.add(3, at: 2); f.add(4, at: 4)
        XCTAssertEqual(f.used, 1)
    }

    func testUseFromHoursAgoIsNotCountedAsTwoMinutes() {
        var f = EnergyForecast()
        f.add(0, at: 0); f.add(295, at: 7_200); f.add(309, at: 7_202)
        XCTAssertEqual(f.used, 14 + 295 * 118 / 7_200, accuracy: 0.01)
        XCTAssertLessThan(f.worst, 48)
    }

    func testStarvedOnlyOnAFullMac() {
        XCTAssertTrue(EnergyForecast.starved(waited: 0.45, worked: 0.03, passed: 0.5, idle: 0.02))
        XCTAssertFalse(EnergyForecast.starved(waited: 0.45, worked: 0.03, passed: 0.5, idle: 0.6)) // many slowed pages, fast cores free
        XCTAssertFalse(EnergyForecast.starved(waited: 0.05, worked: 0.01, passed: 0.5, idle: 0.02)) // a page with little to do
        XCTAssertFalse(EnergyForecast.starved(waited: 0.3, worked: 0.4, passed: 0.5, idle: 0.02)) // it gets its turns
    }
}
