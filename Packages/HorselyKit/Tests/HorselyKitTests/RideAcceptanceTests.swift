import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Scenariusze odbioru wersji 3.0 (Task 31 = [PLAN-A] Task 30; Android 3.0.2 `RideAcceptanceTest.kt`), odtworzone na danych testowych
/// i zaślepce programu (`FakeProgram`) — nigdy prawdziwy serwer. Numery scenariuszy wg `specs/004-treningi-nagrania/acceptance-results.md`:
/// [WYM] 10.1 zdjęcia i film z jazdy, 10.4 przycięcie jazdy z jazdą samochodem na końcu, 10.5 profil konia i przeliczenie chodów,
/// 10.6 raport „Analiza jazd” z programu i z telefonu, [ZAK] 10.1 kopia z Androida z jazdami w iOS. Jazda z pauzą w trybie samodzielnym
/// (10.2 bez satelity) — na punktach z odbiornika zastępczego; prawdziwa jazda z GPS czeka na sprawdzenie na telefonie.
struct RideAcceptanceTests {
    private static let start: Int64 = 1_788_000_000_000
    private static let metersPerDegree = 111_195.0
    private let params: EffectiveRideParameters = RideParameters.resolve(RideDefaults.builtIn, nil)
    private let grom = HorseRef(id: "h1", name: "Grom", passportNumber: "PL-1")
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!

    private struct FakeTranscoder: VideoTranscoding {
        func prepare(source: URL, target: URL, progress: @escaping @Sendable (Int) -> Void) async throws -> URL {
            try Data("film 720p".utf8).write(to: target)
            return target
        }
    }

    private struct Setup {
        let store: RecordStore
        let sessions: RideSessionStore
        let trainings: TrainingRepository
        let mediaRoot: URL
    }

