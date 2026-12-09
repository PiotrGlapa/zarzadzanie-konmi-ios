import Foundation
import HorselyCore

/// Wynik pobrania trasy jednego nagrania z programu (`TrackFetchResult` Androida).
public enum TrackFetchResult: Sendable, Equatable {
    /// Trasa z programu; `StoredTrack.version` to wersja nagrania z odpowiedzi programu (nie z telefonu).
    case fetched(StoredTrack)
    /// Program nie ma już nagrania (`404`) albo odmawia go jako usuniętego/przeniesionego (`409`) — ponawianie nic nie da.
    case gone
    /// Odpowiedź bez trasy, którą da się odczytać (brak `trackData`, zły base64, ucięty gzip) — trasa nie jest zapisywana.
    case unreadable
    /// Nie udało się dotrzeć do programu (sieć, „tylko przez Wi‑Fi”, wstrzymanie, błąd serwera) — warto ponowić później.
    case failed
}

/// Pobranie trasy nagrania `GET trainings/{trainingId}/recording` i kontrola, zanim trafi do magazynu tras (`TrackFetch.kt`). Wspólne
/// dla ekranu, który potrzebuje trasy od razu (mapa, raport, przycięcie), i dla dopobierania w tle.
///
/// `forFile: true` — dopobieranie w tle (`TrackFetcher`): przy ustawieniu „tylko przez Wi‑Fi” w sieci z limitem adresy spoza sieci
/// domowej są pomijane (jak `BulkGateway` Androida) — wynik `failed`, ponowienie później. `false` — ekran (mapa, przycięcie, GPX,
/// „Mapa tras”): zwykłe żądanie bez tej reguły, jak zwykła brama Androida.
public enum TrackFetch {
    public static func fetch(
        client: ApiClient, trainingId: String, recordingId: String, forFile: Bool, log: @Sendable (String) -> Void = { _ in }
    ) async -> TrackFetchResult {
        let response: ApiResponse
        switch await client.execute(ApiRequest(.get, RecordPaths.recording(trainingId: trainingId), forFile: forFile)) {
        case let .success(value):
            response = value
        case .failure(.notFound), .failure(.conflict):
            log("nagranie: program nie ma nagrania treningu")
            return .gone
        case let .failure(failure):
            // Tylko rodzaj błędu — adres i treść odpowiedzi nie trafiają do dziennika.
            log("nagranie: nie pobrano trasy (\(String(describing: failure).prefix { $0 != "(" }))")
            return .failed
        }
        guard let json = response.scaledJSON ?? response.json else {
            log("nagranie: nieczytelna odpowiedź z trasą")
            return .unreadable
        }
        guard let text = json["trackData"]?.stringValue, !text.isEmpty else {
            log("nagranie: program nie przysłał trasy")
            return .unreadable
        }
        guard let bytes = Data(base64Encoded: text) else {
            log("nagranie: trasa z programu nie jest poprawnym base64")
            return .unreadable
        }
        guard let version = json["version"]?.intValue, let format = json["trackFormat"]?.stringValue else {
            log("nagranie: nieczytelna odpowiedź z trasą")
            return .unreadable
        }
        // Format nieznany tej wersji zostaje zapisany bez kontroli (nowsza wersja go odczyta); `zk-track/1` musi być kompletnym gzipem.
        if format == ZkTrack.format, !ZkTrack.isIntact(bytes) {
            log("nagranie: trasa z programu jest uszkodzona lub ucięta")
            return .unreadable
        }
        return .fetched(StoredTrack(recordingId: recordingId, version: version, format: format, data: bytes))
    }

    /// Zapis pobranej trasy tylko dla nagrania, które nadal jest w telefonie, poza koszem, `Synced` i nie ma trasy równie
    /// nowej albo nowszej (nie nadpisuje trasy zapisanej w międzyczasie). `true`, gdy zapisano.
    static func save(_ track: StoredTrack, store: RecordStore) async -> Bool {
        let recordingId = track.recordingId
        return (try? await store.write { access in
            guard let row = try access.get(.trainingRecording, id: recordingId), !row.isDeleted, row.syncState == .synced else { return false }
            if let current = try access.track(recordingId: recordingId), current.version >= track.version { return false }
            try access.putTrack(track)
            return true
        }) ?? false
    }
}

/// Dopobieranie tras nagrań jazd z programu (`TrackFetchJob` Androida, decyzja A4): lista nagrań i eksport przyrostowy niosą rekordy
/// **bez** punktów, więc trasę ma w telefonie tylko nagranie zrobione tu albo pobrane z pełnego eksportu 1.6. Przebieg bierze nagrania
/// `Synced`, którym trasy brakuje albo których trasa jest starsza niż nagranie (`local_track.version < recording.version`), najnowsze
/// jazdy pierwsze, i pobiera je pojedynczo (`TrackFetch`). Nagrań z niewysłaną zmianą (`Pending`, `Conflict`), z trybu samodzielnego
/// (`Local`) i z kosza nie dotyka.
///
/// Bezpieczniki: sekwencyjnie, najwyżej `maxPerRun` pobrań na przebieg, przerwanie po pierwszej awarii sieci, anulowanie sprawdzane
/// przed każdym pobraniem; zapis warunkowy. Trasa usunięta w programie (`404`/`409`) albo nieczytelna jest pomijana.
public final class TrackFetcher: Sendable {
    /// Nagranie, któremu trzeba dopobrać trasę.
    public struct Missing: Sendable, Equatable {
        public let recordingId: String
        public let trainingId: String
        public let version: Int
        public let startedAt: Date
    }

