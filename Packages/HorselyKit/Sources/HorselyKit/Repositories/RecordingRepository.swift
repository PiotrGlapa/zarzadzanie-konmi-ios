import Foundation
import HorselyCore

/// Nagranie jazdy treningu do pokazania: `recording` (bez trasy), `hasTrack` — trasa leży w telefonie, `pendingUpload` — zmiana nagrania
/// czeka na wysłanie do programu (kolejka); w trybie samodzielnym zawsze `false`.
public struct RecordingView: Sendable, Equatable {
    public let recording: Recording
    public let hasTrack: Bool
    public let pendingUpload: Bool

    public init(recording: Recording, hasTrack: Bool, pendingUpload: Bool) {
        self.recording = recording
        self.hasTrack = hasTrack
        self.pendingUpload = pendingUpload
    }
}

/// Zapis nagrania odrzucony przez reguły albo zablokowany stanem rekordu (teksty pokazuje ekran).
public enum RecordingWriteError: Error, Equatable, Sendable {
    /// Reguły odrzuciły zapis (trening ma już nagranie, trasa za duża, za mało punktów, brak treningu).
    case rejected(RuleProblem)
    /// Rekord czeka na rozstrzygnięcie konfliktu (ekran „Konflikty”).
    case inConflict
    /// Rekord `Projected` — pojawi się po wysłaniu zmian do programu, dopiero wtedy można go zmienić.
    case projected
}

/// Los zmiany nagrania po zapisie i próbie wysłania od razu (Android `SaveOutcome`).
public enum RecordingSendStatus: Sendable, Equatable {
    /// Program przyjął zmianę; w trybie samodzielnym zmiana jest po prostu zapisana.
    case saved
    /// Zmiana czeka w kolejce na wysłanie.
    case queued
    /// Program ma inną wersję rekordu — decyzja w „Konflikty”.
    case conflict
    /// Program odrzucił zmianę — operacja czeka w kolejce jako „Wymaga poprawy”.
    case rejected(ApiProblem)
}

/// Los wyniku pobierania pogody (`RecordingRepository.saveWeather`).
enum WeatherSaveOutcome: Sendable, Equatable {
    /// Zapisany (w trybie online — z próbą wysłania do programu).
    case saved
    /// Nagrania już nie ma, nie czeka na pogodę albo zmienił się czas jazdy (przycięcie) — wynik dotyczy czegoś innego.
    case changed
    /// Rekord w konflikcie albo przewidywany — nie wolno go teraz zmieniać; zostaje `Pending`.
    case blocked
}

/// Usunięcie nagrania: wynik reguł, los wysłania i to, czego trzeba do „Cofnij” (`RecordingRepository.undoDelete`).
public struct RecordingDeletion: Sendable {
    public let result: EntryResult
    public let status: RecordingSendStatus
    /// „Cofnij” wolno zaproponować: repozytorium na to pozwala (`EntryUndo.isAvailable`) i usunięcie na pewno nie dotarło do programu.
    public let canUndo: Bool
    /// Trasa sprzed usunięcia — usunięcie online zabiera ją z telefonu razem z wierszem, więc „Cofnij” kładzie ją z powrotem.
    let track: StoredTrack?
}

/// Nagrania jazd (3.0; `RecordingRepository.kt` i `WriteService.createRecording/replaceRecording/deleteRecording` Androida 3.0.2):
/// online — rekord `Pending` + operacja `PutRecording` w kolejce (zależna od treningu, jeśli ten jeszcze czeka; kolejne zmiany
/// czekającego nagrania zlewają się w jedną operację), w trybie samodzielnym — rekord `Local` bez kolejki. Punkty trasy leżą w magazynie
/// tras (`local_track`, decyzja A4), nie w rekordzie. Odczyt z magazynu; brakującą trasę pobiera `GET trainings/{id}/recording`,
/// o ile program ma `trainingRecordings`.
public final class RecordingRepository: Sendable {
    /// Reguła serwera ([K] 4.4): skompresowana trasa najwyżej 5 MB.
    public static let maxTrackBytes = 5_242_880

