import Foundation
import HorselyCore

/// Wynik raportu z informacją o źródle: `fromMemory` — wyliczony w telefonie z danych w pamięci (tryb online bez połączenia;
/// ekran pokazuje „z pamięci”), `fetchedAt` — chwila odpowiedzi programu albo wyliczenia.
public struct ReportResult<Report: Sendable>: Sendable {
    public let report: Report
    public let fromMemory: Bool
    public let fetchedAt: Date
}

/// Raportu nie ma z czego policzyć: telefon nie pobrał jeszcze danych programu (Android `ReportOutcome.NeedsConnection`).
public struct ReportNeedsConnection: Error, Equatable, Sendable {
    public init() {}
}

/// Jazdy z nagraniem: liczba i łączny dystans w metrach (wzmianka „Z nagraniem: N z M treningów · X km”, RAJ-03).
public struct RecordedRides: Equatable, Sendable {
    public let count: Int
    public let distanceMeters: Int

    public static let none = RecordedRides(count: 0, distanceMeters: 0)

    public init(count: Int, distanceMeters: Int) {
        self.count = count
        self.distanceMeters = distanceMeters
    }

    static func of(_ recordings: [Recording]) -> RecordedRides {
        RecordedRides(count: recordings.count, distanceMeters: recordings.reduce(0) { $0 + $1.distanceMeters })
    }
}

/// Raporty (T107, FR-M-RAP-01…07, FR-SAM-03): w trybie online — `GET /reports/*` programu z pamięcią ostatnich 20 odpowiedzi;
/// bez połączenia i w trybie samodzielnym — wyliczenie lokalne (`LocalReports`, ten sam wynik co program na tych samych danych).
public final class ReportRepository: Sendable {
    private let store: RecordStore
    private let client: ApiClient?
    private let mode: @Sendable () -> WorkMode
    private let dates: any DateProvider
    private let capabilities: @Sendable () async -> ProgramCapabilities
    private let cache = ReportCache(limit: 20)

    public init(
        store: RecordStore, client: ApiClient?, mode: @escaping @Sendable () -> WorkMode, dates: any DateProvider = SystemDateProvider(),
        capabilities: @escaping @Sendable () async -> ProgramCapabilities = { .none }
    ) {
        self.store = store
        self.client = client
        self.mode = mode
        self.dates = dates
        self.capabilities = capabilities
    }

    public func costs(_ filter: CostFilter) async throws -> ReportResult<CostReport> {
        var query: [(String, String?)] = [("from", filter.from?.description), ("to", filter.to?.description)]
        if filter.generalOnly {
            query.append(("horseIds", "general"))
        } else if !filter.horseIds.isEmpty {
            query.append(("horseIds", filter.horseIds.sorted().joined(separator: ",")))
        }
        if !filter.categories.isEmpty { query.append(("categories", filter.categories.sorted().joined(separator: ","))) }
        query.append(("groupBy", filter.groupBy.rawValue.lowercased()))
        return try await load("costs", query, as: CostReport.self) { try LocalReports(source: $0).costReport(filter) }
    }

    public func horseBalance(statuses: [HorseStatus], horseIds: [String]) async throws -> ReportResult<HorseBalanceReport> {
        let ordered = HorseStatus.allCases.filter(statuses.contains).map(\.rawValue)
        let query: [(String, String?)] = [
            ("status", ordered.isEmpty ? nil : ordered.joined(separator: ",")), ("horseIds", horseIds.isEmpty ? nil : horseIds.sorted().joined(separator: ",")),
        ]
        return try await load("horse-balance", query, as: HorseBalanceReport.self) { try LocalReports(source: $0).horseBalance(statuses: statuses, horseIds: horseIds) }
    }

    public func trainingSummary(horseId: String, range: TrainingRange, anchor: LocalDate) async throws -> ReportResult<TrainingSummaryReport> {
        let query: [(String, String?)] = [("horseId", horseId), ("range", range.rawValue.lowercased()), ("date", range == .all ? nil : anchor.description)]
        return try await load("training-summary", query, as: TrainingSummaryReport.self) {
            try LocalReports(source: $0).trainingSummary(horseId: horseId, range: range, anchor: anchor)
        }
    }

    public func riderTrainings(riderId: String?, from: LocalDate?, to: LocalDate?, horseId: String?) async throws -> ReportResult<RiderTrainingsReport> {
        let query: [(String, String?)] = [("riderId", riderId), ("horseId", horseId), ("from", from?.description), ("to", to?.description)]
        return try await load("rider-trainings", query, as: RiderTrainingsReport.self) {
            try LocalReports(source: $0).riderTrainings(riderId: riderId, from: from, to: to, horseId: horseId)
        }
    }

    public func riderCompetitions(riderId: String?, from: LocalDate?, to: LocalDate?, horseId: String?) async throws -> ReportResult<RiderCompetitionsReport> {
        let query: [(String, String?)] = [("riderId", riderId), ("horseId", horseId), ("from", from?.description), ("to", to?.description)]
        return try await load("rider-competitions", query, as: RiderCompetitionsReport.self) {
            try LocalReports(source: $0).riderCompetitions(riderId: riderId, from: from, to: to, horseId: horseId)
        }
    }

    // MARK: Analiza jazd

