import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

// Pogoda jazd (Task 25): przebieg po nagraniach `Pending` (port `WeatherWorkerTest.kt` z Androida 3.0.2 i przypadki wyścigów z kolejką,
// przycięciem, usunięciem i „Cofnij”), zlecenia z ponowieniami oraz klient Open-Meteo. Żaden test nie wychodzi do sieci: Open-Meteo to
// atrapa źródła albo `URLProtocol`, program to `FakeProgram`.

/// Wartość współdzielona z domknięciami testu.
private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func change(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}

/// Atrapa Open-Meteo: zapamiętuje adresy i oddaje to, co zwróci `respond`.
private final class FakeWeather: WeatherSource, @unchecked Sendable {
    typealias Handler = @Sendable () async -> WeatherResponse

    private let lock = NSLock()
    private var recorded: [URL] = []
    private var handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    var urls: [URL] { lock.withLock { recorded } }

    func respond(_ handler: @escaping Handler) { lock.withLock { self.handler = handler } }

    func fetch(_ url: URL) async -> WeatherResponse {
        let current = lock.withLock {
            recorded.append(url)
            return handler
        }
        return await current()
    }
}

private enum WeatherData {
    static let capabilities = ProgramCapabilities(names: ["idempotencyKey", "ifMatchDelete", "trainingAttachments", "trainingRecordings", "apiV3"])
    static let stamp = LocalDateTime(year: 2026, month: 11, day: 15, hour: 8)!
    static let date = LocalDate(year: 2026, month: 11, day: 15)!
    static let start = InstantText.parse("2026-11-15T10:20:00Z")!
    static let end = InstantText.parse("2026-11-15T10:50:00Z")!
    static let now = InstantText.parse("2026-11-15T12:00:00Z")!

    /// Jazda 10:20–10:50 UTC z punktami co 10 s w okolicy centrum Warszawy (52,2297; 21,0122).
    static let track = Track(
        startedAtMillis: InstantText.epochMillis(start),
        points: (0 ..< 5).map { index in
            TrackPoint(
                tMillis: InstantText.epochMillis(start) + Int64(index) * 10_000, lat: Double(522_297 + index) / 10_000, lon: 21.0122, altM: 100 + Double(index),
                speedMs: 2, hAccM: 5, cadence: nil, intensity: nil
            )
        },
        pauses: []
    )

    static func resource(_ path: String) -> URL {
        let base = Bundle.module.resourceURL ?? Bundle.module.bundleURL
        let candidates = [base.appendingPathComponent("Resources/\(path)"), base.appendingPathComponent(path)]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? candidates[0]
    }

    static func forecast() throws -> Data { try Data(contentsOf: resource("weather/forecast.json")) }

    /// Nagranie z kontraktu przestawione na czasy trasy testowej, z pogodą w stanie `status` i bez wartości.
    static func sample(_ status: WeatherStatus = .pending) throws -> Recording {
        var recording = try Recording(json: JSONValue.parseKeepingScale(Data(contentsOf: resource("v3/recording.json"))))
        recording.trackData = nil
        recording.pointCount = track.points.count
        recording.startedAt = start
        recording.endedAt = end
        return recording.withWeather(status, nil)
    }

    /// Nagranie w kształcie odpowiedzi programu (`RecordingDto`).
    static func serverJSON(_ recording: Recording, id: String, trainingId: String, version: Int) -> String {
        var copy = recording
        copy.id = id
        copy.trainingId = trainingId
        copy.version = version
        copy.createdAt = now
        copy.updatedAt = now.addingTimeInterval(Double(version))
        copy.trackData = nil
        return copy.toJSON().textKeepingScale()
    }
}

private struct WeatherSetup {
    let store: RecordStore
    let program: FakeProgram
    let processor: OutboxProcessor
    let repository: RecordingRepository
    let source: FakeWeather
    let enabled = Locked(true)
    let logs = Locked<[String]>([])

