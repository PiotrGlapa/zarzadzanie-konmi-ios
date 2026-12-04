import HorselyCore
import HorselyKit
import SwiftUI

// Treść raportu „Analiza jazd” (RAJ-02; Android 3.0.2 `RideAnalysisScreen.kt`): sumy i osiem sekcji w kolejności ze specyfikacji —
// Miesiące, Obciążenie, Postęp kondycji, Odpoczynek, Jeźdźcy, Rekordy, Mapa tras (`RideRoutesSection.swift`), Pogoda. Obciążenie
// i odpoczynek są zawsze osobno dla każdego konia. Teksty wartości liczy `RideAnalysisTexts`.

/// Sumy i sekcje wczytanego raportu; bez jazd zostają tylko sumy.
struct RideAnalysisContent: View {
    let report: RideAnalysisReport
    let routes: RideRoutesState
    /// Nazwa konia z telefonu (dla rekordu konia, którego nie ma w sekcji „Odpoczynek”).
    var horseName: (String) -> String? = { _ in nil }
    var onDownloadRoutes: () -> Void = {}
    var onOpenTraining: (RideRecord) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            RideTotalsCard(report: report)
            if report.rideCount > 0 {
                RideMonthsSection(report: report)
                RideLoadSection(report: report)
                RideConditionSection(report: report)
                RideRestSection(report: report)
                RideRidersSection(report: report)
                RideRecordsSection(records: RideAnalysisTexts.records(report, horseName: horseName), onOpen: onOpenTraining)
                SectionHeader("ride_analysis_routes")
                RideRoutesSection(state: routes, onDownloadRest: onDownloadRoutes)
                RideWeatherSection(report: report)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Etykieta i wartość w karcie sekcji.
struct RideReportField: Identifiable {
    let label: String
    let value: String
    var id: String { label }

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
}

/// Karta sekcji (Android `ReportRowCard`): tytuł, najważniejsze pola, a mniej ważne za „Więcej szczegółów”.
struct RideRowCard: View {
    let title: String
    var subtitle: String?
    let primary: [RideReportField]
    var secondary: [RideReportField] = []

    @State private var expanded = false

    var body: some View {
        InfoCard(tone: .neutral) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.body.weight(.semibold))
                if let subtitle { Text(subtitle).font(.footnote) }
                ForEach(primary) { LabelValueRow(label: $0.label, value: $0.value, numeric: true) }
                if !secondary.isEmpty {
                    if expanded {
                        Divider()
                        ForEach(secondary) { LabelValueRow(label: $0.label, value: $0.value, numeric: true) }
                    }
                    Button(expanded ? tr("reports_collapse") : tr("reports_expand")) { withAnimation { expanded.toggle() } }
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: Spacing.minTouchTarget)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Informacja w miejscu sekcji bez danych.
private struct RideSectionEmpty: View {
    let key: LocalizedStringKey

    var body: some View {
        Text(key).font(.footnote).foregroundStyle(HorselyColor.onSurfaceVariant)
    }
}

/// Sumy: liczba jazd, dystans i czas jazdy.
struct RideTotalsCard: View {
    let report: RideAnalysisReport

    var body: some View {
        InfoCard(tone: .primary) {
            VStack(alignment: .leading, spacing: Spacing.between) {
                LabelValueRow(label: tr("ride_analysis_total_rides"), value: String(report.rideCount), numeric: true)
                LabelValueRow(label: tr("ride_analysis_total_distance"), value: RideAnalysisTexts.distance(meters: report.distanceMeters), numeric: true)
                LabelValueRow(label: tr("ride_analysis_total_time"), value: RideAnalysisTexts.duration(seconds: report.totalSeconds), numeric: true)
            }
        }
        .accessibilityIdentifier("report-totals")
    }
}

// MARK: 1. Miesiące

struct RideMonthsSection: View {
    let report: RideAnalysisReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            SectionHeader("ride_analysis_months")
            ForEach(report.months, id: \.month) { month in
                RideRowCard(
                    title: RideAnalysisTexts.monthTitle(month.month),
                    primary: [
                        RideReportField(tr("ride_analysis_rides"), String(month.rideCount)),
                        RideReportField(tr("ride_analysis_distance"), RideAnalysisTexts.distance(meters: month.distanceMeters)),
                        RideReportField(tr("ride_analysis_time"), RideAnalysisTexts.duration(seconds: month.totalSeconds)),
                        RideReportField(tr("ride_analysis_elevation"), tr("ride_analysis_elevation_value", month.elevationGainM)),
                    ],
                    secondary: [
                        RideReportField(tr("ride_analysis_walk"), RideAnalysisTexts.gait(seconds: month.walkSeconds, meters: month.walkMeters)),
                        RideReportField(tr("ride_analysis_trot"), RideAnalysisTexts.gait(seconds: month.trotSeconds, meters: month.trotMeters)),
                        RideReportField(tr("ride_analysis_canter"), RideAnalysisTexts.gait(seconds: month.canterSeconds, meters: month.canterMeters)),
                    ]
                )
            }
            if let chart = RideAnalysisCharts.gaitMinutes(report) { RideChartCard(chart: .bars(chart)) }
            if let chart = RideAnalysisCharts.gaitKilometers(report) { RideChartCard(chart: .bars(chart)) }
        }
    }
}

private struct RideChartCard: View {
    let chart: RideAnalysisChart

