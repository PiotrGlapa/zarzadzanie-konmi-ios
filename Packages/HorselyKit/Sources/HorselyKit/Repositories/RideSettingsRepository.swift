import Foundation
import HorselyCore

/// Zapis ustawień jazd odrzucony przez reguły albo zablokowany stanem rekordu (teksty pokazuje ekran — Task 27).
public enum RideSettingsWriteError: Error, Equatable, Sendable {
    /// Reguły odrzuciły zapis (wartość poza zakresem, progi w złej kolejności, brak konia).
    case rejected(RuleProblem)
    /// Rekord czeka na rozstrzygnięcie konfliktu (ekran „Konflikty”).
    case inConflict
    /// Koń `Projected` — pojawi się po wysłaniu zmian do programu, dopiero wtedy można go zmienić.
    case projected
    /// Program bez wersji rekordów (tryb zgodności 1.x) — zmian nie da się wysłać.
    case unsupportedProgram

    public var message: String {
        switch self {
        case let .rejected(problem): problem.message
        case .inConflict: Messages.resolveConflictFirst
        case .projected: Messages.recordNotSentYet
        case .unsupportedProgram: Messages.programWithoutVersions
        }
    }
}

/// Ustawienia domyślne jazd i profile jazd koni (PAR-01…PAR-04; `RideSettingsRepository.kt` i `WriteService.saveRideDefaults` /
/// `saveHorseRideProfile` Androida 3.0.2). Tryb samodzielny — rekord `Local` bez kolejki; online — rekord `Pending` i operacja
/// `PutRideDefaults` / `PutHorseRideProfile` (na serwerze bez `trainingRecordings` czeka w kolejce, aplikacja działa na wartościach
/// z telefonu — decyzja A6). Zapis nie wysyła: zwraca operacje kolejki, które ekran może wysłać od razu (`OutboxProcessor.sendNow`).
public final class RideSettingsRepository: Sendable {
    private let store: RecordStore
    private let mode: @Sendable () -> WorkMode
    private let now: @Sendable () -> Date

    public init(store: RecordStore, mode: @escaping @Sendable () -> WorkMode, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.mode = mode
        self.now = now
    }

    private var standalone: Bool { mode() != .online }

    // MARK: Odczyt

    /// Obowiązujące ustawienia domyślne: zapisane albo wbudowane (`RideDefaults.builtIn`). Rodzaj treningu dla nagranych jazd — zapisany,
    /// o ile istnieje i jest aktywny, inaczej aktywna pozycja „Teren” (brak obu — `nil`). Sam odczyt niczego nie zapisuje.
    public func currentDefaults() async throws -> RideDefaults {
        try await store.read { access in try Self.currentDefaults(in: access) }
    }

    /// `currentDefaults()` jako strumień — emituje przy każdej zmianie wartości.
    public func defaults() -> AsyncThrowingStream<RideDefaults, Error> {
        observed { access in try Self.currentDefaults(in: access) }
    }

    /// Własne parametry jazd konia; `nil` — koń dziedziczy wszystko z ustawień domyślnych.
    public func currentProfile(horseId: String) async throws -> RideProfile? {
        try await store.read { access in try Self.profile(in: access, horseId: horseId) }
    }

    /// `currentProfile(horseId:)` jako strumień — emituje przy każdej zmianie wartości.
    public func profile(horseId: String) -> AsyncThrowingStream<RideProfile?, Error> {
        observed { access in try Self.profile(in: access, horseId: horseId) }
    }

    /// Parametry obowiązujące dla konia teraz: z jego profilu, a gdzie go brak — z ustawień domyślnych. Czytane w jednej transakcji.
    public func effective(horseId: String) async throws -> EffectiveRideParameters {
        try await store.read { access in
            RideParameters.resolve(try Self.currentDefaults(in: access), try Self.profile(in: access, horseId: horseId))
        }
    }

    static func currentDefaults(in access: RecordAccess) throws -> RideDefaults {
        var defaults = try storedDefaults(in: access) ?? .builtIn
        let types = try access.query(.dictionary).compactMap { try $0.record(as: LocalDictionaryItem.self) }
            .filter { $0.dictionaryType == .trainingType }.sorted { $0.sortOrder < $1.sortOrder }
        defaults.recordedRideTrainingTypeId = TrainingSuggestions.recordedRideTypeId(defaults.recordedRideTrainingTypeId, types: types)
            ?? TrainingSuggestions.builtInRideTypeId(types)
        return defaults
    }

    private static func storedDefaults(in access: RecordAccess) throws -> RideDefaults? {
        try liveRow(access, .rideDefaults, LocalRideDefaults.ID)?.record(as: LocalRideDefaults.self)?.defaults
    }

    private static func profile(in access: RecordAccess, horseId: String) throws -> RideProfile? {
        guard let record = try liveRow(access, .horseRideProfile, horseId)?.record(as: LocalHorseRideProfile.self), !record.profile.isEmpty else {
            return nil
        }
        return record.profile
    }

    private static func liveRow(_ access: RecordAccess, _ type: RecordType, _ id: String) throws -> StoredRecord? {
        guard let row = try access.get(type, id: id), !row.isDeleted else { return nil }
        return row
    }

