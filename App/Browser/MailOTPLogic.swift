import Foundation

/// A recent incoming email row scanned for one-time verification codes.
struct MailOTPSource: Sendable, Equatable {
    let messageID: Int64
    let sender: String
    let subject: String
    let body: String
    let tsMS: Int64
}

/// One extracted verification code ready to offer in the browser OTP popup.
struct MailOTPCandidate: Identifiable, Hashable, Sendable {
    var id: String { "\(messageID):\(code)" }
    let messageID: Int64
    let code: String
    let senderLabel: String
    let subject: String
    let tsMS: Int64
    let domainScore: Int

    /// Grouped display string (e.g. "123 456" for 6 digits) while `code` stays raw digits for filling.
    var formattedCode: String {
        guard code.count == 6 else { return code }
        let idx = code.index(code.startIndex, offsetBy: 3)
        return "\(code[..<idx]) \(code[idx...])"
    }
}

/// Pure, Foundation-only OTP extraction and ranking from Frequency Mail messages.
enum MailOTPLogic {
    /// Codes older than 15 minutes are ignored so stale emails never clutter the popup.
    static let maxAgeMS: Int64 = 15 * 60 * 1000
    /// Allow small clock skew on incoming mail timestamps.
    static let maxFutureSkewMS: Int64 = 2 * 60 * 1000

    private static let otpKeywords: [String] = [
        "verification code", "verify your", "security code", "one-time", "one time",
        "passcode", "otp", "2fa", "mfa", "two-factor", "two factor",
        "login code", "log in code", "sign-in code", "sign in code", "signin code",
        "confirmation code", "confirm your", "access code", "authentication code",
        "authenticate", "verification pin", "secret code", "temporary code",
        "enter this code", "use code", "your code", "code is", "code:", "pin is", "pin:",
        "verify", "token"
    ]

    private static let rejectBeforePatterns: [String] = [
        "order", "order id", "order is", "invoice", "invoice id", "receipt", "tracking", "tracking id",
        "shipment", "ticket", "ticket id", "case #", "case:", "case id",
        "zip", "postal", "apt", "suite", "po box", "tel", "phone", "call", "ext.",
        "usd", "eur", "gbp", "cad", "aud", "sgd", "total", "amount", "price", "subtotal"
    ]

