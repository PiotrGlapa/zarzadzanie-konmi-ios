import HorselyCore
import HorselyKit
import Observation

/// To, co ekran „Analizy jazd” pokazuje: wynik, tytuł karty błędu i obrazy wykresów do PDF — zawsze z jednego zapytania.
struct RideReportState {
    var load: ReportLoad<RideAnalysisReport> = .loading
    var failureTitleKey: String?
    var pdfCharts: [ChartImage] = []
}

/// Wczytywanie raportu „Analiza jazd”. Wynik jest pamiętany razem z zapytaniem, dla którego przyszedł: po zmianie filtrów, zanim
/// przyjdzie nowy, jest tylko postęp (więc pod nowym opisem filtrów nie ma starych liczb ani czego wyeksportować), a spóźniona odpowiedź
/// poprzedniego zapytania niczego nie nadpisuje. Odświeżenie tego samego zapytania zostawia raport na ekranie.
@MainActor
@Observable
final class RideReportModel {
    private var query: RideAnalysisQuery?
    private var stored = RideReportState()
    @ObservationIgnored private var generation = 0

    /// Stan dla bieżących filtrów; wynik innego zapytania nie jest pokazywany.
    func state(for query: RideAnalysisQuery) -> RideReportState {
        self.query == query ? stored : RideReportState()
    }

    /// Wczytuje raport dla `query`. Zwraca go, gdy właśnie został pokazany; `nil` — błąd albo wynik już nieaktualny.
    @discardableResult
    func reload(
        _ query: RideAnalysisQuery, fetch: @MainActor (RideAnalysisQuery) async throws -> ReportResult<RideAnalysisReport>
    ) async -> RideAnalysisReport? {
        generation += 1
        let current = generation
        // Ponowienie po błędzie znów pokazuje postęp.
        if self.query == query, stored.load.report == nil { stored = RideReportState() }
        var result = RideReportState()
        do {
            let value = try await fetch(query)
            result.load = .loaded(value.report, fromMemory: value.fromMemory, fetchedAt: value.fetchedAt)
        } catch {
            let failure = RideReportFailure(error)
            result.load = .failed(failure.message)
            result.failureTitleKey = failure.titleKey
        }
        guard current == generation, !Task.isCancelled else { return nil }
        if let report = result.load.report { result.pdfCharts = RideChartView.images(report) }
        self.query = query
        stored = result
        return result.load.report
    }
}
