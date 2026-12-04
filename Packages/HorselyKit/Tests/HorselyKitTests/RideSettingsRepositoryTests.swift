import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Ustawienia domyślne jazd i profil konia (zadanie 26 = [PLAN-A] Task 25; `RideSettingsRepositoryTest.kt` i `RideSettingsSyncTest.kt`
/// Androida 3.0.2): wartości wbudowane z „Teren” po nazwie, `If-Match` (`"0"` za pierwszym razem), profil z pełnym wejściem konia i jego
/// wersją, konflikty i ciche ponowienie, odświeżenie po zmianie stempla danych, serwer bez `trainingRecordings`, tryb samodzielny.
/// Zaślepka programu w procesie — nigdy prawdziwy serwer.
struct RideSettingsRepositoryTests {
    private static let full = ProgramCapabilities(names: ["updatedSince", "dataStamp", "idempotencyKey", "ifMatchDelete", "trainingRecordings", "apiV3"])
    private static let old = ProgramCapabilities(names: ["updatedSince", "dataStamp", "idempotencyKey", "ifMatchDelete"])
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!
    private let today = LocalDate(year: 2026, month: 9, day: 28)!

    /// Wartość zmieniana w trakcie testu (możliwości programu).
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
        let repository: RideSettingsRepository
        let capabilities: Box<ProgramCapabilities>
    }

    private func makeSetup(
        mode: WorkMode = .online, capabilities: ProgramCapabilities = RideSettingsRepositoryTests.full,
        client clientCapabilities: ProgramCapabilities = RideSettingsRepositoryTests.full
    ) throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let program = FakeProgram()
        let (client, _) = program.client(capabilities: clientCapabilities)
        let box = Box(capabilities)
        let processor = OutboxProcessor(store: store, client: client, capabilities: { box.value })
        let repository = RideSettingsRepository(store: store, mode: { mode })
        return Setup(store: store, program: program, client: client, processor: processor, repository: repository, capabilities: box)
    }

    // MARK: Dane

    private func dictionaryType(_ id: String, _ value: String, sortOrder: Int, active: Bool = true) -> LocalDictionaryItem {
        LocalDictionaryItem(id: id, createdAt: stamp, updatedAt: stamp, version: 1, dictionaryType: .trainingType, value: value, sortOrder: sortOrder, isActive: active)
    }

    private func seedTypes(_ setup: Setup) async throws {
        try await setup.store.upsert([
            try StoredRecord.of(dictionaryType("type-old", "Teren", sortOrder: 0, active: false), syncState: .synced),
            try StoredRecord.of(dictionaryType("type-uj", "Ujeżdżenie", sortOrder: 1), syncState: .synced),
            try StoredRecord.of(dictionaryType("type-teren", " teren ", sortOrder: 2), syncState: .synced),
        ])
    }

    private func seedHorse(_ setup: Setup, id: String = "h1", version: Int = 1, state: SyncState = .synced) async throws {
        let horse = LocalHorse(id: id, createdAt: stamp, updatedAt: stamp, version: version, name: "Grom", passportNumber: "PL-\(id)")
        try await setup.store.upsert([try StoredRecord.of(horse, syncState: state)])
    }

    private func seedDefaults(_ setup: Setup, _ defaults: RideDefaults, state: SyncState = .synced) async throws {
        try await setup.store.upsert([try StoredRecord.of(LocalRideDefaults(defaults: defaults, createdAt: stamp, updatedAt: stamp), syncState: state)])
    }

    private func seedProfile(_ setup: Setup, _ profile: RideProfile, horseId: String = "h1", version: Int = 1) async throws {
        let record = LocalHorseRideProfile(horseId: horseId, profile: profile, createdAt: stamp, updatedAt: stamp, version: version)
        try await setup.store.upsert([try StoredRecord.of(record, syncState: .synced)])
    }

    private func changed(_ change: (inout RideDefaults) -> Void) -> RideDefaults {
        var defaults = RideDefaults.builtIn
        change(&defaults)
        return defaults
    }

    private func defaultsJSON(version: Int, _ change: (inout RideDefaults) -> Void = { _ in }) -> String {
        var defaults = changed(change)
        defaults.version = version
        return defaults.toJSON().textKeepingScale()
    }

    private func horseJSON(id: String = "h1", version: Int, notes: String? = nil, profile: String = "{}") -> String {
        let notesField = notes.map { #","notes":"\#($0)""# } ?? ""
        return #"{"id":"\#(id)","version":\#(version),"createdAt":"2026-09-01T10:00:00","updatedAt":"2026-09-02T10:00:00","name":"Grom","passportNumber":"PL-\#(id)","status":"Active","rideProfile":\#(profile)\#(notesField)}"#
    }

    private func versionConflict(_ current: String) -> FakeProgram.Reply {
        .json(409, #"{"type":"https://zarzadzanie-konmi/errors/version-mismatch","title":"Konflikt wersji","status":409,"reason":"VersionMismatch","current":"# + current + "}")
    }

    private func operations(_ setup: Setup) async throws -> [OutboxOperation] {
        try await setup.store.read { try $0.operations() }
    }

    private func conflicts(_ setup: Setup) async throws -> [Conflict] {
        try await setup.store.read { try $0.openConflicts() }
    }

    private func horse(_ setup: Setup, _ id: String = "h1") async throws -> (row: StoredRecord, horse: LocalHorse)? {
        guard let row = try await setup.store.get(.horse, id: id), let record = try row.record(as: LocalHorse.self) else { return nil }
        return (row, record)
    }

    private func keepMine(_ setup: Setup) async throws {
        let conflict = try #require(try await conflicts(setup).first)
        let resolver = ConflictResolver(store: setup.store, client: setup.client, capabilities: { Self.full })
        #expect(await resolver.resolve(conflict.id, .keepMine, confirmed: true) == .done)
    }

    private func acceptTheirs(_ setup: Setup) async throws {
        let conflict = try #require(try await conflicts(setup).first)
        let resolver = ConflictResolver(store: setup.store, client: setup.client, capabilities: { Self.full })
        #expect(await resolver.resolve(conflict.id, .acceptTheirs, confirmed: true) == .done)
    }

    private func problem(_ work: () async throws -> Void) async -> RideSettingsWriteError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? RideSettingsWriteError
        }
    }

    private func errorKeys(_ error: RideSettingsWriteError?) -> Set<String> {
        guard case let .rejected(.validation(errors, _))? = error else { return [] }
        return Set(errors.keys)
    }

    // MARK: Wartości obowiązujące

    @Test func defaultsFallBackToBuiltInWithTerenChosenByName() async throws {
        let setup = try makeSetup()
        try await seedTypes(setup)

        let defaults = try await setup.repository.currentDefaults()

        var expected = RideDefaults.builtIn
        expected.recordedRideTrainingTypeId = "type-teren"
        #expect(defaults == expected)
        #expect(try await setup.store.count(.rideDefaults) == 0, "sam odczyt niczego nie zapisuje")
        #expect(try await operations(setup).isEmpty)
    }

    @Test func aSavedTrainingTypeThatIsGoneIsReplacedByTerenButAValidOneStays() async throws {
        let setup = try makeSetup()
        try await seedTypes(setup)
        try await seedDefaults(setup, changed { $0.recordedRideTrainingTypeId = "type-old"; $0.version = 1 })
        #expect(try await setup.repository.currentDefaults().recordedRideTrainingTypeId == "type-teren", "nieaktywny rodzaj zastępuje „Teren”")

        try await seedDefaults(setup, changed { $0.recordedRideTrainingTypeId = "type-uj"; $0.version = 2 })
        #expect(try await setup.repository.currentDefaults().recordedRideTrainingTypeId == "type-uj")
    }

    @Test func aProfileOverridesOnlyItsOwnFields() async throws {
        let setup = try makeSetup(mode: .standalone)
        try await seedHorse(setup, state: .local)
        try await setup.repository.saveDefaults(changed { $0.loadWarnPercent = 40 })
        #expect(try await setup.repository.currentProfile(horseId: "h1") == nil)

        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8, heavyRidePoints: 90))

        let effective = try await setup.repository.effective(horseId: "h1")
        #expect(effective.thresholds.walkMaxKmh == 8)
        #expect(effective.warnPercent == 40)
        #expect(effective.heavyRidePoints == 90)
        #expect(effective.ownFields == ["gaitWalkMaxKmh", "heavyRidePoints"])

        try await setup.repository.saveProfile(horseId: "h1", profile: nil)

        #expect(try await setup.repository.currentProfile(horseId: "h1") == nil)
        let inherited = try await setup.repository.effective(horseId: "h1")
        #expect(inherited.ownFields.isEmpty)
        #expect(inherited.thresholds.walkMaxKmh == 7)
    }

    @Test func standaloneKeepsSettingsLocalWithGrowingVersions() async throws {
        let setup = try makeSetup(mode: .standalone)
        try await seedHorse(setup, state: .local)

        #expect(try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 80 }).isEmpty)
        try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 81 })
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 25))
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 26))

        let defaults = try #require(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID))
        #expect(defaults.syncState == .local)
        #expect(defaults.version == 2)
        let profile = try #require(try await setup.store.get(.horseRideProfile, id: "h1"))
        #expect(profile.syncState == .local)
        #expect(profile.version == 2)
        #expect(try await operations(setup).isEmpty)
        #expect(setup.program.requests.isEmpty)
    }

    @Test func observedDefaultsEmitEveryChange() async throws {
        let setup = try makeSetup(mode: .standalone)
        var iterator = setup.repository.defaults().makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first?.heavyRidePoints == 60)

        try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 77 })

        let second = try await iterator.next()
        #expect(second?.heavyRidePoints == 77)
    }

    // MARK: Ustawienia domyślne w kolejce

    @Test func savingDefaultsQueuesPutWithIfMatch() async throws {
        let setup = try makeSetup()
        setup.program.on(
            "PUT", "settings/ride-defaults",
            .json(200, defaultsJSON(version: 1) { $0.heavyRidePoints = 80 }), .json(200, defaultsJSON(version: 2) { $0.heavyRidePoints = 85 })
        )

        let ids = try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 80 })

        let operation = try #require(try await operations(setup).first)
        #expect(ids == [operation.id])
        #expect(operation.kind == .putRideDefaults)
        #expect(operation.baseVersion == 0)
        #expect(operation.summary == "Ustawienia jazd")
        #expect(operation.payload["version"] == nil)
        #expect(operation.payload["heavyRidePoints"]?.intValue == 80)
        let pending = try #require(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID))
        #expect(pending.syncState == .pending)
        #expect(pending.baseVersion == nil)
        #expect(try await setup.repository.currentDefaults().heavyRidePoints == 80)

        _ = await setup.processor.processAll()

        let first = try #require(setup.program.requests("PUT", "settings/ride-defaults").first)
        #expect(first.url.contains("/api/v3/settings/ride-defaults"))
        #expect(first.header("If-Match") == "\"0\"")
        #expect(first.header("Idempotency-Key") == nil)
        let synced = try #require(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID))
        #expect(synced.syncState == .synced)
        #expect(synced.version == 1)
        #expect(try await operations(setup).isEmpty)

        try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 85 })
        _ = await setup.processor.processAll()

        #expect(setup.program.requests("PUT", "settings/ride-defaults").last?.header("If-Match") == "\"1\"")
        #expect(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID)?.version == 2)
    }

    @Test func unchangedDefaultsAreNotSentAndOfflineEditsMergeIntoOne() async throws {
        let setup = try makeSetup()
        try await seedDefaults(setup, changed { $0.loadWeightWalk = Decimal(string: "2.50")!; $0.version = 1 })

        #expect(try await setup.repository.saveDefaults(changed { $0.loadWeightWalk = Decimal(string: "2.5")! }).isEmpty)
        #expect(try await operations(setup).isEmpty)

        let first = try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 70 })
        let second = try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 71 })

        let queued = try await operations(setup)
        #expect(queued.count == 1)
        #expect(first == second)
        #expect(queued.first?.baseVersion == 1)
        #expect(queued.first?.payload["heavyRidePoints"]?.intValue == 71)
    }

    @Test func invalidDefaultsAreRejectedWithFieldKeys() async throws {
        let setup = try makeSetup()

        let ranges = await problem { try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 0; $0.loadWeightWalk = 0 }) }
        #expect(errorKeys(ranges) == ["heavyRidePoints", "loadWeightWalk"])
        let order = await problem { try await setup.repository.saveDefaults(changed { $0.gaitWalkMaxKmh = Decimal(string: "1.5")!; $0.loadWarnPercent = 4 }) }
        #expect(errorKeys(order) == ["gaitWalkMaxKmh", "loadWarnPercent"])

        #expect(try await operations(setup).isEmpty)
        #expect(try await setup.store.count(.rideDefaults) == 0)
    }

    @Test func defaultsChangedInTheProgramBecomeAConflictAndKeepMineUsesTheirVersion() async throws {
        let setup = try makeSetup()
        try await seedDefaults(setup, changed { $0.version = 1 })
        setup.program.on(
            "PUT", "settings/ride-defaults",
            versionConflict(defaultsJSON(version: 2) { $0.heavyRidePoints = 99 }), .json(200, defaultsJSON(version: 3) { $0.heavyRidePoints = 75 })
        )
        try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 75 })

        _ = await setup.processor.processAll()

        let conflict = try #require(try await conflicts(setup).first)
        #expect(conflict.recordType == .rideDefaults)
        #expect(conflict.kind == .editEdit)
        #expect(conflict.theirsVersion == 2)

        try await keepMine(setup)
        _ = await setup.processor.processAll()

        #expect(setup.program.requests("PUT", "settings/ride-defaults").last?.header("If-Match") == "\"2\"")
        #expect(try await setup.repository.currentDefaults().heavyRidePoints == 75)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func acceptingTheProgramDefaultsReplacesMineAndDropsTheOperation() async throws {
        let setup = try makeSetup()
        try await seedDefaults(setup, changed { $0.version = 1 })
        setup.program.on("PUT", "settings/ride-defaults", versionConflict(defaultsJSON(version: 2) { $0.heavyRidePoints = 99; $0.loadWeightTrot = Decimal(string: "2.5")! }))
        try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 75 })
        _ = await setup.processor.processAll()

        try await acceptTheirs(setup)
        _ = await setup.processor.processAll()

        let row = try #require(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID))
        #expect(row.syncState == .synced)
        #expect(row.version == 2)
        let current = try await setup.repository.currentDefaults()
        #expect(current.heavyRidePoints == 99)
        #expect(current.loadWeightTrot == Decimal(string: "2.5"))
        #expect(try await operations(setup).isEmpty)
        #expect(try await conflicts(setup).isEmpty)
        #expect(setup.program.requests("PUT", "settings/ride-defaults").count == 1, "moja wersja nie wraca do programu")
    }

    // MARK: Profil konia w kolejce

    @Test func profilePutCarriesFullHorseInputAndHorseVersion() async throws {
        let setup = try makeSetup()
        var seeded = LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 3, name: "Grom", passportNumber: "PL-h1")
        seeded.purchasePrice = Money(1000)
        seeded.photoAttachmentId = "photo-1"
        try await setup.store.upsert([try StoredRecord.of(seeded, syncState: .synced)])
        setup.program.on("PUT", "horses/h1", .json(200, horseJSON(version: 3, profile: #"{"gaitWalkMaxKmh":8}"#)))

        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8))

        let operation = try #require(try await operations(setup).first)
        #expect(operation.kind == .putHorseRideProfile)
        #expect(operation.summary == "Parametry jazd konia · Grom")
        #expect(operation.baseVersion == 3)
        #expect(operation.payload["name"]?.stringValue == "Grom")
        #expect(operation.payload["passportNumber"]?.stringValue == "PL-h1")
        #expect(operation.payload["rideProfile"]?["gaitWalkMaxKmh"]?.intValue == 8)
        #expect(operation.payload["finance"] == nil)
        #expect(operation.payload["photoAttachmentId"] == nil)
        #expect(try await horse(setup)?.row.syncState == .synced, "sam profil nie zmienia konia")

        _ = await setup.processor.processAll()

        let request = try #require(setup.program.requests("PUT", "horses/h1").first)
        #expect(request.url.contains("/api/v3/horses/h1"))
        #expect(request.header("If-Match") == "\"3\"")
        #expect(request.header("Idempotency-Key") == nil)
        #expect(request.json?["rideProfile"]?["gaitWalkMaxKmh"]?.intValue == 8)
        let row = try #require(try await setup.store.get(.horseRideProfile, id: "h1"))
        #expect(row.syncState == .synced)
        #expect(row.version == 3)
        #expect(try await horse(setup)?.row.syncState == .synced)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func unchangedProfilesAreNotSavedAndClearingSendsAnEmptyProfile() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)
        #expect(try await setup.repository.saveProfile(horseId: "h1", profile: nil).isEmpty)
        #expect(try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile()).isEmpty)
        #expect(try await setup.store.count(.horseRideProfile) == 0)

        try await seedProfile(setup, RideProfile(loadWarnPercent: 20))
        #expect(try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 20)).isEmpty)
        try await setup.repository.saveProfile(horseId: "h1", profile: nil)

        let operation = try #require(try await operations(setup).first)
        #expect(operation.payload["rideProfile"] == .object([:]))
        #expect(try await setup.repository.currentProfile(horseId: "h1") == nil)
    }

    @Test func aProfileBreakingTheOrderAgainstDefaultsOrOfAMissingHorseIsRejected() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)

        let order = await problem { try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitTrotMaxKmh: 6)) }
        #expect(errorKeys(order) == ["rideProfile.gaitTrotMaxKmh"])
        let missing = await problem { try await setup.repository.saveProfile(horseId: "brak", profile: RideProfile(loadWarnPercent: 20)) }
        #expect(missing == .rejected(.notFound(what: "Horse", id: "brak")))

        try await seedHorse(setup, state: .conflict)
        let blocked = await problem { try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 20)) }
        #expect(blocked == .inConflict)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func aProfileOfAQueuedHorseWaitsForItsCreationAndFollowsTheProgramId() async throws {
        let setup = try makeSetup()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let horses = HorseRepository(store: setup.store, files: try LocalFileStore(root: directory), dates: FixedDateProvider(today: today), mode: { .online })
        var draft = HorseDraft()
        draft.name = "Grom"
        draft.passportNumber = "PL-srv-h1"
        guard case let .saved(created, _) = try await horses.save(draft) else {
            Issue.record("koń nie został zapisany")
            return
        }

        try await setup.repository.saveProfile(horseId: created.id, profile: RideProfile(loadWarnPercent: 20))

        let queued = try await operations(setup)
        let create = try #require(queued.first { $0.kind == .createHorse })
        let put = try #require(queued.first { $0.kind == .putHorseRideProfile })
        #expect(put.dependsOn == [create.id])
        setup.program.on("POST", "horses", .json(201, horseJSON(id: "srv-h1", version: 1)))
        setup.program.on("PUT", "horses/srv-h1", .json(200, horseJSON(id: "srv-h1", version: 1, profile: #"{"loadWarnPercent":20}"#)))

        _ = await setup.processor.processAll()

        #expect(setup.program.requests("PUT", "horses/srv-h1").first?.header("If-Match") == "\"1\"")
        #expect(try await setup.store.get(.horseRideProfile, id: created.id) == nil)
        let row = try #require(try await setup.store.get(.horseRideProfile, id: "srv-h1"))
        #expect(row.syncState == .synced)
        #expect(try await setup.repository.currentProfile(horseId: "srv-h1") == RideProfile(loadWarnPercent: 20))
        #expect(try await horse(setup, "srv-h1")?.row.syncState == .synced)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func deletingAHorseDropsItsWaitingProfile() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 20))
        let entries = EntryRepository(store: setup.store, dates: FixedDateProvider(today: today), mode: { .online })

        let result = try await entries.delete(.horse, id: "h1")

        #expect(result.saved != nil)
        #expect(try await operations(setup).map(\.kind) == [.deleteRecord])
        #expect(try await setup.store.get(.horseRideProfile, id: "h1") == nil)
    }

    @Test func standaloneTrashTakesTheProfileWithTheHorse() async throws {
        let setup = try makeSetup(mode: .standalone)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await seedHorse(setup, state: .local)
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 20))
        let dates = FixedDateProvider(today: today)
        let entries = EntryRepository(store: setup.store, dates: dates, mode: { .standalone })
        let trash = TrashRepository(store: setup.store, entries: entries, files: try LocalFileStore(root: directory), dates: dates)

        _ = try await entries.delete(.horse, id: "h1")

        #expect(try await setup.repository.currentProfile(horseId: "h1") == nil)
        let listed = try await trash.list()
        #expect(listed.map(\.description) == ["Koń: Grom (PL-h1)"])

        _ = try await trash.restore(batchId: "h1")

        #expect(try await setup.repository.currentProfile(horseId: "h1") == RideProfile(loadWarnPercent: 20))
    }

    @Test func aChangeOfOtherHorseFieldsInTheProgramIsRetriedWithoutAsking() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)
        setup.program.on(
            "PUT", "horses/h1",
            versionConflict(horseJSON(version: 2, notes: "z programu")), .json(200, horseJSON(version: 3, notes: "z programu", profile: #"{"gaitWalkMaxKmh":8}"#))
        )
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8))

        _ = await setup.processor.processAll()

        let puts = setup.program.requests("PUT", "horses/h1")
        #expect(puts.map { $0.header("If-Match") } == ["\"1\"", "\"2\""])
        #expect(puts.last?.json?["notes"]?.stringValue == "z programu", "część „koń” z rekordu programu")
        #expect(puts.last?.json?["rideProfile"]?["gaitWalkMaxKmh"]?.intValue == 8)
        #expect(try await conflicts(setup).isEmpty)
        #expect(try await operations(setup).isEmpty)
        #expect(try await horse(setup)?.horse.notes == "z programu")
        #expect(try await horse(setup)?.row.version == 3)
    }

    @Test func aWaitingHorseEditStopsTheSilentRetry() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let horses = HorseRepository(store: setup.store, files: try LocalFileStore(root: directory), dates: FixedDateProvider(today: today), mode: { .online })
        setup.program.on("PUT", "horses/h1", versionConflict(horseJSON(version: 2, notes: "z programu")))
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8))
        let current = try #require(try await horses.horse(id: "h1"))
        var draft = HorseDraft(horse: current)
        draft.breed = "Śląski"
        _ = try await horses.save(draft, id: "h1")
        let edit = try #require(try await operations(setup).first { $0.kind == .updateRecord })
        #expect(edit.payload["rideProfile"] == nil, "zwykła edycja konia nie rusza profilu")

        _ = await setup.processor.processAll()

        #expect(setup.program.requests("PUT", "horses/h1").count == 1, "zmiana konia czeka za profilem w konflikcie")
        let conflict = try #require(try await conflicts(setup).first)
        #expect(conflict.recordType == .horseRideProfile)
        #expect(try await operations(setup).first { $0.id == edit.id }?.state == .pending)
        #expect(try await horse(setup)?.horse.breed == "Śląski")
    }

    @Test func aChangeOfTheSameProfileInTheProgramIsAConflictAndKeepMineKeepsTheirHorseFields() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)
        setup.program.on(
            "PUT", "horses/h1",
            versionConflict(horseJSON(version: 2, notes: "z programu", profile: #"{"gaitWalkMaxKmh":9}"#)),
            .json(200, horseJSON(version: 3, notes: "z programu", profile: #"{"gaitWalkMaxKmh":8}"#))
        )
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8))

        _ = await setup.processor.processAll()

        let conflict = try #require(try await conflicts(setup).first)
        #expect(conflict.recordType == .horseRideProfile)
        #expect(conflict.theirsVersion == 2)

        try await keepMine(setup)
        _ = await setup.processor.processAll()

        let last = try #require(setup.program.requests("PUT", "horses/h1").last)
        #expect(last.header("If-Match") == "\"2\"")
        #expect(last.json?["notes"]?.stringValue == "z programu")
        #expect(last.json?["rideProfile"]?["gaitWalkMaxKmh"]?.intValue == 8)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func acceptingTheProgramProfileReplacesMineAndDropsTheOperation() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)
        setup.program.on("PUT", "horses/h1", versionConflict(horseJSON(version: 2, notes: "z programu", profile: #"{"gaitWalkMaxKmh":9,"loadWarnPercent":20}"#)))
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8))
        _ = await setup.processor.processAll()
        #expect(try await conflicts(setup).first?.recordType == .horseRideProfile)

        try await acceptTheirs(setup)
        _ = await setup.processor.processAll()

        let row = try #require(try await setup.store.get(.horseRideProfile, id: "h1"))
        #expect(row.syncState == .synced)
        #expect(row.version == 2)
        #expect(try await setup.repository.currentProfile(horseId: "h1") == RideProfile(gaitWalkMaxKmh: 9, loadWarnPercent: 20))
        #expect(try await operations(setup).isEmpty)
        #expect(try await conflicts(setup).isEmpty)
        #expect(setup.program.requests("PUT", "horses/h1").count == 1, "moja wersja nie wraca do programu")
    }

    @Test func aProfileTheProgramAlreadyHasIsAcknowledgedWithoutAConflict() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup)
        setup.program.on("PUT", "horses/h1", versionConflict(horseJSON(version: 2, profile: #"{"gaitWalkMaxKmh":8.0}"#)))
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8))

        _ = await setup.processor.processAll()

        #expect(try await conflicts(setup).isEmpty)
        #expect(try await operations(setup).isEmpty)
        let row = try #require(try await setup.store.get(.horseRideProfile, id: "h1"))
        #expect(row.syncState == .synced)
        #expect(row.version == 2)
    }

    // MARK: Serwer bez `trainingRecordings` (A6)

    private static let systemInfoOld = #"{"appVersion":"2.0.0","apiVersion":"v1","schemaVersion":"1.5","capabilities":["updatedSince","dataStamp","ifMatchDelete","idempotencyKey"],"dataStamp":"old-1"}"#

    @Test func aServerWithoutTrainingRecordingsKeepsLocalSettingsAfterAFullSync() async throws {
        let setup = try makeSetup(capabilities: Self.old, client: Self.old)
        try await seedHorse(setup)
        try await seedHorse(setup, id: "h2")
        try await seedProfile(setup, RideProfile(loadWarnPercent: 22), horseId: "h2")
        try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 80 })
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 20))

        _ = await setup.processor.processAll()

        let waiting = try await operations(setup)
        #expect(waiting.count == 2)
        #expect(waiting.allSatisfy { $0.state == .pending && $0.waitsForProgramUpdate(Self.old) })
        #expect(setup.program.requests.allSatisfy { $0.method != "PUT" })
        #expect(try await setup.repository.effective(horseId: "h1").warnPercent == 20)

        setup.program.on("GET", "system/info", .json(200, Self.systemInfoOld))
        setup.program.on(
            "GET", "export",
            .json(200, #"{"schemaVersion":"1.5","exportedAt":"2026-11-14T10:30:00Z","appVersion":"2.0.0","scope":{"type":"full"},"data":{"horses":["# + horseJSON(version: 1) + "," + horseJSON(id: "h2", version: 1) + "]}}")
        )
        let outcome = await SyncService(client: setup.client, store: setup.store).refresh()

        #expect(outcome.succeeded)
        #expect(try await setup.store.get(.horseRideProfile, id: "h1")?.syncState == .pending)
        #expect(try await setup.store.get(.horseRideProfile, id: "h2")?.syncState == .synced, "eksport bez jazd nie usuwa profilu")
        #expect(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID)?.syncState == .pending)
        #expect(try await operations(setup).count == 2)
        #expect(setup.program.requests("GET", "settings/ride-defaults").isEmpty)

        // Aktualizacja programu: czekające zmiany wychodzą.
        setup.capabilities.value = Self.full
        setup.program.on("PUT", "settings/ride-defaults", .json(200, defaultsJSON(version: 1) { $0.heavyRidePoints = 80 }))
        setup.program.on("PUT", "horses/h1", .json(200, horseJSON(version: 1, profile: #"{"loadWarnPercent":20}"#)))

        _ = await setup.processor.processAll()

        #expect(try await operations(setup).isEmpty)
    }

    // MARK: Odświeżenie po zmianie stempla danych

    private func systemInfo(_ stamp: String) -> FakeProgram.Reply {
        .json(200, #"{"appVersion":"3.0.0","apiVersion":"v1","apiVersions":["1","3"],"schemaVersion":"1.5","capabilities":["updatedSince","dataStamp","ifMatchDelete","idempotencyKey","trainingRecordings"],"dataStamp":"\#(stamp)"}"#)
    }

    private func fullExport() -> FakeProgram.Reply {
        .json(200, #"{"schemaVersion":"1.6","exportedAt":"2026-11-14T10:30:00Z","appVersion":"3.0.0","scope":{"type":"full"},"data":{"horses":["# + horseJSON(version: 7) + #"],"trainingRecordings":[],"horseRideProfiles":[],"rideDefaults":null}}"#)
    }

    private func changesExport() -> FakeProgram.Reply {
        .json(200, #"{"schemaVersion":"1.6","exportedAt":"2026-11-14T10:40:00Z","appVersion":"3.0.0","scope":{"type":"full","includesAttachmentFiles":false,"updatedSince":"2026-11-14T10:29:00Z","nextUpdatedSince":"2026-11-14T10:39:00Z"},"data":{},"trashed":[],"purged":[]}"#)
    }

    private func horsesPage(profile: String) -> FakeProgram.Reply {
        .json(200, #"{"items":["# + horseJSON(version: 7, profile: profile) + #"],"totalCount":1}"#)
    }

    /// Lista nagrań bez zmian — pobranie przyrostowe z jazdami czyta ją przed odświeżeniem ustawień (Task 30).
    private func noRecordings() -> FakeProgram.Reply {
        .json(200, #"{"items":[],"totalCount":0,"deleted":[],"nextUpdatedSince":"2026-11-14T10:39:00Z"}"#)
    }

    private static let inheritedProfile = #"{"gaitStopMaxKmh":null,"gaitWalkMaxKmh":null,"gaitTrotMaxKmh":null,"loadWeightWalk":null,"loadWeightTrot":null,"loadWeightCanter":null,"loadClimbPer10m":null,"loadWarnPercent":null,"heavyRidePoints":null}"#

    @Test func aDataStampChangeRefreshesDefaultsAndProfiles() async throws {
        let setup = try makeSetup()
        try await seedHorse(setup, version: 7)
        try await seedProfile(setup, RideProfile(loadWarnPercent: 55), version: 7)
        setup.program.on("GET", "system/info", systemInfo("s1"), systemInfo("s2"), systemInfo("s3"))
        setup.program.on("GET", "export", fullExport(), changesExport())
        setup.program.on(
            "GET", "settings/ride-defaults",
            .json(200, defaultsJSON(version: 2) { $0.heavyRidePoints = 90 }), .json(200, defaultsJSON(version: 0))
        )
        setup.program.on("GET", "horses", horsesPage(profile: #"{"loadWarnPercent":20}"#), horsesPage(profile: Self.inheritedProfile))
        setup.program.on("GET", "training-recordings", noRecordings())
        let service = SyncService(client: setup.client, store: setup.store)

        #expect(await service.refresh().succeeded)
        #expect(try await setup.store.count(.horseRideProfile) == 0, "pełny eksport 1.6 bez profilu usuwa wysłany rekord")
        #expect(setup.program.requests("GET", "settings/ride-defaults").isEmpty, "pełny eksport niesie jazdy sam")

        #expect(await service.refresh().succeeded)

        #expect(setup.program.requests("GET", "settings/ride-defaults").count == 1)
        #expect(setup.program.requests("GET", "horses").first?.url.contains("status=all&page=1&pageSize=200") == true)
        #expect(try await setup.repository.currentDefaults().heavyRidePoints == 90)
        #expect(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID)?.version == 2)
        let row = try #require(try await setup.store.get(.horseRideProfile, id: "h1"))
        #expect(row.syncState == .synced)
        #expect(row.version == 7)
        #expect(try await setup.repository.currentProfile(horseId: "h1") == RideProfile(loadWarnPercent: 20))

        #expect(await service.refresh().succeeded)

        #expect(try await setup.store.count(.horseRideProfile) == 0, "program bez własnych wartości — rekord znika")
        #expect(try await setup.store.count(.rideDefaults) == 0)
        #expect(try await operations(setup).isEmpty)
    }

    @Test func aRefreshKeepsLocalWaitingChangesAndAFailureForcesAFullDownload() async throws {
        let setup = try makeSetup()
        setup.program.on("GET", "system/info", systemInfo("s1"), systemInfo("s2"), systemInfo("s3"))
        setup.program.on("GET", "export", fullExport(), changesExport(), changesExport(), fullExport())
        setup.program.on("GET", "settings/ride-defaults", .json(200, defaultsJSON(version: 4) { $0.heavyRidePoints = 90 }))
        setup.program.on("GET", "horses", horsesPage(profile: #"{"loadWarnPercent":33}"#), .json(500, #"{"title":"Błąd"}"#))
        setup.program.on("GET", "training-recordings", noRecordings())
        let service = SyncService(client: setup.client, store: setup.store)
        #expect(await service.refresh().succeeded)
        try await setup.repository.saveDefaults(changed { $0.heavyRidePoints = 70 })
        try await setup.repository.saveProfile(horseId: "h1", profile: RideProfile(loadWarnPercent: 20))

        #expect(await service.refresh().succeeded)

        #expect(try await setup.repository.currentDefaults().heavyRidePoints == 70)
        #expect(try await setup.repository.currentProfile(horseId: "h1") == RideProfile(loadWarnPercent: 20))
        #expect(try await setup.store.get(.horseRideProfile, id: "h1")?.syncState == .pending)
        #expect(try await setup.store.meta(SyncMetaKey.forceFull) == nil)

        #expect(await service.refresh().succeeded)

        #expect(try await setup.store.meta(SyncMetaKey.forceFull) == "true", "nieudane odświeżenie jazd — następne pobranie pełne")
        #expect(await service.refresh().succeeded)
        #expect(setup.program.requests("GET", "export").last?.url.contains("updatedSince") == false)
    }
}
