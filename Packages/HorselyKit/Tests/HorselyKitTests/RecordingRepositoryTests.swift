import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Nagranie jazdy w kolejce, konfliktach, trybie samodzielnym i repozytorium (zadanie 20 = Task 18 Androida 3.0.2; `RecordingQueueTest.kt`
/// i `RecordingRepositoryTest.kt`): zależność od treningu, `If-Match`, konflikt z podsumowaniami, ponowienie samej pogody (A9),
/// wstrzymanie bez `trainingRecordings` (A6), ten sam `Idempotency-Key` po zerwaniu, `training-has-recording`, kosz w trybie samodzielnym,
/// `id` z programu po wysyłce i trasa pobierana z programu. Zaślepka programu w procesie — nigdy prawdziwy serwer.
struct RecordingRepositoryTests {
    private static let full = ProgramCapabilities(names: ["idempotencyKey", "ifMatchDelete", "trainingAttachments", "trainingRecordings", "apiV3"])
    private static let withoutRecordings = ProgramCapabilities(names: ["idempotencyKey", "ifMatchDelete", "trainingAttachments", "apiV3"])
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!
    private let date = LocalDate(year: 2026, month: 9, day: 1)!

    /// Wartość zmieniana w trakcie testu (możliwości programu, zegar kolejki).
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value

        init(_ value: Value) { stored = value }

        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private struct Setup {
        let store: RecordStore
        let program: FakeProgram
        let client: ApiClient
        let processor: OutboxProcessor
        let repository: RecordingRepository
        let capabilities: Box<ProgramCapabilities>
        let clock: Box<Date>
    }

    private func makeSetup(
        mode: WorkMode = .online, capabilities: ProgramCapabilities = RecordingRepositoryTests.full, network: FixedNetwork = .wifi, sendAfterSave: Bool = false
    ) throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: Self.full, network: network)
        let box = Box(capabilities)
        let clock = Box(Date())
        let processor = OutboxProcessor(store: store, client: client, capabilities: { box.value }, now: { clock.value })
        let repository = RecordingRepository(
            store: store, mode: { mode }, client: client, capabilities: { box.value }, processor: sendAfterSave ? processor : nil,
            dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!)
        )
        return Setup(store: store, program: program, client: client, processor: processor, repository: repository, capabilities: box, clock: clock)
    }

    // MARK: Dane

    private func resource(_ path: String) -> URL {
        let base = Bundle.module.resourceURL ?? Bundle.module.bundleURL
        let candidates = [base.appendingPathComponent("Resources/\(path)"), base.appendingPathComponent(path)]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? candidates[0]
    }

    /// Nagranie z kontraktu (`v3/recording.json`, kopia 1:1 z Androida) bez trasy, z liczbą punktów trasy testowej.
    private func sample() throws -> Recording {
        var recording = try Recording(json: JSONValue.parseKeepingScale(Data(contentsOf: resource("v3/recording.json"))))
        recording.trackData = nil
        recording.pointCount = track.points.count
        return recording
    }

    private let track = Track(
        startedAtMillis: 1_788_000_000_000,
        points: (0 ..< 5).map { index in
            TrackPoint(
                tMillis: 1_788_000_000_000 + Int64(index) * 10_000, lat: Double(522_297 + index) / 10_000, lon: 21.0122, altM: 100 + Double(index),
                speedMs: 2, hAccM: 5, cadence: nil, intensity: nil
            )
        },
        pauses: [Pause(startMillis: 1_788_000_020_000, endMillis: 1_788_000_030_000)]
    )

    private var trimmed: Track { Track(startedAtMillis: track.startedAtMillis, points: Array(track.points.prefix(3)), pauses: []) }

    /// Nagranie w kształcie odpowiedzi programu (`RecordingDto`), liczby ze skalą zapisu.
    private func serverJSON(_ recording: Recording, id: String, trainingId: String, version: Int, trackData: String? = nil) -> String {
        var copy = recording
        copy.id = id
        copy.trainingId = trainingId
        copy.version = version
        copy.createdAt = Date(timeIntervalSince1970: 1_788_000_000)
        copy.updatedAt = Date(timeIntervalSince1970: 1_788_000_000 + Double(version))
        copy.trackData = trackData
        return copy.toJSON().textKeepingScale()
    }

    private func versionConflict(_ current: String) -> FakeProgram.Reply {
        .json(409, #"{"type":"https://zarzadzanie-konmi/errors/version-mismatch","title":"Konflikt wersji","status":409,"reason":"VersionMismatch","current":"# + current + "}")
    }

    private func seedHorse(_ setup: Setup, state: SyncState = .synced) async throws {
        let horse = LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Grom", passportNumber: "PL-1")
        try await setup.store.upsert([try StoredRecord.of(horse, syncState: state)])
    }

    /// Trening w telefonie (`Synced` online, `Local` w trybie samodzielnym).
    private func seedTraining(_ setup: Setup, id: String = "t1", state: SyncState = .synced) async throws {
        try await seedHorse(setup, state: state)
        let type = LocalDictionaryItem(id: "type-1", createdAt: stamp, updatedAt: stamp, version: 1, dictionaryType: .trainingType, value: "Ujeżdżenie", sortOrder: 1)
        let training = LocalTraining(id: id, createdAt: stamp, updatedAt: stamp, version: 1, horseId: "h1", trainingDate: date, trainingTypeId: "type-1")
        try await setup.store.upsert([try StoredRecord.of(type, syncState: state), try StoredRecord.of(training, syncState: state)])
    }

    /// Trening utworzony w telefonie, jeszcze w kolejce (`op-t`, `id` w telefonie `t-local`).
    private func seedQueuedTraining(_ setup: Setup) async throws {
        try await seedHorse(setup)
        let training = LocalTraining(id: "t-local", createdAt: stamp, updatedAt: stamp, version: 1, horseId: "h1", trainingDate: date, trainingTypeId: "type-1")
        try await setup.store.upsert([try StoredRecord.of(training, syncState: .pending)])
        let operation = OutboxOperation(
            id: "op-t", kind: .createTraining, localRef: "t-local",
            payload: .object(["horseId": .string("h1"), "trainingDate": .string("2026-09-01"), "trainingTypeId": .string("type-1")]),
            horseRefs: [HorseRef(id: "h1", name: "Grom", passportNumber: "PL-1")], summary: "Trening · Grom · 01.09.2026", createdAt: Date(), updatedAt: Date(),
            recordType: .training, recordId: "t-local"
        )
        try await setup.store.writeQuietly { try $0.enqueue(operation) }
    }

    /// Nagranie `r1` treningu `t1` wysłane do programu (wersja 1) razem z trasą.
    private func seedSyncedRecording(_ setup: Setup, recording: Recording? = nil, withTrack: Bool = true) async throws {
        try await seedTraining(setup)
        var synced = try recording ?? sample()
        synced.id = "r1"
        synced.trainingId = "t1"
        synced.version = 1
        try await setup.store.upsert([try StoredRecord.of(LocalTrainingRecording(recording: synced, horseId: "h1", trainingDate: date), syncState: .synced)])
        if withTrack {
            try await setup.store.putTrack(StoredTrack(recordingId: "r1", version: 1, format: ZkTrack.format, data: try ZkTrack.encode(track)))
        }
    }

    private func operations(_ setup: Setup) async throws -> [OutboxOperation] {
        try await setup.store.read { try $0.operations() }
    }

    private func recording(_ setup: Setup, _ id: String) async throws -> (row: StoredRecord, recording: Recording)? {
        guard let row = try await setup.store.get(.trainingRecording, id: id), let record = try row.record(as: LocalTrainingRecording.self) else { return nil }
        return (row, record.recording)
    }

    private func puts(_ setup: Setup, _ trainingId: String) -> [FakeProgram.Recorded] {
        setup.program.requests("PUT", "trainings/\(trainingId)/recording")
    }

    private func bodyText(_ request: FakeProgram.Recorded?) -> String {
        request?.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    // MARK: Zależność od treningu, ścieżka `/api/v3`, treść

    @Test func recordingPutDependsOnTrainingCreate() async throws {
        let setup = try makeSetup()
        try await seedQueuedTraining(setup)
        setup.program.on("POST", "trainings", .json(201, #"{"id":"srv-t1","version":1}"#))
        setup.program.on("PUT", "trainings/srv-t1/recording", .json(201, serverJSON(try sample(), id: "srv-r1", trainingId: "srv-t1", version: 1)))

        let localId = try await setup.repository.create(trainingId: "t-local", recording: try sample(), track: track)
        let encodedTrack = try ZkTrack.encode(track)

        let put = try #require(try await operations(setup).first { $0.kind == .putRecording })
        #expect(put.dependsOn == ["op-t"])
        #expect(put.baseVersion == nil)
        #expect(put.recordId == localId)
        #expect(put.payload == .object(["trainingId": .string("t-local")]))
        #expect(put.summary == "Nagranie jazdy · Grom · 01.09.2026")

        let summary = await setup.processor.processAll()

        #expect(summary.sent == 2)
        // Trening powstał w programie pierwszy, a nagranie poszło pod jego `id` z programu — pod `/api/v3`, bez `If-Match`.
        #expect(setup.program.requests.filter { $0.method != "GET" }.map(\.path) == ["trainings", "trainings/srv-t1/recording"])
        let request = try #require(puts(setup, "srv-t1").first)
        #expect(request.url.contains("/api/v3/trainings/srv-t1/recording"))
        #expect(request.header("If-Match") == nil)
        let key = try #require(request.header("Idempotency-Key"))
        #expect(key.hasPrefix(put.id + "-") && key.count <= 64)
        let body = try #require(request.json)
        #expect(body["trackData"]?.stringValue == encodedTrack.base64EncodedString())
        #expect(body["id"] == nil && body["trainingId"] == nil && body["version"] == nil && body["createdAt"] == nil)
        #expect(body["pointCount"]?.intValue == 5)
        #expect(body["trackFormat"]?.stringValue == "zk-track/1")
        #expect(bodyText(request).contains(#""maxSpeedKmh":24.60"#), "liczby ze skalą zapisu")
        #expect(bodyText(request).contains(#""avgMovingSpeedKmh":7.85"#))

        let stored = try #require(try await recording(setup, "srv-r1"))
        #expect(stored.row.syncState == .synced)
        #expect(stored.row.version == 1)
        #expect(stored.recording.trainingId == "srv-t1")
        #expect(stored.row.ownerId == "srv-t1")
        #expect(try await setup.store.get(.trainingRecording, id: localId) == nil)
        // Trasa przeszła pod nowe `id` nagrania.
        #expect(try await setup.store.track(recordingId: "srv-r1")?.data == encodedTrack)
        #expect(try await setup.store.track(recordingId: localId) == nil)
        #expect(try await operations(setup).isEmpty)
    }

    // MARK: Wstrzymanie bez `trainingRecordings` (A6)

    @Test func queueHoldsRecordingUntilServerHasTrainingRecordings() async throws {
        let setup = try makeSetup(capabilities: Self.withoutRecordings)
        try await seedTraining(setup)
        setup.program.on("PUT", "trainings/t1/recording", .json(201, serverJSON(try sample(), id: "srv-r1", trainingId: "t1", version: 1)))
        try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)

        _ = await setup.processor.processAll()

        let put = try #require(try await operations(setup).first)
        #expect(put.state == .pending)
        #expect(put.waitsForProgramUpdate(setup.capabilities.value), "kolejka pokazuje „Czeka na aktualizację programu”")
        #expect(setup.program.requests.allSatisfy { !$0.path.contains("recording") })

        setup.capabilities.value = Self.full
        _ = await setup.processor.processAll()

        #expect(puts(setup, "t1").count == 1)
        #expect(try await operations(setup).isEmpty)
        #expect(try await recording(setup, "srv-r1")?.row.syncState == .synced)
    }

    // MARK: Zastąpienie z `If-Match`

    @Test func replaceSendsIfMatchBaseVersion() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        var edited = try sample()
        edited.distanceMeters = 9000
        edited.trimmedEndSeconds = 30
        var answer = edited
        answer.pointCount = 3
        setup.program.on("PUT", "trainings/t1/recording", .json(200, serverJSON(answer, id: "r1", trainingId: "t1", version: 2)))

        try await setup.repository.replace(recordingId: "r1", recording: edited, track: trimmed)
        let encodedTrimmed = try ZkTrack.encode(trimmed)

        let op = try #require(try await operations(setup).first)
        #expect(op.kind == .putRecording)
        #expect(op.baseVersion == 1)
        let pending = try #require(try await recording(setup, "r1"))
        #expect(pending.row.syncState == .pending)
        #expect(pending.row.baseVersion == 1)
        #expect(pending.recording.pointCount == 3)

        _ = await setup.processor.processAll()

        let request = try #require(puts(setup, "t1").last)
        #expect(request.header("If-Match") == "\"1\"")
        #expect(request.json?["distanceMeters"]?.intValue == 9000)
        #expect(request.json?["trimmedEndSeconds"]?.intValue == 30)
        let stored = try #require(try await recording(setup, "r1"))
        #expect(stored.row.version == 2)
        #expect(stored.row.syncState == .synced)
        #expect(stored.recording.distanceMeters == 9000)
        let route = try #require(try await setup.store.track(recordingId: "r1"))
        #expect(route.data == encodedTrimmed)
        #expect(route.version == 2)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func aQueuedCreateAbsorbsLaterReplaces() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        var changed = try sample()
        changed.distanceMeters = 1234
        setup.program.on("PUT", "trainings/t1/recording", .json(201, serverJSON(changed, id: "srv-r1", trainingId: "t1", version: 1)))
        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        let first = try #require(try await operations(setup).first)

        let merged = try await setup.repository.replace(recordingId: id, recording: changed, track: track)

        let queued = try await operations(setup)
        #expect(queued.map(\.id) == [first.id], "jedna operacja zamiast dwóch")
        #expect(merged == [first.id])
        #expect(queued.first?.baseVersion == nil)
        _ = await setup.processor.processAll()
        #expect(puts(setup, "t1").count == 1)
        #expect(puts(setup, "t1").first?.json?["distanceMeters"]?.intValue == 1234)
        #expect(puts(setup, "t1").first?.header("If-Match") == nil)
    }

    // MARK: Konflikt z porównaniem podsumowań

    @Test func conflictOnReplaceShowsSummaryDiff() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        var edited = try sample()
        edited.distanceMeters = 9000
        edited.trimmedEndSeconds = 30
        var theirs = try sample()
        theirs.distanceMeters = 7000
        theirs.trimmedStartSeconds = 15
        setup.program.on(
            "PUT", "trainings/t1/recording", versionConflict(serverJSON(theirs, id: "r1", trainingId: "t1", version: 2)),
            .json(200, serverJSON(edited, id: "r1", trainingId: "t1", version: 3))
        )
        try await setup.repository.replace(recordingId: "r1", recording: edited, track: track)

        _ = await setup.processor.processAll()

        let op = try #require(try await operations(setup).first)
        #expect(op.state == .conflict)
        let conflict = try #require(try await setup.store.read { try $0.openConflicts() }.first)
        #expect(conflict.kind == .editEdit)
        #expect(conflict.theirsVersion == 2)
        let diff = try #require(conflict.recordingDiff)
        #expect(diff.mine?.distanceMeters == 9000)
        #expect(diff.theirs?.distanceMeters == 7000)
        #expect(diff.mine?.trimmedEndSeconds == 30)
        #expect(diff.theirs?.trimmedStartSeconds == 15)
        #expect(Set(diff.differing) == ["distanceMeters", "trimmedStartSeconds", "trimmedEndSeconds"])
        #expect(try await recording(setup, "r1")?.row.syncState == .conflict)

        // „Zachowaj moją”: wraca z wersją z programu i wygrywa.
        let resolver = ConflictResolver(store: setup.store, client: setup.client, capabilities: { Self.full })
        #expect(await resolver.resolve(conflict.id, .keepMine) == .done)
        _ = await setup.processor.processAll()

        #expect(puts(setup, "t1").map { $0.header("If-Match") } == ["\"1\"", "\"2\""])
        #expect(puts(setup, "t1").last?.json?["distanceMeters"]?.intValue == 9000)
        #expect(try await recording(setup, "r1")?.row.version == 3)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func acceptingTheProgramVersionDropsTheLocalRoute() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        var edited = try sample()
        edited.distanceMeters = 9000
        var theirs = try sample()
        theirs.distanceMeters = 7000
        setup.program.on("PUT", "trainings/t1/recording", versionConflict(serverJSON(theirs, id: "r1", trainingId: "t1", version: 2)))
        try await setup.repository.replace(recordingId: "r1", recording: edited, track: trimmed)
        _ = await setup.processor.processAll()
        let conflict = try #require(try await setup.store.read { try $0.openConflicts() }.first)

        let resolver = ConflictResolver(store: setup.store, client: setup.client, capabilities: { Self.full })
        #expect(await resolver.resolve(conflict.id, .acceptTheirs) == .done)

        let stored = try #require(try await recording(setup, "r1"))
        #expect(stored.row.syncState == .synced)
        #expect(stored.recording.distanceMeters == 7000)
        #expect(stored.row.version == 2)
        // Trasa z telefonu odpowiadała mojej wersji — pobierze się z programu na żądanie.
        #expect(try await setup.store.track(recordingId: "r1") == nil)
        #expect(try await operations(setup).isEmpty)
    }

    // MARK: Ponowienie konfliktu samej pogody (A9)

    @Test func weatherOnlyConflictIsRetriedWithServerCurrent() async throws {
        let setup = try makeSetup()
        var base = try sample()
        base.weatherStatus = .pending
        base.weatherTempC = nil
        base.weatherFeelsLikeC = nil
        base.weatherPrecipMm = nil
        base.weatherWindKmh = nil
        base.weatherHumidityPct = nil
        base.weatherCode = nil
        try await seedSyncedRecording(setup, recording: base)
        var mine = base
        mine.weatherStatus = .fetched
        mine.weatherTempC = DecimalText.parse("17.4")
        mine.weatherWindKmh = DecimalText.parse("12.5")
        mine.weatherCode = 3
        // Ktoś inny zmienił w programie tylko pogodę (np. drugi telefon z innym wynikiem pobrania).
        var theirs = base
        theirs.weatherStatus = .failed
        setup.program.on(
            "PUT", "trainings/t1/recording", versionConflict(serverJSON(theirs, id: "r1", trainingId: "t1", version: 2)),
            .json(200, serverJSON(mine, id: "r1", trainingId: "t1", version: 3))
        )
        try await setup.repository.replace(recordingId: "r1", recording: mine, track: track)

        _ = await setup.processor.processAll()

        #expect(try await setup.store.read { try $0.openConflicts() }.isEmpty, "bez pytania użytkownika")
        #expect(try await operations(setup).isEmpty)
        // Pierwsze `PUT` z wersją 1 dostało `409`, ponowione — z wersją 2 z programu i moją pogodą.
        #expect(puts(setup, "t1").map { $0.header("If-Match") } == ["\"1\"", "\"2\""])
        let retried = try #require(puts(setup, "t1").last)
        #expect(retried.json?["weatherStatus"]?.stringValue == "Fetched")
        #expect(bodyText(retried).contains(#""weatherTempC":17.4"#))
        #expect(retried.json?["weatherCode"]?.intValue == 3)
        let stored = try #require(try await recording(setup, "r1"))
        #expect(stored.row.syncState == .synced)
        #expect(stored.row.version == 3)
        #expect(stored.recording.weatherStatus == .fetched)
    }

    // MARK: Idempotencja

    @Test func idempotencyKeyReusedOnRetry() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        // Odpowiedź na `PUT` nagrania ginie (program mógł je zapisać) — ponowienie niesie ten sam klucz.
        setup.program.on(
            "PUT", "trainings/t1/recording", .fail(.networkConnectionLost), .json(201, serverJSON(try sample(), id: "srv-r1", trainingId: "t1", version: 1),
                                                                                  headers: ["Idempotent-Replayed": "true"])
        )
        try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)

        _ = await setup.processor.processAll()
        let waiting = try #require(try await operations(setup).first)
        #expect(waiting.state == .pending)
        #expect(waiting.attempts == 1)
        #expect(waiting.nextAttemptAt != nil)
        setup.clock.value = Date().addingTimeInterval(5 * 60)
        _ = await setup.processor.processAll()

        let keys = puts(setup, "t1").map { $0.header("Idempotency-Key") }
        #expect(keys.count == 2)
        #expect(keys[0] != nil)
        #expect(keys[0] == keys[1], "ponowienie z tym samym kluczem")
        #expect(try await operations(setup).isEmpty)
    }

    @Test func editMergedAfterALostResponseGetsANewKeyAndEndsAsAConflict() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        var first = try sample()
        first.distanceMeters = 9000
        // Program zapisał wersję 2 (moją pierwszą), odpowiedź zginęła; potem `If-Match "1"` daje `409`, a po „Zachowaj moją” — sukces.
        setup.program.on(
            "PUT", "trainings/t1/recording", .fail(.networkConnectionLost), versionConflict(serverJSON(first, id: "r1", trainingId: "t1", version: 2)),
            .json(200, serverJSON(first, id: "r1", trainingId: "t1", version: 3))
        )
        try await setup.repository.replace(recordingId: "r1", recording: first, track: track)
        _ = await setup.processor.processAll()
        let operationId = try #require(try await operations(setup).first?.id)
        // W oknie ponowienia użytkownik przycina nagranie — edycja zlewa się z tą samą operacją (to samo `id`, inna treść).
        var second = first
        second.trimmedEndSeconds = 30
        try await setup.repository.replace(recordingId: "r1", recording: second, track: track)
        #expect(try await operations(setup).map(\.id) == [operationId])

        _ = await setup.processor.processAll()

        let keys = puts(setup, "t1").compactMap { $0.header("Idempotency-Key") }
        #expect(keys.count == 2)
        #expect(keys.allSatisfy { $0.hasPrefix(operationId) && $0.count <= 64 }, "klucz z `id` operacji: \(keys)")
        #expect(keys[0] != keys[1], "inna treść — nowy klucz")
        let conflict = try #require(try await setup.store.read { try $0.openConflicts() }.first)
        #expect(conflict.kind == .editEdit)
        #expect(conflict.theirsVersion == 2)
        #expect(conflict.recordingDiff?.differing == ["trimmedEndSeconds"])

        let resolver = ConflictResolver(store: setup.store, client: setup.client, capabilities: { Self.full })
        #expect(await resolver.resolve(conflict.id, .keepMine) == .done)
        _ = await setup.processor.processAll()
        #expect(puts(setup, "t1").last?.header("If-Match") == "\"2\"")
        #expect(puts(setup, "t1").last?.json?["trimmedEndSeconds"]?.intValue == 30)
        #expect(try await operations(setup).isEmpty)
    }

    // MARK: `409 training-has-recording`

    @Test func trainingHasRecordingMapsToNeedsFix() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        setup.program.on("PUT", "trainings/t1", .json(409, #"{"type":"https://zarzadzanie-konmi/errors/training-has-recording","status":409}"#))
        let update = OutboxOperation(
            id: "op-u", kind: .updateRecord, localRef: "t1",
            payload: .object(["horseId": .string("h2"), "trainingDate": .string("2026-09-01"), "trainingTypeId": .string("type-1")]),
            summary: "Zmiana · trening · Grom · 01.09.2026", createdAt: Date(), updatedAt: Date(), recordType: .training, recordId: "t1", baseVersion: 1
        )
        try await setup.store.writeQuietly { try $0.enqueue(update) }

        _ = await setup.processor.processAll()

        let op = try #require(try await operations(setup).first)
        #expect(op.state == .needsFix)
        #expect(op.problem?.isTrainingHasRecording == true)
        #expect(op.problem?.message == "Trening ma nagranie jazdy — usuń nagranie, aby zmienić konia lub datę.")
        #expect(try await setup.store.read { try $0.openConflicts() }.isEmpty)
    }

    // MARK: Repozytorium: `id` z programu, widok, podsumowania

    @Test func createKeepsRecordingAndRouteInThePhoneAndExposesThePendingUpload() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)

        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)

        let view = try #require(try await setup.repository.byTraining("t1"))
        #expect(view.recording.id == id)
        #expect(view.hasTrack)
        #expect(view.pendingUpload)
        #expect(view.recording.trackFormat == ZkTrack.format)
        #expect(view.recording.pointCount == track.points.count)
        #expect(view.recording.version == 0)
        let route = try #require(await setup.repository.track(id))
        #expect(route.points.map(\.tMillis) == track.points.map(\.tMillis), "trasa z magazynu tras, bez sieci")
        #expect(setup.program.requests.isEmpty)
        let summaries = try await setup.repository.summaries(["t1", "inny"])
        #expect(summaries.count == 1)
        #expect(summaries["t1"] == RecordingSummary(recordingId: id, distanceMeters: 8500, totalSeconds: 3900, version: 0))
        // Drugie nagranie tego samego treningu jest odrzucane.
        await #expect(throws: RecordingWriteError.rejected(.conflict(reason: .invalidState, message: Messages.recordingExists))) {
            try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        }
        // Trasa z jednym punktem łamie regułę serwera ([K] 4.4).
        let single = Track(startedAtMillis: track.startedAtMillis, points: Array(track.points.prefix(1)), pauses: [])
        await #expect(throws: RecordingWriteError.rejected(.validation(errors: ["pointCount": [Messages.recordingTooFewPoints]]))) {
            try await setup.repository.replace(recordingId: id, recording: try sample(), track: single)
        }
    }

    @Test func createReturnsTheIdTheProgramGaveAndReplaceAndDeleteWorkWithIt() async throws {
        let setup = try makeSetup(sendAfterSave: true)
        try await seedTraining(setup)
        var changed = try sample()
        changed.distanceMeters = 4321
        setup.program.on(
            "PUT", "trainings/t1/recording", .json(201, serverJSON(try sample(), id: "srv-r1", trainingId: "t1", version: 1)),
            .json(200, serverJSON(changed, id: "srv-r1", trainingId: "t1", version: 2))
        )
        setup.program.on("DELETE", "trainings/t1/recording", .empty(204))

        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)

        #expect(id == "srv-r1", "id z programu, nie z zapisu lokalnego")
        #expect(try await recording(setup, id)?.row.syncState == .synced)
        try await setup.repository.replace(recordingId: id, recording: changed, track: track)
        #expect(puts(setup, "t1").last?.json?["distanceMeters"]?.intValue == 4321)
        #expect(try await recording(setup, id)?.row.version == 2)

        let deleted = try await setup.repository.delete(recordingId: id)

        #expect(deleted.saved != nil)
        let request = try #require(setup.program.requests("DELETE", "trainings/t1/recording").first)
        #expect(request.header("If-Match") == "\"2\"")
        #expect(try await setup.repository.byTraining("t1") == nil)
        #expect(try await setup.store.track(recordingId: id) == nil)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func createForATrainingStillInTheQueueResolvesBothNewIds() async throws {
        let setup = try makeSetup(sendAfterSave: true)
        try await seedQueuedTraining(setup)
        setup.program.on("POST", "trainings", .json(201, #"{"id":"srv-t1","version":1}"#))
        setup.program.on("PUT", "trainings/srv-t1/recording", .json(201, serverJSON(try sample(), id: "srv-r1", trainingId: "srv-t1", version: 1)))

        let id = try await setup.repository.create(trainingId: "t-local", recording: try sample(), track: track)

        #expect(id == "srv-r1")
        #expect(try await setup.repository.byTraining("srv-t1")?.recording.id == "srv-r1")
        #expect(try await setup.repository.byTraining("srv-t1")?.pendingUpload == false)
    }

    // MARK: Tryb samodzielny

    @Test func replaceAndDeleteInStandaloneModeAreLocalWithRisingVersionsAndATrash() async throws {
        let setup = try makeSetup(mode: .standalone)
        try await seedTraining(setup, state: .local)

        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        let created = try #require(try await recording(setup, id))
        #expect(created.row.syncState == .local)
        #expect(created.row.version == 1)
        var changed = try sample()
        changed.distanceMeters = 5000
        try await setup.repository.replace(recordingId: id, recording: changed, track: trimmed)

        let replaced = try #require(try await recording(setup, id))
        #expect(replaced.row.syncState == .local)
        #expect(replaced.row.version == 2)
        #expect(replaced.recording.distanceMeters == 5000)
        #expect(await setup.repository.track(id)?.points.count == 3)
        #expect(try await operations(setup).isEmpty)
        #expect(try await setup.repository.byTraining("t1")?.pendingUpload == false)

        _ = try await setup.repository.delete(recordingId: id)

        #expect(try await setup.repository.byTraining("t1") == nil)
        #expect(try await setup.store.get(.trainingRecording, id: id)?.isDeleted == true)
        #expect(try await setup.repository.summaries(["t1"]).isEmpty)
        #expect(setup.program.requests.isEmpty)
    }

    @Test func standaloneDeleteOfTrainingTrashesRecordingInTheSameBatchAndRestoreBringsItBack() async throws {
        let setup = try makeSetup(mode: .standalone)
        try await seedTraining(setup, state: .local)
        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        let dates = FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!)
        let entries = EntryRepository(store: setup.store, dates: dates, mode: { .standalone })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-rec-\(UUID().uuidString)", isDirectory: true)
        let trash = TrashRepository(store: setup.store, entries: entries, files: try LocalFileStore(root: root), dates: dates)
        let route = try await setup.store.track(recordingId: id)

        let deleted = try #require(try await entries.delete(.training, id: "t1").saved)

        let trashed = try #require(try await setup.store.get(.trainingRecording, id: id))
        #expect(trashed.isDeleted)
        #expect(trashed.deletionBatchId == deleted.batchId, "ta sama partia kosza co trening")
        #expect(deleted.batchId == "t1")
        #expect(try await setup.store.track(recordingId: id) == route, "trasa czeka w koszu razem z nagraniem")
        #expect(try await trash.list().first?.dependentCount == 1)

        _ = try await trash.restore(batchId: "t1")

        let back = try #require(try await setup.store.get(.trainingRecording, id: id))
        #expect(!back.isDeleted)
        #expect(back.syncState == .local)
        #expect(try await setup.store.track(recordingId: id) == route)

        // Trwałe usunięcie partii zabiera nagranie razem z trasą.
        _ = try await entries.delete(.training, id: "t1")
        try await trash.purge(batchId: "t1")
        #expect(try await setup.store.get(.trainingRecording, id: id) == nil)
        #expect(try await setup.store.track(recordingId: id) == nil)
    }

    // MARK: Usunięcie treningu online

    /// Załącznik treningu czekający w kolejce (z plikiem operacji).
    private func enqueueTrainingAttachment(_ setup: Setup) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-rec-att-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("jazda.jpg").path
        FileManager.default.createFile(atPath: path, contents: Data([0xFF, 0xD8, 0xFF, 1]))
        let operation = OutboxOperation(
            id: "op-a", kind: .createAttachment, localRef: "a1", payload: .object(["ownerType": .string("Training"), "ownerId": .string("t1")]),
            summary: "Załącznik · Grom", createdAt: Date(), updatedAt: Date(), recordType: .attachment, recordId: "a1"
        )
        let file = OutboxFile(operationId: "op-a", path: path, fileName: "jazda.jpg", contentType: "image/jpeg", sizeBytes: 4, sha256: String(repeating: "a", count: 64))
        try await setup.store.writeQuietly { try $0.enqueue(operation, file: file) }
        return path
    }

    @Test func onlineDeleteOfATrainingDropsTheQueuedOperationsOfItsRecordingAndAttachments() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        let recordingId = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        let filePath = try await enqueueTrainingAttachment(setup)
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })

        _ = try #require(try await entries.delete(.training, id: "t1").saved)

        let queue = try await operations(setup)
        #expect(queue.count == 1, "zostaje tylko usunięcie treningu: \(queue.map(\.kind))")
        #expect(queue.first?.kind == .deleteRecord)
        #expect(queue.first?.recordType == .training)
        #expect(queue.first?.baseVersion == 1)
        #expect(!FileManager.default.fileExists(atPath: filePath), "plik operacji załącznika usunięty")
        #expect(try await setup.store.get(.trainingRecording, id: recordingId) == nil)
        #expect(try await setup.store.track(recordingId: recordingId) == nil)
    }

    @Test func onlineDeleteThatDropsAQueuedAttachmentOffersNoUndo() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        let filePath = try await enqueueTrainingAttachment(setup)
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })

        let saved = try #require(try await entries.delete(.training, id: "t1").saved)

        #expect(!saved.undo.isAvailable, "wycofana operacja i jej plik nie wróciłyby po „Cofnij”")
        #expect(try await entries.undo(saved.undo) == false)
        #expect(try await setup.store.get(.training, id: "t1") == nil, "nic nie zostaje przywrócone")
        #expect(try await operations(setup).map(\.kind) == [.deleteRecord])
        #expect(!FileManager.default.fileExists(atPath: filePath))
    }

    @Test func onlineDeleteOfATrainingWithAnUnsentRecordingOffersNoUndo() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        let recordingId = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        // Operacja nagrania już w drodze — nic nie wypada z kolejki, ale trasa (jedyna kopia) znika z wierszem.
        let put = try #require(try await operations(setup).first)
        try await setup.store.writeQuietly { access in
            try access.updateOperation(put.id, expected: [.pending]) { current in
                var next = current
                next.state = .sending
                return next
            }
        }
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })

        let saved = try #require(try await entries.delete(.training, id: "t1").saved)

        #expect(!saved.undo.isAvailable)
        #expect(try await entries.undo(saved.undo) == false)
        #expect(try await setup.store.get(.trainingRecording, id: recordingId) == nil)
    }

    @Test func onlineDeleteWithoutQueuedOperationsCanStillBeUndone() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })

        let saved = try #require(try await entries.delete(.training, id: "t1").saved)

        #expect(saved.undo.isAvailable)
        #expect(try await operations(setup).map(\.kind) == [.deleteRecord])
        #expect(try await entries.undo(saved.undo) == true)
        #expect(try await setup.store.get(.training, id: "t1")?.syncState == .synced)
        #expect(try await operations(setup).isEmpty)
    }

    private func trainingInput(minutes: Int) -> TrainingInput {
        var input = TrainingInput()
        input.horseId = "h1"
        input.trainingDate = date
        input.trainingTypeId = "type-1"
        input.durationMinutes = minutes
        return input
    }

    @Test func onlineDeleteThatOverridesAQueuedEditOffersNoUndo() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })
        let input = trainingInput(minutes: 45)
        _ = try #require(try await entries.perform { $0.updateTraining(id: "t1", input, expectedVersion: 1) }.saved)
        #expect(try await operations(setup).map(\.kind) == [.updateRecord])

        let saved = try #require(try await entries.delete(.training, id: "t1").saved)

        #expect(!saved.undo.isAvailable, "usunięcie nadpisało czekającą zmianę — „Cofnij” zostawiłoby wiersz bez operacji")
        #expect(try await entries.undo(saved.undo) == false)
        let queue = try await operations(setup)
        #expect(queue.map(\.kind) == [.deleteRecord], "w kolejce zostaje tylko usunięcie")
        #expect(queue.first?.recordId == "t1")
    }

    @Test func onlineDeleteOfAQueuedCreateOffersNoUndo() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })
        let input = trainingInput(minutes: 30)
        let created = try #require(try await entries.perform { $0.createTraining(input) }.saved)
        let id = try #require(created.record?.id)

        let saved = try #require(try await entries.delete(.training, id: id).saved)

        #expect(!saved.undo.isAvailable, "utworzenie i usunięcie zniosły się w kolejce")
        #expect(try await entries.undo(saved.undo) == false)
        #expect(try await operations(setup).isEmpty)
    }

    /// Fala poprawek C1: edycja treningu, którego `CreateTraining` czeka w kolejce (z nagraniem zależnym od tej operacji), zlewa się
    /// z utworzeniem. „Cofnij” skasowałoby całą operację utworzenia — trening zniknąłby przy pełnym pobraniu, a nagranie wisiałoby
    /// w kolejce na zawsze — więc zapis nie oferuje cofnięcia, a próba niczego nie rusza.
    @Test func undoOfAnEditMergedIntoAQueuedCreateIsRefusedAndKeepsTheTrainingAndRecording() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        try await seedQueuedTraining(setup)
        let recordingId = try await setup.repository.create(trainingId: "t-local", recording: try sample(), track: track)
        let before = try await operations(setup)
        #expect(before.count == 2, "utworzenie treningu i nagranie zależne od niego: \(before.map(\.kind))")
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })
        let input = trainingInput(minutes: 45)

        let edited = try #require(try await entries.perform { $0.updateTraining(id: "t-local", input, expectedVersion: 1) }.saved)

        #expect(!edited.undo.isAvailable, "zmiana zlana z czekającym utworzeniem — bez „Cofnij”")
        #expect(try await entries.undo(edited.undo) == false)
        let after = try await operations(setup)
        #expect(Set(after.map(\.id)) == Set(before.map(\.id)), "operacje utworzenia i nagrania zostają w kolejce")
        let create = try #require(after.first { $0.id == "op-t" })
        #expect(create.state == .pending)
        #expect(create.payload.containsString("type-1"))
        let training = try #require(try await setup.store.get(.training, id: "t-local"))
        #expect(training.syncState == .pending)
        #expect(try training.record(as: LocalTraining.self)?.durationMinutes == 45, "trening zostaje z edycją")
        #expect(try await setup.store.get(.trainingRecording, id: recordingId) != nil)
        #expect(try await setup.store.track(recordingId: recordingId) != nil)
    }

    /// Fala poprawek I1: „Cofnij” po tym, jak operacja zdążyła wyjść i zniknąć z kolejki — odmowa bez zmiany danych (Android `WriteFlow.kt`).
    @Test func undoIsRefusedWhenTheOperationIsNoLongerQueued() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })
        let input = trainingInput(minutes: 30)
        let created = try #require(try await entries.perform { $0.createTraining(input) }.saved)
        let id = try #require(created.record?.id)
        #expect(created.undo.isAvailable)
        // Wysłana i wyczyszczona z kolejki (`purgeSent`).
        let queued = try #require(created.operationIds.first)
        try await setup.store.writeQuietly { access in
            _ = try access.deleteOperation(queued, allowed: Set(OutboxState.allCases))
        }

        #expect(try await entries.undo(created.undo) == false)
        #expect(try await setup.store.get(.training, id: id) != nil, "trening zostaje w telefonie")
    }

    @Test func onlineDeleteOfATrainingLeavesARecordingAlreadyInFlight() async throws {
        let setup = try makeSetup()
        try await seedTraining(setup)
        try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        let put = try #require(try await operations(setup).first)
        try await setup.store.writeQuietly { access in
            try access.updateOperation(put.id, expected: [.pending]) { current in
                var next = current
                next.state = .sending
                return next
            }
        }
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { .online })

        _ = try #require(try await entries.delete(.training, id: "t1").saved)

        let queue = try await operations(setup)
        #expect(queue.map(\.kind) == [.putRecording, .deleteRecord], "operacja w drodze zostaje")
        #expect(queue.first?.state == .sending)
    }

    // MARK: Trasa z programu

    @Test func missingRouteIsDownloadedFromTheProgramAndKept() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup, withTrack: false)
        let encodedTrack = try ZkTrack.encode(track)
        let encoded = encodedTrack.base64EncodedString()
        setup.program.on("GET", "trainings/t1/recording", .json(200, serverJSON(try sample(), id: "r1", trainingId: "t1", version: 1, trackData: encoded)))

        let loaded = try #require(await setup.repository.track("r1"))

        #expect(loaded.points.map(\.tMillis) == track.points.map(\.tMillis))
        let stored = try #require(try await setup.store.track(recordingId: "r1"))
        #expect(stored.data == encodedTrack, "zapisana w telefonie")
        #expect(stored.version == 1)
        #expect(setup.program.requests("GET", "trainings/t1/recording").first?.url.contains("/api/v3/trainings/t1/recording") == true)
    }

    @Test func routeIsNotDownloadedWithoutAConnectionOrTheCapability() async throws {
        let offline = try makeSetup(network: .none)
        try await seedSyncedRecording(offline, withTrack: false)
        #expect(await offline.repository.track("r1") == nil)
        #expect(offline.program.requests.isEmpty)

        let older = try makeSetup(capabilities: Self.withoutRecordings)
        try await seedSyncedRecording(older, withTrack: false)
        #expect(await older.repository.track("r1") == nil)
        #expect(older.program.requests.isEmpty)
    }

    /// Nagranie zmienione w programie (wersja 2, np. przycięte) przyszło z listy bez trasy; w telefonie leży trasa wersji 1.
    private func seedChangedInTheProgram(_ setup: Setup) async throws {
        try await seedSyncedRecording(setup)
        var changed = try sample()
        changed.id = "r1"
        changed.trainingId = "t1"
        changed.version = 2
        try await setup.store.upsert([try StoredRecord.of(LocalTrainingRecording(recording: changed, horseId: "h1", trainingDate: date), syncState: .synced)])
    }

    @Test func anOlderRouteIsReplacedByTheRouteOfTheCurrentVersion() async throws {
        let setup = try makeSetup()
        try await seedChangedInTheProgram(setup)
        #expect(await setup.repository.hasTrack("r1") == false, "stara trasa nie liczy się jako obecna")
        #expect(try await setup.repository.byTraining("t1")?.hasTrack == false)
        let newer = try ZkTrack.encode(trimmed)
        setup.program.on("GET", "trainings/t1/recording", .json(200, serverJSON(try sample(), id: "r1", trainingId: "t1", version: 2, trackData: newer.base64EncodedString())))

        let loaded = try #require(await setup.repository.track("r1"))

        #expect(loaded.points.count == trimmed.points.count, "trasa nowej wersji, nie stara")
        let stored = try #require(try await setup.store.track(recordingId: "r1"))
        #expect(stored.version == 2)
        #expect(stored.data == newer)
        #expect(await setup.repository.hasTrack("r1"))
    }

    /// Przycięcie i przeliczenie biorą trasę z `track`: gdy aktualnej nie da się pobrać, nie liczą po cichu ze starej (różnica względem
    /// Androida, SPEC 12.15).
    @Test func trimAndRecalculationDoNotStartFromAnOlderRouteWhenTheDownloadFails() async throws {
        let failing = try makeSetup()
        try await seedChangedInTheProgram(failing)
        failing.program.on("GET", "trainings/t1/recording", .json(500, #"{"title":"Błąd"}"#))
        #expect(await failing.repository.track("r1") == nil)
        #expect(try await failing.store.track(recordingId: "r1")?.version == 1, "stara trasa zostaje do czasu pobrania nowej")

        let offline = try makeSetup(network: .none)
        try await seedChangedInTheProgram(offline)
        #expect(await offline.repository.track("r1") == nil)

        let stale = try makeSetup()
        try await seedChangedInTheProgram(stale)
        stale.program.on("GET", "trainings/t1/recording", .json(200, serverJSON(try sample(), id: "r1", trainingId: "t1", version: 1, trackData: try ZkTrack.encode(track).base64EncodedString())))
        #expect(await stale.repository.track("r1") == nil, "program oddał trasę starszą niż nagranie")
    }

    @Test func aRouteOfARecordingWithAWaitingChangeIsNeverStale() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        var row = try #require(try await setup.store.get(.trainingRecording, id: "r1"))
        row.syncState = .pending
        row.baseVersion = 1
        try await setup.store.upsert([row])

        #expect(await setup.repository.track("r1") != nil)
        #expect(setup.program.requests.isEmpty)
    }
}
