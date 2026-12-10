// Teksty raportu „Analiza jazd” wspólne dla ekranu i PDF — port `report/RideAnalysisTexts.kt` z Androida 3.0.2: ostrzeżenie o gwałtownym
// wzroście obciążenia, opis parametrów konia („Grom: własne wagi — kłus 2,5”), opis filtrów, jednostki i skróty liczb z przecinkiem
// oraz treść raportu poza tabelą miesięcy jako wiersze pod tabelą w PDF. Zaokrąglenia HALF_UP na `Decimal`.

import Foundation

/// Rodzaj rekordu raportu, w kolejności sekcji „Rekordy”.
public enum RideRecordKind: String, CaseIterable, Sendable {
    case distance, duration, canter, speed
}

/// Rekord gotowy do pokazania: wartość z jednostką i „data · koń”; `record` niesie trening, do którego prowadzi odnośnik.
public struct RideRecordEntry: Equatable, Sendable {
    public let kind: RideRecordKind
    public let record: RideRecord
    public let value: String
    public let horseName: String
    public let detail: String
}

public enum RideAnalysisTexts {
    public static let warningTitle = "Gwałtowny wzrost obciążenia"

    /// Punkty obciążenia z jednym miejscem po przecinku (`131,0`).
    public static func points(_ value: Decimal) -> String { Formats.decimal1(Money(value)) }

    /// Wartość bez zbędnych zer (`2`, `2,5`) — wagi i prędkości.
    public static func plain(_ value: Decimal) -> String { ChartDescriptions.plain(Money(value)) }

    /// Kilometry z jednym miejscem po przecinku (`12,9`) z metrów.
    public static func km(meters: Int) -> String { Formats.decimal1(Money(Decimal(meters) / 1000)) }

    /// Całe minuty z sekund, pół minuty w górę (jak w CSV).
    public static func minutes(seconds: Int) -> Int {
        NSDecimalNumber(decimal: HalfUp.round(Decimal(seconds) / Decimal(secondsPerMinute), scale: 0)).intValue
    }

    /// „14.09.2026: 131,0 pkt w 7 dni, limit 130,0 pkt (średnia tygodniowa z poprzednich 28 dni: 100,0 pkt)”.
    public static func warning(_ warning: RideWarning) -> String {
        "\(Formats.date(warning.date)): \(points(warning.last7DaysPoints)) pkt w 7 dni, limit \(points(warning.limit)) pkt "
            + "(średnia tygodniowa z poprzednich 28 dni: \(points(warning.weeklyAverage28Days)) pkt)"
    }

    /// „Gwałtowny wzrost obciążenia — Grom, 14.09.2026: …” (jedna pozycja dla PDF).
    public static func warningLine(horseName: String, _ item: RideWarning) -> String { "\(warningTitle) — \(horseName), \(warning(item))" }

    /// Parametry, które obowiązywały przy liczeniu obciążenia konia: „Grom: własne wagi — kłus 2,5” albo „Grom: parametry domyślne”.
    /// Własne pola profilu (`ownFields`) dostają wartości z odpowiedzi; własne progi chodów nie mają wartości w raporcie, więc są tylko
    /// wymienione.
    public static func parameters(horseName: String, _ parameters: RideLoadParameters) -> String {
        let own = Set(parameters.ownFields)
        if own.isEmpty { return "\(horseName): parametry domyślne" }
        var weights: [String] = []
        if own.contains("loadWeightWalk") { weights.append("stęp \(plain(parameters.weightWalk))") }
        if own.contains("loadWeightTrot") { weights.append("kłus \(plain(parameters.weightTrot))") }
        if own.contains("loadWeightCanter") { weights.append("galop \(plain(parameters.weightCanter))") }
        var parts: [String] = []
        if !weights.isEmpty { parts.append("własne wagi — \(weights.joined(separator: ", "))") }
        if own.contains("loadClimbPer10m") { parts.append("podjazd \(plain(parameters.climbPer10m)) pkt/10 m") }
        if own.contains("loadWarnPercent") { parts.append("próg ostrzeżenia \(parameters.warnPercent) %") }
        if own.contains("heavyRidePoints") { parts.append("ciężka jazda od \(parameters.heavyRidePoints) pkt") }
        if !own.isDisjoint(with: ["gaitStopMaxKmh", "gaitWalkMaxKmh", "gaitTrotMaxKmh"]) { parts.append("własne progi chodów") }
        return "\(horseName): \(parts.joined(separator: "; "))"
    }

