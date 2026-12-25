import XCTest

final class SendErrorTextTests: XCTestCase {
    /// The exact text saved on the Telegram message that failed on 13 Dec 2026.
    private let old = "send text:\n    github.com/gotd/td/telegram/message.(*Builder).Text\n        github.com/gotd/td@v0.166.1/telegram/message/text.go:44\n  - rpcDoRequest:\n    github.com/gotd/td/mtproto.(*Conn).invoke\n        github.com/gotd/td@v0.166.1/mtproto/rpc.go:117\n  - rpc error code 400: PEER_ID_INVALID"

    func testOldStackTraceBecomesPlainWords() {
        let s = SendErrorText.plain(old, network: "telegram")
        XCTAssertFalse(s.contains("gotd"))
        XCTAssertFalse(s.contains("PEER_ID"))
        XCTAssertFalse(s.contains("\n"))
        XCTAssertTrue(s.hasPrefix("Telegram wouldn't accept this chat"))
        XCTAssertTrue(s.contains("Try Again"))
    }

    func testUnknownCodeKeepsOnlyTheCode() {
        let s = SendErrorText.plain("x:\n  - rpc error code 400: SOMETHING_NEW", network: "telegram")
        XCTAssertEqual(s, "Telegram refused this message (its reason: SOMETHING_NEW).")
    }

    func testPlainLineFromTheCoreIsShownAsIs() {
        let line = "You blocked this person on Telegram, so the message can't be sent. Unblock them in the Telegram app first."
        XCTAssertEqual(SendErrorText.plain(line, network: "telegram"), line)
    }

    func testEmptyStillSaysSomething() {
        XCTAssertEqual(SendErrorText.plain("  \n ", network: "whatsapp"), "This message wasn't sent.")
    }

    func testMultiLineKeepsLastLineOnly() {
        XCTAssertEqual(SendErrorText.plain("upload:\n  - connection reset by peer", network: "signal"), "connection reset by peer")
    }
}
