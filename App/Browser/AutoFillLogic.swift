import Foundation

// Pure decision code for the browser's AutoFill (compiled into FrequencyTests).
// Foundation only: no AppKit, no WebKit, no logging. `SystemAutoFill.swift` and
// `BrowserModel` call into this; the tests in `Tests/AutoFillLogicTests.swift` pin it.

/// What a web input box is for, as far as AutoFill cares.
enum AutoFillFieldKind: String, Equatable {
    case username
    case password
    /// `autocomplete="new-password"`: macOS can suggest a strong password here.
    case newPassword
    case oneTimeCode
    case none

    var isPassword: Bool { self == .password || self == .newPassword }
}

/// The few attributes of an input box the page relay reports. Never the page text around it.
struct AutoFillFieldTraits: Equatable {
    var type: String = "text"
    var autocomplete: String = ""
    var name: String = ""
    var id: String = ""
    var placeholder: String = ""
    var ariaLabel: String = ""
    var inputMode: String = ""
    /// nil when the page did not set `maxlength`.
    var maxLength: Int?
    /// How many single-character boxes sit together (a "6 boxes" code input). 0 or 1 = one box.
    var splitCount: Int = 0

    init(type: String = "text", autocomplete: String = "", name: String = "", id: String = "",
         placeholder: String = "", ariaLabel: String = "", inputMode: String = "",
         maxLength: Int? = nil, splitCount: Int = 0) {
        self.type = type
        self.autocomplete = autocomplete
        self.name = name
        self.id = id
        self.placeholder = placeholder
        self.ariaLabel = ariaLabel
        self.inputMode = inputMode
        self.maxLength = maxLength
        self.splitCount = splitCount
    }

    /// Reads the dictionary the injected relay posts (`attrs`). Missing keys fall back to defaults.
    init(dict: [String: Any]) {
        func s(_ k: String) -> String { (dict[k] as? String) ?? "" }
        type = s("type").isEmpty ? "text" : s("type")
        autocomplete = s("autocomplete")
        name = s("name")
        id = s("id")
        placeholder = s("placeholder")
        ariaLabel = s("ariaLabel")
        inputMode = s("inputMode")
        if let n = (dict["maxLength"] as? NSNumber)?.intValue, n > 0 { maxLength = n } else { maxLength = nil }
        splitCount = (dict["splitCount"] as? NSNumber)?.intValue ?? 0
    }
}

/// Which popup a focused field gets. Only one is ever shown on a field.
enum AutoFillPopup: Equatable {
    /// Frequency's own saved-login list (Touch ID before every fill).
    case frequencyLogins
    /// A native macOS field over the box, so the Passwords app's AutoFill menu appears.
    case systemPasswords
    /// A native macOS field over the code box(es), so "From Messages" / "From Mail" codes appear.
    case systemCode
    case none
}

/// A native field the person closed by clicking somewhere else: which web boxes it covered, when.
struct AutoFillDismissal: Equatable {
    var fieldIDs: Set<String>
    /// Seconds (any steady clock; only differences are used).
    var at: Double
}

/// May a native field open for a box, after one was closed by a click elsewhere?
enum AutoFillReopen: Equatable {
    case allow
    /// Allow, and the earlier "closed by a click elsewhere" no longer applies to this box.
    case allowAndForget
    case refuse
}

enum AutoFillLogic {
    /// After a click elsewhere, focus events the page (not the person) causes are ignored this long
    /// for boxes other than the one that was closed.
    static let quietAfterDismiss: Double = 1.0