    /// Zapis jazdy jak w aplikacji (`RideSaveDeps`), z kodekiem filmów podmienionym; `shortSide` 2160 — film 4K do zmniejszenia.
    private func makeSetup(mode: WorkMode, shortSide: Int = 720) async throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-acceptance-\(UUID().uuidString)", isDirectory: true)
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
        let deps = RideSaveDeps(
            attachments: attachments,
            mediaURL: { URL(string: $0) },
            releaseMedia: { uris in for uri in uris { if let url = URL(string: uri) { try? FileManager.default.removeItem(at: url) } } },
            keptDirectory: mediaRoot.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true),
            scheduleVideoPreparation: {},
            appVersion: "3.0.0",
            weatherEnabled: { false },
            scheduleWeather: { _ in }
        )
        let horse = LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Grom", passportNumber: "PL-1")
        let teren = LocalDictionaryItem(id: "type-teren", createdAt: stamp, updatedAt: stamp, version: 1, dictionaryType: .trainingType, value: "Teren", sortOrder: 1)
        let state: SyncState = mode == .online ? .synced : .local
        try await store.upsert([try StoredRecord.of(horse, syncState: state), try StoredRecord.of(teren, syncState: state)])
        return Setup(store: store, sessions: store.makeRideSessionStore(), trainings: TrainingRepository(entries: entries, ride: deps), mediaRoot: mediaRoot)
    }

    /// Odcinek jazdy: `seconds` s ze stałą prędkością `speedMs`, punkt co 5 s, na północ.
    private struct Leg {
        let seconds: Int
        let speedMs: Double
        /// Pauza (s) przed odcinkiem — „Pauza” i „Wznów” na ekranie nagrywania.
        var pauseBefore = 0
    }

    /// Zakończona jazda z odbiornika zastępczego (te same punkty dałby GPS) i pliki z jazdy (`files` — nazwa i typ MIME).
    private func seedRide(_ setup: Setup, legs: [Leg], files: [(name: String, contentType: String)] = []) async throws -> String {
        let id = try await setup.sessions.start(horse: grom, params: params, startedAtMillis: Self.start)
        let recorder = RideRecorder(startedAtMillis: Self.start, thresholds: params.thresholds)
        var second = 0
        var lat = 52.0
        func point(_ second: Int, speed: Double) -> TrackPoint {
            TrackPoint(tMillis: Self.start + Int64(second) * 1_000, lat: lat, lon: 21.0, altM: 100, speedMs: speed, hAccM: 5, cadence: nil, intensity: nil)
        }
        _ = recorder.onLocation(point(0, speed: legs.first?.speedMs ?? 0))
        for leg in legs {
            if leg.pauseBefore > 0 {
                recorder.pause(tMillis: Self.start + Int64(second) * 1_000)
                second += leg.pauseBefore
                recorder.resume(tMillis: Self.start + Int64(second) * 1_000)
            }
            for _ in 0 ..< leg.seconds / 5 {
                second += 5
                lat += leg.speedMs * 5 / Self.metersPerDegree
                _ = recorder.onLocation(point(second, speed: leg.speedMs))
            }
        }
        try await setup.sessions.flush(sessionId: id, points: recorder.drainUnsaved(), snapshot: recorder.snapshot(), pauses: recorder.pauses())
        for (index, file) in files.enumerated() {
            let url = setup.mediaRoot.appendingPathComponent(file.name)
            let bytes = file.contentType.hasPrefix("image/")
                ? TestImages.jpeg(width: 600, height: 400, leftColor: .red, rightColor: .blue)
                : Data((0 ..< 4096).map { UInt8(truncatingIfNeeded: ($0 + index) % 251) })
            try bytes.write(to: url)
            try await setup.sessions.addMedia(
                sessionId: id, uri: url.absoluteString, contentType: file.contentType, capturedAt: Date(timeIntervalSince1970: 1_788_000_060 + Double(index)),
                lat: 52.2297, lon: 21.0122
            )
        }
        try await setup.sessions.setState(sessionId: id, state: .finished, endedAtMillis: Self.start + Int64(second) * 1_000)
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

    private func savedRecording(_ setup: Setup) async throws -> Recording {
        let rows = try await setup.store.query(.trainingRecording)
        #expect(rows.count == 1)
        return try #require(try rows.first?.record(as: LocalTrainingRecording.self)).recording
    }

    // MARK: [WYM] 10.1 — zdjęcia i film z jazdy w trybie z programem

    /// Dwa zdjęcia i film 4K zrobione w trakcie jazdy: po zapisie trening, nagranie i trzy załączniki w kolejce, w tej kolejności; film czeka
    /// na zmniejszenie (`held`), zdjęcia idą od razu; pliki z jazdy mają czas i miejsce wykonania.
    @Test func ridePhotosAndVideoBecomeTrainingAttachments() async throws {
        let setup = try await makeSetup(mode: .online, shortSide: 2160)
        let id = try await seedRide(
            setup, legs: [Leg(seconds: 900, speedMs: 2.2)],
            files: [("zdjecie-1.jpg", "image/jpeg"), ("zdjecie-2.jpg", "image/jpeg"), ("film.mov", "video/quicktime")]
        )
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        #expect(ride.media.count == 3)

        let trainingId = try await setup.trainings.createWithRecording(input(ride), ride: ride)

        let queue = try await setup.store.read { try $0.operations() }
        #expect(queue.map(\.kind) == [.createTraining, .putRecording, .createAttachment, .createAttachment, .createAttachment])
        #expect(queue.filter { $0.kind == .createAttachment && $0.state == .held }.count == 1, "film 4K czeka na zmniejszenie do 720p")
        #expect(queue.filter { $0.kind == .createAttachment && $0.state == .pending }.count == 2, "zdjęcia idą od razu")
        let attachments = try await setup.store.read { try $0.byOwner(.attachment, ownerId: trainingId) }.compactMap { try $0.record(as: LocalAttachment.self) }
        #expect(attachments.count == 3)
        #expect(attachments.allSatisfy { $0.capturedAt != nil && $0.latitude != nil && $0.longitude != nil })
        #expect(try await setup.sessions.unfinished() == nil, "sesja jazdy zamknięta zapisem")
    }

    // MARK: [WYM] 10.2 — jazda z pauzą w trybie samodzielnym (punkty z odbiornika zastępczego)

    /// 30 min stępa, 5 min pauzy, 40 min kłusa: czas jazdy bez pauzy, dystans z punktów, chody bez galopu; zapis w trybie samodzielnym nie
    /// kolejkuje niczego, a trasa zostaje w telefonie.
    @Test func standaloneRideWithPauseKeepsStatsAndTrack() async throws {
        let setup = try await makeSetup(mode: .standalone)
        let id = try await seedRide(setup, legs: [Leg(seconds: 1800, speedMs: 1.25), Leg(seconds: 2400, speedMs: 3.33, pauseBefore: 300)])
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)

        #expect(ride.stats.totalSeconds == 4200, "czas bez pauzy")
        #expect((295 ... 305).contains(ride.stats.pausedSeconds))
        #expect(ride.durationMinutes == 70)
        #expect((10_000 ... 10_500).contains(ride.stats.distanceMeters), "\(ride.stats.distanceMeters)")
        #expect(ride.stats.walkSeconds > 1500 && ride.stats.trotSeconds > 2000)
        #expect(ride.stats.canterSeconds == 0)

        _ = try await setup.trainings.createWithRecording(input(ride), ride: ride)

        #expect(try await setup.store.read { try $0.operations() }.isEmpty, "tryb samodzielny — bez kolejki")
        let recording = try await savedRecording(setup)
        #expect(recording.distanceMeters == ride.stats.distanceMeters)
        let gaits = Set(recording.segments.map(\.gait))
        #expect(gaits.isSuperset(of: [.walk, .trot]) && !gaits.contains(.canter), "stęp i kłus, bez galopu (krótki postój na granicy pauzy dozwolony)")
        #expect(try await setup.store.track(recordingId: recording.id) != nil, "trasa zapisana w telefonie")
        #expect(try await setup.store.query(.trainingRecording).allSatisfy { $0.syncState == .local })
    }

    // MARK: [WYM] 10.4 — przycięcie końca jazdy (powrót samochodem)

    /// 30 min jazdy i 10 min „galopu” 60 km/h (nagrywanie zostało włączone w samochodzie): przycięcie 600 s z końca usuwa galop i prędkość
    /// maksymalną, dystans wraca do jazdy, a nagranie zapamiętuje cięcie.
    @Test func trimmingTheCarDriveRemovesTheFalseCanter() async throws {
        let setup = try await makeSetup(mode: .standalone)
        let id = try await seedRide(setup, legs: [Leg(seconds: 1800, speedMs: 2.2), Leg(seconds: 600, speedMs: 16.67)])
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        #expect(ride.stats.canterSeconds > 0, "przed przycięciem jazda samochodem wygląda jak galop")

        let trimmed = try ride.trimmed(cutStartSeconds: 0, cutEndSeconds: 600)

        #expect(trimmed.stats.canterSeconds == 0)
        #expect((trimmed.stats.maxSpeedKmh ?? 0) < 15)
        #expect((3_800 ... 4_100).contains(trimmed.stats.distanceMeters), "\(trimmed.stats.distanceMeters)")
        #expect(trimmed.durationMinutes == 30)

        _ = try await setup.trainings.createWithRecording(input(trimmed), ride: trimmed)

        let recording = try await savedRecording(setup)
        #expect(recording.trimmedEndSeconds == 600)
        #expect(recording.trimmedStartSeconds == 0)
        #expect(recording.canterSeconds == 0)
    }

    // MARK: [WYM] 10.5 — profil konia i przeliczenie chodów

    /// Jazda 7,9 km/h przy progu stępa 7 km/h to kłus; koń z profilem „stęp do 8 km/h” ma inne progi, więc nagranie można przeliczyć —
    /// po przeliczeniu cała jazda to stęp, a nagranie pamięta nowe progi.
    @Test func horseProfileRecalculatesGaits() async throws {
        let setup = try await makeSetup(mode: .standalone)
        let id = try await seedRide(setup, legs: [Leg(seconds: 1200, speedMs: 2.2)])
        let ride = try await RideFinisher(sessions: setup.sessions).finish(sessionId: id)
        let recording = ride.toRecording(source: FinishedRide.source(appVersion: "3.0.0"))
        #expect(recording.trotSeconds > 1000, "7,9 km/h przy wbudowanym progu stępa 7 km/h")

        let profile = RideProfile(gaitWalkMaxKmh: 8)
        let effective = RideParameters.resolve(RideDefaults.builtIn, profile)
        #expect(effective.thresholds.walkMaxKmh == 8)
        #expect(effective.thresholds.trotMaxKmh == RideDefaults.builtIn.gaitTrotMaxKmh, "pozostałe progi z ustawień jazd")
        #expect(recording.thresholdsDiffer(current: effective.thresholds))

        let recalculated = try recording.recalculated(track: ride.track, params: effective)

        #expect(recalculated.trotSeconds == 0)
        #expect(recalculated.walkSeconds > 1000)
        #expect(recalculated.gaitThresholdsUsed.walkMaxKmh == 8)
        #expect(!recalculated.thresholdsDiffer(current: effective.thresholds))
        #expect(recalculated.distanceMeters == recording.distanceMeters, "dystans nie zależy od progów")
    }

    // MARK: [WYM] 10.6 — „Analiza jazd” z programu i z telefonu

    /// Te same dane: odpowiedź programu 3.x i wynik policzony w telefonie (tryb samodzielny) są identyczne (wzorzec `podstawowy`).
    @Test func rideAnalysisIsTheSameFromServerAndPhone() async throws {
        let store = RecordStore(database: try AppDatabase.inMemory())
        try await ReportRepositoryRideTests.seed(store)
        let capabilities = ProgramCapabilities(names: ["trainingAttachments", "trainingRecordings", "apiV3"])
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: capabilities)
        program.on("GET", "reports/ride-analysis", .json(200, String(decoding: try ReportRepositoryRideTests.golden("expected.json"), as: UTF8.self)))
        let query = RideAnalysisQuery(from: LocalDate("2026-09-01"), to: LocalDate("2026-09-30"))
        let today = FixedDateProvider(today: LocalDate("2026-09-06")!)

        let online = try await ReportRepository(store: store, client: client, mode: { .online }, dates: today, capabilities: { capabilities }).rideAnalysis(query)
        let phone = try await ReportRepository(store: store, client: client, mode: { .standalone }, dates: today, capabilities: { capabilities }).rideAnalysis(query)

        #expect(!online.fromMemory && !phone.fromMemory)
        #expect(online.report == phone.report)
        #expect(try phone.report == ReportRepositoryRideTests.expected())
        #expect(program.requests("GET", "reports/ride-analysis").count == 1, "tryb samodzielny liczy bez programu")
    }

    // MARK: [ZAK] 10.1 — kopia z Androida z jazdami w iOS

    /// Kopia zapisana przez Androida 3.0.2 (dwie jazdy z trasami) odtworzona w świeżej aplikacji: jazdy liczą się w „Analizie jazd”
    /// telefonu (1933 m + 417 m).
    @Test func androidBackupWithRidesCountsInPhoneAnalysis() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-acceptance-backup-\(UUID().uuidString)", isDirectory: true)
        let store = RecordStore(database: try AppDatabase.inMemory())
        let files = try LocalFileStore(root: root.appendingPathComponent("Files", isDirectory: true))
        let dates = FixedDateProvider(today: LocalDate("2026-10-09")!)
        let backup = BackupService(store: store, files: files, workDirectory: root.appendingPathComponent("Work", isDirectory: true), appVersion: "3.0.0", dates: dates)
        let base = Bundle.module.resourceURL ?? Bundle.module.bundleURL
        let file = [base.appendingPathComponent("Resources/backup-3/android-3.0.2.zkkopia"), base.appendingPathComponent("backup-3/android-3.0.2.zkkopia")]
            .first { FileManager.default.fileExists(atPath: $0.path) } ?? base.appendingPathComponent("backup-3/android-3.0.2.zkkopia")

        let prepared = try backup.prepare(file, password: nil)
        defer { backup.discard(prepared) }
        try await backup.apply(prepared)

        #expect(try await store.count(.trainingRecording) == 2)
        let program = FakeProgram()
        let (client, _) = program.client()
        let report = try await ReportRepository(store: store, client: client, mode: { .standalone }, dates: dates, capabilities: { .none })
            .rideAnalysis(RideAnalysisQuery(from: LocalDate("2026-09-01"), to: LocalDate("2026-09-30")))
            .report
        #expect(report.rideCount == 2)
        #expect(report.distanceMeters == 1933 + 417)
        #expect(program.requests.isEmpty)
    }
}
