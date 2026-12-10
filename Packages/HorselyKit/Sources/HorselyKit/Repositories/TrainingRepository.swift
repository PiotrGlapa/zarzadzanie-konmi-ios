import Foundation
import HorselyCore

/// Filtr listy treningów konia (FR-M-TRN-02): rodzaj i zakres dat.
public struct TrainingFilter: Sendable, Hashable {
    public var trainingTypeId: String?
    public var from: LocalDate?
    public var to: LocalDate?

    public init(trainingTypeId: String? = nil, from: LocalDate? = nil, to: LocalDate? = nil) {
        self.trainingTypeId = trainingTypeId
        self.from = from
        self.to = to
    }
}

/// Lista treningów z podsumowaniem „Treningów: N · Razem: kwota” (suma kosztów trenera w filtrze).
public struct TrainingList: Sendable, Equatable {
    public let trainings: [LocalTraining]
    public let totalCost: Money
}

/// Zależności zapisu jazdy jako treningu z nagraniem (Task 21; Android `RideSaveDeps`).
public struct RideSaveDeps: Sendable {
    let attachments: AttachmentStore
    let mediaURL: @Sendable (String) -> URL?
    let releaseMedia: @Sendable ([String]) -> Void
    let keptDirectory: URL
    let scheduleVideoPreparation: @Sendable () async -> Void
    let appVersion: String
    /// Ustawienie „Pobieraj pogodę do jazd” w chwili zapisu: włączone — nagranie czeka na pogodę (`Pending`), wyłączone — `Disabled`.
    let weatherEnabled: @Sendable () -> Bool
    /// Zlecenie pobrania pogody po zatwierdzonym zapisie; argument — operacja kolejki nagrania do wysłania najpierw (`nil` — tryb
    /// samodzielny).
    let scheduleWeather: @Sendable (String?) -> Void
    let log: @Sendable (String) -> Void
    /// Tylko testy: wołane na końcu transakcji zapisu (błąd cofa całą transakcję).
    let beforeCommit: @Sendable (RecordAccess) throws -> Void

    /// - Parameters:
    ///   - mediaURL: plik zdjęcia lub filmu z jazdy wskazany adresem z sesji (`nil` — adres obcy)
    ///   - releaseMedia: usuwa prywatne pliki jazdy po zatwierdzonym zapisie (kopie są już załącznikami albo leżą w `keptDirectory`)
    ///   - keptDirectory: `ride-media/kept/` — tu trafia kopia pliku z jazdy odrzuconego przez zasady plików (nie staje się załącznikiem)
    ///   - scheduleVideoPreparation: przygotowanie filmów z kolejki — wołane dopiero PO zatwierdzeniu transakcji (Review Focus #4)
    ///   - log: dziennik diagnostyczny — bez współrzędnych i nazwy konia
    public init(
        attachments: AttachmentStore, mediaURL: @escaping @Sendable (String) -> URL?, releaseMedia: @escaping @Sendable ([String]) -> Void,
        keptDirectory: URL, scheduleVideoPreparation: @escaping @Sendable () async -> Void, appVersion: String,
        weatherEnabled: @escaping @Sendable () -> Bool, scheduleWeather: @escaping @Sendable (String?) -> Void,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.init(
            attachments: attachments, mediaURL: mediaURL, releaseMedia: releaseMedia, keptDirectory: keptDirectory,
            scheduleVideoPreparation: scheduleVideoPreparation,
            appVersion: appVersion, weatherEnabled: weatherEnabled, scheduleWeather: scheduleWeather, log: log, beforeCommit: { _ in }
        )
    }

    init(
        attachments: AttachmentStore, mediaURL: @escaping @Sendable (String) -> URL?, releaseMedia: @escaping @Sendable ([String]) -> Void,
        keptDirectory: URL, scheduleVideoPreparation: @escaping @Sendable () async -> Void, appVersion: String,
        weatherEnabled: @escaping @Sendable () -> Bool = { true }, scheduleWeather: @escaping @Sendable (String?) -> Void = { _ in },
        log: @escaping @Sendable (String) -> Void, beforeCommit: @escaping @Sendable (RecordAccess) throws -> Void
    ) {
        self.attachments = attachments
        self.mediaURL = mediaURL
        self.releaseMedia = releaseMedia
        self.keptDirectory = keptDirectory
        self.scheduleVideoPreparation = scheduleVideoPreparation
        self.appVersion = appVersion
        self.weatherEnabled = weatherEnabled
        self.scheduleWeather = scheduleWeather
        self.log = log
        self.beforeCommit = beforeCommit
    }
}

/// Błędy zapisu jazdy niezwiązane z regułami (te są w `RecordingWriteError.rejected`).
public enum RideSaveError: Error, Equatable, Sendable {
    /// Sesji jazdy już nie ma (zapisana albo odrzucona w międzyczasie) — drugi trening nie powstaje.
    case sessionGone
    /// Aplikacja nie podała zależności zapisu jazdy.
    case unavailable
}