    private let store: RecordStore
    private let mode: @Sendable () -> WorkMode
    private let client: ApiClient?
    private let capabilities: @Sendable () async -> ProgramCapabilities
    private let processor: OutboxProcessor?
    private let dates: any DateProvider
    private let now: @Sendable () -> Date
    private let newId: @Sendable () -> String
    /// Zdarzenia techniczne bez współrzędnych i treści trasy (konstytucja II).
    private let log: @Sendable (String) -> Void

    /// - Parameter processor: wysyłka zaraz po zapisie (jak `WriteFlow` Androida); `nil` — operacja tylko czeka w kolejce.
    public init(
        store: RecordStore, mode: @escaping @Sendable () -> WorkMode, client: ApiClient? = nil,
        capabilities: @escaping @Sendable () async -> ProgramCapabilities = { .none }, processor: OutboxProcessor? = nil,
        dates: any DateProvider = SystemDateProvider(), now: @escaping @Sendable () -> Date = { Date() },
        newId: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.store = store
        self.mode = mode
        self.client = client
        self.capabilities = capabilities
        self.processor = processor
        self.dates = dates
        self.now = now
        self.newId = newId
        self.log = log
    }

    private var standalone: Bool { mode() != .online }

    // MARK: Zapis

    /// Nowe nagranie treningu `trainingId` (`id` treningu w telefonie; może to być trening jeszcze w kolejce). `recording` to statystyki
    /// policzone z `track`; `id` i czasy nadaje telefon (serwer nada własne `id` przy wysyłce).
    /// - Returns: aktualne `id` nagrania w telefonie — gdy wysyłka zdąży, program nadaje własne `id` (trening też mógł je dostać), więc
    ///   `id` jest ustalane na nowo po wysyłce; późniejsze `replace` i `delete` dostają `id`, które istnieje.
    /// - Throws: `RecordingWriteError` (np. trening ma już nagranie, trasa za duża).
    @discardableResult
    public func create(trainingId: String, recording: Recording, track: Track) async throws -> String {
        let (data, prepared) = try Self.prepare(recording, track)
        let standalone = self.standalone
        let moment = now()
        let id = newId()
        let saved = try await store.write { access -> (id: String, operationIds: [String]) in
            (id, try Self.insertNew(access, trainingId: trainingId, prepared: prepared, data: data, id: id, standalone: standalone, now: moment))
        }
        guard !saved.operationIds.isEmpty else { return saved.id }
        await send(saved.operationIds)
        return try await store.read { access in
            let currentTraining = try RecordReconciler.currentId(access, trainingId)
            if let row = try access.byOwner(.trainingRecording, ownerId: currentTraining).first { return row.id }
            return try RecordReconciler.currentId(access, saved.id)
        }
    }