    init(mode: WorkMode = .online, sendAfterSave: Bool = false) throws {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: WeatherData.capabilities)
        let processor = OutboxProcessor(store: store, client: client, capabilities: { WeatherData.capabilities })
        self.store = store
        self.program = program
        self.processor = processor
        repository = RecordingRepository(
            store: store, mode: { mode }, client: client, capabilities: { WeatherData.capabilities }, processor: sendAfterSave ? processor : nil,
            dates: FixedDateProvider(today: LocalDate(year: 2026, month: 11, day: 15)!)
        )
        let forecast = try WeatherData.forecast()
        source = FakeWeather { .body(forecast) }
    }

    func fetcher(
        _ source: (any WeatherSource)? = nil, sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in },
        retryPending: @escaping @Sendable () async -> Void = {}
    ) -> WeatherFetcher {
        let enabled = self.enabled
        let logs = self.logs
        return WeatherFetcher(
            recordings: repository, source: source ?? self.source, enabled: { enabled.value }, now: { WeatherData.now },
            log: { message in logs.change { $0.append(message) } }, sleep: sleep, retryPending: retryPending
        )
    }

    private func seedHorse(_ state: SyncState) async throws {
        let horse = LocalHorse(id: "h1", createdAt: WeatherData.stamp, updatedAt: WeatherData.stamp, version: 1, name: "Grom", passportNumber: "PL-1")
        try await store.upsert([try StoredRecord.of(horse, syncState: state)])
    }

    func seedTraining(_ id: String = "t1", state: SyncState = .synced) async throws {
        try await seedHorse(state == .pending ? .synced : state)
        let type = LocalDictionaryItem(
            id: "type-1", createdAt: WeatherData.stamp, updatedAt: WeatherData.stamp, version: 1, dictionaryType: .trainingType, value: "Ujeżdżenie", sortOrder: 1
        )
        let training = LocalTraining(
            id: id, createdAt: WeatherData.stamp, updatedAt: WeatherData.stamp, version: 1, horseId: "h1", trainingDate: WeatherData.date, trainingTypeId: "type-1"
        )
        try await store.upsert([try StoredRecord.of(type, syncState: state == .pending ? .synced : state), try StoredRecord.of(training, syncState: state)])
    }

    /// Trening utworzony w telefonie, jeszcze w kolejce (`op-t`, `id` w telefonie `t-local`).
    func seedQueuedTraining() async throws {
        try await seedTraining("t-local", state: .pending)
        let operation = OutboxOperation(
            id: "op-t", kind: .createTraining, localRef: "t-local",
            payload: .object(["horseId": .string("h1"), "trainingDate": .string("2026-11-15"), "trainingTypeId": .string("type-1")]),
            horseRefs: [HorseRef(id: "h1", name: "Grom", passportNumber: "PL-1")], summary: "Trening · Grom · 15.11.2026", createdAt: Date(), updatedAt: Date(),
            recordType: .training, recordId: "t-local"
        )
        try await store.writeQuietly { try $0.enqueue(operation) }
    }

    /// Nowe nagranie treningu w kolejce (online bez wysyłki) albo w telefonie (tryb samodzielny).
    func recorded(_ trainingId: String = "t-local", status: WeatherStatus = .pending) async throws -> String {
        try await repository.create(trainingId: trainingId, recording: try WeatherData.sample(status), track: WeatherData.track)
    }

    /// Nagranie `r1` treningu `t1` wysłane do programu (wersja 1).
    func seedSyncedRecording(withTrack: Bool = true) async throws {
        try await seedTraining()
        var synced = try WeatherData.sample()
        synced.id = "r1"
        synced.trainingId = "t1"
        synced.version = 1
        try await store.upsert([try StoredRecord.of(LocalTrainingRecording(recording: synced, horseId: "h1", trainingDate: WeatherData.date), syncState: .synced)])
        if withTrack {
            try await store.putTrack(StoredTrack(recordingId: "r1", version: 1, format: ZkTrack.format, data: try ZkTrack.encode(WeatherData.track)))
        }
    }

    func stored(_ id: String) async throws -> (row: StoredRecord, recording: Recording) {
        let row = try #require(try await store.get(.trainingRecording, id: id))
        return (row, try #require(try row.record(as: LocalTrainingRecording.self)).recording)
    }

    func operations() async throws -> [OutboxOperation] {
        try await store.read { try $0.operations() }
    }

    var meteoRequests: [URL] { source.urls }
}