    /// `done` — nic więcej do zrobienia, `more` — limit przebiegu, zostało jeszcze, `retry` — sieć albo program zawiodły.
    public enum Outcome: Sendable, Equatable {
        case done
        case more
        case retry
    }

    /// Najwięcej pobrań w jednym przebiegu (reszta w następnym).
    public static let maxPerRun = 300

    private let store: RecordStore
    private let client: ApiClient
    private let capabilities: @Sendable () async -> ProgramCapabilities
    private let standalone: @Sendable () -> Bool
    private let maxPerRun: Int
    /// Zdarzenia techniczne bez współrzędnych i treści trasy (konstytucja II).
    private let log: @Sendable (String) -> Void

    public init(
        store: RecordStore, client: ApiClient, capabilities: @escaping @Sendable () async -> ProgramCapabilities,
        standalone: @escaping @Sendable () -> Bool = { false }, maxPerRun: Int = TrackFetcher.maxPerRun, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store
        self.client = client
        self.capabilities = capabilities
        self.standalone = standalone
        self.maxPerRun = maxPerRun
        self.log = log
    }

    private func canFetch() async -> Bool {
        if standalone() { return false }
        return await capabilities().trainingRecordings
    }

    /// Nagrania z brakującą albo nieaktualną trasą, najnowsza jazda pierwsza. Wersje tras czytane bez bajtów punktów.
    public func missing() async -> [Missing] {
        let found = try? await store.read { access -> [Missing] in
            let versions = try access.trackVersions()
            return try access.query(.trainingRecording).compactMap { row -> Missing? in
                guard row.syncState == .synced else { return nil }
                if let version = versions[row.id], version >= row.version { return nil }
                guard let recording = try row.record(as: LocalTrainingRecording.self)?.recording else { return nil }
                return Missing(recordingId: row.id, trainingId: recording.trainingId, version: row.version, startedAt: recording.startedAt)
            }
        }
        return (found ?? []).sorted { $0.startedAt > $1.startedAt }
    }

    /// Czy jest co dopobierać — do decyzji o zaplanowaniu pracy w tle.
    public func hasWork() async -> Bool {
        guard await canFetch() else { return false }
        return await !missing().isEmpty
    }

    public func run() async -> Outcome {
        guard await canFetch() else { return .done }
        var attempts = 0
        var saved = 0
        defer { if saved > 0 { log("nagranie: dopobrano trasy nagrań (\(saved))") } }
        for item in await missing() {
            if Task.isCancelled { return .retry }
            if attempts >= maxPerRun { return .more }
            attempts += 1
            switch await TrackFetch.fetch(client: client, trainingId: item.trainingId, recordingId: item.recordingId, forFile: true, log: log) {
            case let .fetched(track):
                if await TrackFetch.save(track, store: store) { saved += 1 }
            case .gone, .unreadable:
                // Usunięte w programie albo bez czytelnej trasy: usunięcie dojdzie ze zmianami, trasa wróci przy następnym przebiegu.
                continue
            case .failed:
                return .retry
            }
        }
        return .done
    }
}
