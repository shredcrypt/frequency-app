import AppKit
import WebKit

/// Keeps the Mac from changing what you type inside Frequency.
///
/// Frequency's own boxes: "finish this word for you" is off. It was accepting its own ending of
/// words like "you're" when you pressed the spacebar, and leaving the cursor on the last letter.
/// Web pages: smart quotes, smart dashes, spelling autocorrect and word-finishing are off (see
/// `quietWebPages`). Spelling marks stay everywhere. Nothing here runs while you type: the switches
/// are set once, at launch and when a box or page is made.
enum TypingQuiet {
    static func silence(_ textView: NSTextView) {
        if textView.inlinePredictionType != .no {
            textView.inlinePredictionType = .no
        }
        if textView.isAutomaticTextCompletionEnabled {
            textView.isAutomaticTextCompletionEnabled = false
        }
    }

    /// The Mac's automatic changes to what you type in a web page, all off: smart quotes (" → “),
    /// smart dashes (-- → —) and spelling autocorrect. A page's own editor (Reddit's comment box,
    /// X's post box) keeps its own copy of the text; when WebKit swapped a typed " for “ behind its
    /// back, the editor could lose track and put the cursor somewhere else. Chrome never makes these
    /// changes either. Red spelling marks and your own text replacements (Keyboard settings) stay on.
    /// Frequency's own boxes (chat, email) are not affected: they follow the Mac's Keyboard setting.
    ///
    /// WebKit keeps one copy of these switches for the whole app and reads them from the app's own
    /// settings when its first page is made, so they are written before that, on every launch (a
    /// switch flipped in Edit ▸ Substitutions lasts until the next launch only).
    static let webTextChanges = ["WebAutomaticQuoteSubstitutionEnabled", "WebAutomaticDashSubstitutionEnabled",
                                 "WebAutomaticSpellingCorrectionEnabled"]

    static func quietWebPages() {
        guard !webQuiet else { return }
        webQuiet = true
        let defaults = UserDefaults.standard
        var changed: [String] = []
        for key in webTextChanges where defaults.object(forKey: key) as? Bool != false {
            defaults.set(false, forKey: key)
            changed.append(key)
        }
        if !changed.isEmpty { AppLog.write("typing: web pages no longer change typed quotes, dashes or spelling (\(changed.count) switches set)") }
    }

    /// Also on each page as it is made, in case WebKit read its switches before `quietWebPages` ran.
    static func silence(_ web: WKWebView) {
        quietWebPages()
        for name in ["setAutomaticQuoteSubstitutionEnabled:", "setAutomaticDashSubstitutionEnabled:"] {
            let sel = NSSelectorFromString(name)
            guard web.responds(to: sel) else {
                // Only the saved switch (written at launch) keeps this one off now. Said once.
                if missingSetters.insert(name).inserted { AppLog.write("typing: web pages have no \(name) switch; the saved one is used") }
                continue
            }
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(web.method(for: sel), to: Setter.self)(web, sel, false)
        }
    }

    private static var webQuiet = false
    private static var missingSetters: Set<String> = []

    /// Word-finishing in pages. WebKit's own default is off; set anyway, so no page can have it.
    /// Every page's settings pass through here (`FrequencyWebView` before WebKit copies them).
    static func silence(_ config: WKWebViewConfiguration) {
        if config.allowsInlinePredictions { config.allowsInlinePredictions = false }
    }

    /// Once, at launch. After this, every text box flips the switch as it takes the keyboard.
    static func install() {
        quietWebPages()
        guard !installed else { return }
        installed = true
        let cls: AnyClass = NSTextView.self
        guard let original = class_getInstanceMethod(cls, #selector(NSTextView.becomeFirstResponder)),
              let replacement = class_getInstanceMethod(cls, #selector(NSTextView.fq_quietBecomeFirstResponder))
        else { return }
        method_exchangeImplementations(original, replacement)
    }

    private static var installed = false
}

extension NSTextView {
    @objc func fq_quietBecomeFirstResponder() -> Bool {
        // After the swap, this name is the original becomeFirstResponder.
        let ok = fq_quietBecomeFirstResponder()
        TypingQuiet.silence(self)
        return ok
    }
}
