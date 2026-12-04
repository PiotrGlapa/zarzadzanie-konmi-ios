import HorselyCore
import HorselyKit
import SwiftUI

// Ekran raportu „Analiza jazd” (RAJ-01…RAJ-03; Android 3.0.2 `RideAnalysisScreen.kt`, `ReportRoutes.kt`): filtry (koń, jeździec, rodzaj
// treningu, okres — domyślnie ostatnie 12 miesięcy), sumy i sekcje (`RideAnalysisSections.swift`), mapa tras (`RideRoutesSection.swift`),
// eksport CSV (sekcja „Miesiące”) i PDF (z wykresami i pozostałymi sekcjami). Raport z programu, gdy program go ma i jest połączenie,
// inaczej liczony w telefonie — o tym decyduje `ReportRepository.rideAnalysis`.

/// Filtry raportu „Analiza jazd”.
struct RideReportFilter: Hashable {
    var horseId: String?
    var riderId: String?
    var typeId: String?
    var period: ReportPeriod = .last12Months
    var from: LocalDate?
    var to: LocalDate?

    init() {}

    /// Filtry przeniesione z innego raportu (RAJ-03): okres „Własny” z jego datami (puste — bez ograniczeń).
    init(carried query: RideAnalysisQuery) {
        horseId = query.horseId
        riderId = query.riderId
        typeId = query.trainingTypeId
        period = .custom
        from = query.from
        to = query.to
    }

    /// Zapytanie raportu: szybki okres liczy się od `today`, „Własny” bierze wpisane daty.
    func query(today: LocalDate) -> RideAnalysisQuery {
        var query = RideAnalysisQuery(horseId: horseId, riderId: riderId, from: from, to: to, trainingTypeId: typeId)
        if let range = period.range(today: today) {
            query.from = range.from
            query.to = range.to
        }
        return query
    }
}

/// Błąd raportu: bez połączenia i bez danych w telefonie — tytuł „wymaga połączenia” z wyjaśnieniem; odmowa programu — sam komunikat
/// z tym, co program podał.
struct RideReportFailure: Equatable {
    let titleKey: String?
    let message: String

    init(_ error: any Error) {
        if let failure = error as? ApiFailure {
            titleKey = nil
            let text = tr(Self.messageKey(failure))
            message = failure.problem?.message.map { "\(text)\n\($0)" } ?? text
        } else {
            titleKey = "reports_needs_connection_title"
            message = tr("reports_needs_connection_hint")
        }
    }

    static func messageKey(_ failure: ApiFailure) -> String {
        switch failure {
        case .validationFailed: "error_validation"
        case .conflict: "error_conflict"
        case .notFound: "error_not_found"
        case .unauthorized: "error_key_rejected"
        case .keyHomeOnly: "error_key_home_only"
        case .remoteAccessDisabled: "error_remote_disabled"
        case .certificateRejected: "error_certificate"
        case .payloadTooLarge: "error_payload_too_large"
        case .unsupportedMediaType: "error_unsupported_media"
        case .forbidden: "error_forbidden"
        case .serverError, .unprocessable, .badResponse: "error_server"
        case .network, .noNetwork, .noUsableAddress: "error_no_connection"
        case .suspended: "error_suspended"
        case .rateLimited: "error_rate_limited"
        }
    }
}

/// Pola arkusza filtrów raportu „Analiza jazd”.
struct RideReportFilterFields: View {
    @Binding var filter: RideReportFilter
    let horses: [(id: String, name: String)]
    let riders: [(id: String, name: String)]
    let types: [(id: String, name: String)]
    let today: LocalDate

    var body: some View {
        choice("reports_horse_single", all: RideAnalysisTexts.allHorses, selection: $filter.horseId, options: horses)
        choice("reports_rider", all: ReportTexts.allRiders, selection: $filter.riderId, options: riders)
        choice("ride_analysis_training_type", all: RideAnalysisTexts.allTypes, selection: $filter.typeId, options: types)
        ReportPeriodPicker(period: $filter.period, from: $filter.from, to: $filter.to, today: today)
    }

    private func choice(_ title: LocalizedStringKey, all: String, selection: Binding<String?>, options: [(id: String, name: String)]) -> some View {
        Picker(selection: selection) {
            Text(all).tag(String?.none)
            ForEach(options, id: \.id) { Text($0.name).tag(String?.some($0.id)) }
        } label: {
            Text(title)
        }
    }
}

/// Wzmianka „Z nagraniem: N z M treningów · X km” w innych raportach (RAJ-03): cała karta otwiera „Analizę jazd” z tym samym zakresem.
struct RecordedMentionCard: View {
    let rides: RecordedRides
    /// Wszystkie treningi raportu, w którym stoi wzmianka.
    let total: Int
    var onOpen: () -> Void = {}

