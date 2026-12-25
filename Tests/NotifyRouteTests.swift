import XCTest

final class NotifyRouteTests: XCTestCase {
    func testWhatsAppNotifiesWhenNothingElseApplies() {
        XCTAssertEqual(NotifyRoute.decide(.init(network: "whatsapp")), .banner)
    }

    func testWorkModeHoldsPersonalChatsAndSaysSo() {
        let r = NotifyRoute.decide(.init(network: "whatsapp", space: "personal", workMode: true))
        XCTAssertEqual(r, .heldWorkMode(card: false))
        XCTAssertFalse(r.postsNotification)
        XCTAssertTrue(r.logText.contains("Work Mode"))
        XCTAssertEqual(NotifyRoute.decide(.init(network: "whatsapp", space: "work", workMode: true)), .banner)
    }

    func testRealSignalMessageGetsTheCardLikeTheTestButton() {
        XCTAssertEqual(NotifyRoute.decide(.init(network: "signal", aiCards: true)), .card)
    }

    func testAICardWaitsInPendingDuringWorkModeInsteadOfVanishing() {
        XCTAssertEqual(NotifyRoute.decide(.init(network: "signal", workMode: true, aiCards: true)), .heldWorkMode(card: true))
    }

    func testPausedOrLockedShowsNotificationAndPendingCard() {
        XCTAssertEqual(NotifyRoute.decide(.init(network: "signal", aiCards: true, aiPaused: true)), .cardPending)
        XCTAssertEqual(NotifyRoute.decide(.init(network: "telegram", aiCards: true, locked: true)), .cardPending)
        XCTAssertTrue(NotifyRoute.cardPending.postsNotification)
    }

    func testQuietChatsAndOpenChat() {
        XCTAssertEqual(NotifyRoute.decide(.init(network: "whatsapp", muted: true)), .quiet("muted"))
        XCTAssertEqual(NotifyRoute.decide(.init(network: "whatsapp", archived: true)), .quiet("archived"))
        XCTAssertEqual(NotifyRoute.decide(.init(network: "whatsapp", lowPriority: true)), .quiet("low priority"))
        XCTAssertEqual(NotifyRoute.decide(.init(network: "whatsapp", viewing: true, workMode: true)), .viewing)
    }

    func testEveryNetworkTakesTheSamePath() {
        for n in ["whatsapp", "signal", "telegram", "imessage", "messenger", "linkedin", "fanvue", "gmail", "imap"] {
            XCTAssertEqual(NotifyRoute.decide(.init(network: n, aiCards: true)), .card, n)
            XCTAssertEqual(NotifyRoute.decide(.init(network: n)), .banner, n)
        }
    }

    func testOneCardOnlyAndNothingWhenFine() {
        XCTAssertNil(NotifyProblem.current(workMode: false, heldCount: 0, heldApps: [], workCardHidden: false, macStyle: 2, styleCardDismissed: false))
        let held = NotifyProblem.current(workMode: true, heldCount: 3, heldApps: ["WhatsApp", "Signal"], workCardHidden: false, macStyle: 1, styleCardDismissed: false)
        XCTAssertEqual(held, .workModeHolding(count: 3, apps: ["WhatsApp", "Signal"]))
        XCTAssertTrue(held!.text.contains("3 personal messages from WhatsApp and Signal"))
        XCTAssertEqual(NotifyProblem.current(workMode: true, heldCount: 3, heldApps: [], workCardHidden: true, macStyle: 1, styleCardDismissed: false), .disappear)
        XCTAssertNil(NotifyProblem.current(workMode: false, heldCount: 0, heldApps: [], workCardHidden: false, macStyle: 1, styleCardDismissed: true))
        XCTAssertEqual(NotifyProblem.current(workMode: false, heldCount: 0, heldApps: [], workCardHidden: false, macStyle: 0, styleCardDismissed: false), .notificationsOff)
    }
}