    /// Nowe nagranie treningu `trainingId` w już otwartej transakcji (także zapis jazdy razem z treningiem, Task 21): trasa w magazynie tras,
    /// rekord `Local` (tryb samodzielny) albo `Pending` z operacją `PutRecording` zależną od niewysłanego treningu. Zwraca operacje kolejki.
    static func insertNew(
        _ access: RecordAccess, trainingId: String, prepared: Recording, data: Data, id: String, standalone: Bool, now moment: Date
    ) throws -> [String] {
        let training = try Self.trainingRow(access, trainingId, standalone: standalone)
        guard let trainingRecord = try training.record(as: LocalTraining.self) else { throw RecordingWriteError.rejected(.notFound(what: "Training", id: trainingId)) }
        if try !access.byOwner(.trainingRecording, ownerId: trainingId).isEmpty {
            throw RecordingWriteError.rejected(.conflict(reason: .invalidState, message: Messages.recordingExists))
        }
        let version = standalone ? 1 : 0
        var fresh = prepared
        fresh.id = id
        fresh.trainingId = trainingId
        fresh.version = version
        fresh.createdAt = moment
        fresh.updatedAt = moment
        fresh.trackData = nil
        let record = LocalTrainingRecording(recording: fresh, horseId: trainingRecord.horseId, trainingDate: trainingRecord.trainingDate)
        try access.putTrack(StoredTrack(recordingId: id, version: version, format: fresh.trackFormat, data: data))
        if standalone {
            try access.upsert([try StoredRecord.of(record, syncState: .local, dateKey: trainingRecord.trainingDate)])
            return []
        }
        try access.upsert([try StoredRecord.of(record, syncState: .pending, baseVersion: nil, dateKey: trainingRecord.trainingDate)])
        let operation = try Self.operation(
            access, fresh, horseId: trainingRecord.horseId, trainingDate: trainingRecord.trainingDate, baseVersion: nil, now: moment,
            dependsOn: try Self.creators(access, of: trainingId)
        )
        var applied = OnlineWrites.Applied()
        try OnlineWrites.queue(operation, access: access, now: moment, into: &applied)
        return applied.operationIds
    }

    /// Zastąpienie nagrania w całości (przycięcie trasy, przeliczone statystyki): `track` zastępuje trasę,
    /// `recording` niesie nowe statystyki. Online: wiersz zostaje z wersją z serwera i wersją bazową, operacja `PutRecording` z `If-Match`
    /// wersji bazowej; tryb samodzielny: wyższa wersja. Pogody, która nadeszła po odczycie nagrania przez wywołującego, zapis nie cofa
    /// do „czeka” (status `Pending` w `recording` nie zastępuje wyniku z magazynu).
    /// - Returns: operacje kolejki tego zapisu (puste w trybie samodzielnym).
    @discardableResult
    public func replace(recordingId: String, recording: Recording, track: Track) async throws -> [String] {
        let operationIds = try await write(recordingId: recordingId, recording: recording, track: track)
        _ = await send(operationIds)
        return operationIds
    }

    /// Jak `replace`, ale z losem wysłania — szczegóły treningu („Przytnij”, „Przelicz”) mówią użytkownikowi, co się stało ze zmianą.
    public func save(recordingId: String, recording: Recording, track: Track) async throws -> RecordingSendStatus {
        await send(try await write(recordingId: recordingId, recording: recording, track: track))
    }

    private func write(recordingId: String, recording: Recording, track: Track) async throws -> [String] {
        let (data, prepared) = try Self.prepare(recording, track)
        let standalone = self.standalone
        let moment = now()
        let operationIds = try await store.write { access -> [String] in
            let row = try Self.recordingRow(access, recordingId, standalone: standalone)
            guard let old = try row.record(as: LocalTrainingRecording.self) else { throw RecordingWriteError.rejected(.notFound(what: "TrainingRecording", id: recordingId)) }
            var updated = prepared
            if updated.weatherStatus == .pending, old.recording.weatherStatus != .pending { updated = updated.withWeather(of: old.recording) }
            return try Self.overwrite(access, row: row, old: old, with: updated, trackData: data, standalone: standalone, now: moment)
        }
        return operationIds
    }