    private static let genericDomains: Set<String> = [
        "gmail", "googlemail", "yahoo", "outlook", "hotmail", "icloud", "me", "mac",
        "proton", "protonmail", "fastmail", "mail", "email", "noreply", "no-reply",
        "notifications", "notify", "support", "hello", "info", "team", "accounts",
        "account", "auth", "login", "signin", "security", "verify", "mailer",
        "sendgrid", "mailgun", "postmarkapp", "amazonses", "sparkpost", "mandrillapp",
        "com", "net", "org", "io", "co", "app", "dev", "ai", "gov", "edu", "uk", "us"
    ]
    private static let htmlTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let urlRegex = try! NSRegularExpression(pattern: #"https?://\S+"#, options: [.caseInsensitive])
    private static let emailRegex = try! NSRegularExpression(pattern: #"\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#, options: [.caseInsensitive])
    /// Matches 4–8 digit codes, or 3+3 / 4+4 digit codes separated by a single hyphen or space,
    /// while rejecting multi-group phone numbers (e.g. 555-123-4567 or +1 800 555 1234).
    private static let codeRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9$€£¥#+\-])(?<!\d[\- ])(\d{3}[\- ]\d{3}|\d{4}[\- ]\d{4}|\d{4,8})(?![\- ]\d)(?![A-Za-z0-9%])"#
    )
    private static let yearCheckRegex = try! NSRegularExpression(pattern: #"^(19\d{2}|20[0-3]\d)$"#)

    static func extractCandidates(
        from sources: [MailOTPSource],
        site: String,
        nowMS: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        maxResults: Int = 3
    ) -> [MailOTPCandidate] {
        guard maxResults > 0 else { return [] }
        let siteDomain = registrableDomain(fromHostOrURL: site)
        let siteBrand = primaryBrandToken(ofRegistrableDomain: siteDomain)
        var raw: [MailOTPCandidate] = []

        for source in sources {
            let age = nowMS - source.tsMS
            guard age <= maxAgeMS, age >= -maxFutureSkewMS else { continue }
            guard let code = extractBestCode(subject: source.subject, body: source.body) else { continue }
            let score = domainMatchScore(siteDomain: siteDomain, siteBrand: siteBrand, sender: source.sender, subject: source.subject)
            let label = displaySender(source.sender, subject: source.subject)
            raw.append(MailOTPCandidate(
                messageID: source.messageID,
                code: code,
                senderLabel: label,
                subject: source.subject.trimmingCharacters(in: .whitespacesAndNewlines),
                tsMS: source.tsMS,
                domainScore: score
            ))
        }

        raw.sort { lhs, rhs in
            if lhs.domainScore != rhs.domainScore { return lhs.domainScore > rhs.domainScore }
            if lhs.tsMS != rhs.tsMS { return lhs.tsMS > rhs.tsMS }
            return lhs.messageID > rhs.messageID
        }

        var seenCodes = Set<String>()
        var out: [MailOTPCandidate] = []
        for item in raw {
            if seenCodes.insert(item.code).inserted {
                out.append(item)
                if out.count >= maxResults { break }
            }
        }
        return out
    }

    static func extractBestCode(subject: String, body: String) -> String? {
        let cleanSubject = sanitize(subject)
        let cleanBody = sanitize(body)
        let subjectHasOTPContext = containsOTPKeyword(cleanSubject.lowercased())

        if let subjectCode = bestValidCode(in: cleanSubject, inheritContext: subjectHasOTPContext) {
            return subjectCode
        }
        return bestValidCode(in: cleanBody, inheritContext: subjectHasOTPContext)
    }

    /// Returns `nil` when under 45 seconds ("Just now"), otherwise rounded minutes (>= 1).
    static func relativeAgeMinutes(tsMS: Int64, nowMS: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Int? {
        let seconds = max(0, (nowMS - tsMS) / 1000)
        if seconds < 45 { return nil }
        return max(1, Int((seconds + 30) / 60))
    }

    static func relativeAgeText(tsMS: Int64, nowMS: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
        guard let minutes = relativeAgeMinutes(tsMS: tsMS, nowMS: nowMS) else { return "Just now" }
        return "\(minutes)m ago"
    }

    /// Linear-time removal of `<style>...</style>` and `<script>...</script>` blocks (avoids regex backtracking on malformed HTML).
    private static func stripTagBlock(_ input: String, tag: String) -> String {
        let openNeedle = "<" + tag
        let closeNeedle = "</" + tag + ">"
        var result = ""
        result.reserveCapacity(input.count)
        var cursor = input.startIndex
        while cursor < input.endIndex {
            guard let openRange = input.range(of: openNeedle, options: .caseInsensitive, range: cursor..<input.endIndex) else {
                result.append(contentsOf: input[cursor...])
                break
            }
            let afterTag = openRange.upperBound
            let validBoundary = afterTag == input.endIndex || !input[afterTag].isLetter
            if !validBoundary {
                result.append(contentsOf: input[cursor..<afterTag])
                cursor = afterTag
                continue
            }
            result.append(contentsOf: input[cursor..<openRange.lowerBound])
            result.append(" ")
            if let closeRange = input.range(of: closeNeedle, options: .caseInsensitive, range: afterTag..<input.endIndex) {
                cursor = closeRange.upperBound
            } else {
                // Unclosed style/script tag: drop the remainder safely.
                break
            }
        }
        return result
    }

    static func sanitize(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var text = stripTagBlock(stripTagBlock(raw, tag: "style"), tag: "script")
        let fullRange = { NSRange(text.startIndex..<text.endIndex, in: text) }
        text = htmlTagRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: " ")
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#160;", with: " ")
            .replacingOccurrences(of: "&#32;", with: " ")
            .replacingOccurrences(of: "&#x20;", with: " ", options: .caseInsensitive)
            .replacingOccurrences(of: "&#45;", with: "-")
            .replacingOccurrences(of: "&#x2D;", with: "-", options: .caseInsensitive)
            .replacingOccurrences(of: "&#8203;", with: "")
            .replacingOccurrences(of: "&#x200B;", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "&zwnj;", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "&zwj;", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "&ndash;", with: "-")
            .replacingOccurrences(of: "&mdash;", with: "-")
            .replacingOccurrences(of: "&#8211;", with: "-")
            .replacingOccurrences(of: "&#8212;", with: "-")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
        text = urlRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: " ")
        text = emailRegex.stringByReplacingMatches(in: text, range: fullRange(), withTemplate: " ")
        return text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func bestValidCode(in text: String, inheritContext: Bool) -> String? {
        guard !text.isEmpty else { return nil }
        let ns = text as NSString
        let matches = codeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }

        var bestCode: String?
        var bestScore = Int.min

        for match in matches {
            let range = match.range(at: 1)
            let rawToken = ns.substring(with: range)
            let digits = rawToken.filter(\.isNumber)
            guard (4...8).contains(digits.count) else { continue }

            let beforeStart = max(0, range.location - 40)
            let beforeText = ns.substring(with: NSRange(location: beforeStart, length: range.location - beforeStart)).lowercased()
            if isRejectedPrefix(beforeText) { continue }

            let winStart = max(0, range.location - 140)
            let winEnd = min(ns.length, range.location + range.length + 100)
            let window = ns.substring(with: NSRange(location: winStart, length: winEnd - winStart)).lowercased()
            let localContext = containsOTPKeyword(window)

            guard localContext || inheritContext else { continue }

            // Avoid matching plain years like "2026" unless an explicit code label sits immediately before it.
            if digits.count == 4, yearCheckRegex.firstMatch(in: digits, range: NSRange(location: 0, length: 4)) != nil {
                let tightStart = max(0, range.location - 24)
                let tight = ns.substring(with: NSRange(location: tightStart, length: range.location - tightStart)).lowercased()
                let explicitLabel = tight.contains("code") || tight.contains("otp") || tight.contains("pin") || tight.contains("passcode")
                if !explicitLabel { continue }
            }

            var score = 0
            if localContext { score += 40 }
            if digits.count == 6 { score += 20 }
            else if digits.count == 8 || digits.count == 4 { score += 10 }
            if beforeText.contains("code") || beforeText.contains("otp") || beforeText.contains("pin") {
                score += 25
            }

            if score > bestScore {
                bestScore = score
                bestCode = digits
            }
        }
        return bestCode
    }

    private static func containsOTPKeyword(_ lower: String) -> Bool {
        for kw in otpKeywords where lower.contains(kw) { return true }
        return false
    }

    private static func hasWholeWordSuffix(_ text: String, _ suffix: String) -> Bool {
        guard text.hasSuffix(suffix) else { return false }
        if text.count == suffix.count { return true }
        let boundaryIndex = text.index(text.endIndex, offsetBy: -suffix.count)
        let prev = text[text.index(before: boundaryIndex)]
        return !(prev.isLetter || prev.isNumber)
    }

    private static func isRejectedPrefix(_ lowerBefore: String) -> Bool {
        var normalized = lowerBefore
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip trailing colon/dash punctuation so "Order Number:", "Order #:", "Invoice ID:" normalize cleanly.
        while let last = normalized.last, last == ":" || last == "-" || last == "—" {
            normalized.removeLast()
            normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let suffixes = ["", " #", " no", " no.", " number", " id", " is", " id is", " number is", " # is", " no is", " no. is"]
        for token in rejectBeforePatterns {
            for ext in suffixes {
                if hasWholeWordSuffix(normalized, token + ext) {
                    return true
                }
            }
        }
        return false
    }

    private static let multiPartPublicSuffixes: Set<String> = [
        "co.uk", "org.uk", "gov.uk", "ac.uk", "me.uk",
        "com.au", "net.au", "org.au", "edu.au", "gov.au",
        "com.tw", "org.tw", "net.tw", "edu.tw", "gov.tw",
        "co.jp", "or.jp", "ne.jp", "ac.jp", "go.jp",
        "co.nz", "org.nz", "govt.nz",
        "com.sg", "org.sg", "gov.sg",
        "com.hk", "org.hk", "gov.hk",
        "com.br", "org.br", "gov.br",
        "co.kr", "or.kr", "go.kr",
        "com.cn", "org.cn", "gov.cn", "co.in", "com.mx", "co.za"
    ]

    private static let shortNoiseTokens: Set<String> = [
        "my", "go", "id", "no", "to", "in", "at", "on", "of", "by", "or", "is", "it", "be", "as",
        "de", "fr", "jp", "au", "ca", "sg", "tv", "gg", "cc"
    ]

    /// Normalizes a host or URL into its registrable domain (eTLD+1), e.g. `accounts.stripe.com` -> `stripe.com`.
    private static func registrableDomain(fromHostOrURL raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let host: String
        if trimmed.contains("://"), let parsed = URL(string: trimmed)?.host {
            host = parsed.lowercased()
        } else {
            let stripped = trimmed
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            host = String(stripped.prefix { $0 != "/" && $0 != ":" && $0 != "?" && $0 != "#" && $0 != " " })
        }
        let labels = host.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        guard labels.count >= 2, !host.contains(":") else { return nil }
        // Ignore IPv4 numeric literals (e.g. 127.0.0.1) so they never produce bogus brand tokens.
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) { return nil }
        let lastTwo = "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
        if labels.count >= 3, multiPartPublicSuffixes.contains(lastTwo) {
            return "\(labels[labels.count - 3]).\(lastTwo)"
        }
        return lastTwo
    }

    private static func primaryBrandToken(ofRegistrableDomain domain: String?) -> String? {
        guard let domain, let first = domain.split(separator: ".").first.map(String.init) else { return nil }
        guard !first.isEmpty, !genericDomains.contains(first), !shortNoiseTokens.contains(first) else { return nil }
        return first
    }

    private static func senderRegistrableDomain(fromEmailAddress raw: String) -> String? {
        let lower = raw.lowercased()
        guard let at = lower.lastIndex(of: "@") else { return nil }
        let after = lower[lower.index(after: at)...]
        let host = String(after.prefix { $0 != ">" && $0 != " " && $0 != ")" })
        return registrableDomain(fromHostOrURL: host)
    }

    private static func domainMatchScore(siteDomain: String?, siteBrand: String?, sender: String, subject: String) -> Int {
        if let siteDomain, let senderDomain = senderRegistrableDomain(fromEmailAddress: sender),
           siteDomain == senderDomain {
            return 100
        }
        guard let siteBrand else { return 10 }
        // Compare against sender display name (excluding the email address domain so spoofed subdomains never match).
        let senderDisplay = sender.split(separator: "<", maxSplits: 1).first.map(String.init) ?? sender
        if !senderDisplay.contains("@"), textTokens(senderDisplay).contains(siteBrand) {
            return 75
        }
        if textTokens(subject).contains(siteBrand) {
            return 60
        }
        return 10
    }

    private static func textTokens(_ raw: String) -> Set<String> {
        var out = Set<String>()
        for part in raw.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }) {
            let s = String(part)
            if !s.isEmpty, !genericDomains.contains(s), !shortNoiseTokens.contains(s) {
                out.insert(s)
            }
        }
        return out
    }

    private static func displaySender(_ sender: String, subject: String) -> String {
        let trimmed = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lt = trimmed.firstIndex(of: "<") {
            let name = trimmed[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            if !name.isEmpty { return name }
            let email = trimmed[trimmed.index(after: lt)...].trimmingCharacters(in: CharacterSet(charactersIn: "> "))
            if !email.isEmpty { return email }
        }
        if !trimmed.isEmpty { return trimmed }
        let subj = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return subj.isEmpty ? "Frequency Mail" : subj
    }
}