    var body: some View {
        InfoCard(tone: .neutral) { RideChartView(chart: chart) }
    }
}

// MARK: 2. Obciążenie

struct RideLoadSection: View {
    let report: RideAnalysisReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            SectionHeader("ride_analysis_load")
            if report.load.contains(where: { !$0.warnings.isEmpty }) { RideWarningCard(load: report.load) }
            ForEach(report.load, id: \.horseId) { load in
                let weeks = load.weeks.map { week in
                    RideReportField(tr("ride_analysis_week_of", Formats.date(week.weekStart)), tr("ride_analysis_points_value", RideAnalysisTexts.points(week.points)))
                }
                RideRowCard(
                    title: load.horseName,
                    subtitle: RideAnalysisTexts.parameters(horseName: load.horseName, load.parameters),
                    primary: [RideReportField(tr("ride_analysis_weeks_with_rides"), String(load.weeks.count))] + weeks.suffix(1),
                    secondary: weeks
                )
            }
            if let chart = RideAnalysisCharts.weeklyLoad(report) { RideChartCard(chart: .trend(chart)) }
        }
    }
}

/// Ostrzeżenie „Gwałtowny wzrost obciążenia”: dla każdego konia i dnia data, suma punktów z 7 dni i limit (średnia tygodniowa z 28 dni
/// powiększona o próg konia).
struct RideWarningCard: View {
    let load: [RideHorseLoad]

    var lines: [String] {
        load.flatMap { horse in horse.warnings.map { "\(horse.horseName) — \(RideAnalysisTexts.warning($0))" } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(RideAnalysisTexts.warningTitle).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in Text(line).font(.subheadline) }
        }
        .foregroundStyle(HorselyColor.onErrorContainer)
        .padding(Spacing.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HorselyColor.errorContainer, in: RoundedRectangle(cornerRadius: Spacing.cardRadius))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ride-analysis-warning")
    }
}

// MARK: 3. Postęp kondycji

struct RideConditionSection: View {
    let report: RideAnalysisReport

    private var months: [RideCondition] {
        report.condition.filter { [$0.trotAvgSpeedKmh, $0.trotAvgCadence, $0.canterAvgSpeedKmh, $0.canterAvgCadence].contains { $0 != nil } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            SectionHeader("ride_analysis_condition")
            if months.isEmpty {
                RideSectionEmpty(key: "ride_analysis_condition_empty")
            } else {
                if let chart = RideAnalysisCharts.conditionSpeed(report) { RideChartCard(chart: .trend(chart)) }
                if let chart = RideAnalysisCharts.conditionCadence(report) { RideChartCard(chart: .trend(chart)) }
                ForEach(months, id: \.month) { month in
                    RideRowCard(title: RideAnalysisTexts.monthTitle(month.month), primary: Self.fields(month))
                }
            }
        }
    }

    private static func fields(_ month: RideCondition) -> [RideReportField] {
        let trot = tr("ride_analysis_trot")
        let canter = tr("ride_analysis_canter")
        let speed = tr("ride_analysis_speed")
        let cadence = tr("ride_analysis_cadence")
        return [
            month.trotAvgSpeedKmh.map { RideReportField("\(trot) — \(speed)", RideAnalysisTexts.speed($0)) },
            month.trotAvgCadence.map { RideReportField("\(trot) — \(cadence)", RideAnalysisTexts.cadence($0)) },
            month.canterAvgSpeedKmh.map { RideReportField("\(canter) — \(speed)", RideAnalysisTexts.speed($0)) },
            month.canterAvgCadence.map { RideReportField("\(canter) — \(cadence)", RideAnalysisTexts.cadence($0)) },
        ].compactMap { $0 }
    }
}

// MARK: 4. Odpoczynek