    // MARK: Filtry

    public static let allHorses = "Wszystkie konie"
    public static let allTypes = "Wszystkie rodzaje"

    /// Opis filtrów nad raportem i w nagłówku PDF: koń, jeździec, okres i rodzaj treningu (puste = „wszystkie”).
    public static func description(_ query: RideAnalysisQuery, horseName: String?, riderName: String?, typeName: String?) -> [String] {
        [
            "\(ReportTexts.horse): \(horseName ?? allHorses)",
            "\(ReportTexts.rider): \(riderName ?? ReportTexts.allRiders)",
            ReportTexts.filterPeriod(Formats.date(query.from), Formats.date(query.to)),
            "Rodzaj treningu: \(typeName ?? allTypes)",
        ]
    }

    // MARK: Wartości

    /// Czas jazdy: „45 s” poniżej minuty, inaczej „1 h 5 min” (pół minuty w górę).
    public static func duration(seconds: Int) -> String {
        seconds < secondsPerMinute ? "\(seconds) s" : Formats.duration(minutes: minutes(seconds: seconds))
    }

    /// „8,5 km” z metrów.
    public static func distance(meters: Int) -> String { "\(km(meters: meters)) km" }

    /// „24,6 km/h”.
    public static func speed(_ value: Decimal) -> String { "\(plain(value)) km/h" }

    /// „78 kr./min”.
    public static func cadence(_ value: Decimal) -> String { "\(plain(value)) kr./min" }

    /// „1 h 10 min · 5,4 km” — czas i dystans w jednym chodzie.
    public static func gait(seconds: Int, meters: Int) -> String { "\(duration(seconds: seconds)) · \(distance(meters: meters))" }

    /// Przedział temperatury z odpowiedzi (`<5`, `5-15`, `15-25`, `>25`) jako tekst: „poniżej 5 °C”, „5–15 °C”, „powyżej 25 °C”.
    public static func weatherBand(_ band: String) -> String {
        if band.hasPrefix("<") { return "poniżej \(band.dropFirst()) °C" }
        if band.hasPrefix(">") { return "powyżej \(band.dropFirst()) °C" }
        return "\(band.replacingOccurrences(of: "-", with: "–")) °C"
    }

    private static let monthNames = [
        "Styczeń", "Luty", "Marzec", "Kwiecień", "Maj", "Czerwiec", "Lipiec", "Sierpień", "Wrzesień", "Październik", "Listopad", "Grudzień",
    ]

    /// „Wrzesień 2026” z `2026-09`; inny zapis zostaje bez zmian.
    public static func monthTitle(_ month: String) -> String {
        guard let first = LocalDate("\(month)-01") else { return month }
        return "\(monthNames[first.month - 1]) \(first.year)"
    }

    // MARK: Rekordy

