import AppKit
import XCTest

/// Word-finishing has to be off. That is the switch that was parking the cursor on the last
/// letter of "you're" after the spacebar.
final class TypingQuietTests: XCTestCase {
    func testSilenceTurnsOffWordFinishing() {
        let textView = NSTextView(frame: .zero)
        textView.isAutomaticTextCompletionEnabled = true
        textView.inlinePredictionType = .yes
        TypingQuiet.silence(textView)
        XCTAssertFalse(textView.isAutomaticTextCompletionEnabled)
        XCTAssertEqual(textView.inlinePredictionType, .no)
    }

    func testSilenceLeavesSpellingCorrectionOn() {
        let textView = NSTextView(frame: .zero)
        textView.isAutomaticSpellingCorrectionEnabled = true
        TypingQuiet.silence(textView)
        XCTAssertTrue(textView.isAutomaticSpellingCorrectionEnabled)
    }
}
