import Foundation
import Testing
@testable import ShelfCaseKit

@Suite("Typed amounts")
struct MoneyTests {
    @Test(
        "become cents",
        arguments: [
            ("12.50", 1250), ("12", 1200), (" 0.5 ", 50), (".99", 99), ("", 0), ("12.", 1200), ("19.99", 1999),
            ("1.234", nil), ("1.2.3", nil), ("abc", nil), ("-5", nil), (".", nil), ("99999999999", nil),
        ] as [(String, Int?)])
    func cents(text: String, expected: Int?) {
        #expect(Money.cents(from: text, locale: Locale(identifier: "en_US")) == expected)
    }

    @Test("accept a decimal comma where it is usual")
    func comma() {
        #expect(Money.cents(from: "12,50", locale: Locale(identifier: "de_DE")) == 1250)
        #expect(Money.cents(from: "12,50", locale: Locale(identifier: "en_US")) == nil)
    }
}