    /// The rule behind "click somewhere else and it goes away, and stays away".
    ///
    /// When the native field closes, the web view takes the keyboard back and WebKit tells the same
    /// web box it has focus again. Without this rule that focus opened the native field straight
    /// away, so it could never be closed.
    /// - The box that was closed opens again only when the person clicks it (`byPointer`). A focus
    ///   the page causes, or tabbing back into it, leaves it closed.
    /// - Any other box: a click always opens it; a focus without a click opens it once
    ///   `quietAfterDismiss` has passed (a sign-in page that moves on to its password or code box).
    static func reopen(dismissal: AutoFillDismissal?, activeID: String, byPointer: Bool, now: Double) -> AutoFillReopen {
        guard let d = dismissal else { return .allow }
        if d.fieldIDs.contains(activeID) { return byPointer ? .allowAndForget : .refuse }
        if byPointer { return .allow }
        return now - d.at >= quietAfterDismiss ? .allow : .refuse
    }

    /// Split code inputs Apple and sites use: 4 to 8 single-character boxes.
    static let splitRange = 4...8

    private static let textTypes: Set<String> = ["text", "tel", "number", "email", "search", ""]

    /// Words that mean "this is a code box, but NOT a sign-in code".
    private static let notACode = [
        "promo", "coupon", "voucher", "discount", "gift", "referral", "invite", "zip", "postal",
        "postcode", "post_code", "country", "area", "currency", "language", "captcha", "color",
        "colour", "product", "barcode", "qr", "source", "redeem", "sort", "iban", "swift", "cvc",
        "cvv", "card",
    ]

    /// Words that mean "this is a sign-in code" on their own.
    private static let strongCodeWords = [
        "one-time-code", "onetimecode", "one_time", "one-time", "onetime", "otp", "totp", "2fa",
        "mfa", "twofactor", "two-factor", "two_factor", "verification", "verify", "verif",
        "passcode", "securitycode", "security-code", "security_code", "security code",
        "authcode", "auth_code", "auth-code", "smscode", "sms_code", "sms-code", "sms code",
        "pincode", "token_code", "login code", "logincode", "login_code",
    ]

    /// Decide what a box is for. `relayKind` is what the page script already decided for login
    /// boxes ("user" / "password"); a code box reports "code".
    static func classify(_ t: AutoFillFieldTraits, relayKind: String) -> AutoFillFieldKind {
        let type = t.type.lowercased()
        let autocomplete = t.autocomplete.lowercased()
        if type == "password" || relayKind == "password" {
            return autocomplete.contains("new-password") ? .newPassword : .password
        }
        if isOneTimeCode(t) { return .oneTimeCode }
        if relayKind == "user" { return .username }
        return .none
    }

    static func isOneTimeCode(_ t: AutoFillFieldTraits) -> Bool {
        let type = t.type.lowercased()
        guard textTypes.contains(type) else { return false }
        let autocomplete = t.autocomplete.lowercased()
        // The page said so in the standard way. Trust it.
        if autocomplete.split(separator: " ").contains("one-time-code") { return true }
        let hint = [t.name, t.id, t.placeholder, t.ariaLabel, autocomplete]
            .joined(separator: " ").lowercased()
        if notACode.contains(where: { hint.contains($0) }) { return false }
        if type == "email" || autocomplete.contains("email") || autocomplete.contains("username") {
            return false
        }
        // name="verifyEmail" is an email box, even though it says "verify".
        let key = (t.name + " " + t.id).lowercased()
        if key.contains("email") || key.contains("user") { return false }
        // A row of 4–8 single-character boxes is a code input.
        if splitRange.contains(t.splitCount), (t.maxLength ?? 1) <= 1 { return true }
        if strongCodeWords.contains(where: { hint.contains($0) }) {
            // "verification email" style boxes are long; real code boxes are short or numeric.
            if let max = t.maxLength, max > 12 { return false }
            return true
        }
        // A plain "code" box that is short and numeric (e.g. name="code" inputmode="numeric").
        let words = hint.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        if words.contains("code") || words.contains("pin") {
            let numeric = t.inputMode.lowercased() == "numeric" || type == "tel" || type == "number"
            let short = (t.maxLength.map { (4...10).contains($0) }) ?? false
            return numeric || short
        }
        return false
    }

