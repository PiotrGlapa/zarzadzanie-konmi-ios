import Foundation
import GRDB
import HorselyCore
import Synchronization
import Testing
@testable import HorselyKit

/// Zakończenie jazdy i zapis treningu z nagraniem (Task 21 = Android 3.0.2 `RideFinisherTest.kt` i część `FinishRideFlowTest.kt`): jazda
/// z sesji, za krótkie nagranie, jazda z jednym punktem, kolejność operacji trening → nagranie → załączniki z jazdy w JEDNEJ transakcji,
/// przygotowanie filmów dopiero po zatwierdzeniu, „Anuluj” bez zgody na galerię i przycinanie. Baza w pamięci, pliki na dysku, kodek filmów
/// i galeria podmienione — nigdy prawdziwy serwer.
struct RideFinisherTests {
    private static let start: Int64 = 1_788_000_000_000
    private let params: EffectiveRideParameters = RideParameters.resolve(RideDefaults.builtIn, nil)
    private let grom = HorseRef(id: "h1", name: "Grom", passportNumber: "PL-1")
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!

    /// Wołania zaplanowania przygotowania filmów i stan kolejki widziany w chwili planowania.
    private final class Calls: Sendable {
        let scheduled = Mutex<[[OutboxState]]>([])
        let released = Mutex<[String]>([])
        let log = Mutex<[String]>([])
        /// Zlecenia pogody po zapisie (argument — operacja nagrania).
        let weather = Mutex<[String?]>([])
    }

    /// Galeria zastępcza: odmowa albo zgoda; liczy próby.
    private final class FakeGallery: RideGallery {
        let allows: Bool
        let saved = Mutex<[String]>([])

        init(allows: Bool) { self.allows = allows }

        func save(file: URL, contentType: String) async -> Bool {
            guard allows else { return false }
            saved.withLock { $0.append(file.lastPathComponent) }
            return true
        }
    }

    /// Galeria, która odmawia, a przy drugim pliku zamienia katalog `kept` na zwykły plik — zachowanie drugiego pliku się nie udaje.
    private final class SabotagingGallery: RideGallery {
        let kept: URL
        let calls = Mutex(0)

        init(kept: URL) { self.kept = kept }

        func save(file: URL, contentType: String) async -> Bool {
            let call = calls.withLock { (value: inout Int) -> Int in
                value += 1
                return value
            }
            if call == 2 {
                try? FileManager.default.removeItem(at: kept)
                try? Data("przeszkoda".utf8).write(to: kept)
            }
            return false
        }
    }

    private struct FakeTranscoder: VideoTranscoding {
        func prepare(source: URL, target: URL, progress: @escaping @Sendable (Int) -> Void) async throws -> URL {
            try Data("film 720p".utf8).write(to: target)
            return target
        }
    }

    private struct Setup {
        let store: RecordStore
        let sessions: RideSessionStore
        let attachments: AttachmentStore
        let trainings: TrainingRepository
        let mediaRoot: URL
        let kept: URL
        let calls: Calls
    }

