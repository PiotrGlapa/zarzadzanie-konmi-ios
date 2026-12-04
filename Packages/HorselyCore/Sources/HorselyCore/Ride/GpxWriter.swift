// Zapis trasy jako GPX 1.1 (MAP-06; port `GpxWriter.kt` z Androida 3.0.2). Dla tej samej trasy tekst jest identyczny z Androidem:
// kolejność elementów, przestrzenie nazw, wcięcia, ucieczka znaków, liczby jak `BigDecimal.valueOf(x).toPlainString()`, czasy jak
// `DateTimeFormatter.ISO_INSTANT`. Plik zawiera współrzędne — powstaje tylko na żądanie użytkownika i nie trafia do dziennika.

import Foundation

/// Błąd zapisu GPX: trasa bez punktów albo współrzędna poza zakresem (`message` po polsku, bez wartości współrzędnych).
public struct GpxError: Error, Sendable, Equatable {
    public let message: String

    static let noPoints = GpxError(message: "Trasa bez punktów nie jest poprawnym plikiem GPX.")
    static let latitude = GpxError(message: "Szerokość geograficzna poza zakresem.")
    static let longitude = GpxError(message: "Długość geograficzna poza zakresem.")
}

/// Zapis trasy jako GPX 1.1: jedna ścieżka `<trk>`, na każdy odcinek bez pauzy osobny `<trkseg>`, punkty `<trkpt lat lon>` z `<ele>`,
/// `<time>` (UTC, `Z`) i rozszerzeniem `zk:` z chodem i rytmem.
public enum GpxWriter {
    public static let mimeType = "application/gpx+xml"
    public static let fileExtension = "gpx"

    private static let namespace = "http://www.topografix.com/GPX/1/1"
    private static let zkNamespace = "https://zarzadzanie-konmi/gpx/1"
    private static let creator = "Horsely"
    /// Najwięcej jednostek UTF-16 w jednej części nazwy pliku (Android `String.take`).
    private static let maxNamePart = 60

    /// Dokument GPX (UTF-8). `segments` to odcinki chodów nagrania (offsety w sekundach aktywnych od startu, bez pauz): chód punktu to
    /// odcinek, w którym leży jego czas aktywny. `name` trafia do `<trk><name>`.
    public static func write(track: Track, segments: [GaitSegment], name: String) throws -> Data {
        guard !track.points.isEmpty else { throw GpxError.noPoints }
        // Sortowanie stabilne, jak `sortedBy` w Kotlinie.
        let ordered = segments.enumerated()
            .sorted { ($0.element.startOffsetSeconds, $0.offset) < ($1.element.startOffsetSeconds, $1.offset) }
            .map(\.element)

        var text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        text += "<gpx version=\"1.1\" creator=\"\(escape(creator))\" xmlns=\"\(namespace)\" xmlns:zk=\"\(zkNamespace)\">\n"
        text += "  <trk>\n    <name>\(escape(name))</name>\n"

        let pauses = track.pauses.filter { $0.endMillis > $0.startMillis }
        var segmentIndex = 0
        var previous: TrackPoint?
        var open = false
        for point in track.points {
            // Punkt w środku pauzy nie istnieje (nagranie wstrzymane) — pomijamy go, żeby nie rysować linii przez przerwę.
            if pauses.contains(where: { point.tMillis > $0.startMillis && point.tMillis < $0.endMillis }) { continue }
            if open, let last = previous, pauses.contains(where: { $0.startMillis < point.tMillis && $0.endMillis > last.tMillis }) {
                text += "    </trkseg>\n"
                open = false
            }
            if !open {
                text += "    <trkseg>\n"
                open = true
            }
            let active = activeSeconds(startedAtMillis: track.startedAtMillis, tMillis: point.tMillis, pauses: pauses)
            while segmentIndex + 1 < ordered.count, active >= ordered[segmentIndex + 1].startOffsetSeconds { segmentIndex += 1 }
            var gait: Gait?
            if segmentIndex < ordered.count, active >= ordered[segmentIndex].startOffsetSeconds { gait = ordered[segmentIndex].gait }
            try writePoint(&text, point, gait)
            previous = point
        }
        if open { text += "    </trkseg>\n" }
        text += "  </trk>\n</gpx>\n"
        return Data(text.utf8)
    }

