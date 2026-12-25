import Foundation

/// Parses a phone number (or wa.me / WhatsApp send link) typed into the chat search bar.
/// Mirrors `whatsapp.NormalizePhone` in the Go core so the UI only offers the row when valid.
enum WhatsAppPhoneParse: Equatable {
    case valid(e164: String, digits: String)
    case needsCountryCode(digits: String)
    case none
}

enum WhatsAppPhone {
    static func parse(_ raw: String) -> WhatsAppPhoneParse {
        var s = stripInvisible(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !s.isEmpty else { return .none }

        if let linkPhone = phoneFromWhatsAppLink(s) {
            s = stripInvisible(linkPhone.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !s.isEmpty else { return .none }
        }

        if s.hasPrefix("(+") {
            s = "+" + s.dropFirst(2)
        }

        var hasPlus = false
        if s.hasPrefix("+") {
            hasPlus = true
            s.removeFirst()
        }

        var digits = ""
        digits.reserveCapacity(15)
        for ch in s {
            if ch.isASCII && ch.isNumber {
                digits.append(ch)
            } else if isPhoneSeparator(ch) {
                continue
            } else {
                return .none
            }
        }

        if !hasPlus && digits.hasPrefix("00") && digits.count > 2 {
            digits.removeFirst(2)
        }
        guard digits.count >= 7 && digits.count <= 15 else { return .none }
        if digits.hasPrefix("0") {
            return .needsCountryCode(digits: digits)
        }
        return .valid(e164: "+\(digits)", digits: digits)
    }

    private static func stripInvisible(_ s: String) -> String {
        String(s.unicodeScalars.filter { scalar in
            // Unicode Format characters (LTR/RTL marks, bidi isolates, BOM, zero-width spaces)
            scalar.properties.generalCategory != .format
        })
    }

    private static func isPhoneSeparator(_ ch: Character) -> Bool {
        switch ch {
        case " ", "\t", "\u{00A0}", "\u{202F}", "-", "–", "—", "(", ")", ".", "/":
            return true
        default:
            return false
        }
    }

    private static func phoneFromWhatsAppLink(_ s: String) -> String? {
        let low = s.lowercased()
        let candidate: String
        if low.hasPrefix("wa.me/") || low.hasPrefix("api.whatsapp.com/") || low.hasPrefix("web.whatsapp.com/") {
            candidate = "https://" + s
        } else if low.hasPrefix("https://") || low.hasPrefix("http://") || low.hasPrefix("whatsapp://") {
            candidate = s
        } else {
            return nil
        }
        guard let comps = URLComponents(string: candidate) else { return nil }
        let host = comps.host?.lowercased() ?? ""
        let scheme = comps.scheme?.lowercased() ?? ""
        if host == "wa.me" || host == "www.wa.me" {
            let trimmed = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed.split(separator: "/").first.map(String.init)
        }
        if host == "api.whatsapp.com" || host == "web.whatsapp.com" || scheme == "whatsapp" {
            return comps.queryItems?.first(where: { $0.name == "phone" })?.value
        }
        return nil
    }
}