    /// Raport „Analiza jazd” (RAJ-01…RAJ-05; Android `ReportRepository.rideAnalysis`): z programem, który ma `trainingRecordings` i `/api/v3`,
    /// — `GET reports/ride-analysis`; w trybie samodzielnym i ze starszym programem — z telefonu. Gdy program nie odpowiada (brak sieci,
    /// wstrzymanie, limit żądań) — z telefonu z oznaczeniem „z pamięci” i datą ostatniego pobrania; odmowa albo błąd programu nie są
    /// zastępowane danymi telefonu. Bez pamięci odpowiedzi (telefon liczy ten sam raport).
    /// - Throws: `ReportNeedsConnection` (nic jeszcze nie pobrano), `ApiFailure` (odmowa albo błąd programu).
    public func rideAnalysis(_ query: RideAnalysisQuery) async throws -> ReportResult<RideAnalysisReport> {
        guard mode() == .online else { return try await localRideAnalysis(query, fromMemory: false, fetchedAt: Date()) }
        let known = await capabilities()
        guard known.trainingRecordings, known.apiV3, let client else {
            // Możliwości programu nieznane i w telefonie nic nie ma — raportu nie ma z czego policzyć.
            guard try await lastSync() != nil else { throw ReportNeedsConnection() }
            return try await localRideAnalysis(query, fromMemory: false, fetchedAt: Date())
        }
        switch await client.get(ApiClient.rideAnalysisPath(query)) {
        case let .success(response):
            guard let report = response.decode(RideAnalysisReport.self) else { throw ApiFailure.badResponse }
            return ReportResult(report: report, fromMemory: false, fetchedAt: Date())
        case let .failure(failure):
            guard Self.isOffline(failure) else { throw failure }
            guard let synced = try await lastSync() else { throw ReportNeedsConnection() }
            return try await localRideAnalysis(query, fromMemory: true, fetchedAt: synced)
        }
    }

    /// Jazdy z nagraniem konia w okresie (daty treningów) z danych telefonu — wzmianka w podsumowaniu treningów.
    public func recordedRides(horseId: String?, from: LocalDate?, to: LocalDate?) async throws -> RecordedRides {
        try await store.read { access in
            let rows = try access.query(.trainingRecording, horseId: horseId, from: from, to: to)
            return RecordedRides.of(try Self.recordings(rows))
        }
    }

    /// Jazdy z nagraniem wśród treningów `trainingIds` (wiersze raportu „Treningi jeźdźca”).
    public func recordedRides(trainingIds: [String]) async throws -> RecordedRides {
        let wanted = Set(trainingIds)
        guard !wanted.isEmpty else { return .none }
        return try await store.read { access in
            let rows = try access.query(.trainingRecording)
            return RecordedRides.of(try Self.recordings(rows).filter { wanted.contains($0.trainingId) })
        }
    }

    private static func recordings(_ rows: [StoredRecord]) throws -> [Recording] {
        try rows.compactMap { try $0.record(as: LocalTrainingRecording.self)?.recording }
    }

    private func localRideAnalysis(_ query: RideAnalysisQuery, fromMemory: Bool, fetchedAt: Date) async throws -> ReportResult<RideAnalysisReport> {
        let today = dates.today()
        let report = try await store.read { access in try LocalReports(source: AccessRecordSource(access: access)).rideAnalysis(query, today: today) }
        return ReportResult(report: report, fromMemory: fromMemory, fetchedAt: fetchedAt)
    }

    /// Chwila ostatniego udanego odświeżenia danych z programu; `nil` — telefon nic jeszcze nie pobrał.
    private func lastSync() async throws -> Date? {
        try await store.read { try $0.pairingInfo().lastSyncAt }
    }

    /// Błędy, po których raport liczy się z telefonu (`UiError.offline` Androida): program nie odpowiada albo każe poczekać.
    static func isOffline(_ failure: ApiFailure) -> Bool {
        switch failure {
        case .network, .noNetwork, .noUsableAddress, .suspended, .rateLimited: true
        default: false
        }
    }

    // MARK: Wspólne

    private func load<T: Decodable & Sendable>(
        _ name: String, _ query: [(String, String?)], as type: T.Type, local: @escaping @Sendable (RecordSource) throws -> T
    ) async throws -> ReportResult<T> {
        let path = "reports/\(name)" + Self.queryString(query)
        if mode() == .online, let client {
            switch await client.get(path) {
            case let .success(response):
                if let report = response.decode(T.self) {
                    let result = ReportResult(report: report, fromMemory: false, fetchedAt: Date())
                    await cache.put(path, result)
                    return result
                }
            case .failure(.notFound):
                throw ReportTargetNotFound(what: name, id: path)
            case .failure:
                // Ostatnia odpowiedź programu dla tego filtra albo — gdy jej nie ma — wyliczenie z pamięci telefonu.
                if let cached: ReportResult<T> = await cache.get(path) { return ReportResult(report: cached.report, fromMemory: true, fetchedAt: cached.fetchedAt) }
            }
        }
        let report = try await store.read { access in try local(AccessRecordSource(access: access)) }
        return ReportResult(report: report, fromMemory: mode() == .online, fetchedAt: Date())
    }

    static func queryString(_ items: [(String, String?)]) -> String {
        let pairs = items.compactMap { key, value in value.map { "\(key)=\(MatchSpec.encode($0))" } }
        return pairs.isEmpty ? "" : "?" + pairs.joined(separator: "&")
    }
}

/// Pamięć ostatnich odpowiedzi raportów (najdawniej użyte wypadają pierwsze).
actor ReportCache {
    private let limit: Int
    private var order: [String] = []
    private var items: [String: any Sendable] = [:]

    init(limit: Int) {
        self.limit = limit
    }

    func put(_ key: String, _ value: any Sendable) {
        order.removeAll { $0 == key }
        order.append(key)
        items[key] = value
        while order.count > limit { items.removeValue(forKey: order.removeFirst()) }
    }

    func get<T: Sendable>(_ key: String) -> T? {
        guard let value = items[key] as? T else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return value
    }
}
