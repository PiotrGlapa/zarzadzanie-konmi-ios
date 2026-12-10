import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Przejścia trybów z nagraniami jazd, blokada niezapisanej jazdy i sprzątanie plików jazd (Task 31 = [PLAN-A] Task 30; Android 3.0.2
/// `ModeSwitchTest.kt`, `RideSessionGuard.kt`, `MaintenanceTasks.sweepRideMedia`). Zmianę trybu na iOS robią `PairingService`
/// (`switchToStandalone`, `commit(replacingStandaloneData:)`, `disconnect`) i `BackupService.apply` — wszystkie pytają `RideSessionGuard`
/// przed jakąkolwiek zmianą. Baza w pamięci, pliki na dysku — nigdy prawdziwy serwer.
struct ModeSwitchRideTests {
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!
    private let date = LocalDate(year: 2026, month: 9, day: 1)!
    private let params: EffectiveRideParameters = RideParameters.resolve(RideDefaults.builtIn, nil)
    private static let rideStart: Int64 = 1_788_000_000_000

    private struct Setup {
        let store: RecordStore
        let sessions: RideSessionStore
        let secrets: InMemorySecretStore
        let pairing: PairingService
        let backup: BackupService
        let files: LocalFileStore
        let root: URL
        let program: FakeProgram
    }

    /// `guarded` — usługi z prawdziwym strażnikiem na sklepie sesji tej samej bazy (jak `AppEnvironment`).
    private func makeSetup(guarded: Bool = true) throws -> Setup {
        let store = RecordStore(database: try AppDatabase.inMemory())
        let sessions = store.makeRideSessionStore()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-mode-ride-\(UUID().uuidString)", isDirectory: true)
        let files = try LocalFileStore(root: root.appendingPathComponent("Files", isDirectory: true))
        let program = FakeProgram()
        let (client, _) = program.client()
        let secrets = InMemorySecretStore("hk_stary")
        let rideGuard = RideSessionGuard(guarded ? sessions : nil)
        return Setup(
            store: store, sessions: sessions, secrets: secrets,
            pairing: PairingService(store: store, client: client, secrets: secrets, files: files, rideGuard: rideGuard),
            backup: BackupService(
                store: store, files: files, workDirectory: root.appendingPathComponent("Work", isDirectory: true), appVersion: "3.0.0",
                dates: FixedDateProvider(today: LocalDate(year: 2026, month: 10, day: 9)!), rideGuard: rideGuard
            ),
            files: files, root: root, program: program
        )
    }

    // MARK: Dane

    private func resource(_ path: String) -> URL {
        let base = Bundle.module.resourceURL ?? Bundle.module.bundleURL
        let candidates = [base.appendingPathComponent("Resources/\(path)"), base.appendingPathComponent(path)]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) } ?? candidates[0]
    }

    private func recording(_ id: String, trainingId: String) throws -> Recording {
        var recording = try Recording(json: JSONValue.parseKeepingScale(Data(contentsOf: resource("v3/recording.json"))))
        recording.id = id
        recording.trainingId = trainingId
        recording.version = 1
        recording.trackData = nil
        return recording
    }

    private func trackBytes(_ seed: Int) -> Data {
        Data((0 ..< 2000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed) })
    }

    /// Koń, dwa treningi z nagraniami i trasami, profil jazd konia i ustawienia jazd w stanie `state`; online — także operacja w kolejce
    /// i adres programu.
    private func rideData(_ setup: Setup, state: SyncState) async throws {
        let horse = LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Grom", passportNumber: "PL-1")
        var rows = [try StoredRecord.of(horse, syncState: state)]
        for index in 1 ... 2 {
            let training = LocalTraining(id: "t\(index)", createdAt: stamp, updatedAt: stamp, version: 1, horseId: "h1", trainingDate: date, trainingTypeId: "type-1")
            let recording = LocalTrainingRecording(recording: try recording("r\(index)", trainingId: "t\(index)"), horseId: "h1", trainingDate: date)
            rows += [try StoredRecord.of(training, syncState: state), try StoredRecord.of(recording, syncState: state)]
        }
        rows.append(try StoredRecord.of(LocalHorseRideProfile(horseId: "h1", profile: RideProfile(gaitWalkMaxKmh: 8), createdAt: stamp, updatedAt: stamp, version: 1), syncState: state))
        // Zapisane ustawienia jazd (wersja > 0 — wbudowanych wartości z wersją 0 eksport nie przenosi, jak w Androidzie).
        var defaults = RideDefaults.builtIn
        defaults.version = 1
        defaults.gaitWalkMaxKmh = 6
        rows.append(try StoredRecord.of(LocalRideDefaults(defaults: defaults, createdAt: stamp, updatedAt: stamp), syncState: state))
        try await setup.store.upsert(rows)
        for index in 1 ... 2 {
            try await setup.store.putTrack(StoredTrack(recordingId: "r\(index)", version: 1, format: ZkTrack.format, data: trackBytes(index)))
        }
        guard state != .local else { return }
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        let waiting = OutboxOperation(
            id: "op-r1", kind: .putRecording, localRef: "r1", payload: .object(["trainingId": .string("t1")]), summary: "Nagranie jazdy",
            createdAt: now, updatedAt: now, recordType: .trainingRecording, recordId: "r1"
        )
        let address = setup.program.address()
        try await setup.store.writeQuietly { access in
            try access.enqueue(waiting)
            try access.saveAddress(address)
        }
    }

    /// Zrzut danych telefonu: rekordy z wersją, stanem i koszem, kolejka, trasy, adresy i klucz — porównywany przed i po zablokowanej operacji.
    private func snapshot(_ setup: Setup) async throws -> [String] {
        var lines = try await setup.store.read { access in
            var result: [String] = []
            for type in RecordType.allCases {
                for row in try access.query(type, includeDeleted: true) {
                    result.append("\(type.rawValue) \(row.id) v\(row.version) \(row.syncState.rawValue) \(row.deletedAt.map { String(describing: $0) } ?? "-")")
                }
            }
            result += try access.operations().map { "op \($0.id) \($0.state.rawValue)" }
            for row in try access.query(.trainingRecording, includeDeleted: true) {
                let digest = try access.track(recordingId: row.id).map { BackupService.sha256($0.data) } ?? "-"
                result.append("track \(row.id) \(digest)")
            }
            result += try access.addresses().map { "address \($0.url)" }
            return result.sorted()
        }
        lines.append("key \(try setup.secrets.read() ?? "-")")
        return lines
    }

    private func startRide(_ setup: Setup) async throws -> String {
        try await setup.sessions.start(horse: HorseRef(id: "h1", name: "Grom", passportNumber: nil), params: params, startedAtMillis: Self.rideStart)
    }

    private func pairingRequest(_ setup: Setup) -> (PairingRequest, PairingResult) {
        let address = CheckedAddress(baseUrl: setup.program.baseUrl, host: setup.program.host, port: 5080, isLocal: true, isHttps: false)
        let result = PairingResult(programVersion: "3.0.0", versionCheck: .supported, horseCount: 0, capabilities: .none, unencrypted: true)
        return (PairingRequest(url: address, key: "hk_nowy"), result)
    }

    private func states(_ setup: Setup) async throws -> [RecordType: Set<SyncState>] {
        var result: [RecordType: Set<SyncState>] = [:]
        for type in [RecordType.trainingRecording, .horseRideProfile, .rideDefaults, .training] {
            result[type] = Set(try await setup.store.query(type, includeDeleted: true).map(\.syncState))
        }
        return result
    }

    // MARK: Przejścia trybów z nagraniami

    /// Android: `online to standalone keeps recordings tracks profiles and defaults as Local`.
    @Test func onlineToStandaloneKeepsRecordingsTracksProfilesAndDefaultsAsLocal() async throws {
        let setup = try makeSetup()
        try await rideData(setup, state: .synced)
        // Nagranie czeka na wysłanie, ustawienia jazd mają konflikt — wszystko ma zostać jako moja wersja.
        let pending = try #require(try await setup.store.get(.trainingRecording, id: "r1"))
        let conflicted = try #require(try await setup.store.get(.rideDefaults, id: LocalRideDefaults.ID))
        try await setup.store.upsert([
            try StoredRecord.of(try pending.record(), syncState: .pending, baseVersion: 1),
            try StoredRecord.of(try conflicted.record(), syncState: .conflict, baseVersion: 1),
        ])

        try await setup.pairing.switchToStandalone()

        #expect(try await setup.store.query(.trainingRecording).map(\.id).sorted() == ["r1", "r2"], "żadne nagranie nie znika")
        #expect(try await setup.store.count(.horseRideProfile) == 1)
        #expect(try await setup.store.count(.rideDefaults) == 1)
        for (type, values) in try await states(setup) { #expect(values == [.local], "\(type)") }
        for index in 1 ... 2 { #expect(try await setup.store.track(recordingId: "r\(index)")?.data == trackBytes(index), "trasa r\(index) bez zmian") }
        #expect(try await setup.store.read { try $0.operations() }.isEmpty)
        #expect(try await setup.store.read { try $0.addresses() }.isEmpty)
        #expect(try setup.secrets.read() == nil)
    }

    /// Android: `going online replaces the phone rides together with their tracks` — zamierzone zastąpienie danymi programu (dwa okna ostrzegają).
    @Test func goingOnlineReplacesThePhoneRidesTogetherWithTheirTracks() async throws {
        let setup = try makeSetup()
        try await rideData(setup, state: .local)
        let (request, result) = pairingRequest(setup)

        _ = try await setup.pairing.commit(request, result: result, replacingStandaloneData: true)

        #expect(try await setup.store.count(.trainingRecording) == 0)
        #expect(try await setup.store.count(.horseRideProfile) == 0)
        #expect(try await setup.store.count(.rideDefaults) == 0)
        for index in 1 ... 2 { #expect(try await setup.store.track(recordingId: "r\(index)") == nil, "trasa r\(index) znika razem z danymi telefonu") }
        #expect(try setup.secrets.read() == "hk_nowy")
    }

    /// Android: `standalone backup restored to fresh app has recordings` — kopia z hasłem odtworzona w pustym magazynie.
    @Test func standaloneBackupRestoredToFreshAppHasRecordings() async throws {
        let source = try makeSetup()
        try await rideData(source, state: .local)
        let file = source.root.appendingPathComponent("kopia.zkkopia")
        try FileManager.default.createDirectory(at: source.root, withIntermediateDirectories: true)
        _ = try await source.backup.write(to: file, password: "tajne", attachmentsCacheMb: 200)
        let before = try await source.store.query(.trainingRecording).compactMap { try $0.record(as: LocalTrainingRecording.self) }

        // „Nowa aplikacja”: pusty magazyn i brak plików.
        let fresh = try makeSetup()
        #expect(try await fresh.store.count(.trainingRecording) == 0)
        #expect(try fresh.backup.inspect(file, password: "tajne").counts.horses == 1)
        let prepared = try fresh.backup.prepare(file, password: "tajne")
        defer { fresh.backup.discard(prepared) }
        try await fresh.backup.apply(prepared)

        #expect(try await fresh.store.query(.trainingRecording).map(\.id).sorted() == ["r1", "r2"], "nagrania wracają z kopii")
        for index in 1 ... 2 { #expect(try await fresh.store.track(recordingId: "r\(index)")?.data == trackBytes(index), "trasa r\(index) wraca bajt w bajt") }
        #expect(try await fresh.store.count(.horseRideProfile) == 1, "profil jazd konia")
        #expect(try await fresh.store.count(.rideDefaults) == 1, "ustawienia jazd")
        for (type, values) in try await states(fresh) { #expect(values == [.local], "\(type)") }
        let restored = try await fresh.store.query(.trainingRecording).compactMap { try $0.record(as: LocalTrainingRecording.self) }
        let restoredById = Dictionary(uniqueKeysWithValues: restored.map { ($0.recording.id, $0.recording) })
        #expect(restoredById.count == before.count)
        for original in before {
            #expect(restoredById[original.recording.id]?.distanceMeters == original.recording.distanceMeters, "dystans \(original.recording.id)")
            #expect(restoredById[original.recording.id]?.segments == original.recording.segments)
        }
    }

    // MARK: Niezapisana jazda blokuje zmianę trybu, odtworzenie kopii i „Rozłącz”

    /// Android: `mode switch blocked while recording` — nagrywanie, pauza i przerwanie to jazda w toku, zakończona a niezapisana też blokuje
    /// (inny komunikat); po odrzuceniu przejście działa.
    @Test func modeSwitchBlockedWhileRecording() async throws {
        let setup = try makeSetup()
        try await rideData(setup, state: .synced)
        let id = try await startRide(setup)
        let before = try await snapshot(setup)
        let guardOfApp = RideSessionGuard(setup.sessions)

        for state in [RideState.recording, .paused, .interrupted, .finished] {
            try await setup.sessions.setState(sessionId: id, state: state)
            let expected: RideModeBlock = state == .finished ? .waitingForSave : .recording
            #expect(try await guardOfApp.blockedBy() == expected, "\(state)")
            await #expect(throws: RideBlockedError(block: expected, action: .switchMode), "\(state)") { try await setup.pairing.switchToStandalone() }
            #expect(try await snapshot(setup) == before, "dane, kolejka, adresy i klucz bez zmian przy \(state)")
        }

        try await setup.sessions.discard(sessionId: id)
        #expect(try await guardOfApp.blockedBy() == nil)
        try await setup.pairing.switchToStandalone()
        #expect(try await setup.store.read { try $0.addresses() }.isEmpty)
    }

    /// Android: `going online is blocked while recording and keeps the phone data` — klucz nie jest nawet zapisywany.
    @Test func goingOnlineIsBlockedWhileRecordingAndKeepsThePhoneData() async throws {
        let setup = try makeSetup()
        try await rideData(setup, state: .local)
        _ = try await startRide(setup)
        let before = try await snapshot(setup)
        let (request, result) = pairingRequest(setup)

        await #expect(throws: RideBlockedError(block: .recording, action: .switchMode)) {
            _ = try await setup.pairing.commit(request, result: result, replacingStandaloneData: true)
        }

        #expect(try await snapshot(setup) == before)
        #expect(try await setup.store.count(.trainingRecording) == 2)
        #expect(try setup.secrets.read() == "hk_stary", "nowy klucz nie został zapisany")
    }

    /// Wymagany test Task 31 (Task 14: `RecordAccess.clear()` nie kasuje sesji — bronić jej musi strażnik): przejście na tryb samodzielny,
    /// zastąpienie danych przy parowaniu, odtworzenie kopii i „Rozłącz” odmawiają przy każdej niezapisanej jeździe, z komunikatem ze
    /// `strings.xml` Androida, i niczego nie ruszają; po odrzuceniu jazdy wszystkie działają.
    @Test func unsavedRideBlocksModeSwitchRestoreAndDisconnect() async throws {
        let setup = try makeSetup()
        try await rideData(setup, state: .local)
        let file = setup.root.appendingPathComponent("kopia.zkkopia")
        try FileManager.default.createDirectory(at: setup.root, withIntermediateDirectories: true)
        _ = try await setup.backup.write(to: file, password: nil, attachmentsCacheMb: 200)
        // Po kopii telefon się zmienia — odtworzenie zastąpiłoby te dane, więc tylko niezmieniony zrzut dowodzi, że nic nie ruszyło.
        let note = LocalNote(id: "n3", createdAt: stamp, updatedAt: stamp, version: 1, horseId: "h1", noteDate: date, title: "Po kopii")
        try await setup.store.upsert([try StoredRecord.of(note, syncState: .local)])
        let address = setup.program.address()
        try await setup.store.writeQuietly { try $0.saveAddress(address) }
        let before = try await snapshot(setup)
        let id = try await startRide(setup)
        let (request, result) = pairingRequest(setup)

        for state in [RideState.recording, .paused, .interrupted, .finished] {
            try await setup.sessions.setState(sessionId: id, state: state)
            let block: RideModeBlock = state == .finished ? .waitingForSave : .recording
            await #expect(throws: RideBlockedError(block: block, action: .switchMode), "\(state)") { try await setup.pairing.switchToStandalone() }
            await #expect(throws: RideBlockedError(block: block, action: .switchMode), "\(state)") {
                _ = try await setup.pairing.commit(request, result: result, replacingStandaloneData: true)
            }
            await #expect(throws: RideBlockedError(block: block, action: .restoreBackup), "\(state)") {
                let prepared = try setup.backup.prepare(file, password: nil)
                defer { setup.backup.discard(prepared) }
                try await setup.backup.apply(prepared)
            }
            await #expect(throws: RideBlockedError(block: block, action: .disconnect), "\(state)") { try await setup.pairing.disconnect() }
            #expect(try await snapshot(setup) == before, "dane bez zmian przy \(state)")
            #expect(try await setup.sessions.unfinished()?.sessionId == id, "sesja jazdy zostaje")
        }

        // Komunikaty ze `strings.xml` Androida 3.0.2 (`RideSessionGuard.messageRes`).
        #expect(RideBlockedError(block: .recording, action: .switchMode).messageKey == "work_mode_blocked_recording")
        #expect(RideBlockedError(block: .waitingForSave, action: .switchMode).messageKey == "work_mode_blocked_unsaved")
        #expect(RideBlockedError(block: .recording, action: .restoreBackup).messageKey == "backup_blocked_recording")
        #expect(RideBlockedError(block: .waitingForSave, action: .restoreBackup).messageKey == "backup_blocked_unsaved")
        #expect(RideBlockedError(block: .recording, action: .disconnect).messageKey == "connection_blocked_recording")
        #expect(RideBlockedError(block: .waitingForSave, action: .disconnect).messageKey == "connection_blocked_unsaved")

        // Po odrzuceniu jazdy: odtworzenie działa i zastępuje dane, a „Rozłącz” czyści telefon.
        try await setup.sessions.discard(sessionId: id)
        let prepared = try setup.backup.prepare(file, password: nil)
        defer { setup.backup.discard(prepared) }
        try await setup.backup.apply(prepared)
        #expect(try await setup.store.get(.note, id: "n3") == nil, "odtworzenie zastąpiło dane")
        #expect(try await setup.store.count(.trainingRecording) == 2)
        try await setup.pairing.disconnect()
        #expect(try await setup.store.count(.trainingRecording) == 0)
        #expect(try setup.secrets.read() == nil)
    }

    /// Fala poprawek (B/C, „Rozłącz”): nieudane czyszczenie danych nie zabiera klucza — komunikat `work_mode_failed` („Dane i tryb
    /// zostały bez zmian”) mówi prawdę; klucz znika dopiero po zatwierdzonej transakcji.
    @Test func aFailedDisconnectKeepsTheKeyAndTheData() async throws {
        let setup = try makeSetup()
        try await rideData(setup, state: .synced)
        try await setup.store.writeQuietly { access in
            try access.db.execute(sql: "CREATE TEMP TRIGGER test_disconnect_fails BEFORE DELETE ON local_record BEGIN SELECT RAISE(ABORT, 'test'); END")
        }

        await #expect(throws: (any Error).self) { try await setup.pairing.disconnect() }

        #expect(try setup.secrets.read() == "hk_stary", "klucz zostaje po nieudanym „Rozłącz”")
        #expect(try await setup.store.count(.trainingRecording) == 2, "dane bez zmian")
    }

    /// Runda poprawek 1 (I1): parowanie, które zastępuje dane telefonu (także wznowienie przerwanej zmiany trybu), przy jeździe zakończonej,
    /// a niezapisanej daje błąd, z którego kreator buduje okno „Nie można teraz zmienić trybu” z komunikatem „Zapisz lub odrzuć nagraną jazdę,
    /// zanim zmienisz tryb pracy.” (Android `WorkModeScreen`); zwykłe ponowne parowanie (bez zastępowania danych) nie jest blokowane.
    @Test func pairingOverPhoneDataBlockedByAnUnsavedRideCarriesTheWorkModeWindow() async throws {
        let setup = try makeSetup()
        try await rideData(setup, state: .local)
        let id = try await startRide(setup)
        try await setup.sessions.setState(sessionId: id, state: .finished, endedAtMillis: Self.rideStart + 600_000)
        let (request, result) = pairingRequest(setup)

        var caught: RideBlockedError?
        do {
            _ = try await setup.pairing.commit(request, result: result, replacingStandaloneData: true)
        } catch let error as RideBlockedError {
            caught = error
        }

        let blocked = try #require(caught)
        #expect(blocked == RideBlockedError(block: .waitingForSave, action: .switchMode))
        #expect(RideSessionGuard.titleKey(blocked.action) == "work_mode_blocked_title")
        #expect(blocked.messageKey == "work_mode_blocked_unsaved")
        #expect(RideSessionGuard.titleKey(.disconnect) == "connection_blocked_title")
        #expect(RideSessionGuard.titleKey(.restoreBackup) == nil, "odtworzenie kopii — sam komunikat w oknie odtwarzania")
        #expect(try await setup.store.count(.trainingRecording) == 2, "dane telefonu bez zmian")

        // Ponowne parowanie w trybie z programem (bez zastępowania danych) nie dotyka danych telefonu — bez blokady.
        _ = try await setup.pairing.commit(request, result: result, replacingStandaloneData: false)
        #expect(try setup.secrets.read() == "hk_nowy")
    }

    /// Usługi bez strażnika (testy i wywołania sprzed Task 31) zachowują się jak dotąd.
    @Test func withoutAGuardNothingIsBlocked() async throws {
        let setup = try makeSetup(guarded: false)
        try await rideData(setup, state: .synced)
        _ = try await startRide(setup)

        try await setup.pairing.switchToStandalone()

        #expect(try await RideSessionGuard(nil).blockedBy() == nil)
        #expect(try await setup.sessions.unfinished() != nil, "sesji nie rusza ani przejście, ani strażnik")
    }

    // MARK: Sprzątanie plików jazd

    private func write(_ url: URL, age: TimeInterval) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("plik z jazdy".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func folder(_ url: URL, age: TimeInterval) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("plik".utf8).write(to: url.appendingPathComponent("plik.jpg"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Wymagany test Task 31 (Android `MaintenanceTasksTest` — zamiatacz `ride-media/`): przy czekającej sesji nic nie znika; potem tylko
    /// niereferowane pliki starsze niż godzina. `ride-media/kept/` (jedyna kopia zdjęć odrzuconej jazdy) zostaje zawsze. Różnica iOS:
    /// osierocone katalogi `Outbox/<id operacji>` starsze niż godzina też znikają, katalogi operacji z kolejki zostają.
    @Test func janitorRemovesUnreferencedRideFilesOlderThanHour() async throws {
        let setup = try makeSetup()
        let media = setup.root.appendingPathComponent("ride-media", isDirectory: true)
        let outbox = setup.root.appendingPathComponent("Outbox", isDirectory: true)
        let oldOrphan = media.appendingPathComponent("stare.jpg")
        let youngOrphan = media.appendingPathComponent("swieze.jpg")
        let referenced = media.appendingPathComponent("z-jazdy.mov")
        let kept = media.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true).appendingPathComponent("zachowane.jpg")
        try write(oldOrphan, age: 7200)
        try write(youngOrphan, age: 600)
        try write(referenced, age: 7200)
        try write(kept, age: 7200 * 24)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: kept.deletingLastPathComponent().path)
        let queuedFolder = outbox.appendingPathComponent("op-czeka", isDirectory: true)
        let orphanFolder = outbox.appendingPathComponent("op-sierota", isDirectory: true)
        let youngFolder = outbox.appendingPathComponent("op-swiezy", isDirectory: true)
        try folder(queuedFolder, age: 7200)
        try folder(orphanFolder, age: 7200)
        try folder(youngFolder, age: 60)
        let now = Date()
        let operation = OutboxOperation(
            id: "op-czeka", kind: .createAttachment, localRef: "a1", payload: .object([:]), summary: "Załącznik", createdAt: now, updatedAt: now,
            recordType: .attachment, recordId: "a1"
        )
        try await setup.store.writeQuietly { try $0.enqueue(operation) }
        let lines = LogLines()
        let janitor = RideMediaJanitor(sessions: setup.sessions, mediaDirectory: media, store: setup.store, outboxDirectory: outbox, log: lines.append)

        // Jazda czeka (z plikiem `z-jazdy.mov`): lista plików sesji mogłaby być niepełna — `ride-media/` nietknięte.
        let id = try await startRide(setup)
        try await setup.sessions.addMedia(sessionId: id, uri: "ride-media/z-jazdy.mov", contentType: "video/quicktime", capturedAt: now, lat: 52.1, lon: 21.1)
        #expect(await janitor.sweepRideMedia() == 0)
        #expect(exists(oldOrphan) && exists(youngOrphan) && exists(referenced) && exists(kept))

        // Po odrzuceniu jazdy (pliki sesji zostają — sprząta je zamiatacz).
        try await setup.sessions.discard(sessionId: id)
        #expect(await janitor.sweep() == 3)

        #expect(!exists(oldOrphan), "niereferowany plik starszy niż godzina znika")
        #expect(exists(youngOrphan), "świeży plik (aparat przed zapisem adresu w sesji) zostaje")
        #expect(!exists(referenced), "plik odrzuconej jazdy bez odwołania znika")
        #expect(exists(kept), "ride-media/kept/ nigdy nie jest sprzątany")
        #expect(exists(queuedFolder), "katalog operacji z kolejki zostaje")
        #expect(!exists(orphanFolder), "osierocony katalog kolejki znika")
        #expect(exists(youngFolder), "świeży katalog (plik przygotowany przed zatwierdzeniem zapisu) zostaje")
        #expect(lines.lines.allSatisfy { !$0.contains("52.") && !$0.contains("Grom") && !$0.contains(setup.root.path) }, "dziennik bez współrzędnych, konia i ścieżek")
        #expect(await janitor.sweep() == 0, "drugi przebieg nie ma nic do zrobienia")
    }
}