/// Zapisana jazda: `id` treningu i zapis do komunikatu „Zapisano” (operacje do wysłania; bez „Cofnij” — jak w Androidzie).
public struct RideSaved: Sendable {
    public let trainingId: String
    public let saved: EntrySaved
}

/// Treningi w magazynie lokalnym: lista, podpowiedzi nowego treningu (trener, jeździec i koszt z ostatniego treningu konia), zapis.
public final class TrainingRepository: Sendable {
    private let entries: EntryRepository
    private let ride: RideSaveDeps?

    public init(entries: EntryRepository, ride: RideSaveDeps? = nil) {
        self.entries = entries
        self.ride = ride
    }

    // MARK: Zapis jazdy (Task 21)

    /// Zapis jazdy jako treningu z nagraniem; zwraca `id` treningu (zob. `saveWithRecording`).
    @discardableResult
    public func createWithRecording(_ input: TrainingInput, ride finished: FinishedRide) async throws -> String {
        try await saveWithRecording(input, ride: finished).trainingId
    }

    /// Zapis jazdy jako treningu z nagraniem w JEDNEJ transakcji GRDB: trening (reguły programu) → nagranie z trasą (`PutRecording`
    /// zależne od treningu) → załączniki z plików jazdy (`CreateAttachment` z `ownerType` `Training`, czasem i miejscem; zależne od
    /// treningu) → usunięcie sesji. Pliki są kopiowane i przygotowywane przed transakcją; gdy transakcja się nie uda, kopie znikają, a sesja
    /// i jej pliki zostają nietknięte (można zapisać ponownie albo odrzucić). Dopiero po zatwierdzeniu: usunięcie prywatnych plików jazdy
    /// i zaplanowanie przygotowania filmów (operacje `held` już istnieją). Plik, którego już nie ma, jest pomijany; plik trwale odrzucony
    /// przez zasady plików (typ, rozmiar) też — jak w Androidzie — ale jego oryginał zostaje skopiowany do `ride-media/kept/` (Android go
    /// usuwa). Każdy inny błąd przygotowania pliku (kopiowanie, brak miejsca, przerwanie) przerywa zapis: nic nie jest usuwane.
    /// Tryb samodzielny: rekordy `Local`, bez kolejki.
    /// Pogoda (Task 25): nagranie czeka na nią (`Pending`) albo — przy wyłączonym ustawieniu — jest `Disabled`; pobranie jest zlecane po
    /// zatwierdzeniu i nie wstrzymuje zapisu.
    /// - Throws: `RecordingWriteError.rejected` — reguły odrzuciły trening albo nagranie (np. mniej niż 2 punkty); `RideSaveError`.
    public func saveWithRecording(_ input: TrainingInput, ride finished: FinishedRide) async throws -> RideSaved {
        guard let deps = ride else { throw RideSaveError.unavailable }
        let weatherStatus: WeatherStatus = deps.weatherEnabled() ? .pending : .disabled
        let recording = finished.toRecording(source: FinishedRide.source(appVersion: deps.appVersion), weatherStatus: weatherStatus)
        let (data, prepared) = try RecordingRepository.prepare(recording, finished.track)
        let online = entries.mode() == .online
        let stagedMedia = try await stage(finished.media, deps: deps, online: online)
        let staged = stagedMedia.files
        let entryDates = entries.dates
        let sessionId = finished.sessionId
        let recordingId = UUID().uuidString.lowercased()
        let moment = Date()
        let saved: RideSaved
        let recordingOperationId: String?
        do {
            (saved, recordingOperationId) = try await entries.store.write { access -> (RideSaved, String?) in
                let result = try EntryRepository.apply({ $0.createTraining(input) }, access: access, dates: entryDates, online: online, now: moment)
                let entry: EntrySaved
                switch result {
                case let .rejected(problem): throw RecordingWriteError.rejected(problem)
                case let .saved(value): entry = value
                }
                guard let training = entry.record as? LocalTraining else { throw RecordingWriteError.rejected(.notFound(what: "Training", id: "")) }
                var operationIds = entry.operationIds
                let recordingOperations = try RecordingRepository.insertNew(
                    access, trainingId: training.id, prepared: prepared, data: data, id: recordingId, standalone: !online, now: moment
                )
                operationIds += recordingOperations
                let owner = AttachmentOwner(type: .training, id: training.id, horseId: training.horseId)
                for file in staged {
                    try deps.attachments.write(file, owner: owner, access: access, now: moment)
                    if case let .queued(operationId, _, _, _, _, _) = file.kind { operationIds.append(operationId) }
                }
                guard try RideSessionStore.delete(access.db, sessionId: sessionId) else { throw RideSaveError.sessionGone }
                try deps.beforeCommit(access)
                // Bez „Cofnij”: cofnięcie nie przywróciłoby sesji jazdy (Android: zapis jazdy bez uchwytu cofnięcia).
                let undo = EntryUndo(steps: [], operationIds: operationIds, isAvailable: false)
                let rideSaved = RideSaved(
                    trainingId: training.id,
                    saved: EntrySaved(record: training, effects: entry.effects, warnings: entry.warnings, batchId: entry.batchId, undo: undo)
                )
                return (rideSaved, recordingOperations.last)
            }
        } catch {
            stagedMedia.cleanUp(deps)
            deps.log("Zapis jazdy nie powiódł się (\(String(describing: type(of: error))))")
            throw error
        }
        for file in staged { deps.attachments.completed(file) }
        deps.releaseMedia(finished.media.map(\.uri))
        if staged.contains(where: \.held) { await deps.scheduleVideoPreparation() }
        if weatherStatus == .pending { deps.scheduleWeather(recordingOperationId) }
        return saved
    }