    /// Which popup to show for a focused box.
    /// - frequencySaved: how many of Frequency's own saved logins match this site (0 when its autofill is off).
    /// - trigger: "focusin" / "click" / "input". A native field is never thrown over a box while the
    ///   person is typing in it ("input"); Frequency's list may refresh on input as before.
    static func popup(kind: AutoFillFieldKind, frequencySaved: Int, systemEnabled: Bool,
                      privatePage: Bool, trigger: String) -> AutoFillPopup {
        if privatePage { return .none }
        switch kind {
        case .none:
            return .none
        case .oneTimeCode:
            return systemEnabled && trigger != "input" ? .systemCode : .none
        case .username, .password, .newPassword:
            // Frequency's own list wins when it has something for this site; it carries an
            // "Apple Passwords…" row, so the system list is still one click away (never two popups).
            if frequencySaved > 0 { return .frequencyLogins }
            return systemEnabled && trigger != "input" ? .systemPasswords : .none
        }
    }

    /// The characters of a code worth keeping: letters and digits only ("123 456", "123-456" → "123456").
    static func cleanCode(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(Character.init))
    }

    /// One character per box for a split code input. Extra characters are dropped; missing ones
    /// leave the remaining boxes empty. A single box gets the whole cleaned code.
    static func spreadCode(_ raw: String, boxCount: Int) -> [String] {
        let code = cleanCode(raw)
        guard boxCount > 1 else { return [code] }
        let chars = Array(code)
        return (0..<boxCount).map { $0 < chars.count ? String(chars[$0]) : "" }
    }

    /// True when a change to the native field looks like AutoFill (or a drag) rather than typing:
    /// more than one character arrived at once and no key was being pressed.
    static func looksLikeSystemFill(oldValue: String, newValue: String, duringKeyPress: Bool) -> Bool {
        !duringKeyPress && newValue.count - oldValue.count > 1
    }

    /// Where a native field goes, in the web view's own points (flipped, origin top-left).
    /// CSS points from `getBoundingClientRect` are multiplied by the page zoom × pinch zoom.
    /// The result is kept inside the view so a half-scrolled-away box doesn't put a field off screen.
    static func overlayFrame(cssX: Double, cssY: Double, cssWidth: Double, cssHeight: Double,
                             scale: Double, viewWidth: Double, viewHeight: Double)
        -> (x: Double, y: Double, width: Double, height: Double)? {
        let s = scale > 0 ? scale : 1
        var x = cssX * s, y = cssY * s
        var w = cssWidth * s, h = cssHeight * s
        guard w >= 8, h >= 8 else { return nil }
        // Entirely outside the visible page: nothing to put a field over.
        guard x < viewWidth, y < viewHeight, x + w > 0, y + h > 0 else { return nil }
        if x < 0 { w += x; x = 0 }
        if y < 0 { h += y; y = 0 }
        w = min(w, viewWidth - x)
        h = min(h, viewHeight - y)
        guard w >= 8, h >= 8 else { return nil }
        return (x, y, w, h)
    }

    /// The box that covers several split code boxes.
    static func union(_ rects: [(x: Double, y: Double, width: Double, height: Double)])
        -> (x: Double, y: Double, width: Double, height: Double)? {
        guard let first = rects.first else { return nil }
        var minX = first.x, minY = first.y
        var maxX = first.x + first.width, maxY = first.y + first.height
        for r in rects.dropFirst() {
            minX = min(minX, r.x); minY = min(minY, r.y)
            maxX = max(maxX, r.x + r.width); maxY = max(maxY, r.y + r.height)
        }
        return (minX, minY, maxX - minX, maxY - minY)
    }

    /// How a log line names a box kind. Never a value, never a site.
    static func logName(_ kind: AutoFillFieldKind) -> String {
        switch kind {
        case .username: return "email/username"
        case .password: return "password"
        case .newPassword: return "new password"
        case .oneTimeCode: return "one-time code"
        case .none: return "other"
        }
    }
}