    var text: String {
        tr(total == 1 ? "reports_recorded_of_one" : "reports_recorded_of", rides.count, total, RideAnalysisTexts.km(meters: rides.distanceMeters))
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Spacing.cardPadding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(text).font(.body)
                    Text("reports_recorded_open").font(.caption.weight(.semibold))
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.right").accessibilityHidden(true)
            }
            .foregroundStyle(HorselyColor.onTertiaryContainer)
            .padding(Spacing.cardPadding)
            .frame(minHeight: Spacing.minTouchTarget)
            .background(HorselyColor.tertiaryContainer, in: RoundedRectangle(cornerRadius: Spacing.cardRadius))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(text). \(tr("reports_recorded_open"))")
        .accessibilityAction { onOpen() }
        .accessibilityIdentifier("recorded-mention")
    }
}

/// „Analiza jazd”. Raport wczytuje się od nowa po zmianie filtrów, po powrocie na ekran, po nowych danych z programu i po „Spróbuj
/// ponownie” — nie po każdej zmianie danych w telefonie, bo zapis pobieranej trasy też nią jest.
struct RideAnalysisReportView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var filter: RideReportFilter
    @State private var names = SectionNames()
    @State private var load: ReportLoad<RideAnalysisReport> = .loading
    @State private var failureTitleKey: String?
    @State private var pdfCharts: [ChartImage] = []
    @State private var routes: RideRoutesModel?
    @State private var retries = 0
    @State private var opened: EntryRoute?

    /// `carried` — filtry przeniesione z innego raportu; bez nich ostatnie 12 miesięcy, wszystkie konie.
    init(carried: RideAnalysisQuery? = nil) {
        _filter = State(initialValue: carried.map { RideReportFilter(carried: $0) } ?? RideReportFilter())
    }

    private struct LoadKey: Hashable {
        let query: RideAnalysisQuery
        let retries: Int
        let dataFrom: Date?
    }

    var body: some View {
        let today = environment.dates.today()
        let query = filter.query(today: today)
        let horses = ReportOptions.horses(environment)
        let horseNames = Dictionary(horses.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let report = load.report
        let table: TabularReport? = report.map { RideAnalysisCsv.table($0) }
        let pdfTable: TabularReport? = report.map { RideAnalysisTexts.pdfTable($0) }
        // Nieznane (albo jeszcze niewczytane) `id` — jak w Androidzie opis „wszystkie”, nigdy surowy identyfikator.
        let filterLines = RideAnalysisTexts.description(
            query, horseName: query.horseId.flatMap { horseNames[$0] }, riderName: names.contactName(query.riderId),
            typeName: names.dictionaryName(query.trainingTypeId)
        )
        let fileName = ReportFormat.fileName(ReportTexts.rideAnalysisTitle, today: today, fromMemory: load.fromMemory, fetchedAt: load.fetchedAt)
        ReportScaffold(
            titleKey: "reports_ride_analysis", table: table, isEmpty: (report?.rideCount ?? 0) == 0, fromMemory: load.fromMemory,
            fetchedAt: load.fetchedAt, filterLines: filterLines, failure: load.failure, loading: load.isLoading, pdfCharts: pdfCharts,
            fileName: fileName, showsTotals: false, showsRows: false, pdfTable: pdfTable, failureTitleKey: failureTitleKey,
            onRetry: { retries += 1 }
        ) {
            if let report {
                RideAnalysisContent(
                    report: report, routes: routes?.state ?? .hidden, horseName: { horseNames[$0] },
                    onDownloadRoutes: { routes?.downloadRest() },
                    onOpenTraining: { opened = EntryRoute(recordType: .training, id: $0.trainingId) }
                )
            }
        } filters: {
            RideReportFilterFields(
                filter: $filter, horses: horses, riders: RiderReportSupport.riders(names),
                types: names.items(.trainingType).map { (id: $0.id, name: $0.value) }, today: today
            )
        }
        .navigationDestination(item: $opened) { EntryDetailView(route: $0) }
        .onAppear { fillPeriodDates(today) }
        .task { await names.load(using: environment) }
        .task(id: LoadKey(query: query, retries: retries, dataFrom: environment.connection.dataFrom)) { await reload(query) }
    }

    /// Daty szybkiego okresu stoją w polach, gdy użytkownik przełączy na „Własny” (jak w Androidzie).
    private func fillPeriodDates(_ today: LocalDate) {
        if let range = filter.period.range(today: today) {
            filter.from = range.from
            filter.to = range.to
        }
    }

    private func reload(_ query: RideAnalysisQuery) async {
        // Pokazany raport zostaje do czasu nowego wyniku; po błędzie widać postęp.
        if load.report == nil { load = .loading }
        let result: ReportLoad<RideAnalysisReport>
        var title: String?
        do {
            let value = try await environment.reports.rideAnalysis(query)
            result = .loaded(value.report, fromMemory: value.fromMemory, fetchedAt: value.fetchedAt)
        } catch {
            let failure = RideReportFailure(error)
            result = .failed(failure.message)
            title = failure.titleKey
        }
        guard !Task.isCancelled else { return }
        load = result
        failureTitleKey = title
        guard let report = result.report else {
            pdfCharts = []
            return
        }
        let model = routes ?? RideRoutesModel(recordings: environment.recordings)
        routes = model
        model.show(report.routes)
        pdfCharts = RideChartView.images(report)
    }
}
