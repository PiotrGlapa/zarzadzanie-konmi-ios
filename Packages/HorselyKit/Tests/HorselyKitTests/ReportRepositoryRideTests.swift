import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Raport „Analiza jazd” w repozytorium (Task 29 = Task 28 Androida 3.0.2; `RideAnalysisReportRepositoryTest` w `ReportRepositoryTest.kt`):
/// z programem 3.x odpowiedź serwera, bez połączenia i ze starszym programem ten sam wynik policzony w telefonie z tych samych danych
/// (wzorzec `golden/ride-analysis/podstawowy`, czytany wprost z testów `HorselyCore`), odmowa programu nie jest zastępowana danymi telefonu,
/// wariant CSV i jazdy z nagraniem do wzmianki RAJ-03. Zaślepka programu w procesie — nigdy prawdziwy serwer.
struct ReportRepositoryRideTests {
    private static let server = ProgramCapabilities(names: ["trainingAttachments", "trainingRecordings", "apiV3"])
    private static let synced = Date(timeIntervalSince1970: 1_788_600_000)
    private let today = LocalDate("2026-09-06")!
    private let september = RideAnalysisQuery(from: LocalDate("2026-09-01"), to: LocalDate("2026-09-30"))

    private struct Setup {
        let store: RecordStore
        let program: FakeProgram
        let client: ApiClient
        let repository: ReportRepository
    }