    /// Nowa treść i trasa istniejącego wiersza nagrania w otwartej transakcji (`replace`, `save`, pogoda). Zwraca operacje kolejki.
    private static func overwrite(
        _ access: RecordAccess, row: StoredRecord, old: LocalTrainingRecording, with recording: Recording, trackData: Data,
        standalone: Bool, now moment: Date
    ) throws -> [String] {
        let base = old.recording
        var updated = recording
        updated.id = row.id
        updated.trainingId = base.trainingId
        updated.createdAt = base.createdAt
        updated.updatedAt = moment
        updated.trackData = nil
        if standalone {
            updated.version = row.version + 1
            var record = old
            record.recording = updated
            try access.upsert([try StoredRecord.of(record, syncState: .local, dateKey: row.dateKey)])
            try access.putTrack(StoredTrack(recordingId: row.id, version: updated.version, format: updated.trackFormat, data: trackData))
            return []
        }
        let baseVersion = row.syncState.isUnsent ? row.baseVersion : (row.syncState == .synced ? row.version : nil)
        updated.version = base.version
        var record = old
        record.recording = updated
        try access.upsert([try StoredRecord.of(record, syncState: .pending, baseVersion: baseVersion, dateKey: row.dateKey)])
        try access.putTrack(StoredTrack(recordingId: row.id, version: base.version, format: updated.trackFormat, data: trackData))
        let operation = try Self.operation(
            access, updated, horseId: old.horseId, trainingDate: old.trainingDate, baseVersion: baseVersion, now: moment,
            dependsOn: try Self.creators(access, of: row.id) + Self.creators(access, of: base.trainingId)
        )
        var applied = OnlineWrites.Applied()
        try OnlineWrites.queue(operation, access: access, now: moment, into: &applied)
        return applied.operationIds
    }

    // MARK: Pogoda

    /// Nagrania poza koszem czekające na pogodę (status `Pending`), od najstarszej jazdy.
    public func pendingWeather() async throws -> [Recording] {
        try await store.read { access -> [Recording] in
            let recordings = try access.query(.trainingRecording).compactMap { try $0.record(as: LocalTrainingRecording.self)?.recording }
            let pending = recordings.filter { $0.weatherStatus == .pending }
            return pending.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
        }
    }

    /// Wynik pobierania pogody dla nagrania `original` (stan z chwili wysłania żądania). Sprawdzenie i zapis idą w jednej transakcji,
    /// więc usunięcie, przycięcie ani wysyłka w czasie pobierania nie giną: zapisywany jest tylko wynik dla nagrania, które nadal
    /// istnieje (także pod nowym `id` z programu), nadal czeka na pogodę i ma ten sam czas jazdy. Zmieniane są wyłącznie pola pogody —
    /// statystyki i trasa zostają z magazynu. W trybie online to zwykły zapis nagrania (kolejka) z próbą wysłania od razu.
    func saveWeather(for original: Recording, status: WeatherStatus, values: WeatherValues?) async throws -> WeatherSaveOutcome {
        let standalone = self.standalone
        let moment = now()
        let result = try await store.write { access -> (WeatherSaveOutcome, [String]) in
            let id = try RecordReconciler.currentId(access, original.id)
            guard let row = try access.get(.trainingRecording, id: id), !row.isDeleted,
                  let old = try row.record(as: LocalTrainingRecording.self), old.recording.weatherStatus == .pending,
                  InstantText.epochMillis(old.recording.startedAt) == InstantText.epochMillis(original.startedAt),
                  InstantText.epochMillis(old.recording.endedAt) == InstantText.epochMillis(original.endedAt),
                  let track = try access.track(recordingId: id),
                  // Stara trasa (nagranie zmienione w programie) nie może wrócić do programu pod nową wersją.
                  !Self.isStale(track, row: row)
            else { return (.changed, []) }
            if !standalone, row.syncState == .conflict || row.syncState == .projected { return (.blocked, []) }
            let updated = old.recording.withWeather(status, values)
            let operationIds = try Self.overwrite(access, row: row, old: old, with: updated, trackData: track.data, standalone: standalone, now: moment)
            return (.saved, operationIds)
        }
        _ = await send(result.1)
        return result.0
    }

    /// Usunięcie nagrania: online `DELETE` z wersją bazową (nagranie czekające w kolejce znika razem z operacją), w trybie samodzielnym
    /// do kosza (trasa czeka w nim razem z nagraniem).
    public func delete(recordingId: String) async throws -> EntryResult {
        try await remove(recordingId: recordingId).result
    }

