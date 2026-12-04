import Charts
import HorselyCore
import SwiftUI

// Wykresy raportu „Analiza jazd” (RAJ-02 p. 1–3, Android `ChartSpec.Bars`/`ChartSpec.Trend`) z danych `RideAnalysisCharts`; te same widoki
// rysują ekran i obrazy do PDF.

/// Czas albo dystans w chodach według miesięcy: słupki skumulowane w kolorach chodów (jak na mapie), oś z jednostką.
struct RideBarChartView: View {
    let chart: RideBarChart

    private struct Point: Identifiable {
        let id: String
        let month: String
        let series: String
        let value: Double
    }

    var body: some View {
        let points = chart.chart.series.flatMap { series in
            zip(chart.chart.months, series.values).map { Point(id: "\(series.name)-\($0.0)", month: Self.monthLabel($0.0), series: series.name, value: $0.1.double) }
        }
        VStack(alignment: .leading, spacing: Spacing.between) {
            Text(chart.title).font(.subheadline.weight(.semibold))
            Chart(points) { point in
                BarMark(x: .value("Miesiąc", point.month), y: .value(chart.unit, point.value))
                    .foregroundStyle(by: .value("Chód", point.series))
            }
            .chartForegroundStyleScale(domain: chart.chart.series.map(\.name), range: chart.gaits.map(GaitColors.of))
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let number = value.as(Double.self) { Text("\(Self.axisNumber(number)) \(chart.unit)") }
                    }
                }
            }
            .chartLegend(position: .bottom, alignment: .leading)
            .frame(height: 220)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chart.description)
        .accessibilityIdentifier("chart-ride-bars")
    }

    /// `09.2026` z `2026-09`.
    static func monthLabel(_ month: String) -> String {
        let parts = month.split(separator: "-")
        return parts.count == 2 ? "\(parts[1]).\(parts[0])" : month
    }

    private static func axisNumber(_ value: Double) -> String {
        value.formatted(.number.locale(Locale(identifier: "pl_PL")))
    }
}

/// Linie po datach (obciążenie tygodniowe — linia na konia; postęp kondycji — kłus i galop): kolor i kształt znacznika z `paletteIndex`.
struct RideTrendChartView: View {
    let chart: RideTrendChart

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            Text(chart.title).font(.subheadline.weight(.semibold))
            Chart {
                ForEach(chart.series.indices, id: \.self) { index in
                    let series = chart.series[index]
                    let style = series.style
                    ForEach(series.points, id: \.date) { point in
                        LineMark(x: .value("Data", LineChartView.date(point.date)), y: .value(chart.unit, point.value.double))
                            .foregroundStyle(by: .value("Seria", series.name))
                            .lineStyle(StrokeStyle(lineWidth: style.thickLine ? 3 : 2, dash: style.dashed ? [6, 4] : []))
                            .symbol(LineChartView.symbol(style.marker))
                    }
                }
            }
            .chartForegroundStyleScale(domain: chart.series.map(\.name), range: chart.series.map { ChartPalette.swiftUIColor($0.style.colorIndex) })
            .chartYScale(domain: .automatic(includesZero: false))
            .chartLegend(position: .bottom, alignment: .leading)
            .frame(height: 220)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chart.description)
        .accessibilityIdentifier("chart-ride-trend")
    }
}

/// Dowolny wykres raportu „Analiza jazd”.
struct RideChartView: View {
    let chart: RideAnalysisChart

    var body: some View {
        switch chart {
        case let .bars(bars): RideBarChartView(chart: bars)
        case let .trend(trend): RideTrendChartView(chart: trend)
        }
    }

    /// Obrazy wszystkich wykresów raportu do PDF, w kolejności sekcji.
    @MainActor
    static func images(_ report: RideAnalysisReport) -> [ChartImage] {
        RideAnalysisCharts.all(report).compactMap { ChartRendering.image(RideChartView(chart: $0), title: $0.title, description: $0.description) }
    }
}