private func text(_ value: Decimal?) -> String? { value.map { DecimalText.text($0) } }

private func query(_ url: URL, _ name: String) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
}

struct WeatherFetcherTests {
    // MARK: - Przebieg

    @Test func pendingRideGetsTheWeather() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded()

        let retry = await setup.fetcher().run()

        #expect(!retry)
        let recording = try await setup.stored(id).recording
        #expect(recording.weatherStatus == .fetched)
        #expect(text(recording.weatherTempC) == "4.9")
        #expect(text(recording.weatherFeelsLikeC) == "2.8")
        #expect(text(recording.weatherPrecipMm) == "0.0")
        #expect(text(recording.weatherWindKmh) == "12.6")
        #expect(recording.weatherHumidityPct == 77)
        #expect(recording.weatherCode == 2)
        #expect(setup.meteoRequests.count == 1)
        let url = try #require(setup.meteoRequests.first)
        #expect(query(url, "latitude") == "52.23", "położenie zaokrąglone do 0,01°")
        #expect(query(url, "longitude") == "21.01")
        #expect(query(url, "start_date") == "2026-11-15")
        #expect(url.host() == "api.open-meteo.com")
        let encoded = try ZkTrack.encode(WeatherData.track)
        #expect(try await setup.store.track(recordingId: id)?.data == encoded, "trasa zostaje nietknięta")
        #expect(setup.program.requests.isEmpty)
    }

    @Test func weatherJoinsTheQueuedCreateAndGoesToTheProgram() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded()
        await setup.fetcher().run()
        #expect(try await setup.operations().filter { $0.kind == .putRecording }.count == 1, "jedna operacja utworzenia nagrania")
        var answer = try WeatherData.sample()
        answer.weatherStatus = .fetched
        setup.program.on("POST", "trainings", .json(201, #"{"id":"srv-t1","version":1}"#))
        setup.program.on("PUT", "trainings/srv-t1/recording", .json(201, WeatherData.serverJSON(answer, id: "srv-r1", trainingId: "srv-t1", version: 1)))

        _ = await setup.processor.processAll()

        let put = try #require(setup.program.requests("PUT", "trainings/srv-t1/recording").first)
        let body = put.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(body.contains(#""weatherStatus":"Fetched""#))
        #expect(body.contains(#""weatherTempC":4.9"#))
        #expect(body.contains(#""weatherPrecipMm":0.0"#), "liczby ze skalą")
        #expect(put.header("If-Match") == nil)
        #expect(try await setup.store.get(.trainingRecording, id: id) == nil, "program nadał własne id")
        #expect(try await setup.operations().isEmpty)
    }

    @Test func weatherOfASentRecordingIsAnOrdinaryWriteSentAtOnce() async throws {
        let setup = try WeatherSetup(sendAfterSave: true)
        try await setup.seedSyncedRecording()
        var answer = try WeatherData.sample()
        answer.weatherStatus = .fetched
        setup.program.on("PUT", "trainings/t1/recording", .json(200, WeatherData.serverJSON(answer, id: "r1", trainingId: "t1", version: 2)))

        await setup.fetcher().run()

        let puts = setup.program.requests("PUT", "trainings/t1/recording")
        #expect(puts.count == 1)
        #expect(puts.first?.header("If-Match") == "\"1\"")
        #expect(puts.first?.json?["weatherStatus"]?.stringValue == "Fetched")
        #expect(try await setup.stored("r1").row.version == 2)
        #expect(try await setup.operations().isEmpty)
    }

    @Test func disabledSettingMarksDisabledWithoutAnyRequest() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded()
        setup.enabled.value = false

        let retry = await setup.fetcher().run()

        #expect(!retry)
        #expect(try await setup.stored(id).recording.weatherStatus == .disabled)
        #expect(try await setup.stored(id).recording.weatherTempC == nil)
        #expect(setup.meteoRequests.isEmpty)
    }

    @Test func switchingTheSettingOffMidRunStopsFurtherRequests() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        try await setup.seedTraining("t2", state: .local)
        let first = try await setup.recorded("t1")
        let second = try await setup.recorded("t2")
        let forecast = try WeatherData.forecast()
        let enabled = setup.enabled
        // Użytkownik wyłącza przełącznik w trakcie pierwszego żądania.
        setup.source.respond {
            enabled.value = false
            return .body(forecast)
        }

        #expect(await setup.fetcher().run() == false)

        #expect(setup.meteoRequests.count == 1, "drugie żądanie nie wychodzi po wyłączeniu przełącznika")
        var statuses: [WeatherStatus] = []
        for id in [first, second] { statuses.append(try await setup.stored(id).recording.weatherStatus) }
        #expect(statuses.filter { $0 == .fetched }.count == 1)
        #expect(statuses.filter { $0 == .disabled }.count == 1)
    }

    @Test func offlineKeepsPendingAndALaterRunFetches() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        try await setup.seedTraining("t2", state: .local)
        let id = try await setup.recorded("t1")
        _ = try await setup.recorded("t2")
        setup.source.respond { .unavailable }
        let fetcher = setup.fetcher()

        #expect(await fetcher.run())

        #expect(try await setup.stored(id).recording.weatherStatus == .pending)
        #expect(setup.meteoRequests.count == 1, "kolejne nagrania miałyby to samo — przebieg kończy się po pierwszym")

        let forecast = try WeatherData.forecast()
        setup.source.respond { .body(forecast) }
        #expect(await fetcher.run() == false)
        #expect(try await setup.stored(id).recording.weatherStatus == .fetched)
        #expect(try await setup.repository.pendingWeather().isEmpty)
    }

    @Test func clientErrorMarksFailedAndIsNotRetried() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded()
        setup.source.respond { .rejected(code: 400) }
        let fetcher = setup.fetcher()

        #expect(await fetcher.run() == false)
        await fetcher.run()

        #expect(try await setup.stored(id).recording.weatherStatus == .failed)
        #expect(setup.meteoRequests.count == 1)
        #expect(setup.logs.value.contains("pogoda: Open-Meteo odrzuciło żądanie (HTTP 400)"))
    }

    @Test func noDataForTheStartHourMarksFailed() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded()
        setup.source.respond { .body(Data(#"{"hourly":{"time":["2026-11-14T10:00"],"temperature_2m":[4.0]}}"#.utf8)) }

        #expect(await setup.fetcher().run() == false)

        #expect(try await setup.stored(id).recording.weatherStatus == .failed)
    }

    @Test func unreadableAnswerKeepsPending() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded()
        setup.source.respond { .body(Data("<html>Zaloguj się do sieci Wi-Fi</html>".utf8)) }

        #expect(await setup.fetcher().run())

        #expect(try await setup.stored(id).recording.weatherStatus == .pending)
    }

    @Test(arguments: [WeatherStatus.none, .failed, .disabled, .fetched])
    func recordingsInOtherStatusesAreLeftAlone(_ status: WeatherStatus) async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded(status: status)

        #expect(await setup.fetcher().run() == false)

        #expect(try await setup.stored(id).recording.weatherStatus == status)
        #expect(setup.meteoRequests.isEmpty)
    }

    @Test func standaloneRecordingGetsWeatherWithANewVersion() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")

        #expect(await setup.fetcher().run() == false)

        let stored = try await setup.stored(id)
        #expect(stored.recording.weatherStatus == .fetched)
        #expect(text(stored.recording.weatherTempC) == "4.9")
        #expect(stored.row.syncState == .local)
        #expect(stored.row.version == 2)
        #expect(try await setup.store.track(recordingId: id)?.version == 2)
        #expect(try await setup.operations().isEmpty)
        #expect(setup.program.requests.isEmpty)
    }

    @Test func missingRouteIsSkippedWithoutARequest() async throws {
        let setup = try WeatherSetup()
        try await setup.seedSyncedRecording(withTrack: false)

        #expect(await setup.fetcher().run() == false)

        #expect(try await setup.stored("r1").recording.weatherStatus == .pending)
        #expect(setup.meteoRequests.isEmpty)
        #expect(setup.logs.value == ["pogoda: brak trasy nagrania — pominięto"])
    }

    // MARK: - Zmiany w czasie pobierania

    @Test func recordingTrimmedWhileTheAnswerWasOnItsWayIsNotOverwritten() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        let id = try await setup.recorded()
        let forecast = try WeatherData.forecast()
        let repository = setup.repository
        // Użytkownik przyciął jazdę w czasie pobierania: start inny niż w żądaniu.
        setup.source.respond {
            var trimmed = try! WeatherData.sample()
            trimmed.startedAt = WeatherData.start.addingTimeInterval(60)
            _ = try! await repository.replace(recordingId: id, recording: trimmed, track: WeatherData.track)
            return .body(forecast)
        }

        #expect(await setup.fetcher().run() == false)

        let recording = try await setup.stored(id).recording
        #expect(recording.weatherStatus == .pending, "zostaje do następnego przebiegu — pogoda dla innego startu byłaby nieprawdziwa")
        #expect(recording.weatherTempC == nil)
        #expect(recording.startedAt == WeatherData.start.addingTimeInterval(60))
        #expect(setup.logs.value.contains("pogoda: nagranie zmieniło się w czasie pobierania — wynik pominięty"))
    }

    @Test func statisticsChangedWhileFetchingAreKept() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")
        let forecast = try WeatherData.forecast()
        let repository = setup.repository
        // „Przelicz” w czasie pobierania: te same czasy jazdy, inne statystyki.
        setup.source.respond {
            var recalculated = try! WeatherData.sample()
            recalculated.distanceMeters = 4000
            _ = try! await repository.replace(recordingId: id, recording: recalculated, track: WeatherData.track)
            return .body(forecast)
        }

        await setup.fetcher().run()

        let recording = try await setup.stored(id).recording
        #expect(recording.weatherStatus == .fetched)
        #expect(recording.distanceMeters == 4000)
    }

    @Test func staleWriteDoesNotTakeFetchedWeatherBackToPending() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")
        // Ekran odczytał nagranie przed pogodą i zapisuje je (np. przycięcie końca) po jej nadejściu.
        var stale = try await setup.stored(id).recording
        await setup.fetcher().run()
        stale.distanceMeters = 3000

        try await setup.repository.replace(recordingId: id, recording: stale, track: WeatherData.track)

        let recording = try await setup.stored(id).recording
        #expect(recording.weatherStatus == .fetched)
        #expect(text(recording.weatherTempC) == "4.9")
        #expect(recording.weatherCode == 2)
        #expect(recording.distanceMeters == 3000)
    }

    @Test func recordingDeletedWhileFetchingStaysDeletedAndUndoBringsItBackAsPending() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")
        let forecast = try WeatherData.forecast()
        let repository = setup.repository
        let deletion = Locked<RecordingDeletion?>(nil)
        setup.source.respond {
            deletion.value = try! await repository.remove(recordingId: id)
            return .body(forecast)
        }
        let fetcher = setup.fetcher()

        #expect(await fetcher.run() == false)

        let trashed = try await setup.stored(id)
        #expect(trashed.row.isDeleted)
        #expect(trashed.recording.weatherStatus == .pending, "do kosza nic nie zapisujemy")
        let removed = try #require(deletion.value)
        #expect(try await repository.undoDelete(removed))
        setup.source.respond { .body(forecast) }
        await fetcher.run()
        #expect(try await setup.stored(id).recording.weatherStatus == .fetched)
    }

    @Test func onlineDeletionWhileFetchingKeepsItsUndo() async throws {
        let setup = try WeatherSetup()
        try await setup.seedSyncedRecording()
        let forecast = try WeatherData.forecast()
        let repository = setup.repository
        let deletion = Locked<RecordingDeletion?>(nil)
        setup.source.respond {
            deletion.value = try! await repository.remove(recordingId: "r1")
            return .body(forecast)
        }

        await setup.fetcher().run()

        #expect(try await setup.operations().map(\.kind) == [.deleteRecord], "pogoda nie wskrzesza usuniętego nagrania")
        #expect(try await repository.byTraining("t1") == nil)
        let removed = try #require(deletion.value)
        #expect(try await repository.undoDelete(removed))
        #expect(try await setup.stored("r1").recording.weatherStatus == .pending)
        #expect(try await setup.operations().isEmpty)
    }

    @Test func recordingSentWhileFetchingGetsTheWeatherUnderItsNewId() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        _ = try await setup.recorded()
        let created = try WeatherData.sample()
        setup.program.on("POST", "trainings", .json(201, #"{"id":"srv-t1","version":1}"#))
        setup.program.on("PUT", "trainings/srv-t1/recording", .json(201, WeatherData.serverJSON(created, id: "srv-r1", trainingId: "srv-t1", version: 1)))
        let forecast = try WeatherData.forecast()
        let processor = setup.processor
        setup.source.respond {
            _ = await processor.processAll()
            return .body(forecast)
        }

        await setup.fetcher().run()

        let stored = try await setup.stored("srv-r1")
        #expect(stored.recording.weatherStatus == .fetched)
        #expect(stored.row.syncState == .pending)
        #expect(stored.row.baseVersion == 1)
        let operation = try #require(try await setup.operations().first)
        #expect(operation.kind == .putRecording)
        #expect(operation.recordId == "srv-r1")
        #expect(operation.baseVersion == 1)
    }

    @Test func conflictedRecordingKeepsPendingWithoutARetryLoop() async throws {
        let setup = try WeatherSetup()
        try await setup.seedSyncedRecording()
        var row = try await setup.stored("r1").row
        row.syncState = .conflict
        try await setup.store.upsert([row])

        #expect(await setup.fetcher().run() == false)

        #expect(try await setup.stored("r1").recording.weatherStatus == .pending)
        #expect(try await setup.operations().isEmpty)
        #expect(setup.logs.value.contains("pogoda: zapis nagrania odrzucony — zostaje do następnego przebiegu"))
    }

    @Test func logsNeverContainCoordinates() async throws {
        let setup = try WeatherSetup()
        try await setup.seedQueuedTraining()
        _ = try await setup.recorded()
        let fetcher = setup.fetcher()
        setup.source.respond { .unavailable }
        await fetcher.run()
        setup.source.respond { .body(Data("<html>".utf8)) }
        await fetcher.run()
        setup.source.respond { .rejected(code: 404) }
        await fetcher.run()

        let logs = setup.logs.value
        #expect(logs.count == 3)
        #expect(logs.allSatisfy { $0.range(of: #"\d+[.,]\d{2}"#, options: .regularExpression) == nil }, "\(logs)")
        #expect(logs.allSatisfy { !$0.contains("open-meteo.com") && !$0.contains("latitude") && !$0.contains("Grom") })
    }

    @Test func weatherSettingIsOnByDefaultAndSurvivesDisconnect() throws {
        let suite = "horsely.test.weather.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)

        #expect(settings.rideWeatherEnabled)
        settings.rideWeatherEnabled = false
        settings.clearPushConnectionState()

        #expect(!SettingsStore(defaults: defaults).rideWeatherEnabled)
    }

    // MARK: - Zlecenia i ponowienia

    @Test func requestRetriesWithGrowingDelaysUntilTheWeatherArrives() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")
        let forecast = try WeatherData.forecast()
        let source = setup.source
        source.respond { source.urls.count < 3 ? .unavailable : .body(forecast) }
        let delays = Locked<[Duration]>([])
        let hooks = Locked(0)
        let fetcher = setup.fetcher(sleep: { delay in delays.change { $0.append(delay) } }, retryPending: { hooks.change { $0 += 1 } })

        await fetcher.request()
        await fetcher.idle()

        #expect(source.urls.count == 3)
        #expect(delays.value == [.seconds(30), .seconds(60)])
        #expect(hooks.value == 2, "po każdym przebiegu, który zostawił coś do ponowienia")
        #expect(try await setup.stored(id).recording.weatherStatus == .fetched)
    }

    @Test func requestGivesUpAfterEightRetries() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")
        setup.source.respond { .unavailable }
        let delays = Locked<[Duration]>([])
        let fetcher = setup.fetcher(sleep: { delay in delays.change { $0.append(delay) } })

        await fetcher.request()
        await fetcher.idle()

        #expect(setup.meteoRequests.count == 9)
        #expect(delays.value.count == 8)
        #expect(delays.value.last == .seconds(3840))
        #expect(try await setup.stored(id).recording.weatherStatus == .pending)
        #expect(WeatherFetcher.delay(beforeRetry: 12) == .seconds(5 * 3600), "najwyżej 5 godzin")
    }

    @Test func newRequestCutsTheWaitShort() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")
        setup.source.respond { .unavailable }
        let (waits, signal) = AsyncStream<Duration>.makeStream()
        let fetcher = setup.fetcher(sleep: { delay in
            signal.yield(delay)
            try await Task.sleep(for: .seconds(3600))
        })
        await fetcher.request()
        var iterator = waits.makeAsyncIterator()
        let firstWait = await iterator.next()
        #expect(firstWait == .seconds(30))

        // Np. powrót sieci: nie czekamy do końca odstępu.
        let forecast = try WeatherData.forecast()
        setup.source.respond { .body(forecast) }
        await fetcher.request()
        await fetcher.idle()

        #expect(setup.meteoRequests.count == 2)
        #expect(try await setup.stored(id).recording.weatherStatus == .fetched)
    }

    @Test func runsDoNotOverlap() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        _ = try await setup.recorded("t1")
        let forecast = try WeatherData.forecast()
        setup.source.respond {
            try? await Task.sleep(for: .milliseconds(200))
            return .body(forecast)
        }
        let fetcher = setup.fetcher()

        async let first = fetcher.run()
        async let second = fetcher.run()
        _ = await (first, second)

        #expect(setup.meteoRequests.count == 1, "drugi przebieg czeka na pierwszy i nie pyta drugi raz")
    }

    @Test func cancelledRunKeepsPending() async throws {
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        let id = try await setup.recorded("t1")
        let (started, signal) = AsyncStream<Void>.makeStream()
        setup.source.respond {
            signal.yield()
            try? await Task.sleep(for: .seconds(3600))
            return .unavailable
        }
        let fetcher = setup.fetcher()
        let run = Task { await fetcher.run() }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()

        run.cancel()

        #expect(await run.value, "przerwany przebieg prosi o ponowienie")
        #expect(try await setup.stored(id).recording.weatherStatus == .pending)
    }
}