    /// `shortSide` — krótszy bok filmów z jazdy (2160 → film do zmniejszenia, operacja `held`); `weather` — ustawienie „Pobieraj pogodę
    /// do jazd”; `beforeCommit` — błąd na końcu transakcji.
    private func makeSetup(
        mode: WorkMode = .online, shortSide: Int = 720, weather: Bool = true, beforeCommit: @escaping @Sendable (RecordAccess) throws -> Void = { _ in }
    ) throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-ride-\(UUID().uuidString)", isDirectory: true)
        let files = try LocalFileStore(root: root.appendingPathComponent("Files", isDirectory: true))
        let mediaRoot = root.appendingPathComponent("ride-media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaRoot, withIntermediateDirectories: true)
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: ProgramCapabilities(names: ["idempotencyKey", "trainingAttachments", "trainingRecordings", "apiV3"]))
        let videos = VideoPreparation(
            transcoder: FakeTranscoder(), inspect: { _ in VideoInfo(shortSidePx: shortSide, durationSeconds: 60) }, thumbnail: { _ in Data([0xFF, 0xD8, 0xFF, 0xE0]) }
        )
        let attachments = AttachmentStore(store: store, files: files, client: client, mode: { mode }, settings: { AttachmentSettings() }, videos: videos)
        let entries = EntryRepository(store: store, dates: FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!), mode: { mode })
        let calls = Calls()
        let deps = RideSaveDeps(
            attachments: attachments,
            mediaURL: { URL(string: $0) },
            releaseMedia: { uris in
                calls.released.withLock { $0 += uris }
                for uri in uris { if let url = URL(string: uri) { try? FileManager.default.removeItem(at: url) } }
            },
            keptDirectory: mediaRoot.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true),
            scheduleVideoPreparation: {
                let states = (try? await store.read { try $0.operations().filter { $0.kind == .createAttachment }.map(\.state) }) ?? []
                calls.scheduled.withLock { $0.append(states) }
            },
            appVersion: "3.0.0",
            weatherEnabled: { weather },
            scheduleWeather: { operation in calls.weather.withLock { $0.append(operation) } },
            log: { line in calls.log.withLock { $0.append(line) } },
            beforeCommit: beforeCommit
        )
        return Setup(
            store: store, sessions: store.makeRideSessionStore(), attachments: attachments, trainings: TrainingRepository(entries: entries, ride: deps),
            mediaRoot: mediaRoot, kept: mediaRoot.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true), calls: calls
        )
    }

    private func seedHorseAndTypes(_ setup: Setup) async throws {
        let horse = LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Grom", passportNumber: "PL-1")
        let teren = LocalDictionaryItem(id: "type-teren", createdAt: stamp, updatedAt: stamp, version: 1, dictionaryType: .trainingType, value: "Teren", sortOrder: 1)
        try await setup.store.upsert([try StoredRecord.of(horse, syncState: .synced), try StoredRecord.of(teren, syncState: .synced)])
    }

    private func point(_ second: Int) -> TrackPoint {
        TrackPoint(
            tMillis: Self.start + Int64(second) * 1_000, lat: 52.0 + Double(second / 5) * 0.0001, lon: 21.0, altM: 100, speedMs: 2.2, hAccM: 5,
            cadence: nil, intensity: nil
        )
    }

    /// Zakończona jazda: punkty co 5 s od 0 do `seconds` (albo jeden punkt) i pliki z jazdy (filmy z czasem i miejscem).
    private func seedRide(
        _ setup: Setup, seconds: Int, singlePoint: Bool = false, videos: Int = 0, others: [(name: String, contentType: String)] = []
    ) async throws -> String {
        let id = try await setup.sessions.start(horse: grom, params: params, startedAtMillis: Self.start)
        let recorder = RideRecorder(startedAtMillis: Self.start, thresholds: params.thresholds)
        let seconds = singlePoint ? [0] : Array(stride(from: 0, through: seconds, by: 5))
        for second in seconds { _ = recorder.onLocation(point(second)) }
        try await setup.sessions.flush(sessionId: id, points: recorder.drainUnsaved(), snapshot: recorder.snapshot(), pauses: recorder.pauses())
        for index in 0 ..< videos {
            let file = setup.mediaRoot.appendingPathComponent("film-\(index).mov")
            try Data((0 ..< 4096).map { UInt8(truncatingIfNeeded: ($0 + index) % 251) }).write(to: file)
            try await setup.sessions.addMedia(
                sessionId: id, uri: file.absoluteString, contentType: "video/quicktime", capturedAt: Date(timeIntervalSince1970: 1_788_000_060 + Double(index)),
                lat: 52.2297, lon: 21.0122
            )
        }
        for other in others {
            let file = setup.mediaRoot.appendingPathComponent(other.name)
            try Data("plik z jazdy".utf8).write(to: file)
            try await setup.sessions.addMedia(
                sessionId: id, uri: file.absoluteString, contentType: other.contentType, capturedAt: Date(timeIntervalSince1970: 1_788_000_010), lat: nil, lon: nil
            )
        }
        try await setup.sessions.setState(sessionId: id, state: .finished, endedAtMillis: Self.start + Int64(seconds.last ?? 0) * 1_000)
        return id
    }

    private func input(_ ride: FinishedRide) -> TrainingInput {
        var input = TrainingInput()
        input.horseId = ride.horse.id
        input.trainingDate = ride.trainingDate(zone: TimeZone(identifier: "Europe/Warsaw")!)
        input.trainingTypeId = "type-teren"
        input.durationMinutes = ride.durationMinutes
        return input
    }

    private func operations(_ setup: Setup) async throws -> [OutboxOperation] {
        try await setup.store.read { try $0.operations() }
    }

    private func outboxFiles(_ setup: Setup) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: setup.attachments.outboxDirectory.path)) ?? []
    }

    // MARK: Jazda z sesji

    @Test func finishComputesStatsDateAndDuration() async throws {
        let setup = try makeSetup()
        let id = try await seedRide(setup, seconds: 600, videos: 1)

        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        #expect(ride.horse.id == "h1")
        #expect(ride.track.points.count > 100)
        #expect(ride.stats.totalSeconds == 600)
        #expect(ride.durationMinutes == 10)
        #expect(ride.stats.distanceMeters > 100)
        #expect(!ride.tooShort)
        #expect(ride.canSave)
        #expect(ride.media.count == 1)
        #expect(ride.trainingDate(zone: TimeZone(identifier: "Europe/Warsaw")!) == LocalDate(year: 2026, month: 8, day: 29))
        #expect(ride.toRecording(source: FinishedRide.source(appVersion: "3.0.0")).pointCount == ride.track.points.count)
    }

    /// Android: `short ride proposes discard` — 30 s jazdy to mniej niż minuta i mniej niż 100 m.
    @Test func shortRideProposesDiscard() async throws {
        let setup = try makeSetup()
        let id = try await seedRide(setup, seconds: 30)

        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        #expect(ride.tooShort)
        #expect(ride.canSave, "za krótką jazdę można zapisać mimo to")
        #expect(ride.durationMinutes == 1)
    }

    /// Android: `single point ride cannot be saved` — serwer przyjmuje nagranie od 2 punktów; nic nie powstaje, sesja zostaje.
    @Test func singlePointRideCannotBeSaved() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 0, singlePoint: true)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        #expect(ride.tooShort)
        #expect(!ride.canSave)

        await #expect(throws: RecordingWriteError.self) { try await setup.trainings.createWithRecording(input(ride), ride: ride) }

        #expect(try await setup.store.count(.training) == 0)
        #expect(try await operations(setup).isEmpty)
        #expect(try await setup.sessions.load(sessionId: id).track.points.count == 1, "sesja zostaje — można ją odrzucić")
    }

    // MARK: Zapis

    /// Android: `save queues training then recording then ride attachments`.
    @Test func saveQueuesTrainingThenRecordingThenRideAttachments() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 2)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        let trainingId = try await setup.trainings.createWithRecording(input(ride), ride: ride)

        let queue = try await operations(setup)
        #expect(queue.map(\.kind) == [.createTraining, .putRecording, .createAttachment, .createAttachment])
        let trainingOperation = try #require(queue.first)
        #expect(queue.dropFirst().allSatisfy { $0.dependsOn == [trainingOperation.id] }, "nagranie i pliki czekają na trening")
        #expect(queue.dropFirst(2).allSatisfy { $0.state == .pending }, "film 720p nie czeka na przygotowanie")
        let training = try #require(try await setup.store.get(.training, id: trainingId)?.record(as: LocalTraining.self))
        #expect(training.trainingTypeId == "type-teren")
        #expect(training.durationMinutes == 10)
        let attachments = try await setup.store.read { try $0.byOwner(.attachment, ownerId: trainingId) }
            .compactMap { try $0.record(as: LocalAttachment.self) }
        #expect(attachments.count == 2)
        #expect(attachments.allSatisfy { $0.ownerType == .training && $0.horseId == "h1" })
        #expect(attachments.allSatisfy { $0.latitude == Decimal(string: "52.2297") && $0.longitude == Decimal(string: "21.0122") })
        #expect(Set(attachments.compactMap(\.capturedAt)) == [Date(timeIntervalSince1970: 1_788_000_060), Date(timeIntervalSince1970: 1_788_000_061)])
        #expect(try await setup.store.count(.trainingRecording) == 1)
        await #expect(throws: (any Error).self, "sesja jazdy usunięta w tej samej transakcji") { try await setup.sessions.load(sessionId: id) }
        #expect(setup.calls.released.withLock { $0 }.count == 2, "prywatne pliki jazdy zwolnione po zapisie")
        #expect(setup.calls.scheduled.withLock { $0 }.isEmpty, "bez filmów do zmniejszenia nie ma czego planować")
        #expect(!setup.calls.log.withLock { $0 }.joined().contains("Grom"), "dziennik bez nazwy konia")
        #expect(!setup.calls.log.withLock { $0 }.joined().contains("52."), "dziennik bez współrzędnych")
    }

    /// Review Focus #4: błąd w transakcji nie zostawia operacji, wierszy ani plików kolejki i nie planuje przygotowania filmów; sesja i jej
    /// pliki zostają. Po udanym zapisie przygotowanie jest planowane, gdy operacja `held` już istnieje.
    @Test func videoPrepareScheduledAfterCommit() async throws {
        struct Boom: Error {}
        let failing = try makeSetup(shortSide: 2160, beforeCommit: { _ in throw Boom() })
        try await seedHorseAndTypes(failing)
        let id = try await seedRide(failing, seconds: 600, videos: 1)
        let ride = try await RideFinisher(sessions: failing.sessions).finish(sessionId: id)

        await #expect(throws: Boom.self) { try await failing.trainings.createWithRecording(input(ride), ride: ride) }

        #expect(try await operations(failing).isEmpty)
        #expect(try await failing.store.count(.training) == 0)
        #expect(try await failing.store.count(.trainingRecording) == 0)
        #expect(try await failing.store.count(.attachment) == 0)
        #expect(outboxFiles(failing).isEmpty, "bez osieroconych plików kolejki")
        #expect(failing.calls.scheduled.withLock { $0 }.isEmpty)
        #expect(failing.calls.weather.withLock { $0 }.isEmpty)
        #expect(failing.calls.released.withLock { $0 }.isEmpty)
        let kept = try await failing.sessions.load(sessionId: id)
        #expect(kept.media.count == 1, "sesja i jej pliki zostają")
        #expect(FileManager.default.fileExists(atPath: try #require(URL(string: kept.media[0].uri)).path))

        let setup = try makeSetup(shortSide: 2160)
        try await seedHorseAndTypes(setup)
        let second = try await seedRide(setup, seconds: 600, videos: 1)
        let secondRide = try await RideFinisher(sessions: setup.sessions).finish(sessionId: second)
        try await setup.trainings.createWithRecording(input(secondRide), ride: secondRide)
        #expect(setup.calls.scheduled.withLock { $0 } == [[.held]], "planowanie po zatwierdzeniu — operacja held już jest w kolejce")
    }

    // MARK: Pogoda (Task 25)

    private func savedWeatherStatus(_ setup: Setup) async throws -> WeatherStatus? {
        try await setup.store.read { try $0.query(.trainingRecording) }.first?.record(as: LocalTrainingRecording.self)?.recording.weatherStatus
    }

    @Test func savedRideWaitsForWeatherAndSchedulesItAfterCommit() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        try await setup.trainings.createWithRecording(input(ride), ride: ride)

        #expect(try await savedWeatherStatus(setup) == .pending)
        let recordingOperation = try #require(try await operations(setup).first { $0.kind == .putRecording })
        #expect(setup.calls.weather.withLock { $0 } == [recordingOperation.id], "najpierw wysyłka nagrania, potem pogoda")
    }

    @Test func savedRideWithWeatherSwitchedOffIsDisabled() async throws {
        let setup = try makeSetup(weather: false)
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        try await setup.trainings.createWithRecording(input(ride), ride: ride)

        #expect(try await savedWeatherStatus(setup) == .disabled)
        #expect(setup.calls.weather.withLock { $0 }.isEmpty)
    }

    @Test func standaloneSaveSchedulesWeatherWithoutAnOperation() async throws {
        let setup = try makeSetup(mode: .standalone)
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        try await setup.trainings.createWithRecording(input(ride), ride: ride)

        #expect(try await savedWeatherStatus(setup) == .pending)
        #expect(setup.calls.weather.withLock { $0 } == [nil])
    }

    @Test func secondSaveOfTheSameRideIsRefused() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        try await setup.trainings.createWithRecording(input(ride), ride: ride)

        await #expect(throws: RideSaveError.sessionGone) { try await setup.trainings.createWithRecording(input(ride), ride: ride) }

        #expect(try await setup.store.count(.training) == 1, "drugi trening nie powstaje")
        #expect(try await operations(setup).count == 2)
    }

    @Test func missingRideFileIsSkipped() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 2)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        try FileManager.default.removeItem(at: try #require(URL(string: ride.media[0].uri)))

        try await setup.trainings.createWithRecording(input(ride), ride: ride)

        #expect(try await operations(setup).map(\.kind) == [.createTraining, .putRecording, .createAttachment])
        #expect(setup.calls.log.withLock { $0 }.contains { $0.contains("pominięty") })
    }

    @Test func standaloneSaveKeepsEverythingLocal() async throws {
        let setup = try makeSetup(mode: .standalone)
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 1)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        let trainingId = try await setup.trainings.createWithRecording(input(ride), ride: ride)

        #expect(try await operations(setup).isEmpty)
        #expect(try await setup.store.get(.training, id: trainingId)?.syncState == .local)
        #expect(try await setup.store.count(.trainingRecording) == 1)
        #expect(try await setup.store.count(.attachment) == 1)
    }

    /// Runda poprawek 1 (I1): błąd przygotowania pliku inny niż odrzucenie przez zasady plików (tu: przerwanie zadania, np. po zejściu
    /// aplikacji w tło) przerywa zapis — nic nie powstaje, sesja i wszystkie pliki jazdy zostają.
    @Test func filePreparationFailureAbortsSaveAndKeepsRideFiles() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 2)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        let trainings = setup.trainings
        let entry = input(ride)

        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await trainings.createWithRecording(entry, ride: ride)
        }.result

        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(try await operations(setup).isEmpty)
        #expect(try await setup.store.count(.training) == 0)
        #expect(try await setup.store.count(.attachment) == 0)
        #expect(outboxFiles(setup).isEmpty)
        #expect(setup.calls.released.withLock { $0 }.isEmpty, "żaden plik jazdy nie został zwolniony")
        let kept = try await setup.sessions.load(sessionId: id)
        #expect(kept.media.count == 2)
        for item in kept.media { #expect(FileManager.default.fileExists(atPath: try #require(URL(string: item.uri)).path)) }
    }

    /// Runda poprawek 1 (I1): plik odrzucony przez zasady plików jest pomijany (jak w Androidzie), ale jego oryginał nie ginie — kopia
    /// w `ride-media/kept/`; reszta jazdy się zapisuje.
    @Test func rejectedRideFileIsSkippedButKeptInTheApp() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 1, others: [("program.exe", "application/x-msdownload")])
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        try await setup.trainings.createWithRecording(input(ride), ride: ride)

        #expect(try await operations(setup).map(\.kind) == [.createTraining, .putRecording, .createAttachment])
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.kept.path) == ["program.exe"])
        #expect(try Data(contentsOf: setup.kept.appendingPathComponent("program.exe")) == Data("plik z jazdy".utf8))
        #expect(setup.calls.released.withLock { $0 }.count == 2)
    }

    @Test func failedSaveRemovesTheKeptCopyOfARejectedFile() async throws {
        struct Boom: Error {}
        let setup = try makeSetup(beforeCommit: { _ in throw Boom() })
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, others: [("program.exe", "application/x-msdownload")])
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        await #expect(throws: Boom.self) { try await setup.trainings.createWithRecording(input(ride), ride: ride) }

        #expect(((try? FileManager.default.contentsOfDirectory(atPath: setup.kept.path)) ?? []).isEmpty, "oryginał został w sesji — kopia niepotrzebna")
        #expect(FileManager.default.fileExists(atPath: setup.mediaRoot.appendingPathComponent("program.exe").path))
    }

    /// Runda poprawek 2 (M1): plik odrzucony przez zasady plików już skopiowany do `kept/`, a przygotowanie następnego (film; katalog
    /// kolejki zajęty przez zwykły plik) się nie udaje — zapis się przerywa, kopia w `kept/` i pliki importu znikają, oryginały i sesja
    /// zostają; po usunięciu przeszkody zapis tworzy komplet załączników.
    @Test func stagingFailureAfterAPreparedFileAbortsSaveAndCleansUp() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 2, others: [("program.exe", "application/x-msdownload")])
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        #expect(ride.media.first?.contentType == "application/x-msdownload", "plik odrzucany idzie pierwszy")
        try? FileManager.default.removeItem(at: setup.attachments.outboxDirectory)
        try Data("przeszkoda".utf8).write(to: setup.attachments.outboxDirectory)

        await #expect(throws: (any Error).self) { try await setup.trainings.createWithRecording(input(ride), ride: ride) }

        #expect(try await operations(setup).isEmpty)
        #expect(try await setup.store.count(.training) == 0)
        #expect(try await setup.store.count(.attachment) == 0)
        #expect(setup.calls.released.withLock { $0 }.isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: setup.kept.path)) ?? []).isEmpty, "kopia odrzuconego pliku usunięta")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: setup.attachments.importDirectory.path)) ?? []).isEmpty, "bez plików importu")
        let loaded = try await setup.sessions.load(sessionId: id)
        #expect(loaded.media.count == 3)
        for item in loaded.media { #expect(FileManager.default.fileExists(atPath: try #require(URL(string: item.uri)).path)) }

        try FileManager.default.removeItem(at: setup.attachments.outboxDirectory)
        try await setup.trainings.createWithRecording(input(ride), ride: ride)
        #expect(try await operations(setup).map(\.kind) == [.createTraining, .putRecording, .createAttachment, .createAttachment])
    }

    /// Runda poprawek 2 (N1a): pliki zachowane w `kept/`, ale odrzucenie sesji się nie udaje — kopie znikają, sesja zostaje z kompletem
    /// plików i późniejszy „Zapisz” tworzy wszystkie załączniki.
    @Test func failedDiscardAfterKeepingLeavesTheRideCompleteForSaving() async throws {
        struct Boom: Error {}
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 2)
        let keeper = RideMediaKeeper(gallery: FakeGallery(allows: false), mediaURL: { URL(string: $0) }, keptDirectory: setup.kept)

        await #expect(throws: Boom.self) {
            try await RideDiscard(store: setup.sessions, keeper: keeper) { _ in throw Boom() }.run(sessionId: id)
        }
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: setup.kept.path)) ?? []).isEmpty, "bez dubli w kept/")

        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        try await setup.trainings.createWithRecording(input(ride), ride: ride)
        #expect(try await operations(setup).map(\.kind) == [.createTraining, .putRecording, .createAttachment, .createAttachment])
        #expect(try await setup.store.count(.attachment) == 2)
    }

    /// Runda poprawek 2 (N1b): pierwszy plik zachowany w `kept/`, drugiego nie da się zachować — odrzucenie przerwane, oryginały na
    /// miejscu, późniejszy „Zapisz” tworzy wszystkie załączniki (wcześniej pierwszy plik był przenoszony i zapis go pomijał).
    @Test func discardInterruptedOnTheSecondFileLeavesTheRideCompleteForSaving() async throws {
        let setup = try makeSetup()
        try await seedHorseAndTypes(setup)
        let id = try await seedRide(setup, seconds: 600, videos: 2)
        let keeper = RideMediaKeeper(gallery: SabotagingGallery(kept: setup.kept), mediaURL: { URL(string: $0) }, keptDirectory: setup.kept)
        let sessions = setup.sessions

        await #expect(throws: (any Error).self) {
            try await RideDiscard(store: sessions, keeper: keeper) { try await sessions.discard(sessionId: $0) }.run(sessionId: id)
        }
        let loaded = try await sessions.load(sessionId: id)
        #expect(loaded.media.count == 2)
        for item in loaded.media { #expect(FileManager.default.fileExists(atPath: try #require(URL(string: item.uri)).path)) }

        try FileManager.default.removeItem(at: setup.kept)
        let ride = try await RideFinisher(sessions: sessions).finish(sessionId: id)
        try await setup.trainings.createWithRecording(input(ride), ride: ride)
        #expect(try await operations(setup).map(\.kind) == [.createTraining, .putRecording, .createAttachment, .createAttachment])
    }

    // MARK: Anuluj

    /// Bez zgody na galerię pliki z jazdy przenoszą się do `kept/`, sesja znika, a wynik mówi, ile plików zostało w aplikacji.
    @Test func discardKeepsMediaWhenGalleryDenied() async throws {
        let setup = try makeSetup()
        let id = try await seedRide(setup, seconds: 600, videos: 2)
        let kept = setup.mediaRoot.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true)
        let keeper = RideMediaKeeper(gallery: FakeGallery(allows: false), mediaURL: { URL(string: $0) }, keptDirectory: kept)
        let sessions = setup.sessions

        let count = try await RideDiscard(store: sessions, keeper: keeper) { try await sessions.discard(sessionId: $0) }.run(sessionId: id)

        #expect(count == 2)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: kept.path)) == ["film-0.mov", "film-1.mov"])
        await #expect(throws: (any Error).self) { try await sessions.load(sessionId: id) }
    }

    /// Runda poprawek 1 (I4): pliku nie da się zachować ani w galerii, ani w `kept/` — odrzucenie się przerywa, sesja i pliki zostają;
    /// ponowienie po naprawie przenosi pliki, nic nie ginie.
    @Test func discardStopsWhenAFileCannotBeKept() async throws {
        let setup = try makeSetup()
        let id = try await seedRide(setup, seconds: 600, videos: 2)
        let sessions = setup.sessions
        // `kept` jest plikiem, więc nie da się w nim utworzyć katalogu ani niczego przenieść.
        try Data("x".utf8).write(to: setup.kept)
        let broken = RideMediaKeeper(gallery: FakeGallery(allows: false), mediaURL: { URL(string: $0) }, keptDirectory: setup.kept)

        await #expect(throws: (any Error).self) {
            try await RideDiscard(store: sessions, keeper: broken) { try await sessions.discard(sessionId: $0) }.run(sessionId: id)
        }

        let loaded = try await sessions.load(sessionId: id)
        #expect(loaded.media.count == 2, "sesja zostaje")
        for item in loaded.media { #expect(FileManager.default.fileExists(atPath: try #require(URL(string: item.uri)).path)) }

        try FileManager.default.removeItem(at: setup.kept)
        let keeper = RideMediaKeeper(gallery: FakeGallery(allows: false), mediaURL: { URL(string: $0) }, keptDirectory: setup.kept)
        let count = try await RideDiscard(store: sessions, keeper: keeper) { try await sessions.discard(sessionId: $0) }.run(sessionId: id)
        #expect(count == 2)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: setup.kept.path)) == ["film-0.mov", "film-1.mov"])
    }

    /// Ponowne „Anuluj” po częściowym zachowaniu albo plik o tej samej nazwie z innej jazdy: nic w `kept/` nie jest nadpisywane.
    @Test func keptFilesAreNeverOverwritten() async throws {
        let setup = try makeSetup()
        try FileManager.default.createDirectory(at: setup.kept, withIntermediateDirectories: true)
        try Data("wcześniejszy".utf8).write(to: setup.kept.appendingPathComponent("film-0.mov"))
        let id = try await seedRide(setup, seconds: 600, videos: 1)
        let keeper = RideMediaKeeper(gallery: FakeGallery(allows: false), mediaURL: { URL(string: $0) }, keptDirectory: setup.kept)
        let sessions = setup.sessions

        _ = try await RideDiscard(store: sessions, keeper: keeper) { try await sessions.discard(sessionId: $0) }.run(sessionId: id)

        let names = try FileManager.default.contentsOfDirectory(atPath: setup.kept.path)
        #expect(names.count == 2)
        #expect(try Data(contentsOf: setup.kept.appendingPathComponent("film-0.mov")) == Data("wcześniejszy".utf8))
    }

    /// Runda poprawek 1 (I4): bez listy plików jazdy odrzucenie się nie zaczyna (nic nie jest usuwane).
    @Test func discardStopsWhenTheMediaListCannotBeRead() async throws {
        let empty = RideSessionStore(db: try DatabaseQueue())
        let keeper = RideMediaKeeper(gallery: FakeGallery(allows: true), mediaURL: { URL(string: $0) }, keptDirectory: FileManager.default.temporaryDirectory)
        let calls = Calls()

        await #expect(throws: (any Error).self) {
            try await RideDiscard(store: empty, keeper: keeper) { id in calls.released.withLock { $0.append(id) } }.run(sessionId: "s1")
        }
        #expect(calls.released.withLock { $0 }.isEmpty, "odrzucenie nie zostało wywołane")
    }

    @Test func discardWithGalleryAccessKeepsNothingInTheApp() async throws {
        let setup = try makeSetup()
        let id = try await seedRide(setup, seconds: 600, videos: 1)
        let kept = setup.mediaRoot.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true)
        let gallery = FakeGallery(allows: true)
        let keeper = RideMediaKeeper(gallery: gallery, mediaURL: { URL(string: $0) }, keptDirectory: kept)
        let sessions = setup.sessions

        let count = try await RideDiscard(store: sessions, keeper: keeper) { try await sessions.discard(sessionId: $0) }.run(sessionId: id)

        #expect(count == 0)
        #expect(gallery.saved.withLock { $0 } == ["film-0.mov"])
        #expect(!FileManager.default.fileExists(atPath: kept.path))
    }

    // MARK: Przycinanie

    @Test func trimmingCutsBothEndsAndRecomputesStats() async throws {
        let setup = try makeSetup()
        let id = try await seedRide(setup, seconds: 600)
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        let trimmed = try ride.trimmed(cutStartSeconds: 60, cutEndSeconds: 120)

        #expect(trimmed.trimmedStartSeconds == 60)
        #expect(trimmed.trimmedEndSeconds == 120)
        #expect(trimmed.stats.totalSeconds == 420)
        #expect(trimmed.durationMinutes == 7)
        #expect(trimmed.track.points.count < ride.track.points.count)
        #expect(trimmed.toRecording(source: [:]).trimmedStartSeconds == 60)
        let preview = TrimPreview(
            track: ride.track, endedAtMillis: Self.start + 600_000, params: ride.params, cutStartSeconds: 60, cutEndSeconds: 120
        )
        #expect(preview.stats == trimmed.stats, "podgląd liczy to samo co zapis")
        #expect(throws: TrackTrimError.self) { try ride.trimmed(cutStartSeconds: 300, cutEndSeconds: 299) }
        #expect(TrimPreview(track: ride.track, endedAtMillis: Self.start + 600_000, params: ride.params, cutStartSeconds: 300, cutEndSeconds: 299).tooLittle)
    }
}
