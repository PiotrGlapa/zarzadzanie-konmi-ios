import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Trening z nagraniem w szczegółach (Task 22 = Task 20 Androida 3.0.2): usunięcie nagrania do kosza i „Cofnij” tylko wtedy, gdy
/// usunięcie nie wyszło do programu, przycinanie i przeliczanie bez gubienia trasy i bez dublowania operacji, brak trasy w telefonie,
/// blokada konia i daty (NAG-25) i podsumowania do listy. Zaślepka programu w procesie — nigdy prawdziwy serwer.
struct TrainingWithRecordingTests {
    private static let full = ProgramCapabilities(names: ["idempotencyKey", "ifMatchDelete", "trainingAttachments", "trainingRecordings", "apiV3"])
    private static let today = LocalDate(year: 2026, month: 9, day: 28)!
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!
    private let date = LocalDate(year: 2026, month: 9, day: 1)!

    private struct Setup {
        let store: RecordStore
        let program: FakeProgram
        let processor: OutboxProcessor
        let repository: RecordingRepository
        let entries: EntryRepository
    }

    private func makeSetup(mode: WorkMode = .online, network: FixedNetwork = .wifi, sendAfterSave: Bool = true) throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: Self.full, network: network)
        let processor = OutboxProcessor(store: store, client: client, capabilities: { Self.full })
        let dates = FixedDateProvider(today: Self.today)
        let repository = RecordingRepository(
            store: store, mode: { mode }, client: client, capabilities: { Self.full }, processor: sendAfterSave ? processor : nil, dates: dates
        )
        return Setup(
            store: store, program: program, processor: processor, repository: repository,
            entries: EntryRepository(store: store, dates: dates, mode: { mode })
        )
    }

    // MARK: Dane

    private let track = Track(
        startedAtMillis: 1_788_000_000_000,
        points: (0 ..< 6).map { index in
            TrackPoint(
                tMillis: 1_788_000_000_000 + Int64(index) * 10_000, lat: Double(522_297 + index) / 10_000, lon: 21.0122, altM: 100 + Double(index),
                speedMs: 2, hAccM: 5, cadence: nil, intensity: nil
            )
        },
        pauses: []
    )

    private func shortTrack(_ count: Int) -> Track {
        Track(startedAtMillis: track.startedAtMillis, points: Array(track.points.prefix(count)), pauses: [])
    }

    private func sample() throws -> Recording {
        let base = Bundle.module.resourceURL ?? Bundle.module.bundleURL
        let candidates = [base.appendingPathComponent("Resources/v3/recording.json"), base.appendingPathComponent("v3/recording.json")]
        let url = candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? candidates[0]
        var recording = try Recording(json: JSONValue.parseKeepingScale(Data(contentsOf: url)))
        recording.trackData = nil
        recording.pointCount = track.points.count
        return recording
    }

    private func seedTraining(_ setup: Setup, id: String = "t1", state: SyncState = .synced) async throws {
        let horse = LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Grom")
        let type = LocalDictionaryItem(id: "type-1", createdAt: stamp, updatedAt: stamp, version: 1, dictionaryType: .trainingType, value: "Ujeżdżenie", sortOrder: 1)
        let training = LocalTraining(id: id, createdAt: stamp, updatedAt: stamp, version: 1, horseId: "h1", trainingDate: date, trainingTypeId: "type-1")
        try await setup.store.upsert([
            try StoredRecord.of(horse, syncState: state), try StoredRecord.of(type, syncState: state), try StoredRecord.of(training, syncState: state),
        ])
    }

    /// Trening `t1` i jego nagranie `r1` — jak pobrane z programu (online, wersja 1).
    private func seedSyncedRecording(_ setup: Setup, withTrack: Bool = true) async throws {
        try await seedTraining(setup)
        var synced = try sample()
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

    private func storedTrack(_ setup: Setup, _ id: String) async throws -> Track? {
        try await setup.store.track(recordingId: id).map { try ZkTrack.decode($0.data) }
    }

    private var deletePath: String { "trainings/t1/recording" }

    // MARK: Usunięcie i „Cofnij”

    @Test func standaloneDeleteMovesTheRecordingToTrashAndUndoBringsItBack() async throws {
        let setup = try makeSetup(mode: .standalone, sendAfterSave: false)
        try await seedTraining(setup, state: .local)
        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)

        let deletion = try await setup.repository.remove(recordingId: id)

        #expect(deletion.result.problem == nil)
        #expect(deletion.status == .saved)
        #expect(deletion.canUndo)
        #expect(try await setup.repository.byTraining("t1") == nil)
        #expect(try await setup.store.get(.trainingRecording, id: id)?.isDeleted == true, "w koszu")
        #expect(try await storedTrack(setup, id) == track, "trasa czeka w koszu razem z nagraniem")
        #expect(try await setup.store.get(.training, id: "t1") != nil, "trening zostaje")

        #expect(try await setup.repository.undoDelete(deletion))

        #expect(try await setup.repository.byTraining("t1")?.hasTrack == true)
    }

    @Test func onlineDeleteThatReachedTheProgramOffersNoUndo() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        setup.program.on("DELETE", deletePath, .empty(204))

        let deletion = try await setup.repository.remove(recordingId: "r1")

        #expect(deletion.status == .saved)
        #expect(!deletion.canUndo)
        #expect(try await setup.repository.undoDelete(deletion) == false)
        #expect(try await setup.repository.byTraining("t1") == nil)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func offlineDeleteCanBeUndoneTogetherWithTheRoute() async throws {
        let setup = try makeSetup(network: .none)
        try await seedSyncedRecording(setup)

        let deletion = try await setup.repository.remove(recordingId: "r1")

        #expect(deletion.status == .queued)
        #expect(deletion.canUndo)
        #expect(try await setup.store.track(recordingId: "r1") == nil)

        #expect(try await setup.repository.undoDelete(deletion))

        let view = try #require(try await setup.repository.byTraining("t1"))
        #expect(view.hasTrack && !view.pendingUpload)
        #expect(try await setup.store.get(.trainingRecording, id: "r1")?.syncState == .synced)
        #expect(try await storedTrack(setup, "r1") == track)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func undoIsRefusedOnceTheDeleteHasGoneOut() async throws {
        let setup = try makeSetup(sendAfterSave: false)
        try await seedSyncedRecording(setup)
        setup.program.on("DELETE", deletePath, .empty(204))
        let deletion = try await setup.repository.remove(recordingId: "r1")
        #expect(deletion.canUndo)
        _ = await setup.processor.processAll()

        #expect(try await setup.repository.undoDelete(deletion) == false)

        #expect(try await setup.store.get(.trainingRecording, id: "r1") == nil, "nic nie wraca po usunięciu w programie")
        #expect(try await setup.store.track(recordingId: "r1") == nil)
    }

    @Test func aDeleteThatMayHaveReachedTheProgramOffersNoUndo() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        setup.program.on("DELETE", deletePath, .fail(.networkConnectionLost))

        let deletion = try await setup.repository.remove(recordingId: "r1")

        #expect(deletion.status == .queued)
        #expect(!deletion.canUndo, "połączenie zerwane po wysłaniu — program mógł już usunąć nagranie")
    }

    @Test func deletingAnUnsentRecordingOnlineOffersNoUndo() async throws {
        let setup = try makeSetup(network: .none)
        try await seedTraining(setup)
        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)

        let deletion = try await setup.repository.remove(recordingId: id)

        #expect(!deletion.canUndo)
        #expect(try await setup.repository.undoDelete(deletion) == false)
        #expect(try await operations(setup).isEmpty)
    }

    // MARK: Przycinanie i przeliczanie

    @Test func twoOfflineTrimsStayOneOperationWithTheBaseVersionAndTheLatestRoute() async throws {
        let setup = try makeSetup(network: .none)
        try await seedSyncedRecording(setup)

        let first = try await setup.repository.save(recordingId: "r1", recording: try sample(), track: shortTrack(5))
        let second = try await setup.repository.save(recordingId: "r1", recording: try sample(), track: shortTrack(3))

        #expect(first == .queued && second == .queued)
        let queue = try await operations(setup)
        #expect(queue.map(\.kind) == [.putRecording])
        #expect(queue.first?.baseVersion == 1)
        #expect(try await storedTrack(setup, "r1") == shortTrack(3))
        let view = try #require(try await setup.repository.byTraining("t1"))
        #expect(view.pendingUpload && view.hasTrack)
        #expect(view.recording.pointCount == 3)
    }

    /// Jak w Androidzie (`OutboxProcessor.sendNow`): operacja z rekordem w telefonie, którą program odrzucił, zostaje w kolejce do poprawy,
    /// a zapis liczy się jako czekający.
    @Test func aChangeTheProgramRejectsKeepsTheRouteAndWaitsInTheQueue() async throws {
        let setup = try makeSetup()
        try await seedSyncedRecording(setup)
        setup.program.on("PUT", deletePath, .json(422, #"{"title":"Błąd","status":422,"detail":"Za krótka trasa."}"#))

        let status = try await setup.repository.save(recordingId: "r1", recording: try sample(), track: shortTrack(4))

        #expect(status == .queued)
        #expect(try await storedTrack(setup, "r1") == shortTrack(4))
        let queue = try await operations(setup)
        #expect(queue.map(\.state) == [.needsFix])
        #expect(queue.first?.problem?.firstMessage == "Za krótka trasa.")
    }

    @Test func standaloneRecalculationKeepsTheRouteAndRaisesTheVersion() async throws {
        let setup = try makeSetup(mode: .standalone, sendAfterSave: false)
        try await seedTraining(setup, state: .local)
        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        let before = try #require(try await setup.repository.byTraining("t1"))

        let status = try await setup.repository.save(recordingId: id, recording: before.recording, track: track)

        #expect(status == .saved)
        let after = try #require(try await setup.repository.byTraining("t1"))
        #expect(after.recording.version == before.recording.version + 1)
        #expect(try await storedTrack(setup, id) == track)
        #expect(try await operations(setup).isEmpty)
    }

    // MARK: Brak trasy w telefonie

    @Test func aRecordingWithoutARouteInThePhoneStaysUntouchedWhileOffline() async throws {
        let setup = try makeSetup(network: .none)
        try await seedSyncedRecording(setup, withTrack: false)
        let before = try #require(try await setup.store.get(.trainingRecording, id: "r1"))

        #expect(await setup.repository.track("r1") == nil)

        let after = try #require(try await setup.store.get(.trainingRecording, id: "r1"))
        #expect(after.body == before.body && after.syncState == .synced)
        let view = try #require(try await setup.repository.byTraining("t1"))
        #expect(!view.hasTrack)
        #expect(view.recording.distanceMeters == (try sample()).distanceMeters)
        #expect(try await operations(setup).isEmpty)
    }

    // MARK: Blokada konia i daty (NAG-25)

    @Test func changingTheDateOfATrainingWithARecordingIsRejected() async throws {
        let setup = try makeSetup(mode: .standalone, sendAfterSave: false)
        try await seedTraining(setup, state: .local)
        try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)
        var input = TrainingInput()
        input.horseId = "h1"
        input.trainingDate = date.adding(days: 1)
        input.trainingTypeId = "type-1"
        let moved = input

        let result = try await setup.entries.perform { $0.updateTraining(id: "t1", moved, expectedVersion: 1) }

        #expect(result.problem?.message == Messages.trainingHasRecording)
    }

    // MARK: Lista treningów

    @Test func summariesOfManyTrainingsComeInOneMap() async throws {
        let setup = try makeSetup(mode: .standalone, sendAfterSave: false)
        try await seedTraining(setup, state: .local)
        try await seedTraining(setup, id: "t2", state: .local)
        let id = try await setup.repository.create(trainingId: "t1", recording: try sample(), track: track)

        let summaries = try await setup.repository.summaries(["t1", "t2"])

        #expect(summaries.keys.sorted() == ["t1"])
        #expect(summaries["t1"]?.recordingId == id)
        #expect(summaries["t1"]?.distanceMeters == (try sample()).distanceMeters)
        #expect(try await setup.repository.summaries([String]()).isEmpty)
    }
}