struct RideRestSection: View {
    let report: RideAnalysisReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            SectionHeader("ride_analysis_rest")
            ForEach(report.rest, id: \.horseId) { rest in
                RideRowCard(
                    title: rest.horseName,
                    primary: [
                        RideReportField(tr("ride_analysis_last_heavy"), rest.lastHeavyRideDate.map { Formats.date($0) } ?? tr("ride_analysis_no_heavy")),
                        RideReportField(tr("ride_analysis_days_since_heavy"), rest.daysSinceLastHeavyRide.map { String($0) } ?? Formats.dash),
                        RideReportField(tr("ride_analysis_days_without"), String(rest.daysWithoutRide)),
                    ]
                )
            }
        }
    }
}

// MARK: 5. Jeźdźcy

struct RideRidersSection: View {
    let report: RideAnalysisReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            SectionHeader("ride_analysis_riders")
            ForEach(report.riders, id: \.self) { rider in
                RideRowCard(
                    title: rider.riderName,
                    primary: [
                        RideReportField(tr("ride_analysis_rides"), String(rider.rideCount)),
                        RideReportField(tr("ride_analysis_distance"), RideAnalysisTexts.distance(meters: rider.distanceMeters)),
                        RideReportField(tr("ride_analysis_time"), RideAnalysisTexts.duration(seconds: rider.totalSeconds)),
                    ],
                    secondary: [
                        RideReportField(tr("ride_analysis_walk"), RideAnalysisTexts.duration(seconds: rider.walkSeconds)),
                        RideReportField(tr("ride_analysis_trot"), RideAnalysisTexts.duration(seconds: rider.trotSeconds)),
                        RideReportField(tr("ride_analysis_canter"), RideAnalysisTexts.duration(seconds: rider.canterSeconds)),
                    ]
                )
            }
        }
    }
}

// MARK: 6. Rekordy

struct RideRecordsSection: View {
    let records: [RideRecordEntry]
    var onOpen: (RideRecord) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            SectionHeader("ride_analysis_records")
            if records.isEmpty { RideSectionEmpty(key: "ride_analysis_records_empty") }
            ForEach(records, id: \.kind) { entry in
                RideRecordCard(entry: entry) { onOpen(entry.record) }
            }
        }
    }
}

/// Rekord z odnośnikiem do treningu: cała karta jest przyciskiem „Otwórz trening”.
private struct RideRecordCard: View {
    let entry: RideRecordEntry
    let onOpen: () -> Void

    private var label: String {
        switch entry.kind {
        case .distance: tr("ride_analysis_record_distance")
        case .duration: tr("ride_analysis_record_duration")
        case .canter: tr("ride_analysis_record_canter")
        case .speed: tr("ride_analysis_record_speed")
        }
    }

    var body: some View {
        Button(action: onOpen) {
            InfoCard(tone: .neutral) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Spacing.cardPadding) {
                        texts.frame(maxWidth: .infinity, alignment: .leading)
                        link(.center)
                    }
                    VStack(alignment: .leading, spacing: Spacing.between) {
                        texts
                        link(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(tr("ride_analysis_open_training_for", label)). \(entry.value), \(entry.detail)")
        .accessibilityAction { onOpen() }
        .accessibilityIdentifier("ride-analysis-record-\(entry.kind.rawValue)")
    }

    private var texts: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.body.weight(.semibold))
            Text(entry.value).font(.title2).monospacedDigit()
            Text(entry.detail).font(.footnote)
        }
        .multilineTextAlignment(.leading)
    }

    private func link(_ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Image(systemName: "arrow.right").accessibilityHidden(true)
            Text("ride_analysis_open_training").font(.caption.weight(.semibold))
        }
        .foregroundStyle(HorselyColor.primary)
    }
}

// MARK: 8. Pogoda

struct RideWeatherSection: View {
    let report: RideAnalysisReport

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            SectionHeader("ride_analysis_weather")
            if report.weather.isEmpty { RideSectionEmpty(key: "ride_analysis_weather_empty") }
            ForEach(report.weather, id: \.band) { weather in
                RideRowCard(
                    title: RideAnalysisTexts.weatherBand(weather.band),
                    primary: [
                        RideReportField(tr("ride_analysis_weather_rides"), String(weather.rideCount)),
                        RideReportField(tr("ride_analysis_weather_load"), tr("ride_analysis_points_value", RideAnalysisTexts.points(weather.avgLoadPoints))),
                        RideReportField(tr("ride_analysis_weather_speed"), weather.avgMovingSpeedKmh.map { RideAnalysisTexts.speed($0) } ?? Formats.dash),
                    ]
                )
            }
        }
    }
}
