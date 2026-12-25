import XCTest

final class SendProgressTextTests: XCTestCase {
    private func line(_ status: String, _ reason: String = "", left: Int = 0, _ sent: Int64? = nil, _ total: Int64? = nil) -> String {
        SendProgressText.line(status: status, reason: reason, networkName: "Signal", secondsLeft: left, sent: sent, total: total)
    }

    func testWhileUploading() {
        XCTAssertEqual(line("sending"), "Getting ready…")
        XCTAssertEqual(line("sending", "", 5_100_000, 12_000_000), "Sending 42% · 5 of 12 MB")
        XCTAssertEqual(line("sending", "", 1_500_000, 3_000_000), "Sending 50% · 1.5 of 3.0 MB")
        XCTAssertEqual(line("sending", "", 100, 40_000), "Sending 0% · 1 of 40 KB")
        XCTAssertEqual(line("sending", "", 500_000_000, 2_000_000_000), "Sending 25% · 0.50 of 2.00 GB")
        XCTAssertEqual(line("sending", "", 10, 10), "Finishing…")
    }

    func testWhileWaiting() {
        XCTAssertEqual(line("queued", "", left: 4), "Goes out in 4 s")
        XCTAssertEqual(line("queued", "", left: 0), "Sending…")
        XCTAssertEqual(line("queued", "Waiting for Signal to reconnect"), "Waiting for Signal to reconnect…")
        XCTAssertEqual(line("queued", "The connection to Signal was too slow or dropped."), "The connection to Signal was too slow or dropped. Trying again…")
        XCTAssertEqual(line("queued", "waiting for connection"), "Waiting for Signal to connect…")
    }

    func testSelfSendAsksAreLimited() {
        func parse(_ extra: [String: Any]) -> Result<AgentJob.Request, AgentJob.ParseError> {
            AgentJob.parse(try! JSONSerialization.data(withJSONObject: ["id": "1", "op": "self-send"].merging(extra) { $1 }))
        }
        guard case .success(let r) = parse(["site": "signal", "files": ["/tmp/a.mp4"], "message": "hi"]) else { return XCTFail("signal") }
        XCTAssertEqual(r.files, ["/tmp/a.mp4"])
        for bad in [["site": "telegram", "files": ["/tmp/a"]], ["site": "whatsapp", "files": ["/tmp/a"]], ["site": "signal"],
                    ["site": "signal", "files": ["a.mp4"]], ["site": "signal", "files": ["/tmp/../etc/x"]]] as [[String: Any]] {
            guard case .failure(.badSelf) = parse(bad) else { return XCTFail("\\(bad)") }
        }
    }
}
