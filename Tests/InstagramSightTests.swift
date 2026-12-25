import XCTest

/// When a message counts as sent: the conversation from before the press, and exactly this message after it.
final class InstagramSightTests: XCTestCase {
    private func lines(_ s: [String]) -> [InstagramSight.Line] {
        s.map { l in
            let p = l.split(separator: ":", maxSplits: 1).map(String.init)
            return .init(from: InstagramSight.Side(rawValue: p[0])!, text: p[1])
        }
    }
    private func chat(_ s: [String], around: [String] = []) -> InstagramSight.Chat {
        .init(lines: lines(s), draft: "", send: "text", loading: false, around: around)
    }
    private func arrival(_ m: String, _ before: [String], _ now: [String], around: [String] = [], alerts: [String] = []) -> InstagramSight.Arrival {
        InstagramSight.arrival(of: m, before: chat(before), now: chat(now, around: around), alertsBefore: [], alertsNow: alerts)
    }

    func testArrives() {
        XCTAssertEqual(arrival("hey", [], ["us:hey"]), .arrived)
        XCTAssertEqual(arrival("hey", [], ["note:Today 5:01", "us:hey", "us:Seen just now"]), .arrived)
        XCTAssertEqual(arrival("hey", ["them:hi", "us:hello"], ["them:hi", "us:hello", "us:hey"]), .arrived)
        XCTAssertEqual(arrival("hey", ["them:hi"], ["them:hi", "us:hey", "them:oh hi!"]), .arrived, "they answered at once")
        XCTAssertEqual(arrival("hi ❤️  you", ["them:hi"], ["them:hi", "us:hi ❤ you"]), .arrived, "the same text, written another way")
        XCTAssertEqual(arrival("yes", ["us:yes", "them:ok?"], ["us:yes", "them:ok?", "us:yes"]), .arrived)
        XCTAssertEqual(arrival("Seen", ["them:hi"], ["them:hi", "us:Seen", "us:Seen"]), .arrived, "with Instagram's own word under it")
        XCTAssertEqual(arrival("look https://example.com", ["them:hi"], ["them:hi", "us:look https://example.com", "us:Example Domain"]), .arrived, "with a card for the link")
        XCTAssertEqual(arrival("did it not send earlier?", ["them:hi"], ["them:hi", "us:did it not send earlier?"]), .arrived)
    }

    func testOnlyTheNewestOrMoreOfTheOldIsDrawn() {
        XCTAssertEqual(arrival("a", ["us:a", "them:b", "us:c"], ["us:c", "us:a"]), .arrived)
        XCTAssertEqual(arrival("a", ["us:a", "them:b", "us:c"], ["them:b", "us:c"]), .notThere)
        XCTAssertEqual(arrival("a", ["them:b", "us:c"], ["us:a", "them:x", "them:b", "us:c"]), .notThere, "an older copy appeared above")
        XCTAssertEqual(arrival("a", ["them:b", "us:c"], ["us:a", "them:x", "them:b", "us:c", "us:a"]), .arrived)
        XCTAssertEqual(arrival("a", ["them:b", "us:ok"], ["us:ok", "them:x", "them:b", "us:ok", "us:a"]), .arrived, "more of the old on top, starting with a line like the last one")
        XCTAssertEqual(arrival("a", ["us:ok"], ["them:x", "us:ok", "us:a"]), .arrived)
        XCTAssertEqual(arrival("a", ["them:b"], []), .unclear)
        XCTAssertEqual(arrival("yes", ["us:yes"], ["us:yes", "us:yes"]), .unclear, "added below, or an older one above?")
        // It can't be told whether the one "yes" is the old one or the new one.
        XCTAssertNotEqual(arrival("yes", ["them:b", "us:yes"], ["us:yes"]), .arrived)
        XCTAssertNotEqual(arrival("yes", ["us:yes", "us:yes"], ["us:yes"]), .arrived)
    }

    func testDoesNotArrive() {
        XCTAssertEqual(arrival("yes", ["us:yes"], ["us:yes"]), .notThere)
        XCTAssertEqual(arrival("yes", ["them:ok?"], ["them:ok?", "them:yes"]), .notThere, "they wrote the same word")
        XCTAssertEqual(arrival("a", [], []), .notThere)
        XCTAssertEqual(arrival("a", [], ["us:a", "us:b"]), .unclear, "old messages that were drawn late")
        XCTAssertEqual(arrival("a", ["them:b"], ["them:something else", "us:a"]), .unclear)
        XCTAssertEqual(arrival("a", ["them:b"], ["them:b", "us:a", "us:a"]), .unclear)
    }

    func testInstagramSaysNo() {
        for notice in ["us:Couldn't send", "note:Message not delivered", "them:Failed to send. Tap to retry"] {
            XCTAssertEqual(arrival("hey", ["them:hi"], ["them:hi", "us:hey", notice]), .refused, notice)
        }
        XCTAssertEqual(arrival("send", ["them:hi"], ["them:hi", "us:send", "us:Couldn't send"]), .refused)
        XCTAssertEqual(arrival("couldn't send", ["them:hi"], ["them:hi", "us:couldn't send", "us:Message not sent"]), .refused)
        XCTAssertEqual(arrival("couldn't send", ["them:hi"], ["them:hi", "us:couldn't send", "us:couldn't send"]), .unclear)
        XCTAssertEqual(arrival("hey", ["them:hi"], ["them:hi", "us:hey"], around: ["Failed to send"]), .refused, "an icon or a bar in the chat")
        XCTAssertEqual(arrival("hey", ["them:hi"], ["them:hi", "us:hey"], alerts: ["Your message couldn't be sent"]), .refused)
        // An old failure higher up is not about this one.
        XCTAssertEqual(arrival("hey", ["us:hi", "us:Couldn't send"], ["us:hi", "us:Couldn't send", "us:hey"]), .arrived)
    }

    func testLimitAndFollow() {
        var s = InstagramSight(place: .profile, buttons: ["Follow", "Message"], alerts: ["Try Again Later. We restrict certain activity."], asksNotNow: false, chat: nil)
        XCTAssertNotNil(s.warning); XCTAssertNil(s.followed)
        s.alerts = ["We suspect automated behavior on your account"]; XCTAssertNotNil(s.warning)
        s.alerts = ["Turn on notifications"]; s.buttons = ["Requested"]
        XCTAssertNil(s.warning); XCTAssertEqual(s.followed, "Requested")
    }
}
