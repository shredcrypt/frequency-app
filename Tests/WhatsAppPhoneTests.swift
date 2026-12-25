import XCTest

final class WhatsAppPhoneTests: XCTestCase {
    func testValidNumbersAndLinks() {
        XCTAssertEqual(WhatsAppPhone.parse("+62 812-3456-7890"), .valid(e164: "+6281234567890", digits: "6281234567890"))
        XCTAssertEqual(WhatsAppPhone.parse("+1 (415) 555-2671"), .valid(e164: "+14155552671", digits: "14155552671"))
        XCTAssertEqual(WhatsAppPhone.parse("(+62) 812.3456.7890"), .valid(e164: "+6281234567890", digits: "6281234567890"))
        XCTAssertEqual(WhatsAppPhone.parse("0044 7911 123456"), .valid(e164: "+447911123456", digits: "447911123456"))
        XCTAssertEqual(WhatsAppPhone.parse("6281234567890"), .valid(e164: "+6281234567890", digits: "6281234567890"))
        XCTAssertEqual(WhatsAppPhone.parse("\u{202A}+91\u{00A0}98765–43210\u{202C}"), .valid(e164: "+919876543210", digits: "919876543210"))
        XCTAssertEqual(WhatsAppPhone.parse("wa.me/6281234567890"), .valid(e164: "+6281234567890", digits: "6281234567890"))
        XCTAssertEqual(WhatsAppPhone.parse("https://wa.me/6281234567890?text=hi"), .valid(e164: "+6281234567890", digits: "6281234567890"))
        XCTAssertEqual(WhatsAppPhone.parse("https://api.whatsapp.com/send?phone=14155552671&text=yo"), .valid(e164: "+14155552671", digits: "14155552671"))
        XCTAssertEqual(WhatsAppPhone.parse("https://web.whatsapp.com/send/?phone=%2B447911123456"), .valid(e164: "+447911123456", digits: "447911123456"))
        XCTAssertEqual(WhatsAppPhone.parse("whatsapp://send?phone=+6281234567890"), .valid(e164: "+6281234567890", digits: "6281234567890"))
    }

    func testNeedsCountryCodeAndIgnoredQueries() {
        XCTAssertEqual(WhatsAppPhone.parse("081234567890"), .needsCountryCode(digits: "081234567890"))
        XCTAssertEqual(WhatsAppPhone.parse("0812 3456 7890"), .needsCountryCode(digits: "081234567890"))

        XCTAssertEqual(WhatsAppPhone.parse(""), .none)
        XCTAssertEqual(WhatsAppPhone.parse("alice"), .none)
        XCTAssertEqual(WhatsAppPhone.parse("2026"), .none)
        XCTAssertEqual(WhatsAppPhone.parse("12345"), .none)
        XCTAssertEqual(WhatsAppPhone.parse("1234567890123456"), .none)
        XCTAssertEqual(WhatsAppPhone.parse("https://api.whatsapp.com/send?text=hi"), .none)
        XCTAssertEqual(WhatsAppPhone.parse("order #12345678"), .none)
    }
}