    /// Rekordy raportu w kolejności sekcji (tylko obecne). Nazwa konia z sekcji „Odpoczynek” raportu, a gdy jej tam nie ma — z
    /// `horseName` (konie w telefonie), w ostateczności `id`.
    public static func records(_ report: RideAnalysisReport, horseName: (String) -> String? = { _ in nil }) -> [RideRecordEntry] {
        let horses = Dictionary(report.rest.map { ($0.horseId, $0.horseName) }, uniquingKeysWith: { _, last in last })
        func entry(_ kind: RideRecordKind, _ record: RideRecord?, _ value: (RideRecord) -> String) -> RideRecordEntry? {
            guard let record else { return nil }
            let horse = horses[record.horseId] ?? horseName(record.horseId) ?? record.horseId
            return RideRecordEntry(kind: kind, record: record, value: value(record), horseName: horse, detail: "\(Formats.date(record.trainingDate)) · \(horse)")
        }
        let records = report.records
        return [
            entry(.distance, records.longestDistance) { distance(meters: whole($0.value)) },
            entry(.duration, records.longestDuration) { duration(seconds: whole($0.value)) },
            entry(.canter, records.longestCanter) { duration(seconds: whole($0.value)) },
            entry(.speed, records.maxSpeed) { speed($0.value) },
        ].compactMap { $0 }
    }

    // MARK: Sekcje w postaci tekstu (PDF)

    /// Treść raportu poza tabelą miesięcy jako wiersze tekstu pod tabelą w PDF: ostrzeżenia o obciążeniu, parametry koni, odpoczynek,
    /// jeźdźcy, rekordy i pogoda (CSV zawiera tylko sekcję „Miesiące”, więc te wiersze nie trafiają do pliku CSV).
    public static func notes(_ report: RideAnalysisReport) -> [String] {
        var lines: [String] = []
        for load in report.load {
            for item in load.warnings { lines.append(warningLine(horseName: load.horseName, item)) }
        }
        for load in report.load { lines.append("Obciążenie — \(parameters(horseName: load.horseName, load.parameters))") }
        for rest in report.rest { lines.append("Odpoczynek — \(rest.horseName): \(lastHeavy(rest)), dni bez jazdy: \(rest.daysWithoutRide)") }
        for rider in report.riders {
            lines.append(
                "Jeździec — \(rider.riderName): jazdy \(rider.rideCount), \(distance(meters: rider.distanceMeters)), \(duration(seconds: rider.totalSeconds)) "
                    + "(stęp \(duration(seconds: rider.walkSeconds)), kłus \(duration(seconds: rider.trotSeconds)), galop \(duration(seconds: rider.canterSeconds)))"
            )
        }
        for entry in records(report) {
            lines.append("Rekord — \(noteLabel(entry.kind)): \(entry.value) (\(Formats.date(entry.record.trainingDate)), \(entry.horseName))")
        }
        for band in report.weather {
            lines.append(
                "Pogoda \(weatherBand(band.band)) — jazdy: \(band.rideCount), średnie obciążenie \(points(band.avgLoadPoints)) pkt, "
                    + "średnia prędkość \(band.avgMovingSpeedKmh.map(speed) ?? Formats.dash)"
            )
        }
        return lines
    }

    /// Tabela PDF: te same wiersze co CSV (sekcja „Miesiące”) i pozostałe sekcje jako uwagi pod tabelą.
    public static func pdfTable(_ report: RideAnalysisReport) -> TabularReport {
        let table = RideAnalysisCsv.table(report)
        return TabularReport(title: table.title, columns: table.columns, rows: table.rows, totalRows: table.totalRows, notes: notes(report))
    }

    // MARK: Pomocnicze

    private static let secondsPerMinute = 60

    private static func lastHeavy(_ rest: RideRest) -> String {
        guard let date = rest.lastHeavyRideDate else { return "brak ciężkiej jazdy" }
        let days = rest.daysSinceLastHeavyRide.map { String($0) } ?? Formats.dash
        return "\(days) dni od ostatniej ciężkiej jazdy (\(Formats.date(date)))"
    }

    /// Rekordy dystansu i czasu są całkowite (metry, sekundy) — jak `toLong()` w Androidzie.
    private static func whole(_ value: Decimal) -> Int { NSDecimalNumber(decimal: value).intValue }

    private static func noteLabel(_ kind: RideRecordKind) -> String {
        switch kind {
        case .distance: "najdłuższa jazda"
        case .duration: "najdłuższa jazda (czas)"
        case .canter: "najdłuższy galop"
        case .speed: "największa prędkość"
        }
    }
}
