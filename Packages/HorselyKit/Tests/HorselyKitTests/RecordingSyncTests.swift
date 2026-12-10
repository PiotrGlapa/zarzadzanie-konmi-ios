import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Pobieranie nagrań, tras, profili i ustawień jazd z programu (Task 30 = [PLAN-A] Task 29 Androida 3.0.2: `ProgramSyncTest`,
/// `RecordingsPullTest`, `SyncMergerTest`, `TrackFetchWorkerTest`). Zaślepka programu w procesie — nigdy prawdziwy serwer.
struct RecordingSyncTests {
    private static let full = ProgramCapabilities(names: ["updatedSince", "dataStamp", "ifMatchDelete", "idempotencyKey", "trainingRecordings", "apiV3"])
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!
    private let date = LocalDate(year: 2026, month: 9, day: 1)!
    private static let now = Date(timeIntervalSince1970: 1_795_000_000)

    private struct Setup {
        let store: RecordStore
        let program: FakeProgram
        let client: ApiClient
        let service: SyncService
        let removed: Removed
    }

    /// Rekordy zgłoszone przez `onRemoved`.
    private final class Removed: @unchecked Sendable {
        private let lock = NSLock()
        private var refs: [RecordRef] = []
        func add(_ items: [RecordRef]) { lock.withLock { refs += items } }
        var all: [RecordRef] { lock.withLock { refs } }
    }

    private func makeSetup(capabilities: ProgramCapabilities = RecordingSyncTests.full) throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: capabilities)
        let removed = Removed()
        let service = SyncService(client: client, store: store, now: { Self.now }, onRemoved: { removed.add($0) })
        return Setup(store: store, program: program, client: client, service: service, removed: removed)
    }

    // MARK: Dane

    private func resource(_ path: String) -> URL {
        let base = Bundle.module.resourceURL ?? Bundle.module.bundleURL
        let candidates = [base.appendingPathComponent("Resources/\(path)"), base.appendingPathComponent(path)]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? candidates[0]
    }

    private let track = Track(
        startedAtMillis: 1_788_000_000_000,
        points: (0 ..< 5).map { index in
            TrackPoint(
                tMillis: 1_788_000_000_000 + Int64(index) * 10_000, lat: Double(522_297 + index) / 10_000, lon: 21.0122, altM: 100 + Double(index),
                speedMs: 2, hAccM: 5, cadence: nil, intensity: nil
            )
        },
        pauses: []
    )

    /// Nagranie `id` treningu `trainingId` z kontraktu (`v3/recording.json`); `hoursLater` przesuwa jazdę (kolejność „najnowsze pierwsze”).
    private func recording(_ id: String, trainingId: String, version: Int = 1, hoursLater: Double = 0) throws -> Recording {
        var recording = try Recording(json: JSONValue.parseKeepingScale(Data(contentsOf: resource("v3/recording.json"))))
        recording.id = id
        recording.trainingId = trainingId
        recording.version = version
        recording.trackData = nil
        recording.pointCount = track.points.count
        recording.startedAt = recording.startedAt.addingTimeInterval(hoursLater * 3600)
        recording.endedAt = recording.endedAt.addingTimeInterval(hoursLater * 3600)
        return recording
    }

    private func horse() -> LocalHorse {
        LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Grom", passportNumber: "PL-1")
    }

    private func training(_ id: String) -> LocalTraining {
        LocalTraining(id: id, createdAt: stamp, updatedAt: stamp, version: 1, horseId: "h1", trainingDate: date, trainingTypeId: "type-1")
    }

    private func local(_ recording: Recording) -> LocalTrainingRecording {
        LocalTrainingRecording(recording: recording, horseId: "h1", trainingDate: date)
    }

    private func storedTrack(_ id: String, version: Int, data: Data? = nil) throws -> StoredTrack {
        StoredTrack(recordingId: id, version: version, format: ZkTrack.format, data: try data ?? ZkTrack.encode(track))
    }

    private func systemInfo(_ stamp: String, recordings: Bool = true) -> FakeProgram.Reply {
        let capabilities = recordings
            ? #""updatedSince","dataStamp","ifMatchDelete","idempotencyKey","trainingRecordings""#
            : #""updatedSince","dataStamp","ifMatchDelete","idempotencyKey""#
        let versions = recordings ? #","apiVersions":["1","3"]"# : ""
        return .json(200, #"{"appVersion":"3.0.0","apiVersion":"v1","schemaVersion":"1.5","capabilities":["# + capabilities + #"],"dataStamp":""# + stamp + "\"" + versions + "}")
    }

    /// Pełny eksport 1.6: koń, treningi `trainings` i nagrania z trasami (`track`).
    private func fullExport(trainings: [String], recordings: [(Recording, StoredTrack?)] = [], next: String? = "2026-11-14T10:29:00Z") throws -> FakeProgram.Reply {
        var records = [ExportedRecord(record: horse(), dateKey: nil)]
        records += trainings.map { ExportedRecord(record: training($0), dateKey: date) }
        records += recordings.map { ExportedRecord(record: local($0.0), dateKey: date, track: $0.1) }
        let header = ExportHeader(schemaVersion: "1.6", exportedAt: "2026-11-14T10:30:00Z", appVersion: "3.0.0", scope: ExportScope(nextUpdatedSince: next))
        return .json(200, String(decoding: try ExportDocument(header: header, records: records).toJSON(), as: UTF8.self))
    }

    /// Eksport przyrostowy bez zmian (nowe kolekcje w nim nie chodzą — lista nagrań osobno).
    private func changesExport() -> FakeProgram.Reply {
        .json(200, #"{"schemaVersion":"1.6","exportedAt":"2026-11-14T10:40:00Z","appVersion":"3.0.0","scope":{"type":"full","includesAttachmentFiles":false,"updatedSince":"2026-11-14T10:29:00Z","nextUpdatedSince":"2026-11-14T10:39:00Z"},"data":{},"trashed":[],"purged":[]}"#)
    }

    private func page(_ items: [Recording], deleted: [String] = [], total: Int? = nil, next: String? = "2026-11-14T10:38:00Z") -> FakeProgram.Reply {
        let list = items.map { $0.toJSON().textKeepingScale() }.joined(separator: ",")
        let nextText = next.map { "\"\($0)\"" } ?? "null"
        return .json(200, #"{"items":["# + list + #"],"totalCount":\#(total ?? items.count),"deleted":["# + deleted.joined(separator: ",") + #"],"nextUpdatedSince":\#(nextText)}"#)
    }

    private func deletion(_ id: String, purged: Bool) -> String {
        #"{"recordingId":"\#(id)","trainingId":null,"deletedAt":"2026-11-14T10:35:00Z","purged":\#(purged)}"#
    }

    /// Odświeżenie ustawień jazd po udanej liście (wartości bez znaczenia dla tych testów).
    private func rideSettingsRoutes(_ setup: Setup) {
        setup.program.on("GET", "settings/ride-defaults", .json(404, #"{"title":"Brak"}"#))
        setup.program.on("GET", "horses", .json(200, #"{"items":[],"totalCount":0}"#))
    }

    // MARK: Pełny eksport 1.6

    @Test func full16ExportStoresRecordingsWithTracks() async throws {
        let setup = try makeSetup()
        let truncated = try ZkTrack.encode(track).dropLast(12)
        setup.program.on("GET", "system/info", systemInfo("s1"))
        setup.program.on("GET", "export", try fullExport(
            trainings: ["t1", "t2"],
            recordings: [(try recording("r1", trainingId: "t1"), try storedTrack("r1", version: 1)), (try recording("r2", trainingId: "t2"), try storedTrack("r2", version: 1, data: Data(truncated)))]
        ))

        #expect(await setup.service.refresh().succeeded)

        let row = try #require(try await setup.store.get(.trainingRecording, id: "r1"))
        #expect(row.syncState == .synced)
        let stored = try #require(try await setup.store.track(recordingId: "r1"), "trasa zapisana razem z nagraniem")
        #expect(stored.version == 1)
        #expect(try ZkTrack.decode(stored.data).points.count == track.points.count)
        #expect(try await setup.store.get(.trainingRecording, id: "r2") != nil, "nagranie z uciętą trasą wchodzi bez niej")
        #expect(try await setup.store.track(recordingId: "r2") == nil)
        #expect(try await setup.store.meta(SyncMetaKey.trainingRecordingsSince) == "2026-11-14T10:29:00Z")
        let fetcher = TrackFetcher(store: setup.store, client: setup.client, capabilities: { Self.full })
        #expect(await fetcher.missing().map(\.recordingId) == ["r2"])
    }

    @Test func aMissingOrOlderTrackOfAnUnchangedRecordingIsFilledFromAFullExport() async throws {
        let setup = try makeSetup()
        try await setup.store.upsert([
            try StoredRecord.of(horse(), syncState: .synced), try StoredRecord.of(training("t1"), syncState: .synced),
            try StoredRecord.of(training("t2"), syncState: .synced), try StoredRecord.of(training("t3"), syncState: .synced),
            try StoredRecord.of(local(try recording("r1", trainingId: "t1")), syncState: .synced),
            try StoredRecord.of(local(try recording("r2", trainingId: "t2", version: 2)), syncState: .synced),
            try StoredRecord.of(local(try recording("r3", trainingId: "t3")), syncState: .synced),
        ])
        try await setup.store.putTrack(try storedTrack("r2", version: 1, data: Data([1])))
        try await setup.store.putTrack(try storedTrack("r3", version: 1, data: Data([7])))
        setup.program.on("GET", "system/info", systemInfo("s1"))
        setup.program.on("GET", "export", try fullExport(trainings: ["t1", "t2", "t3"], recordings: [
            (try recording("r1", trainingId: "t1"), try storedTrack("r1", version: 1)),
            (try recording("r2", trainingId: "t2", version: 2), try storedTrack("r2", version: 2)),
            (try recording("r3", trainingId: "t3"), try storedTrack("r3", version: 1)),
        ]))

        #expect(await setup.service.refresh().succeeded)

        #expect(try await setup.store.track(recordingId: "r1")?.version == 1, "brakująca trasa uzupełniona")
        #expect(try await setup.store.track(recordingId: "r2")?.version == 2, "starsza trasa zastąpiona")
        #expect(try await setup.store.track(recordingId: "r3")?.data == Data([7]), "aktualnej trasy nie rusza")
    }

    /// Serwer 2.x (`/api/v1`, eksport 1.5 bez kolekcji jazd): pełne pobranie nie usuwa nagrań, tras, profili ani ustawień jazd.
    @Test func syncMergerKeepsRecordingsOnV1Server() async throws {
        let old = ProgramCapabilities(names: ["updatedSince", "dataStamp", "ifMatchDelete", "idempotencyKey"])
        let setup = try makeSetup(capabilities: old)
        try await setup.store.upsert([
            try StoredRecord.of(horse(), syncState: .synced), try StoredRecord.of(training("t1"), syncState: .synced),
            try StoredRecord.of(local(try recording("r1", trainingId: "t1")), syncState: .synced),
            try StoredRecord.of(LocalHorseRideProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 22), createdAt: stamp, updatedAt: stamp, version: 1), syncState: .synced),
            try StoredRecord.of(LocalRideDefaults(defaults: RideDefaults.builtIn, createdAt: stamp, updatedAt: stamp), syncState: .synced),
            try StoredRecord.of(training("t2"), syncState: .synced), try StoredRecord.of(training("t3"), syncState: .synced),
            // Nagranie czekające w kolejce na aktualizację programu (A6) i nagranie z trybu samodzielnego.
            try StoredRecord.of(local(try recording("r2", trainingId: "t2", version: 0)), syncState: .pending),
            try StoredRecord.of(local(try recording("r3", trainingId: "t3")), syncState: .local),
        ])
        try await setup.store.putTrack(try storedTrack("r1", version: 1))
        try await setup.store.putTrack(try storedTrack("r2", version: 0))
        try await setup.store.putTrack(try storedTrack("r3", version: 1))
        let waiting = OutboxOperation(
            id: "op-r2", kind: .putRecording, localRef: "r2", payload: .object(["trainingId": .string("t2")]), summary: "Nagranie jazdy",
            createdAt: Self.now, updatedAt: Self.now, recordType: .trainingRecording, recordId: "r2"
        )
        try await setup.store.writeQuietly { try $0.enqueue(waiting) }
        let queued = try await setup.store.read { try $0.operations() }
        setup.program.on("GET", "system/info", systemInfo("s1", recordings: false))
        let header = ExportHeader(schemaVersion: "1.5", exportedAt: "2026-11-14T10:30:00Z", appVersion: "2.0.0")
        let document = ExportDocument(header: header, records: [horse()].map { ExportedRecord(record: $0, dateKey: nil) } + ["t1", "t2", "t3"].map { ExportedRecord(record: training($0), dateKey: date) })
        setup.program.on("GET", "export", .json(200, String(decoding: try document.toJSON(), as: UTF8.self)))

        #expect(await setup.service.refresh().succeeded)

        #expect(try await setup.store.get(.trainingRecording, id: "r1") != nil)
        #expect(try await setup.store.track(recordingId: "r1") != nil)
        #expect(try await setup.store.get(.horseRideProfile, id: "h1") != nil)
        #expect(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID) != nil)
        #expect(try await setup.store.get(.trainingRecording, id: "r2")?.syncState == .pending)
        #expect(try await setup.store.track(recordingId: "r2") != nil)
        #expect(try await setup.store.get(.trainingRecording, id: "r3")?.syncState == .local)
        #expect(try await setup.store.track(recordingId: "r3") != nil)
        #expect(try await setup.store.read { try $0.operations() } == queued, "operacja nietknięta — czeka na aktualizację programu")
        #expect(setup.program.requests.allSatisfy { $0.method == "GET" }, "nic nie wyszło do programu")
        #expect(try await setup.store.meta(SyncMetaKey.trainingRecordingsSince) == nil, "bez jazd w eksporcie — bez punktu listy")
        #expect(setup.program.requests("GET", "training-recordings").isEmpty)
    }

    // MARK: Lista nagrań (pobranie przyrostowe)

    /// Pełne pobranie z nagraniami `r1`…`r3` (treningi `t1`…`t4`) i drugie odświeżenie po zmianie stempla.
    private func fullThenChanges(_ setup: Setup, pages list: FakeProgram.Reply) async throws {
        setup.program.on("GET", "system/info", systemInfo("s1"), systemInfo("s2"))
        setup.program.on("GET", "export", try fullExport(trainings: ["t1", "t2", "t3", "t4"], recordings: [
            (try recording("r1", trainingId: "t1"), try storedTrack("r1", version: 1)),
            (try recording("r2", trainingId: "t2"), try storedTrack("r2", version: 1)),
            (try recording("r3", trainingId: "t3"), try storedTrack("r3", version: 1)),
        ]), changesExport())
        rideSettingsRoutes(setup)
        #expect(await setup.service.refresh().succeeded)
        #expect(setup.program.requests("GET", "training-recordings").isEmpty, "pełny eksport 1.6 niesie nagrania sam")
        setup.program.on("GET", "training-recordings", list)
        #expect(await setup.service.refresh().succeeded)
    }

    @Test func incrementalPullsRecordingsAndAppliesDeletedAndPurged() async throws {
        let setup = try makeSetup()
        try await fullThenChanges(setup, pages: page(
            [try recording("r4", trainingId: "t4"), try recording("r1", trainingId: "t1", version: 2)],
            deleted: [deletion("r2", purged: false), deletion("r3", purged: true)]
        ))

        let request = try #require(setup.program.requests("GET", "training-recordings").first)
        #expect(request.url.contains("/api/v3/training-recordings?updatedSince="))
        #expect(request.url.contains("&page=1&pageSize=200"))
        #expect(try await setup.store.get(.trainingRecording, id: "r4")?.syncState == .synced, "nowe nagranie bez trasy")
        #expect(try await setup.store.track(recordingId: "r4") == nil)
        #expect(try await setup.store.get(.trainingRecording, id: "r1")?.version == 2)
        #expect(try await setup.store.track(recordingId: "r1")?.version == 1, "stara trasa czeka na dopobranie")
        let trashed = try #require(try await setup.store.get(.trainingRecording, id: "r2"))
        #expect(trashed.isDeleted, "kosz programu — nagranie ukryte")
        #expect(try await setup.store.track(recordingId: "r2") != nil, "trasa czeka w koszu")
        #expect(try await setup.store.get(.trainingRecording, id: "r3") == nil, "trwale usunięte znika")
        #expect(try await setup.store.track(recordingId: "r3") == nil)
        #expect(setup.removed.all.contains(RecordRef(type: .trainingRecording, id: "r3")))
        #expect(setup.program.requests("GET", "settings/ride-defaults").count == 1, "ustawienia jazd po udanej liście")
        let fetcher = TrackFetcher(store: setup.store, client: setup.client, capabilities: { Self.full })
        #expect(Set(await fetcher.missing().map(\.recordingId)) == ["r1", "r4"])
    }

    @Test func nextUpdatedSinceIsStored() async throws {
        let setup = try makeSetup()
        try await setup.store.upsert([try StoredRecord.of(horse(), syncState: .synced)])
        let trainings = (1 ... 201).map { "t\($0)" }
        setup.program.on("GET", "system/info", systemInfo("s1"), systemInfo("s2"), systemInfo("s3"))
        setup.program.on("GET", "export", try fullExport(trainings: trainings), changesExport())
        rideSettingsRoutes(setup)
        #expect(await setup.service.refresh().succeeded)
        let first = try (1 ... 200).map { try recording("r\($0)", trainingId: "t\($0)") }
        setup.program.on(
            "GET", "training-recordings",
            page(first, total: 201, next: "2026-11-14T10:38:00Z"), page([try recording("r201", trainingId: "t201")], total: 201, next: "2026-11-14T10:41:00Z"),
            page([], next: nil)
        )

        #expect(await setup.service.refresh().succeeded)

        let requests = setup.program.requests("GET", "training-recordings")
        #expect(requests.count == 2)
        #expect(requests.last?.url.contains("page=2") == true)
        #expect(try await setup.store.count(.trainingRecording) == 201)
        #expect(try await setup.store.meta(SyncMetaKey.trainingRecordingsSince) == "2026-11-14T10:38:00Z", "punkt z pierwszej strony")

        // Program bez punktu: chwila odczytu cofnięta o 5 minut.
        #expect(await setup.service.refresh().succeeded)
        #expect(try await setup.store.meta(SyncMetaKey.trainingRecordingsSince) == RefreshPlan.formatInstant(Self.now.addingTimeInterval(-300)))
        let updatedSince = try #require(setup.program.requests("GET", "training-recordings").last?.url)
        #expect(updatedSince.contains("updatedSince=2026-11-14T10%3A38%3A00Z") || updatedSince.contains("updatedSince=2026-11-14T10:38:00Z"))
    }

    @Test func aFailedListKeepsThePointsAndForgetsTheStamp() async throws {
        let setup = try makeSetup()
        try await fullThenChanges(setup, pages: .json(500, #"{"title":"Błąd"}"#))

        #expect(try await setup.store.meta(SyncMetaKey.trainingRecordingsSince) == "2026-11-14T10:29:00Z")
        #expect(try await setup.store.meta(SyncMetaKey.nextUpdatedSince) == "2026-11-14T10:29:00Z", "punkt eksportu się nie przesuwa")
        #expect(try await setup.store.meta(SyncMetaKey.dataStamp) == nil)
        #expect(setup.program.requests("GET", "settings/ride-defaults").isEmpty)
    }

    @Test func aRecordingOfAnUnknownTrainingForcesAFullDownload() async throws {
        let setup = try makeSetup()
        try await fullThenChanges(setup, pages: page([try recording("r9", trainingId: "t-obcy")]))

        #expect(try await setup.store.meta(SyncMetaKey.forceFull) == "true")
        #expect(try await setup.store.meta(SyncMetaKey.trainingRecordingsSince) == "2026-11-14T10:29:00Z")
        #expect(try await setup.store.get(.trainingRecording, id: "r9") == nil)
    }

    // MARK: Dopobieranie tras

    private func recordingReply(_ recording: Recording, track data: Data) -> FakeProgram.Reply {
        var copy = recording
        copy.trackData = data.base64EncodedString()
        return .json(200, copy.toJSON().textKeepingScale())
    }

    /// `r1` bez trasy (najstarsza jazda), `r2` ze starszą trasą (najnowsza), `r3` z niewysłaną zmianą, `r4` z trybu samodzielnego,
    /// `r5` w koszu.
    private func seedForFetching(_ setup: Setup) async throws {
        var trashed = try StoredRecord.of(local(try recording("r5", trainingId: "t5", hoursLater: 5)), syncState: .synced)
        trashed.deletedAt = stamp
        try await setup.store.upsert([
            try StoredRecord.of(horse(), syncState: .synced),
            try StoredRecord.of(local(try recording("r1", trainingId: "t1")), syncState: .synced),
            try StoredRecord.of(local(try recording("r2", trainingId: "t2", version: 2, hoursLater: 2)), syncState: .synced),
            try StoredRecord.of(local(try recording("r3", trainingId: "t3", hoursLater: 3)), syncState: .pending, baseVersion: 1),
            try StoredRecord.of(local(try recording("r4", trainingId: "t4", hoursLater: 4)), syncState: .local),
            trashed,
        ])
        try await setup.store.putTrack(try storedTrack("r2", version: 1, data: Data([1])))
    }

    @Test func trackFetcherDownloadsMissingTracks() async throws {
        let setup = try makeSetup()
        try await seedForFetching(setup)
        let encoded = try ZkTrack.encode(track)
        setup.program.on("GET", "trainings/t1/recording", recordingReply(try recording("r1", trainingId: "t1"), track: encoded))
        setup.program.on("GET", "trainings/t2/recording", recordingReply(try recording("r2", trainingId: "t2", version: 2), track: encoded))
        let fetcher = TrackFetcher(store: setup.store, client: setup.client, capabilities: { Self.full })

        #expect(await fetcher.missing().map(\.recordingId) == ["r2", "r1"], "najnowsza jazda pierwsza; Pending, Local i kosz pominięte")
        #expect(await fetcher.hasWork())
        #expect(await fetcher.run() == .done)

        #expect(setup.program.requests.filter { $0.method == "GET" }.map(\.path) == ["trainings/t2/recording", "trainings/t1/recording"])
        #expect(try await setup.store.track(recordingId: "r1") == StoredTrack(recordingId: "r1", version: 1, format: ZkTrack.format, data: encoded))
        #expect(try await setup.store.track(recordingId: "r2")?.version == 2)
        #expect(await !fetcher.hasWork())
    }

    @Test func trackFetcherStopsAtTheLimitAndAfterANetworkFailure() async throws {
        let limited = try makeSetup()
        try await seedForFetching(limited)
        limited.program.on("GET", "trainings/t2/recording", recordingReply(try recording("r2", trainingId: "t2", version: 2), track: try ZkTrack.encode(track)))
        #expect(await TrackFetcher(store: limited.store, client: limited.client, capabilities: { Self.full }, maxPerRun: 1).run() == .more)
        #expect(limited.program.requests.count == 1)

        let failing = try makeSetup()
        try await seedForFetching(failing)
        failing.program.on("GET", "trainings/t2/recording", .fail(.networkConnectionLost))
        #expect(await TrackFetcher(store: failing.store, client: failing.client, capabilities: { Self.full }).run() == .retry)
        #expect(failing.program.requests("GET", "trainings/t1/recording").isEmpty, "przerwanie po pierwszej awarii sieci")
    }

    @Test func goneAndUnreadableTracksAreSkipped() async throws {
        let setup = try makeSetup()
        try await seedForFetching(setup)
        setup.program.on("GET", "trainings/t2/recording", .json(404, #"{"title":"Nie znaleziono"}"#))
        let truncated = try ZkTrack.encode(track).dropLast(12)
        setup.program.on("GET", "trainings/t1/recording", recordingReply(try recording("r1", trainingId: "t1"), track: Data(truncated)))

        #expect(await TrackFetcher(store: setup.store, client: setup.client, capabilities: { Self.full }).run() == .done)

        #expect(try await setup.store.track(recordingId: "r1") == nil, "ucięty gzip nie jest zapisywany")
        #expect(try await setup.store.track(recordingId: "r2")?.data == Data([1]))
    }

    @Test func aFetchedTrackOlderThanTheStoredOneIsNotSaved() async throws {
        let setup = try makeSetup()
        try await seedForFetching(setup)
        setup.program.on("GET", "trainings/t2/recording", recordingReply(try recording("r2", trainingId: "t2", version: 1), track: try ZkTrack.encode(track)))
        setup.program.on("GET", "trainings/t1/recording", .json(404, #"{"title":"Nie znaleziono"}"#))

        _ = await TrackFetcher(store: setup.store, client: setup.client, capabilities: { Self.full }).run()

        #expect(try await setup.store.track(recordingId: "r2")?.data == Data([1]), "trasa tej samej wersji nie nadpisuje")

        // Ściśle starsza wersja niż trasa w telefonie — też bez zapisu.
        let older = StoredTrack(recordingId: "r2", version: 0, format: ZkTrack.format, data: try ZkTrack.encode(track))
        #expect(await TrackFetch.save(older, store: setup.store) == false)
        #expect(try await setup.store.track(recordingId: "r2")?.data == Data([1]))
        #expect(try await setup.store.track(recordingId: "r2")?.version == 1)
    }

    @Test func aRecordingTheProgramRefusesWith409IsSkipped() async throws {
        let setup = try makeSetup()
        try await seedForFetching(setup)
        setup.program.on("GET", "trainings/t2/recording", .json(409, #"{"title":"Usunięte","status":409}"#))
        setup.program.on("GET", "trainings/t1/recording", recordingReply(try recording("r1", trainingId: "t1"), track: try ZkTrack.encode(track)))

        #expect(await TrackFetcher(store: setup.store, client: setup.client, capabilities: { Self.full }).run() == .done)

        #expect(try await setup.store.track(recordingId: "r2")?.data == Data([1]), "409 — nic do zapisania, przebieg idzie dalej")
        #expect(try await setup.store.track(recordingId: "r1")?.version == 1)
    }

    /// „Tylko przez Wi‑Fi” dotyczy dopobierania w tle; ekran (mapa, przycięcie, GPX) pobiera trasę zwykłym żądaniem — jak Android.
    @Test func theScreenDownloadsARouteOnCellularWithWifiOnlyButTheBackgroundFetchDoesNot() async throws {
        let program = FakeProgram()
        let store = RecordStore(database: try AppDatabase.inMemory())
        let (cellular, _) = program.client(addresses: [program.address(remote: true)], capabilities: Self.full, network: .cellular)
        let setup = Setup(store: store, program: program, client: cellular, service: SyncService(client: cellular, store: store), removed: Removed())
        try await seedForFetching(setup)
        program.on("GET", "trainings/t1/recording", recordingReply(try recording("r1", trainingId: "t1"), track: try ZkTrack.encode(track)))

        #expect(await TrackFetcher(store: store, client: cellular, capabilities: { Self.full }).run() == .retry)
        #expect(program.requests.isEmpty)

        let repository = RecordingRepository(store: store, mode: { .online }, client: cellular, capabilities: { Self.full })
        #expect(await repository.track("r1") != nil)
        #expect(program.requests("GET", "trainings/t1/recording").count == 1)
        #expect(try await store.track(recordingId: "r1")?.version == 1)
    }

    @Test func trackFetcherDoesNothingWithoutTheCapabilityInStandaloneModeOrWithWifiOnlyOnCellular() async throws {
        let older = try makeSetup()
        try await seedForFetching(older)
        let without = TrackFetcher(store: older.store, client: older.client, capabilities: { .none })
        #expect(await !without.hasWork())
        #expect(await without.run() == .done)
        let standalone = TrackFetcher(store: older.store, client: older.client, capabilities: { Self.full }, standalone: { true })
        #expect(await standalone.run() == .done)
        #expect(older.program.requests.isEmpty)

        // „Tylko przez Wi‑Fi” (włączone w kliencie testowym): sieć komórkowa i adres spoza sieci domowej — bez żądania, ponowienie później.
        let program = FakeProgram()
        let store = RecordStore(database: try AppDatabase.inMemory())
        let (cellular, _) = program.client(addresses: [program.address(remote: true)], capabilities: Self.full, network: .cellular)
        let setup = Setup(store: store, program: program, client: cellular, service: SyncService(client: cellular, store: store), removed: Removed())
        try await seedForFetching(setup)
        #expect(await TrackFetcher(store: store, client: cellular, capabilities: { Self.full }).run() == .retry)
        #expect(program.requests.isEmpty)
    }

    // MARK: Gzip dla Javy (przeniesienie 5)

    /// Trasa zakodowana na iOS dla sprawdzenia `java.util.zip.GZIPInputStream`: w CI zmienna `HORSELY_BACKUP_OUT` wskazuje katalog
    /// artefaktu (razem ze wzorcową kopią zapasową).
    @Test func writesAnIosTrackForTheJavaGzipCheck() async throws {
        guard let out = ProcessInfo.processInfo.environment["HORSELY_BACKUP_OUT"], !out.isEmpty else { return }
        let folder = URL(fileURLWithPath: out, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoded = try ZkTrack.encode(track)
        #expect(ZkTrack.isIntact(encoded))
        try encoded.write(to: folder.appendingPathComponent("ios-zk-track.gz"))
    }
}