    /// `Grom_2026-11-12_Teren.gpx`: znaki spoza `[\p{L}\p{N}_-]` zamieniamy na `_` (polskie litery zostają), puste nazwy dostają
    /// zastępniki.
    public static func fileName(horseName: String, date: LocalDate, trainingType: String) -> String {
        "\(namePart(horseName, fallback: "Kon"))_\(date)_\(namePart(trainingType, fallback: "Trening")).\(fileExtension)"
    }

    private static func namePart(_ value: String, fallback: String) -> String {
        var scalars = Array(value.unicodeScalars)[...]
        while let first = scalars.first, isKotlinWhitespace(first) { scalars = scalars.dropFirst() }
        while let last = scalars.last, isKotlinWhitespace(last) { scalars = scalars.dropLast() }
        var result = String.UnicodeScalarView()
        var length = 0
        for scalar in scalars {
            let kept: Unicode.Scalar = isNameScalar(scalar) ? scalar : "_"
            length += UTF16.width(kept)
            if length > maxNamePart { break }
            result.append(kept)
        }
        return result.isEmpty ? fallback : String(result)
    }

    /// `Char.isWhitespace` z Kotlina: kategorie Zs, Zl, Zp oraz U+0009…U+000D i U+001C…U+001F.
    private static func isKotlinWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09 ... 0x0D, 0x1C ... 0x1F: return true
        default:
            switch scalar.properties.generalCategory {
            case .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }
    }

    /// `[\p{L}\p{N}_-]`.
    private static func isNameScalar(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "_" || scalar == "-" { return true }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    private static func writePoint(_ text: inout String, _ point: TrackPoint, _ gait: Gait?) throws {
        guard point.lat.isFinite, point.lat >= -90, point.lat <= 90 else { throw GpxError.latitude }
        guard point.lon.isFinite, point.lon >= -180, point.lon <= 180 else { throw GpxError.longitude }
        text += "      <trkpt lat=\"\(number(point.lat))\" lon=\"\(number(point.lon))\">\n"
        if let altitude = point.altM, altitude.isFinite { text += "        <ele>\(number(altitude))</ele>\n" }
        text += "        <time>\(instant(point.tMillis))</time>\n"
        let cadence = point.cadence.flatMap { $0.isFinite ? $0 : nil }
        if gait != nil || cadence != nil {
            text += "        <extensions>"
            if let gait { text += "<zk:gait>\(gait.rawValue)</zk:gait>" }
            if let cadence { text += "<zk:cadence>\(number(cadence))</zk:cadence>" }
            text += "</extensions>\n"
        }
        text += "      </trkpt>\n"
    }

    /// Czas aktywny punktu (bez pauz) w pełnych sekundach od startu nagrania — tak liczone są offsety odcinków chodów. Arytmetyka
    /// z zawijaniem jak `Long` w Kotlinie (uszkodzona trasa nie przerywa programu).
    private static func activeSeconds(startedAtMillis: Int64, tMillis: Int64, pauses: [Pause]) -> Int {
        var paused: Int64 = 0
        for pause in pauses {
            let from = max(pause.startMillis, startedAtMillis)
            let to = min(pause.endMillis, tMillis)
            if to > from { paused &+= to &- from }
        }
        return Int(Int32(truncatingIfNeeded: max(tMillis &- startedAtMillis &- paused, 0) / 1000))
    }

    /// Chwila w UTC jak `DateTimeFormatter.ISO_INSTANT` dla milisekund: bez ułamka dla pełnej sekundy, inaczej trzy cyfry.
    static func instant(_ millis: Int64) -> String {
        var seconds = millis / 1000
        var fraction = millis % 1000
        if fraction < 0 {
            fraction += 1000
            seconds -= 1
        }
        var days = seconds / 86_400
        var rest = seconds % 86_400
        if rest < 0 {
            rest += 86_400
            days -= 1
        }
        let date = LocalDate(dayNumber: Int(days))
        let year = (date.year > 9999 ? "+" : date.year < 0 ? "-" : "") + padded(abs(date.year), 4)
        var text = "\(year)-\(padded(date.month, 2))-\(padded(date.day, 2))"
        text += "T\(padded(Int(rest / 3600), 2)):\(padded(Int(rest / 60 % 60), 2)):\(padded(Int(rest % 60), 2))"
        if fraction != 0 { text += ".\(padded(Int(fraction), 3))" }
        return text + "Z"
    }

    private static func padded(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    /// Liczba jak `BigDecimal.valueOf(x).toPlainString()` w Javie: kropka dziesiętna, bez zapisu wykładniczego. Cyfry to najkrótszy
    /// zapis liczby (`Double.description`, jak `Double.toString`); Java poza przedziałem [10⁻³, 10⁷) przechodzi przez notację
    /// wykładniczą, więc np. `0.00001` daje „0.000010”, a `1e7` „10000000” (bez „.0”).
    static func number(_ value: Double) -> String {
        var text = Substring(value.description)
        let negative = text.first == "-"
        if negative { text = text.dropFirst() }
        var exponent = 0
        if let marker = text.firstIndex(of: "e") {
            exponent = Int(text[text.index(after: marker)...]) ?? 0
            text = text[..<marker]
        }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        var digits = String(parts[0]) + (parts.count > 1 ? String(parts[1]) : "")
        // Wykładnik w notacji naukowej: wartość = d₁,d₂d₃… · 10^scientific.
        var scientific = parts[0].count - 1 + exponent
        while digits.first == "0" {
            digits.removeFirst()
            scientific -= 1
        }
        while digits.last == "0" { digits.removeLast() }
        if digits.isEmpty { return "0.0" }
        let sign = negative ? "-" : ""

        if scientific >= 0, scientific < 7 {
            let whole = digits.prefix(scientific + 1)
            let zeros = String(repeating: "0", count: scientific + 1 - whole.count)
            let fraction = digits.dropFirst(scientific + 1)
            return "\(sign)\(whole)\(zeros).\(fraction.isEmpty ? "0" : fraction)"
        }
        if scientific < 0, scientific >= -3 {
            return "\(sign)0.\(String(repeating: "0", count: -scientific - 1))\(digits)"
        }
        // Mantysa Javy ma co najmniej jedną cyfrę po kropce („1.0E-5”) i ta cyfra zostaje w skali.
        let mantissa = digits.count == 1 ? digits + "0" : digits
        let scale = mantissa.count - 1 - scientific
        if scale <= 0 { return sign + mantissa + String(repeating: "0", count: -scale) }
        let unscaled = String(repeating: "0", count: max(0, scale + 1 - mantissa.count)) + mantissa
        return "\(sign)\(unscaled.dropLast(scale)).\(unscaled.suffix(scale))"
    }

    /// Zamiana znaków specjalnych XML i usunięcie znaków niedozwolonych w XML 1.0 (sterujące, U+FFFE, U+FFFF).
    private static func escape(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result.append(contentsOf: "&amp;".unicodeScalars)
            case "<": result.append(contentsOf: "&lt;".unicodeScalars)
            case ">": result.append(contentsOf: "&gt;".unicodeScalars)
            case "\"": result.append(contentsOf: "&quot;".unicodeScalars)
            case "'": result.append(contentsOf: "&apos;".unicodeScalars)
            case "\t", "\n", "\r": result.append(scalar)
            default:
                if scalar.value >= 0x20, scalar.value != 0xFFFE, scalar.value != 0xFFFF { result.append(scalar) }
            }
        }
        return String(result)
    }
}
