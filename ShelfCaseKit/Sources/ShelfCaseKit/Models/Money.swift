import Foundation

public enum Money {
    /// The server stores cents in 32 bits.
    static let maximumCents = Decimal(Int32.max)

    /// Cents from what a person typed, `0` for an empty field, `nil` if it is not an amount.
    public static func cents(from text: String, locale: Locale = .current) -> Int? {
        let separator = locale.decimalSeparator ?? "."
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        let parts = trimmed.replacingOccurrences(of: separator, with: ".")
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }), parts.contains(where: { !$0.isEmpty }),
            parts.count == 1 || parts[1].count <= 2,
            let amount = Decimal(string: parts.joined(separator: "."), locale: Locale(identifier: "en_US_POSIX"))
        else { return nil }
        let cents = amount * 100
        return cents <= maximumCents ? NSDecimalNumber(decimal: cents).intValue : nil
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}