    private func makeSetup(
        mode: WorkMode = .online, capabilities: ProgramCapabilities = ReportRepositoryRideTests.server, data: Bool = true, synced: Bool = true
    ) async throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        if data { try await Self.seed(store) }
        if synced {
            let stamp = Self.synced
            try await store.write { try $0.setMeta(SyncMetaKey.lastSyncAt, RefreshPlan.formatInstant(stamp)) }
        }
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: capabilities)
        let repository = ReportRepository(
            store: store, client: client, mode: { mode }, dates: FixedDateProvider(today: today), capabilities: { capabilities }
        )
        return Setup(store: store, program: program, client: client, repository: repository)
    }

    // MARK: Wzorzec `podstawowy`

    private static func golden(_ file: String) throws -> Data {
        // …/Packages/HorselyKit/Tests/HorselyKitTests/<ten plik> → …/Packages
        var packages = URL(fileURLWithPath: #filePath)
        for _ in 0 ..< 4 { packages.deleteLastPathComponent() }
        return try Data(contentsOf: packages.appendingPathComponent("HorselyCore/Tests/HorselyCoreTests/Resources/golden/ride-analysis/podstawowy/\(file)"))
    }

    private static func expected() throws -> RideAnalysisReport {
        try JSONDecoder().decode(RideAnalysisReport.self, from: golden("expected.json"))
    }

    /// Wejście wzorca (`input.json`) jako zsynchronizowane rekordy magazynu telefonu; klucze wzorca są identyfikatorami.
    private static func seed(_ store: RecordStore) async throws {
        let root = try JSONValue.parseKeepingScale(golden("input.json"))
        let stamp = LocalDateTime("2026-09-01T10:00:00")!
        func text(_ value: JSONValue, _ key: String) throws -> String { try #require(value[key]?.stringValue, "brak pola \(key)") }
        func items(_ key: String) throws -> [JSONValue] { try #require(root[key]?.arrayValue, "brak listy \(key)") }
        #expect(root["rideDefaults"] == .null, "wzorzec `podstawowy` nie ma ustawień jazd")

        var rows: [StoredRecord] = []
        for horse in try items("horses") {
            #expect(horse["rideProfile"] == .null)
            rows.append(try StoredRecord.of(LocalHorse(id: text(horse, "key"), createdAt: stamp, updatedAt: stamp, version: 1, name: text(horse, "name")), syncState: .synced))
        }
        for rider in try items("riders") {
            rows.append(try StoredRecord.of(LocalContact(id: text(rider, "key"), createdAt: stamp, updatedAt: stamp, version: 1, name: text(rider, "name"), types: [.rider]), syncState: .synced))
        }
        for ride in try items("rides") {
            let key = try text(ride, "key")
            let horse = try text(ride, "horse")
            let date = try #require(LocalDate(try text(ride, "trainingDate")))
            let training = LocalTraining(
                id: key, createdAt: stamp, updatedAt: stamp, version: 1, horseId: horse, trainingDate: date, trainingTypeId: try text(ride, "type"),
                riderContactId: ride["rider"]?.stringValue
            )
            rows.append(try StoredRecord.of(training, syncState: .synced))
            var body = try #require(ride["recording"]?.objectValue)
            body["id"] = .string(key)
            body["trainingId"] = .string(key)
            body["version"] = .number(1)
            let recording = try Recording(json: .object(body))
            rows.append(try StoredRecord.of(LocalTrainingRecording(recording: recording, horseId: horse, trainingDate: date), syncState: .synced))
        }
        let saved = rows
        try await store.write { try $0.upsert(saved) }
    }

    // MARK: Serwer

    @Test func onlineReportComesFromServer() async throws {
        let setup = try await makeSetup(data: false)
        setup.program.on("GET", "reports/ride-analysis", .json(200, String(decoding: try Self.golden("expected.json"), as: UTF8.self)))

        let result = try await setup.repository.rideAnalysis(september)

        #expect(!result.fromMemory)
        #expect(try result.report == Self.expected(), "odpowiedź serwera bez zmian — w telefonie nie ma żadnych nagrań")
        let request = try #require(setup.program.requests("GET", "reports/ride-analysis").first)
        #expect(setup.program.requests("GET", "reports/ride-analysis").count == 1)
        #expect(request.url.contains("/api/v3/reports/ride-analysis?from=2026-09-01&to=2026-09-30"))
        #expect(!request.url.contains("horseId"), "filtry bez wartości nie idą do serwera")
    }

    @Test func filtersGoToTheServerAsParameters() async throws {
        let setup = try await makeSetup(data: false)
        setup.program.on("GET", "reports/ride-analysis", .json(200, String(decoding: try Self.golden("expected.json"), as: UTF8.self)))
        let query = RideAnalysisQuery(horseId: "grom", riderId: "jan", from: LocalDate("2026-09-01"), to: LocalDate("2026-09-30"), trainingTypeId: "teren")

        _ = try await setup.repository.rideAnalysis(query)

        let request = try #require(setup.program.requests("GET", "reports/ride-analysis").first)
        let items = try #require(URLComponents(string: request.url)?.queryItems)
        #expect(items.map { "\($0.name)=\($0.value ?? "")" } == ["horseId=grom", "riderId=jan", "from=2026-09-01", "to=2026-09-30", "trainingTypeId=teren"])
    }

    @Test func offlineFallsBackToLocalWithSameResult() async throws {
        let setup = try await makeSetup()
        setup.program.on("GET", "reports/ride-analysis", .fail(.cannotConnectToHost))

        let result = try await setup.repository.rideAnalysis(september)

        #expect(result.fromMemory)
        #expect(result.fetchedAt == Self.synced, "data ostatniego pobrania danych")
        #expect(try result.report == Self.expected(), "telefon liczy to samo co serwer")
    }

    @Test func serverWithoutTrainingRecordingsUsesLocal() async throws {
        for capabilities in [ProgramCapabilities(names: ["trainingAttachments", "apiV3"]), ProgramCapabilities(names: ["trainingRecordings"]), .none] {
            let setup = try await makeSetup(capabilities: capabilities)

            let result = try await setup.repository.rideAnalysis(september)

            #expect(!result.fromMemory, "\(capabilities)")
            #expect(try result.report == Self.expected())
            #expect(setup.program.requests.isEmpty, "program nie zna tego raportu — bez żądania")
        }
    }

    @Test func standaloneCountsInThePhoneWithoutAnyDownload() async throws {
        let setup = try await makeSetup(mode: .standalone, synced: false)

        let result = try await setup.repository.rideAnalysis(september)

        #expect(!result.fromMemory)
        #expect(try result.report == Self.expected())
        #expect(setup.program.requests.isEmpty)
    }

    @Test func aRefusalOfTheProgramIsNotHiddenByLocalData() async throws {
        let setup = try await makeSetup()
        setup.program.on("GET", "reports/ride-analysis", .json(403, #"{"title":"Brak uprawnień","status":403}"#))

        let error = await #expect(throws: ApiFailure.self) { _ = try await setup.repository.rideAnalysis(september) }

        guard case .forbidden? = error else {
            Issue.record("oczekiwano odmowy, jest \(String(describing: error))")
            return
        }
    }

    @Test func anUnreadableAnswerIsAnError() async throws {
        let setup = try await makeSetup()
        setup.program.on("GET", "reports/ride-analysis", .json(200, #"{"rideCount":"?"}"#))

        await #expect(throws: ApiFailure.badResponse) { _ = try await setup.repository.rideAnalysis(september) }
    }

    @Test func withoutAnyDownloadThereIsNothingToCountFrom() async throws {
        let offline = try await makeSetup(data: false, synced: false)
        offline.program.on("GET", "reports/ride-analysis", .fail(.cannotConnectToHost))
        let unknown = try await makeSetup(capabilities: .none, data: false, synced: false)

        await #expect(throws: ReportNeedsConnection.self) { _ = try await offline.repository.rideAnalysis(september) }
        await #expect(throws: ReportNeedsConnection.self) { _ = try await unknown.repository.rideAnalysis(september) }
    }

    @Test func onlyAnUnansweringProgramLeadsToThePhone() {
        let offline: [ApiFailure] = [.network(sentBody: false, idempotent: true), .noNetwork, .noUsableAddress]
        let refused: [ApiFailure] = [.certificateRejected, .remoteAccessDisabled, .badResponse]

        #expect(offline.allSatisfy(ReportRepository.isOffline))
        #expect(!refused.contains(where: ReportRepository.isOffline))
    }

    @Test func csvVariantIsTheRawFileOfTheServer() async throws {
        let setup = try await makeSetup(data: false)
        let csv = try Self.golden("expected.csv")
        setup.program.on("GET", "reports/ride-analysis", .bytes(200, csv, contentType: "text/csv"))

        let result = await setup.client.rideAnalysisCsv(september)

        #expect(try result.get() == csv)
        let request = try #require(setup.program.requests("GET", "reports/ride-analysis").first)
        #expect(request.url.contains("format=csv"))
        #expect(ApiClient.rideAnalysisPath(RideAnalysisQuery()) == "reports/ride-analysis")
    }

    // MARK: Jazdy z nagraniem (RAJ-03)

    @Test func recordedRidesCountTheRecordingsOfThePhone() async throws {
        let setup = try await makeSetup(mode: .standalone)
        let from = LocalDate("2026-09-01")
        let to = LocalDate("2026-09-30")

        #expect(try await setup.repository.recordedRides(horseId: "grom", from: from, to: to) == RecordedRides(count: 2, distanceMeters: 12_900))
        #expect(try await setup.repository.recordedRides(horseId: nil, from: from, to: from) == RecordedRides(count: 1, distanceMeters: 8_500))
        #expect(try await setup.repository.recordedRides(trainingIds: ["g2", "bez-nagrania"]) == RecordedRides(count: 1, distanceMeters: 4_400))
        #expect(try await setup.repository.recordedRides(horseId: "inny", from: nil, to: nil) == .none)
        #expect(try await setup.repository.recordedRides(trainingIds: []) == .none)
    }

    @Test func aTrackIsLocalOnlyAfterItIsStored() async throws {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let recordings = RecordingRepository(store: store, mode: { .standalone })

        #expect(await recordings.hasTrack("r1") == false)
        try await store.putTrack(StoredTrack(recordingId: "r1", version: 1, format: ZkTrack.format, data: Data([1])))
        #expect(await recordings.hasTrack("r1"))
    }
}
