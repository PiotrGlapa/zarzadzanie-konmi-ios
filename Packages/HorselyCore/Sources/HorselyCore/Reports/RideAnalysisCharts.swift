// Dane wykresów raportu „Analiza jazd” (RAJ-02 p. 1–3) — port `export/RideAnalysisCharts.kt` z Androida 3.0.2: czas i dystans w chodach
// według miesięcy (kolory chodów jak na mapie), punkty obciążenia tygodniowo (linia na konia) i postęp kondycji miesiąc po miesiącu
// (prędkość i rytm w kłusie i galopie). Te same dane rysuje ekran i PDF. Wykres bez żadnego punktu nie powstaje.

import Foundation

/// Słupki skumulowane miesięcy w chodach; `gaits` w kolejności serii (kolory chodów).
public struct RideBarChart: Equatable, Sendable {
    public let title: String
    public let unit: String
    public let gaits: [Gait]
    public let chart: StackedBarChart

    public var description: String { ChartDescriptions.bars(chart, title: title, unit: unit) }
}

/// Linie wartości po datach (obciążenie tygodniowe, postęp kondycji).
public struct RideTrendChart: Equatable, Sendable {
    public let title: String
    public let unit: String
    public let series: [LineSeries]

    public var description: String { ChartDescriptions.trend(title, series: series, unit: unit) }
}

public enum RideAnalysisChart: Equatable, Sendable {
    case bars(RideBarChart)
    case trend(RideTrendChart)

    public var title: String {
        switch self {
        case let .bars(chart): chart.title
        case let .trend(chart): chart.title
        }
    }

    public var description: String {
        switch self {
        case let .bars(chart): chart.description
        case let .trend(chart): chart.description
        }
    }
}

public enum RideAnalysisCharts {
    private static let gaits: [(name: String, gait: Gait)] = [("Stęp", .walk), ("Kłus", .trot), ("Galop", .canter)]

    /// Wszystkie wykresy raportu w kolejności sekcji RAJ-02: miesiące (czas, dystans), obciążenie, kondycja (prędkość, rytm).
    public static func all(_ report: RideAnalysisReport) -> [RideAnalysisChart] {
        [
            gaitMinutes(report).map(RideAnalysisChart.bars), gaitKilometers(report).map(RideAnalysisChart.bars),
            weeklyLoad(report).map(RideAnalysisChart.trend), conditionSpeed(report).map(RideAnalysisChart.trend),
            conditionCadence(report).map(RideAnalysisChart.trend),
        ].compactMap { $0 }
    }

    /// Czas w stępie, kłusie i galopie w minutach (jedno miejsce, HALF_UP), słupki po miesiącach.
    public static func gaitMinutes(_ report: RideAnalysisReport) -> RideBarChart? {
        bars(report, title: "Czas w chodach według miesięcy", unit: "min") { month in
            [month.walkSeconds, month.trotSeconds, month.canterSeconds].map { HalfUp.round(Decimal($0) / 60, scale: 1) }
        }
    }

    /// Dystans w stępie, kłusie i galopie w kilometrach (dwa miejsca, HALF_UP), słupki po miesiącach.
    public static func gaitKilometers(_ report: RideAnalysisReport) -> RideBarChart? {
        bars(report, title: "Dystans w chodach według miesięcy", unit: "km") { month in
            [month.walkMeters, month.trotMeters, month.canterMeters].map { HalfUp.round(Decimal($0) / 1000, scale: 2) }
        }
    }

    /// Punkty obciążenia tygodniami od poniedziałku — linia na konia (przy jednym koniu jedna linia); styl linii według pozycji konia.
    public static func weeklyLoad(_ report: RideAnalysisReport) -> RideTrendChart? {
        let series = report.load.enumerated().compactMap { index, load -> LineSeries? in
            load.weeks.isEmpty ? nil : LineSeries(name: load.horseName, paletteIndex: index, points: load.weeks.map { LinePoint(date: $0.weekStart, value: Money($0.points)) })
        }
        return series.isEmpty ? nil : RideTrendChart(title: "Obciążenie tygodniowe (punkty)", unit: "pkt", series: series)
    }

    /// Średnia prędkość w kłusie i galopie miesiąc po miesiącu.
    public static func conditionSpeed(_ report: RideAnalysisReport) -> RideTrendChart? {
        condition(report, title: "Postęp kondycji: prędkość", unit: "km/h", trot: \.trotAvgSpeedKmh, canter: \.canterAvgSpeedKmh)
    }

    /// Średni rytm w kłusie i galopie miesiąc po miesiącu.
    public static func conditionCadence(_ report: RideAnalysisReport) -> RideTrendChart? {
        condition(report, title: "Postęp kondycji: rytm", unit: "kr./min", trot: \.trotAvgCadence, canter: \.canterAvgCadence)
    }

    private static func bars(_ report: RideAnalysisReport, title: String, unit: String, values: (RideMonthTotals) -> [Decimal]) -> RideBarChart? {
        guard !report.months.isEmpty else { return nil }
        let perMonth = report.months.map(values)
        let series = gaits.enumerated().map { index, item in BarSeries(name: item.name, values: perMonth.map { Money($0[index]) }) }
        return RideBarChart(title: title, unit: unit, gaits: gaits.map(\.gait), chart: StackedBarChart(months: report.months.map(\.month), series: series))
    }

    private static func condition(
        _ report: RideAnalysisReport, title: String, unit: String, trot: KeyPath<RideCondition, Decimal?>, canter: KeyPath<RideCondition, Decimal?>
    ) -> RideTrendChart? {
        let series = [("Kłus", trot), ("Galop", canter)].enumerated().compactMap { index, item -> LineSeries? in
            let points = report.condition.compactMap { month -> LinePoint? in
                guard let value = month[keyPath: item.1], let day = LocalDate("\(month.month)-01") else { return nil }
                return LinePoint(date: day, value: Money(value))
            }
            return points.isEmpty ? nil : LineSeries(name: item.0, paletteIndex: index, points: points)
        }
        return series.isEmpty ? nil : RideTrendChart(title: title, unit: unit, series: series)
    }
}