    /// Jak `delete`, ale z losem wysłania i danymi do „Cofnij”.
    public func remove(recordingId: String) async throws -> RecordingDeletion {
        let dates = self.dates
        let online = !standalone
        let moment = now()
        let (result, track) = try await store.write { access -> (EntryResult, StoredTrack?) in
            let track = try access.track(recordingId: recordingId)
            let result = try EntryRepository.apply(
                { $0.delete(.trainingRecording, id: recordingId) }, access: access, dates: dates, online: online, now: moment
            )
            return (result, track)
        }
        guard let saved = result.saved else { return RecordingDeletion(result: result, status: .saved, canUndo: false, track: nil) }
        let status = await send(saved.operationIds)
        var canUndo = saved.undo.isAvailable
        if canUndo {
            let ids = saved.operationIds
            canUndo = try await store.read { access in try Self.untouched(access, ids) }
        }
        return RecordingDeletion(result: result, status: status, canUndo: canUndo, track: track)
    }

    /// „Cofnij” usunięcia: nagranie wraca z kosza (tryb samodzielny) albo do telefonu razem z trasą, a operacja wypada z kolejki.
    /// `false` — cofnięcie nie jest oferowane albo usunięcie zdążyło już wyjść do programu; wtedy nic się nie zmienia.
    @discardableResult
    public func undoDelete(_ deletion: RecordingDeletion) async throws -> Bool {
        guard deletion.canUndo, let undo = deletion.result.saved?.undo else { return false }
        let track = deletion.track
        return try await store.write { access in
            guard try Self.untouched(access, undo.operationIds) else { return false }
            try EntryRepository.revert(undo, access: access)
            if let track, try access.track(recordingId: track.recordingId) == nil { try access.putTrack(track) }
            return true
        }
    }

    /// Każda z operacji nadal czeka w kolejce i nie było próby, która mogła dotrzeć do programu.
    private static func untouched(_ access: RecordAccess, _ operationIds: [String]) throws -> Bool {
        for id in operationIds {
            guard let operation = try access.operation(id), operation.state == .pending, operation.attempts == 0 else { return false }
        }
        return true
    }

    /// Próba wysłania od razu (jak `WriteFlow` Androida); bez `processor` operacje tylko czekają w kolejce.
    @discardableResult
    private func send(_ operationIds: [String]) async -> RecordingSendStatus {
        guard !operationIds.isEmpty else { return .saved }
        guard let processor else { return .queued }
        var status = RecordingSendStatus.saved
        for id in operationIds {
            switch await processor.sendNow(id) {
            case .sent, .alreadyHandled: break
            case let .rejected(problem): status = .rejected(problem)
            case .conflict: status = .conflict
            case .queued: if status == .saved { status = .queued }
            }
        }
        return status
    }

    // MARK: Odczyt

    /// Nagranie treningu `trainingId` (`nil` — brak) z informacją o trasie i oczekiwaniu na wysyłkę.
    public func byTraining(_ trainingId: String) async throws -> RecordingView? {
        try await store.read { access in
            guard let row = try access.byOwner(.trainingRecording, ownerId: trainingId).first,
                  let record = try row.record(as: LocalTrainingRecording.self)
            else { return nil }
            let pending = try access.operations().contains { $0.kind == .putRecording && $0.recordId == row.id && $0.state.isUnsent }
            // Trasa starsza niż zsynchronizowane nagranie nie jest „w telefonie” — ekran pobierze aktualną.
            let hasTrack = try access.track(recordingId: row.id).map { !Self.isStale($0, row: row) } ?? false
            return RecordingView(recording: record.recording, hasTrack: hasTrack, pendingUpload: pending)
        }
    }

