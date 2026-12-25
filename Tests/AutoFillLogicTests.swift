import XCTest

/// Pins the pure decisions behind Apple Passwords / one-time-code AutoFill in the browser.
final class AutoFillLogicTests: XCTestCase {

    // MARK: classify

    func testPasswordBoxes() {
        XCTAssertEqual(AutoFillLogic.classify(.init(type: "password"), relayKind: "password"), .password)
        XCTAssertEqual(AutoFillLogic.classify(.init(type: "password", autocomplete: "new-password"),
                                              relayKind: "password"), .newPassword)
        XCTAssertTrue(AutoFillFieldKind.newPassword.isPassword)
        XCTAssertFalse(AutoFillFieldKind.oneTimeCode.isPassword)
    }

    func testUsernameBoxStaysUsername() {
        XCTAssertEqual(AutoFillLogic.classify(.init(type: "email", name: "email"), relayKind: "user"), .username)
        XCTAssertEqual(AutoFillLogic.classify(.init(type: "text", autocomplete: "username", name: "username"),
                                              relayKind: "user"), .username)
        // "verifyEmail" says verify but is an email box.
        XCTAssertEqual(AutoFillLogic.classify(.init(type: "text", name: "verifyEmail"), relayKind: "user"), .username)
    }

    func testStandardOneTimeCodeAttribute() {
        let t = AutoFillFieldTraits(type: "text", autocomplete: "one-time-code")
        XCTAssertEqual(AutoFillLogic.classify(t, relayKind: "code"), .oneTimeCode)
        // Even when the page relay thought it was a login box (e.g. name="login").
        let t2 = AutoFillFieldTraits(type: "text", autocomplete: "one-time-code", name: "login")
        XCTAssertEqual(AutoFillLogic.classify(t2, relayKind: "user"), .oneTimeCode)
    }

