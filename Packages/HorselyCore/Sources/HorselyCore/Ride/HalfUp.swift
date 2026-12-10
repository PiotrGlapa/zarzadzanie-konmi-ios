// Zaokrąglanie HALF_UP „od zera" na `Decimal`.
// Odpowiednik Androida `RoundingMode.HALF_UP` z odchyleniem od zera — przy remisie (0,5) oddala od zera.

import Foundation

/// Enum zaokrągleń HALF_UP „od zera" — równoważnik Androida `RoundingMode.HALF_UP` z odchyleniem od zera.
public enum HalfUp {
    /// Zaokrągla `value` do `scale` miejsc po przecinku, HALF_UP „od zera".
    /// Przykład: `2.345` → `2.35`, `-2.345` → `-2.35`, `2.5` → `3`.
    public static func round(_ value: Decimal, scale: Int) -> Decimal {
        let handler = NSDecimalNumberHandler(roundingMode: .plain, scale: Int16(scale), raiseOnExactness: false, raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false)
        let number = NSDecimalNumber(decimal: value)
        return number.rounding(accordingToBehavior: handler).decimalValue
    }

    /// `BigDecimal.setScale(scale, RoundingMode.HALF_UP)`: zaokrągla jak `round` i zapisuje dokładnie `scale` miejsc po przecinku
    /// (`21`, 1 → `21.0`) — skala jest widoczna w `DecimalText.text`, jak w liczbach z Androida.
    public static func setScale(_ value: Decimal, scale: Int) -> Decimal {
        let rounded = round(value, scale: scale)
        var text = DecimalText.text(rounded)
        if scale > 0 {
            if !text.contains(".") { text += "." }
            let fraction = text.split(separator: ".", omittingEmptySubsequences: false).last?.count ?? 0
            text += String(repeating: "0", count: max(0, scale - fraction))
        }
        return DecimalText.parse(text) ?? rounded
    }

    /// Liczba `unscaled · 10^−scale` zapisana ze skalą `scale` (`500`, 2 → `5.00`), jak `BigDecimal(unscaled, scale)` w Javie.
    static func decimal(unscaled: Int64, scale: Int) -> Decimal {
        var digits = String(unscaled.magnitude)
        if scale > 0 {
            if digits.count <= scale { digits = String(repeating: "0", count: scale - digits.count + 1) + digits }
            digits.insert(".", at: digits.index(digits.endIndex, offsetBy: -scale))
        }
        return DecimalText.parse((unscaled < 0 ? "-" : "") + digits) ?? Decimal(unscaled)
    }
}