    /// Podsumowania nagrań treningów `trainingIds` (klucz — `id` treningu) do list: dystans i czas.
    public func summaries(_ trainingIds: some Collection<String>) async throws -> [String: RecordingSummary] {
        let wanted = Set(trainingIds)
        guard !wanted.isEmpty else { return [:] }
        return try await store.read { access in
            var result: [String: RecordingSummary] = [:]
            for row in try access.query(.trainingRecording) {
                guard let recording = try row.record(as: LocalTrainingRecording.self)?.recording, wanted.contains(recording.trainingId) else { continue }
                result[recording.trainingId] = RecordingSummary(
                    recordingId: recording.id, distanceMeters: recording.distanceMeters, totalSeconds: recording.totalSeconds, version: recording.version
                )
            }
            return result
        }
    }

    /// Czy aktualna trasa nagrania leży w telefonie (jej wczytanie nie wymaga pobierania z programu) — limit pobierania mapy raportu.
    /// Trasa starsza niż zsynchronizowane nagranie (zmienione w programie) się nie liczy — `track` ją pobierze.
    public func hasTrack(_ recordingId: String) async -> Bool {
        (try? await store.read { access in
            guard let stored = try access.track(recordingId: recordingId) else { return false }
            return !Self.isStale(stored, row: try access.get(.trainingRecording, id: recordingId))
        }) ?? false
    }

    /// Trasa w telefonie jest nieaktualna: nagranie `Synced` ma wyższą wersję niż trasa (nagranie zmieniono w programie, np. przycięto,
    /// a nową trasę dopiero trzeba pobrać). Wiersze z niewysłaną zmianą i z trybu samodzielnego mają trasę zawsze aktualną — zapisuje ją
    /// telefon razem z wierszem.
    static func isStale(_ stored: StoredTrack, row: StoredRecord?) -> Bool {
        guard let row, row.syncState == .synced else { return false }
        return stored.version < row.version
    }

    /// Punkty trasy nagrania: z magazynu tras; gdy ich brak (nagranie pobrane z programu) albo trasa jest starsza niż zsynchronizowane
    /// nagranie, a program ma `trainingRecordings` — pobranie `GET trainings/{id}/recording` (`TrackFetch`) i zapis w telefonie.
    /// `nil`, gdy aktualnej trasy nie ma i nie da się jej pobrać (tryb samodzielny, brak sieci, uszkodzona trasa). Różnica względem
    /// Androida (SPEC 12.15): starej trasy nie zwraca — przycięcie, przeliczenie, mapa, GPX i raport nie liczą po cichu ze starych punktów.
    public func track(_ recordingId: String) async -> Track? {
        let row = try? await store.get(.trainingRecording, id: recordingId)
        let stored = try? await store.track(recordingId: recordingId)
        if let stored, !Self.isStale(stored, row: row) { return decode(recordingId, stored.data) }
        guard !standalone, let client, await capabilities().trainingRecordings, let row, !row.isDeleted,
              let record = try? row.record(as: LocalTrainingRecording.self)
        else {
            if stored != nil { log("nagranie: trasa w telefonie jest starsza niż nagranie — nie pobrano nowej") }
            return nil
        }
        guard case let .fetched(fetched) = await TrackFetch.fetch(client: client, trainingId: record.recording.trainingId, recordingId: recordingId, forFile: false, log: log) else {
            return nil
        }
        // Program oddał trasę starszą niż nagranie w telefonie — to nie jest trasa tej wersji.
        guard row.syncState != .synced || fetched.version >= row.version else {
            log("nagranie: program oddał trasę starszą niż nagranie")
            return nil
        }
        guard let track = decode(recordingId, fetched.data) else { return nil }
        // Zapis warunkowy: nie nadpisuje trasy, którą w międzyczasie zapisano nowszą (np. zmiana nagrania w telefonie).
        _ = try? await store.write { access in
            guard let current = try access.track(recordingId: recordingId), current.version >= fetched.version else {
                try access.putTrack(fetched)
                return true
            }
            return false
        }
        return track
    }