    private func observed<Value: Equatable & Sendable>(
        _ read: @escaping @Sendable (RecordAccess) throws -> Value
    ) -> AsyncThrowingStream<Value, Error> {
        let store = self.store
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var previous: Value?
                    for try await _ in store.observeChanges() {
                        let value = try await store.read(read)
                        if previous != .some(value) {
                            previous = value
                            continuation.yield(value)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Zapis

    /// Zapisuje ustawienia domyślne jazd całej stajni. Ustawienia bez zmian (a nic nie czeka) nie powodują zapisu; kolejne zapisy
    /// przed wysłaniem zlewają się w jedną operację. `version` z `defaults` jest pomijana — nadaje ją telefon albo program.
    /// - Returns: operacje kolejki do wysłania (pusto w trybie samodzielnym i gdy nic się nie zmieniło).
    /// - Throws: `RideSettingsWriteError`.
    @discardableResult
    public func saveDefaults(_ defaults: RideDefaults) async throws -> [String] {
        let errors = RideParameters.validate(defaults)
        guard errors.isEmpty else { throw Self.invalid(errors) }
        let standalone = self.standalone
        let moment = now()
        return try await store.write { access in
            let row = try Self.liveRow(access, .rideDefaults, LocalRideDefaults.ID)
            let old = try row?.record(as: LocalRideDefaults.self)
            if let row, let old, !row.syncState.isUnsent, old.defaults.sameValues(defaults) { return [] }
            let stamp = InstantText.localDateTime(moment)
            let createdAt = old.flatMap { $0.createdAt == .unknownTime ? nil : $0.createdAt } ?? stamp
            var record = LocalRideDefaults(defaults: defaults, createdAt: createdAt, updatedAt: stamp)
            if standalone {
                record.defaults.version = (row?.version ?? 0) + 1
                try access.upsert([try StoredRecord.of(record, syncState: .local)])
                return []
            }
            try Self.requireVersions(access)
            if row?.syncState == .conflict { throw RideSettingsWriteError.inConflict }
            let base: Int? = row.flatMap { $0.syncState.isUnsent ? $0.baseVersion : $0.version }
            record.defaults.version = base ?? 0
            try access.upsert([try StoredRecord.of(record, syncState: .pending, baseVersion: base)])
            var applied = OnlineWrites.Applied()
            let operation = OperationFactory.putRideDefaults(record.defaults, baseVersion: base ?? 0, now: moment)
            try OnlineWrites.queue(operation, access: access, now: moment, into: &applied)
            return applied.operationIds
        }
    }

    /// Zapisuje własne parametry jazd konia; `nil` albo pusty profil — koń dziedziczy wszystko. Profil jest częścią zasobu konia
    /// w programie: operacja niesie pełne dane konia (bez kwot i zdjęcia) z `rideProfile` i wersję konia w `If-Match`.
    /// - Returns: operacje kolejki do wysłania (pusto w trybie samodzielnym i gdy nic się nie zmieniło).
    /// - Throws: `RideSettingsWriteError`.
    @discardableResult
    public func saveProfile(horseId: String, profile: RideProfile?) async throws -> [String] {
        let standalone = self.standalone
        let moment = now()
        return try await store.write { access in
            guard let horseRow = try Self.liveRow(access, .horse, horseId), let horse = try horseRow.record(as: LocalHorse.self) else {
                throw RideSettingsWriteError.rejected(.notFound(what: "Horse", id: horseId))
            }
            if !standalone {
                if horseRow.syncState == .conflict { throw RideSettingsWriteError.inConflict }
                if horseRow.syncState == .projected { throw RideSettingsWriteError.projected }
            }
            let value = profile ?? RideProfile()
            let errors = RideParameters.validate(value, try Self.storedDefaults(in: access) ?? .builtIn)
            guard errors.isEmpty else { throw Self.invalid(errors) }
            let row = try Self.liveRow(access, .horseRideProfile, horseId)
            let old = try row?.record(as: LocalHorseRideProfile.self)
            let before = old?.profile ?? RideProfile()
            if row?.syncState.isUnsent != true, before.sameValues(value) { return [] }
            let stamp = InstantText.localDateTime(moment)
            var record = LocalHorseRideProfile(horseId: horseId, profile: value, createdAt: horse.createdAt, updatedAt: stamp)
            if standalone {
                record.createdAt = old?.createdAt ?? horse.createdAt
                record.version = (row?.version ?? 0) + 1
                try access.upsert([try StoredRecord.of(record, syncState: .local)])
                return []
            }
            try Self.requireVersions(access)
            if row?.syncState == .conflict { throw RideSettingsWriteError.inConflict }
            // Wersja konia, od której zaczęła się zmiana; koń jeszcze niewysłany nie ma jej (`If-Match` dostanie po utworzeniu).
            let base: Int? = horseRow.syncState.isUnsent ? horseRow.baseVersion : horseRow.version
            if row?.syncState.isUnsent != true {
                // Profil sprzed pierwszej niewysłanej zmiany — po `409` pozwala poznać, że program zmienił tylko inne pola konia.
                try access.setMeta(OperationFactory.rideProfileBaseKey(horseId), before.toJSON().textKeepingScale())
            }
            record.version = base ?? horseRow.version
            try access.upsert([try StoredRecord.of(record, syncState: .pending, baseVersion: base)])
            let input = ApiRecordMapping.input(horse, includeFinance: false, includePhoto: false, rideProfile: value)
            let dependsOn = try access.operations().filter { $0.createsRecord && $0.state.isUnsent && $0.recordId == horseId }.map(\.id)
            let operation = OperationFactory.putHorseRideProfile(
                HorseRef(horse), input: input, baseVersion: base ?? 0, now: moment, dependsOn: dependsOn
            )
            var applied = OnlineWrites.Applied()
            try OnlineWrites.queue(operation, access: access, now: moment, into: &applied)
            return applied.operationIds
        }
    }

    private static func invalid(_ errors: RideFieldErrors) -> RideSettingsWriteError {
        .rejected(.validation(errors: errors.dictionary.mapValues { [$0] }))
    }

    private static func requireVersions(_ access: RecordAccess) throws {
        if try access.meta(SyncMetaKey.unversioned) == "true" { throw RideSettingsWriteError.unsupportedProgram }
    }
}