/// Zaślepka Open-Meteo na poziomie `URLProtocol` — przechwytuje każde żądanie sesji, więc nic nie wychodzi do sieci.
private final class OpenMeteoStub: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case answer(Int, Data, headers: [String: String])
        case redirect(String)
        case fail(URLError.Code)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var reply = Reply.fail(.notConnectedToInternet)
    nonisolated(unsafe) private static var recorded: [URLRequest] = []

    static func reset(_ next: Reply) {
        lock.withLock {
            reply = next
            recorded = []
        }
    }

    static var requests: [URLRequest] { lock.withLock { recorded } }

    static func client() -> OpenMeteoClient {
        OpenMeteoClient(configure: { $0.protocolClasses = [OpenMeteoStub.self] })
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock {
            Self.recorded.append(request)
            return Self.reply
        }
        switch current {
        case let .fail(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case let .answer(status, body, headers):
            finish(status, headers, body)
        case let .redirect(target):
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: target)!), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func finish(_ status: Int, _ headers: [String: String], _ body: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Klient Open-Meteo. Zaślepka ma wspólny stan, więc testy idą po kolei.
@Suite(.serialized) struct OpenMeteoClientTests {
    private let url = Weather.requestUrl(
        lat: 52.2297, lon: 21.0122, start: WeatherData.start, end: WeatherData.end, today: WeatherData.date
    )!

    @Test func requestCarriesNoIdentifiers() async throws {
        let body = try WeatherData.forecast()
        OpenMeteoStub.reset(.answer(200, body, headers: ["Content-Type": "application/json"]))

        let response = await OpenMeteoStub.client().fetch(url)

        #expect(response == .body(body))
        let request = try #require(OpenMeteoStub.requests.first)
        #expect(OpenMeteoStub.requests.count == 1)
        #expect(request.url == url)
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil && request.httpBodyStream == nil)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "zarzadzanie-konmi")
        #expect(request.value(forHTTPHeaderField: "Accept-Language") == "*", "bez języka telefonu")
        let names = Set((request.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() })
        #expect(names.isSubset(of: ["user-agent", "accept-language", "accept", "accept-encoding"]), "\(names)")
    }

    @Test func sessionKeepsNoCookiesCacheOrCredentials() {
        let configuration = OpenMeteoClient().configuration

        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(configuration.timeoutIntervalForResource == 30)
        #expect(configuration.httpAdditionalHeaders?.isEmpty ?? true)
    }

    @Test(arguments: [
        (400, WeatherResponse.rejected(code: 400)), (404, .rejected(code: 404)), (408, .unavailable), (429, .unavailable),
        (500, .unavailable), (503, .unavailable), (301, .unavailable),
    ])
    func statusDecidesWhetherToRetry(_ status: Int, _ expected: WeatherResponse) async {
        OpenMeteoStub.reset(.answer(status, Data("{}".utf8), headers: [:]))

        #expect(await OpenMeteoStub.client().fetch(url) == expected)
    }

    @Test func lostConnectionIsRetried() async {
        OpenMeteoStub.reset(.fail(.networkConnectionLost))

        #expect(await OpenMeteoStub.client().fetch(url) == .unavailable)
    }

    @Test func redirectIsNotFollowed() async {
        OpenMeteoStub.reset(.redirect("https://example.invalid/forecast"))

        let response = await OpenMeteoStub.client().fetch(url)

        #expect(response == .unavailable)
        #expect(OpenMeteoStub.requests.map { $0.url?.host() } == ["api.open-meteo.com"], "żadnego żądania poza Open-Meteo")
    }

    @Test func disabledSettingSendsNothingEvenWithTheRealClient() async throws {
        OpenMeteoStub.reset(.answer(200, try WeatherData.forecast(), headers: [:]))
        let setup = try WeatherSetup(mode: .standalone)
        try await setup.seedTraining("t1", state: .local)
        try await setup.seedTraining("t2", state: .local)
        let first = try await setup.recorded("t1")
        setup.enabled.value = false
        let fetcher = setup.fetcher(OpenMeteoStub.client())

        await fetcher.run()

        #expect(OpenMeteoStub.requests.isEmpty, "wyłączony przełącznik — żadnego połączenia z Open-Meteo")
        #expect(try await setup.stored(first).recording.weatherStatus == .disabled)

        // Kontrola układu testu: ten sam klient przy włączonym przełączniku wysyła żądanie.
        setup.enabled.value = true
        let second = try await setup.recorded("t2")
        await fetcher.run()
        #expect(OpenMeteoStub.requests.count == 1)
        #expect(try await setup.stored(second).recording.weatherStatus == .fetched)
    }
}