    func testCodeWordsInNameOrPlaceholder() {
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "tel", name: "otp")))
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "text", id: "verification_code", maxLength: 6)))
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "text", placeholder: "Enter 2FA code")))
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "number", name: "totp")))
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "text", ariaLabel: "Security code")))
        // A plain "code" box counts only when it's short or numeric.
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "code", inputMode: "numeric")))
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "code", maxLength: 6)))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "code")))
    }

    func testNotSignInCodes() {
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "promo_code", maxLength: 8)))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "zip", placeholder: "ZIP code", inputMode: "numeric")))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", placeholder: "Coupon code")))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "postal_code", maxLength: 6)))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "cvc", inputMode: "numeric")))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "password", autocomplete: "one-time-code")))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "email", name: "verification")))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "checkbox", name: "otp")))
        // A long "verification" text box (e.g. a message) is not a code box.
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", name: "verification_note", maxLength: 200)))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "search", name: "q")))
    }

    func testSplitBoxes() {
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "tel", maxLength: 1, splitCount: 6)))
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "text", maxLength: 1, splitCount: 4)))
        XCTAssertTrue(AutoFillLogic.isOneTimeCode(.init(type: "number", maxLength: 1, splitCount: 8)))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", maxLength: 1, splitCount: 3)))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", maxLength: 1, splitCount: 9)))
        XCTAssertFalse(AutoFillLogic.isOneTimeCode(.init(type: "text", maxLength: 4, splitCount: 6)))
    }

    func testTraitsFromRelayDictionary() {
        let t = AutoFillFieldTraits(dict: ["type": "tel", "autocomplete": "one-time-code", "name": "c",
                                           "maxLength": NSNumber(value: 1), "splitCount": NSNumber(value: 6),
                                           "inputMode": "numeric"])
        XCTAssertEqual(t.type, "tel")
        XCTAssertEqual(t.maxLength, 1)
        XCTAssertEqual(t.splitCount, 6)
        XCTAssertEqual(t.inputMode, "numeric")
        let empty = AutoFillFieldTraits(dict: ["maxLength": NSNumber(value: 0)])
        XCTAssertEqual(empty.type, "text")
        XCTAssertNil(empty.maxLength)
        XCTAssertEqual(empty.splitCount, 0)
    }

    // MARK: which popup wins

    func testFrequencyListWinsWhenItHasLogins() {
        XCTAssertEqual(AutoFillLogic.popup(kind: .password, frequencySaved: 2, systemEnabled: true,
                                           privatePage: false, trigger: "click"), .frequencyLogins)
        XCTAssertEqual(AutoFillLogic.popup(kind: .username, frequencySaved: 1, systemEnabled: false,
                                           privatePage: false, trigger: "input"), .frequencyLogins)
    }

    func testApplePasswordsWhenFrequencyHasNothing() {
        XCTAssertEqual(AutoFillLogic.popup(kind: .username, frequencySaved: 0, systemEnabled: true,
                                           privatePage: false, trigger: "focusin"), .systemPasswords)
        XCTAssertEqual(AutoFillLogic.popup(kind: .newPassword, frequencySaved: 0, systemEnabled: true,
                                           privatePage: false, trigger: "click"), .systemPasswords)
        XCTAssertEqual(AutoFillLogic.popup(kind: .password, frequencySaved: 0, systemEnabled: false,
                                           privatePage: false, trigger: "click"), AutoFillPopup.none)
    }

    func testCodesAlwaysGoToTheSystem() {
        XCTAssertEqual(AutoFillLogic.popup(kind: .oneTimeCode, frequencySaved: 5, systemEnabled: true,
                                           privatePage: false, trigger: "focusin"), .systemCode)
        XCTAssertEqual(AutoFillLogic.popup(kind: .oneTimeCode, frequencySaved: 0, systemEnabled: false,
                                           privatePage: false, trigger: "focusin"), AutoFillPopup.none)
    }

    func testNoNativeFieldWhileTyping() {
        XCTAssertEqual(AutoFillLogic.popup(kind: .oneTimeCode, frequencySaved: 0, systemEnabled: true,
                                           privatePage: false, trigger: "input"), AutoFillPopup.none)
        XCTAssertEqual(AutoFillLogic.popup(kind: .password, frequencySaved: 0, systemEnabled: true,
                                           privatePage: false, trigger: "input"), AutoFillPopup.none)
    }

    func testPrivatePagesGetNothing() {
        for kind in [AutoFillFieldKind.username, .password, .newPassword, .oneTimeCode] {
            XCTAssertEqual(AutoFillLogic.popup(kind: kind, frequencySaved: 3, systemEnabled: true,
                                               privatePage: true, trigger: "click"), AutoFillPopup.none)
        }
        XCTAssertEqual(AutoFillLogic.popup(kind: .none, frequencySaved: 3, systemEnabled: true,
                                           privatePage: false, trigger: "click"), AutoFillPopup.none)
    }

    // MARK: codes

    func testCleanCode() {
        XCTAssertEqual(AutoFillLogic.cleanCode("123 456"), "123456")
        XCTAssertEqual(AutoFillLogic.cleanCode("123-456"), "123456")
        XCTAssertEqual(AutoFillLogic.cleanCode(" G-482913 "), "G482913")
        XCTAssertEqual(AutoFillLogic.cleanCode(""), "")
    }

    func testSpreadCodeAcrossBoxes() {
        XCTAssertEqual(AutoFillLogic.spreadCode("482913", boxCount: 6), ["4", "8", "2", "9", "1", "3"])
        XCTAssertEqual(AutoFillLogic.spreadCode("482 913", boxCount: 6), ["4", "8", "2", "9", "1", "3"])
        // Short: remaining boxes are emptied (so a deleted digit disappears from the page too).
        XCTAssertEqual(AutoFillLogic.spreadCode("48", boxCount: 4), ["4", "8", "", ""])
        // Long: extra characters are dropped.
        XCTAssertEqual(AutoFillLogic.spreadCode("12345678", boxCount: 6), ["1", "2", "3", "4", "5", "6"])
        // One box gets the whole cleaned code.
        XCTAssertEqual(AutoFillLogic.spreadCode("123-456", boxCount: 1), ["123456"])
        XCTAssertEqual(AutoFillLogic.spreadCode("", boxCount: 4), ["", "", "", ""])
    }

    func testSystemFillDetection() {
        XCTAssertTrue(AutoFillLogic.looksLikeSystemFill(oldValue: "", newValue: "482913", duringKeyPress: false))
        // Typing one character, or a paste with ⌘V (a key press), is not AutoFill.
        XCTAssertFalse(AutoFillLogic.looksLikeSystemFill(oldValue: "48", newValue: "482", duringKeyPress: false))
        XCTAssertFalse(AutoFillLogic.looksLikeSystemFill(oldValue: "", newValue: "482913", duringKeyPress: true))
        XCTAssertFalse(AutoFillLogic.looksLikeSystemFill(oldValue: "482913", newValue: "", duringKeyPress: false))
    }

    // MARK: placement

    func testOverlayFrameScalesAndClips() throws {
        let f = try XCTUnwrap(AutoFillLogic.overlayFrame(cssX: 10, cssY: 20, cssWidth: 200, cssHeight: 30,
                                                         scale: 1.5, viewWidth: 1000, viewHeight: 800))
        XCTAssertEqual(f.x, 15); XCTAssertEqual(f.y, 30); XCTAssertEqual(f.width, 300); XCTAssertEqual(f.height, 45)
        // Half scrolled off the top: clipped to the visible part.
        let g = try XCTUnwrap(AutoFillLogic.overlayFrame(cssX: 0, cssY: -10, cssWidth: 100, cssHeight: 40,
                                                         scale: 1, viewWidth: 500, viewHeight: 500))
        XCTAssertEqual(g.y, 0); XCTAssertEqual(g.height, 30)
        // Clipped on the right edge.
        let h = try XCTUnwrap(AutoFillLogic.overlayFrame(cssX: 450, cssY: 0, cssWidth: 100, cssHeight: 40,
                                                         scale: 1, viewWidth: 500, viewHeight: 500))
        XCTAssertEqual(h.width, 50)
        // Off screen or tiny: nothing.
        XCTAssertNil(AutoFillLogic.overlayFrame(cssX: 0, cssY: 900, cssWidth: 100, cssHeight: 40,
                                                scale: 1, viewWidth: 500, viewHeight: 500))
        XCTAssertNil(AutoFillLogic.overlayFrame(cssX: 0, cssY: 0, cssWidth: 4, cssHeight: 40,
                                                scale: 1, viewWidth: 500, viewHeight: 500))
        // A bad scale falls back to 1.
        XCTAssertEqual(AutoFillLogic.overlayFrame(cssX: 1, cssY: 1, cssWidth: 50, cssHeight: 20,
                                                  scale: 0, viewWidth: 500, viewHeight: 500)?.width, 50)
    }

    func testUnionOfSplitBoxes() throws {
        let boxes = (0..<6).map { (x: Double(100 + $0 * 50), y: 200.0, width: 40.0, height: 48.0) }
        let u = try XCTUnwrap(AutoFillLogic.union(boxes))
        XCTAssertEqual(u.x, 100); XCTAssertEqual(u.y, 200); XCTAssertEqual(u.width, 290); XCTAssertEqual(u.height, 48)
        XCTAssertNil(AutoFillLogic.union([]))
    }

    func testLogNamesNeverCarryValues() {
        XCTAssertEqual(AutoFillLogic.logName(.oneTimeCode), "one-time code")
        XCTAssertEqual(AutoFillLogic.logName(.password), "password")
    }

    // MARK: closed by a click elsewhere stays closed

    private let closed = AutoFillDismissal(fieldIDs: ["f1", "f2"], at: 100)

    func testNothingClosedMeansAlwaysAllowed() {
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: nil, activeID: "f1", byPointer: false, now: 100), .allow)
    }

    /// The bug: WebKit re-sends focus to the same box the moment the native field closes.
    func testPageFocusOnTheClosedBoxNeverReopensIt() {
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f1", byPointer: false, now: 100.01), .refuse)
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f2", byPointer: false, now: 100.5), .refuse)
        // Not after a while either (tabbing back into it, or the page focusing it again).
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f1", byPointer: false, now: 3600), .refuse)
    }

    func testClickingTheClosedBoxOpensItAgain() {
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f1", byPointer: true, now: 100.2), .allowAndForget)
    }

    func testAnotherBoxIsQuietForOneSecondUnlessClicked() {
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f9", byPointer: false, now: 100.4), .refuse)
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f9", byPointer: true, now: 100.4), .allow)
        // A sign-in page that moves to its password box by itself two seconds later still gets AutoFill.
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f9", byPointer: false, now: 102), .allow)
        XCTAssertEqual(AutoFillLogic.reopen(dismissal: closed, activeID: "f9", byPointer: false, now: 101), .allow)
    }
}