    private func decode(_ recordingId: String, _ bytes: Data) -> Track? {
        do {
            return try ZkTrack.decode(bytes)
        } catch {
            log("nagranie: uszkodzona trasa nagrania \(recordingId)")
            return nil
        }
    }

    // MARK: Pomocnicze

    /// Trasa zakodowana w `zk-track/1` i nagranie z jej formatem i liczbą punktów; reguły serwera niezależne od statystyk ([K] 4.4):
    /// trasa najwyżej 5 MB, co najmniej 2 punkty.
    static func prepare(_ recording: Recording, _ track: Track) throws -> (Data, Recording) {
        let data = try ZkTrack.encode(track)
        var prepared = recording
        prepared.trackFormat = ZkTrack.format
        prepared.pointCount = track.points.count
        var errors: [String: [String]] = [:]
        if data.count > maxTrackBytes { errors["trackData"] = [Messages.recordingTrackTooLarge] }
        if prepared.pointCount < 2 { errors["pointCount"] = [Messages.recordingTooFewPoints] }
        if !errors.isEmpty { throw RecordingWriteError.rejected(.validation(errors: errors)) }
        return (data, prepared)
    }

    private static func trainingRow(_ access: RecordAccess, _ id: String, standalone: Bool) throws -> StoredRecord {
        try activeRow(access, .training, id, writable: !standalone)
    }

    private static func recordingRow(_ access: RecordAccess, _ id: String, standalone: Bool) throws -> StoredRecord {
        try activeRow(access, .trainingRecording, id, writable: !standalone)
    }

    /// Wiersz poza koszem; online także nie w konflikcie i nie przewidywany (`writable` z Androida).
    private static func activeRow(_ access: RecordAccess, _ type: RecordType, _ id: String, writable: Bool) throws -> StoredRecord {
        guard let row = try access.get(type, id: id), !row.isDeleted else { throw RecordingWriteError.rejected(.notFound(what: type.rawValue, id: id)) }
        if writable && row.syncState == .conflict { throw RecordingWriteError.inConflict }
        if writable && row.syncState == .projected { throw RecordingWriteError.projected }
        return row
    }

    /// Operacje tworzące rekord `recordId`, jeśli jeszcze nie wyszły — zmiana idzie za nimi.
    private static func creators(_ access: RecordAccess, of recordId: String) throws -> [String] {
        try access.operations().filter { $0.createsRecord && $0.state.isUnsent && $0.recordId == recordId }.map(\.id)
    }

    /// Operacja `PutRecording` (decyzja A5): `baseVersion` `nil` — utworzenie (`PUT` bez `If-Match`), inaczej zastąpienie z wersją bazową.
    /// Treść niesie tylko `trainingId` — pola nagrania i punkty trasy wysyłka bierze z magazynu w chwili wysyłki (trasa do 5 MB nie mieści się
    /// w wierszu kolejki), więc kolejne zmiany tego nagrania zlewają się w jedną operację.
    private static func operation(
        _ access: RecordAccess, _ recording: Recording, horseId: String, trainingDate: LocalDate, baseVersion: Int?, now: Date, dependsOn: [String]
    ) throws -> OutboxOperation {
        let horse = try access.get(.horse, id: horseId)?.record(as: LocalHorse.self).map { HorseRef($0) }
        return OutboxOperation(
            id: UUID().uuidString.lowercased(), kind: .putRecording, localRef: recording.id, payload: .object(["trainingId": .string(recording.trainingId)]),
            dependsOn: dependsOn, horseRefs: horse.map { [$0] } ?? [],
            summary: "\(OperationKind.putRecording.label) · \(horse?.name ?? "stajnia") · \(Formats.date(trainingDate))",
            createdAt: now, updatedAt: now, recordType: .trainingRecording, recordId: recording.id, baseVersion: baseVersion
        )
    }
}