    /// Pliki jazdy przygotowane do zapisu: kopie dla załączników i kopie w `kept/` plików odrzuconych przez zasady plików.
    private struct StagedRideMedia {
        var files: [AttachmentStore.StagedAttachment] = []
        var keptCopies: [URL] = []

        /// Nieudany zapis: kopie znikają, oryginały jazdy zostają nietknięte.
        func cleanUp(_ deps: RideSaveDeps) {
            for file in files { deps.attachments.discard(file) }
            for copy in keptCopies { try? FileManager.default.removeItem(at: copy) }
        }
    }

    /// Kopie plików jazdy przygotowane do zapisu. Brakujący plik jest pomijany; plik odrzucony przez zasady plików (`AttachmentError.rejected`
    /// — trwale, ponowienie nic nie zmieni) też, ale z kopią oryginału w `kept/`. Każdy inny błąd przerywa zapis (to, co już przygotowano,
    /// znika), żeby po zatwierdzeniu nie usunąć oryginału pliku, który nie stał się załącznikiem.
    private func stage(_ media: [RideMedia], deps: RideSaveDeps, online: Bool) async throws -> StagedRideMedia {
        var staged = StagedRideMedia()
        do {
            for item in media {
                try Task.checkCancellation()
                guard let url = deps.mediaURL(item.uri), FileManager.default.fileExists(atPath: url.path) else {
                    deps.log("Zapis jazdy: brak pliku z jazdy — pominięty")
                    continue
                }
                let file: ImportedFile
                do {
                    file = try await deps.attachments.prepare(fileAt: url, fileName: url.lastPathComponent, mimeType: item.contentType)
                } catch AttachmentError.rejected(_) {
                    staged.keptCopies.append(try RideMediaKeeper.copy(url, into: deps.keptDirectory))
                    deps.log("Zapis jazdy: plik z jazdy odrzucony przez zasady plików — pominięty, oryginał zachowany w aplikacji")
                    continue
                }
                let pending = PendingAttachment(
                    file: file, capturedAt: item.capturedAt, latitude: Self.decimal(item.latitude), longitude: Self.decimal(item.longitude)
                ).forOwner(.training)
                do {
                    staged.files.append(try await deps.attachments.stage(pending, online: online))
                } catch {
                    deps.attachments.discard(file)
                    throw error
                }
            }
        } catch {
            staged.cleanUp(deps)
            deps.log("Zapis jazdy: nie przygotowano pliku z jazdy (\(String(describing: type(of: error)))) — zapis przerwany, jazda zostaje")
            throw error
        }
        return staged
    }

    /// Najkrótszy zapis dziesiętny współrzędnej (`52.2297`, nie `52.22970000000001`).
    private static func decimal(_ value: Double?) -> Decimal? {
        guard let value, value.isFinite else { return nil }
        return Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(value)
    }

    /// Najnowsze treningi na początku.
    public func trainings(horseId: String, filter: TrainingFilter = TrainingFilter()) async throws -> TrainingList {
        try await entries.read { source, _ in
            let list = try source.records(.training, as: LocalTraining.self, horseId: horseId, from: filter.from, to: filter.to)
                .filter { filter.trainingTypeId == nil || $0.trainingTypeId == filter.trainingTypeId }
                .sorted { ($0.trainingDate, $0.createdAt, $0.id) > ($1.trainingDate, $1.createdAt, $1.id) }
            return TrainingList(trainings: list, totalCost: list.reduce(Money.zero) { $0 + ($1.cost ?? .zero) })
        }
    }

    /// Podpowiedzi do nowego treningu konia; kontakty zarchiwizowane i bez wymaganego typu są pomijane.
    public func defaults(horseId: String) async throws -> TrainingDefaults {
        try await entries.read { source, _ in
            let latest = TrainingSuggestions.latest(try source.records(.training, as: LocalTraining.self, horseId: horseId))
            return TrainingSuggestions.defaults(from: latest, contacts: try source.records(.contact, as: LocalContact.self))
        }
    }

    public func create(_ input: TrainingInput) async throws -> EntryResult {
        try await entries.perform { $0.createTraining(input) }
    }

    public func update(id: String, _ input: TrainingInput, expectedVersion: Int) async throws -> EntryResult {
        try await entries.perform { $0.updateTraining(id: id, input, expectedVersion: expectedVersion) }
    }

    public func delete(id: String) async throws -> EntryResult {
        try await entries.delete(.training, id: id)
    }
}
