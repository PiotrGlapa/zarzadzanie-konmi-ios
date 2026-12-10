import Foundation
import HorselyCore

/// Co zrobiło odświeżenie.
public enum SyncKind: String, Sendable {
    case full
    case incremental
    case upToDate
}

/// Postęp pobrania: rekordy i — gdy program podał `Content-Length` — ułamek bajtów.
public struct SyncProgress: Equatable, Sendable {
    public let records: Int
    public let bytes: Int64
    public let totalBytes: Int64?

    public init(records: Int, bytes: Int64, totalBytes: Int64?) {
        self.records = records
        self.bytes = bytes
        self.totalBytes = totalBytes
    }

    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, max(0, Double(bytes) / Double(totalBytes)))
    }
}

/// Wynik pobrania danych z programu.
public enum SyncOutcome: Equatable, Sendable {
    /// `unversioned` — program bez wersji rekordów: tryb zgodności 1.x, zmiany i usunięcia zablokowane (FR-SYN2-09).
    case done(kind: SyncKind, merge: MergeResult, records: Int, at: Date, unversioned: Bool)
    /// Pobranie nie doszło do skutku; zapisane paczki zostają, nic nie zostało uznane za usunięte w programie.
    case failed(ApiFailure)

    public var succeeded: Bool {
        if case .done = self { return true }
        return false
    }
}

/// Pobranie danych z programu (contracts/android/program-2.0-integration.md §3, mode-and-sync.md §2; `ProgramSync.kt`):
///
/// 1. `GET /system/info` — możliwości i stempel danych (zmiana `updatedSince`/`horseStatusInjured` wymusza pełne pobranie);
/// 2. plan: dane aktualne (stempel bez zmian i pusta kolejka) / zmiany (`updatedSince`) / pełne (brak możliwości, wymuszenie,
///    w tle raz na dobę);
/// 3. `GET /export?scope=full[&updatedSince=…]` do pliku z postępem, uzgadnianie paczkami po 500 rekordów — każda paczka w osobnej
///    transakcji ze świeżymi metadanymi (zmiana zrobiona w trakcie pobierania nigdy nie jest nadpisana);
/// 4. ocena nieobecności (pełne) albo usunięcia z `trashed[]`/`purged[]` (zmiany) — dopiero po przeczytaniu całości;
/// 5. stan (punkt, stempel, chwila pełnego) zapisany dopiero po udanym pobraniu — przerwane pobranie niczego nie przesuwa.
///
/// Program bez listy możliwości (1.5.0–1.6.x) dostaje zawsze pełne pobranie.
public final class SyncService: Sendable {
    public static let batchSize = 500

    private let client: ApiClient
    private let store: RecordStore
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let onRemoved: @Sendable ([RecordRef]) async -> Void
    private let onCapabilitiesChange: @Sendable (CapabilitiesChange) -> Void
    private let gate = SyncGate()

    public init(
        client: ApiClient, store: RecordStore, now: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in },
        onRemoved: @escaping @Sendable ([RecordRef]) async -> Void = { _ in },
        onCapabilitiesChange: @escaping @Sendable (CapabilitiesChange) -> Void = { _ in }
    ) {
        self.client = client
        self.store = store
        self.now = now
        self.log = log
        self.onRemoved = onRemoved
        self.onCapabilitiesChange = onCapabilitiesChange
    }

    // MARK: Możliwości

    /// Zapamiętuje możliwości z `system/info`; zmiana `updatedSince` albo `horseStatusInjured` ustawia wymuszenie pełnego pobrania.
    @discardableResult
    public func record(_ info: ProgramInfo) async throws -> CapabilitiesChange {
        let change = try await store.writeQuietly { access in
            let before = ProgramCapabilities(serialized: try access.meta(SyncMetaKey.capabilities))
            let after = info.programCapabilities
            let change = CapabilitiesChange(before: before, after: after)
            try access.setMeta(SyncMetaKey.programVersion, info.appVersion)
            if change.changed {
                try access.setMeta(SyncMetaKey.capabilities, after.serialized.isEmpty ? nil : after.serialized)
                if change.forcesFullSync { try access.setMeta(SyncMetaKey.forceFull, "true") }
            }
            return change
        }
        // Zmiana możliwości (np. `push` pojawiło się albo zniknęło) trafia do rejestratora push (spec 003, FR-002, FR-011).
        if change.changed { onCapabilitiesChange(change) }
        return change
    }

    public func capabilities() async -> ProgramCapabilities {
        ProgramCapabilities(serialized: try? await store.meta(SyncMetaKey.capabilities))
    }

    // MARK: Odświeżenie

    /// Jedno odświeżenie naraz — kolejne wywołanie czeka na trwające i zwraca jego wynik (gest „Odśwież” w trakcie odświeżania).
    /// - Parameter background: praca w tle — raz na dobę pełne pobranie dla bezpieczeństwa.
    public func refresh(background: Bool = false, onProgress: @escaping @Sendable (SyncProgress) -> Void = { _ in }) async -> SyncOutcome {
        await gate.run { await self.run(background: background, onProgress: onProgress) }
    }

    private func run(background: Bool, onProgress: @escaping @Sendable (SyncProgress) -> Void) async -> SyncOutcome {
        let info: ProgramInfo
        switch await client.systemInfo() {
        case let .success(value): info = value
        case let .failure(failure): return .failed(failure)
        }
        guard let change = try? await record(info) else { return .failed(.badResponse) }
        let known = change.after
        let stamp = known.dataStamp ? info.dataStamp : nil
        let state = (try? await store.read { try $0.syncMetaState() }) ?? SyncMetaState()
        let queueEmpty = ((try? await store.read { try $0.operations() }) ?? []).allSatisfy { !$0.state.isUnsent }
        switch RefreshPlan.plan(capabilities: known, stamp: stamp, state: state, background: background, queueEmpty: queueEmpty, now: now()) {
        case .upToDate:
            log("odświeżanie: dane aktualne (stempel bez zmian)")
            try? await store.writeQuietly { try $0.setMeta(SyncMetaKey.lastSyncAt, RefreshPlan.formatInstant(self.now())) }
            return .done(kind: .upToDate, merge: MergeResult(), records: 0, at: now(), unversioned: false)
        case let .incremental(since):
            if let outcome = await download(since: since, known: known, stamp: stamp, onProgress: onProgress) { return outcome }
            log("odświeżanie: program odrzucił punkt zmian (400) — jedno pełne pobranie")
            return await download(since: nil, known: known, stamp: stamp, onProgress: onProgress) ?? .failed(.badResponse)
        case .full:
            return await download(since: nil, known: known, stamp: stamp, onProgress: onProgress) ?? .failed(.badResponse)
        }
    }

    /// Jedno pobranie; dla planu przyrostowego `400` kasuje punkt i zwraca `nil` (wołający robi jedno pełne pobranie).
    private func download(since: String?, known: ProgramCapabilities, stamp: String?, onProgress: @escaping @Sendable (SyncProgress) -> Void) async -> SyncOutcome? {
        var path = "export?scope=full"
        if let since { path += "&updatedSince=" + MatchSpec.encode(since) }
        let request = ApiRequest(.get, path, downloadToFile: true)
        let response: ApiResponse
        switch await client.execute(request, progress: { bytes, total in onProgress(SyncProgress(records: 0, bytes: bytes, totalBytes: total)) }) {
        case let .success(value):
            response = value
        case let .failure(.validationFailed(problem)):
            guard since != nil else { return .failed(.validationFailed(problem)) }
            try? await store.writeQuietly { try $0.setMeta(SyncMetaKey.nextUpdatedSince, nil) }
            return nil
        case let .failure(failure):
            return .failed(failure)
        }
        defer { if let file = response.file { try? FileManager.default.removeItem(at: file) } }
        let data: Data
        if let file = response.file {
            guard let read = try? Data(contentsOf: file, options: .mappedIfSafe) else { return .failed(.badResponse) }
            data = read
        } else {
            data = response.body
        }
        let document: ExportDocument
        do {
            // Pobranie z programu: nieczytelna trasa nagrania nie psuje odświeżania — nagranie wchodzi bez niej (jak `ExportCursor` Androida).
            document = try ExportDocument.parse(data, lenientTracks: true)
        } catch {
            return .failed(.badResponse)
        }
        let incremental = RefreshPlan.isIncremental(requested: since != nil, header: document.header)
        let total = Int64(data.count)
        do {
            let applier = ExportApplier(store: store)
            try await applier.begin()
            var merge = MergeResult()
            var done = 0
            for start in stride(from: 0, to: document.records.count, by: Self.batchSize) {
                let batch = Array(document.records[start..<min(start + Self.batchSize, document.records.count)])
                merge = merge + (try await applier.merge(batch))
                done += batch.count
                onProgress(SyncProgress(records: done, bytes: total, totalBytes: total))
            }
            // Eksport bez jazd (program 2.x, `/api/v1`) nie mówi nic o nagraniach, profilach i ustawieniach jazd — ich nieobecność nie usuwa.
            let serverHasRides = known.trainingRecordings && document.header.carriesRides
            let tail = incremental
                ? try await applier.applyRemovals(document.removals.map { RecordRef(type: $0.type, id: $0.id) })
                : try await applier.finish(serverHasRides: serverHasRides)
            merge = merge + tail
            if !document.unknownRemovalTypes.isEmpty { log("odświeżanie: pominięto usunięcia nieznanych typów \(Set(document.unknownRemovalTypes).sorted())") }
            if !tail.removed.isEmpty { await onRemoved(tail.removed) }
            let unversioned = document.records.contains { $0.record.version <= 0 }
            let kind: SyncKind = incremental ? .incremental : .full
            // Pobranie przyrostowe z jazdami: lista nagrań idzie PRZED zapisem stempla i punktu — proces zabity w trakcie stron nie
            // zostawia stempla, który uznałby dane za aktualne (`ProgramSync.download` Androida).
            var pulled: RecordingsPull.Outcome?
            if kind == .incremental, known.trainingRecordings {
                let pull = await RecordingsPull(client: client, store: store, now: now, log: log, onRemoved: onRemoved).run()
                pulled = pull.outcome
                merge = merge + pull.merge
            }
            let moment = now()
            if pulled == .failed {
                // Błąd listy: punkt eksportu się nie przesuwa (następne odświeżenie czyta te same zmiany ponownie — idempotentnie),
                // a stempel jest zapominany.
                try await store.writeQuietly { try $0.setMeta(SyncMetaKey.dataStamp, nil) }
            } else {
                let point = known.updatedSince ? RefreshPlan.nextPoint(header: document.header) : nil
                // Pełny eksport 1.6 niesie komplet nagrań z trasami: od jego punktu lista nagrań czyta już tylko zmiany. Program bez
                // jazd — bez punktu.
                let ridesRead = known.trainingRecordings && document.header.carriesRides
                let recordingsPoint = ridesRead
                    ? RefreshPlan.nextPoint(header: document.header) ?? RefreshPlan.formatInstant(moment.addingTimeInterval(-RefreshPlan.recordingsFallbackMargin))
                    : nil
                let needsFull = pulled == .needsFull
                try await store.writeQuietly { access in
                    try access.setMeta(SyncMetaKey.dataStamp, stamp)
                    try access.setMeta(SyncMetaKey.nextUpdatedSince, point)
                    try access.setMeta(SyncMetaKey.lastSyncAt, RefreshPlan.formatInstant(moment))
                    try access.setMeta(SyncMetaKey.unversioned, unversioned ? "true" : nil)
                    if kind == .full {
                        try access.setMeta(SyncMetaKey.lastFullAt, RefreshPlan.formatInstant(moment))
                        try access.setMeta(SyncMetaKey.forceFull, nil)
                        try access.setMeta(SyncMetaKey.trainingRecordingsSince, recordingsPoint)
                    }
                    if needsFull { try access.setMeta(SyncMetaKey.forceFull, "true") }
                }
                if pulled == .done {
                    // Zmiana samego profilu konia ani ustawień jazd nie wchodzi do zmian od punktu (decyzje A4, D7) — czytane osobno.
                    let refresh = RideSettingsRefresh(client: client, store: store, now: now, log: log)
                    if await !refresh.run() {
                        try await store.writeQuietly { try $0.setMeta(SyncMetaKey.forceFull, "true") }
                    }
                }
            }
            log("odświeżanie: \(kind.rawValue), rekordów \(document.records.count), usunięto \(merge.removed.count)")
            return .done(kind: kind, merge: merge, records: document.records.count, at: moment, unversioned: unversioned)
        } catch {
            return .failed(.badResponse)
        }
    }

    // MARK: Sprawdzenie połączenia

    /// „Odśwież” / sprawdzanie samoczynne: zwalnia wstrzymania czasowe (nie klucza ani certyfikatu) i pyta `GET /system/info`.
    public func checkConnection() async -> Bool {
        try? await store.writeQuietly { access in
            for address in try access.addresses() where address.hold.reason == .rateLimited || address.hold.reason == .addressBlocked {
                try access.setHold(address.id, .active)
            }
        }
        guard case let .success(info) = await client.systemInfo() else { return false }
        _ = try? await record(info)
        return true
    }
}

/// Zapis wyników pobrania do magazynu (`SyncMerger` z Androida): decyzje z `HorselyCore.SyncMerger`, metadane czytane świeżo
/// w transakcji każdej paczki.
struct ExportApplier: Sendable {
    let store: RecordStore
    private let seen = SeenRecords()

    init(store: RecordStore) {
        self.store = store
    }

    /// Usuwa przewidywane skutki reguł (`Projected`) — liczone są od nowa po pobraniu.
    func begin() async throws {
        try await store.write { access in
            if try !access.withState(.projected).isEmpty { try access.deleteState(.projected) }
        }
    }

    func merge(_ batch: [ExportedRecord]) async throws -> MergeResult {
        guard !batch.isEmpty else { return MergeResult() }
        await seen.add(batch.map { RecordRef(type: $0.record.recordType, id: $0.record.id) })
        return try await store.write { access in
            let live = try access.liveRecords()
            var fresh: [RecordType: [String: RecordMeta]] = [:]
            for (type, group) in Dictionary(grouping: batch, by: { $0.record.recordType }) {
                fresh[type] = try access.metas(type, ids: group.map(\.record.id))
            }
            var result = MergeResult()
            var writes: [StoredRecord] = []
            var tracks: [StoredTrack] = []
            // Wersje tras w telefonie czytane tylko wtedy, gdy paczka niesie trasy (eksport 1.6) — bez bajtów punktów.
            let localTracks = batch.contains { $0.track != nil } ? try access.trackVersions() : [:]
            for exported in batch {
                let record = exported.record
                let local = fresh[record.recordType]?[record.id]
                let decision = SyncMerger.incoming(version: record.version, local: local, hasOperation: live.contains(RecordRef(type: record.recordType, id: record.id)))
                switch decision {
                case .insert:
                    writes.append(try StoredRecord.of(record, syncState: .synced, dateKey: exported.dateKey))
                    result.inserted += 1
                case .replace:
                    writes.append(try StoredRecord.of(record, syncState: .synced, dateKey: exported.dateKey))
                    result.replaced += 1
                case .unchanged:
                    result.unchanged += 1
                case .keepPending:
                    result.keptPending += 1
                }
                // Trasa nagrania z pliku 1.6 idzie razem z rekordem; przy rekordzie bez zmian uzupełnia brakującą albo starszą trasę
                // (nagranie z listy leży bez trasy), aktualnej nie rusza.
                if let track = exported.track, SyncMerger.storesTrack(decision, localTrackVersion: localTracks[record.id], recordVersion: record.version) {
                    tracks.append(track)
                }
            }
            if !writes.isEmpty { try access.upsert(writes) }
            for track in tracks { try access.putTrack(track) }
            return result
        }
    }

    /// Wpisy `deleted[]` listy nagrań (`SyncMerger.applyRecordingDeletions` Androida): trwale usunięte jak rekord nieobecny (rekord
    /// i trasa znikają), kosz programu — wysłane nagranie zostaje ukryte (`deletedAt`) razem z trasą, niewysłane jak nieobecne.
    /// Nagrania obecne w `items` tej samej listy są pomijane. Wszystko w jednej transakcji.
    func applyRecordingDeletions(_ entries: [RecordingRemovalEntry]) async throws -> MergeResult {
        guard !entries.isEmpty else { return MergeResult() }
        let present = await seen.all()
        return try await store.write { access in
            let live = try access.liveRecords()
            var result = MergeResult()
            var handled = Set<String>()
            for entry in entries where handled.insert(entry.id).inserted {
                let ref = RecordRef(type: .trainingRecording, id: entry.id)
                guard !present.contains(ref), var row = try access.get(.trainingRecording, id: entry.id) else { continue }
                let meta = RecordMeta(version: row.version, syncState: row.syncState, baseVersion: row.baseVersion, deleted: row.isDeleted)
                switch SyncMerger.recordingDeletion(purged: entry.purged, local: meta, hasOperation: live.contains(ref)) {
                case .trash:
                    row.deletedAt = entry.at
                    row.deletionBatchId = entry.id
                    try access.upsert([row])
                case let .absent(decision):
                    try Self.apply(decision, ref, access: access, result: &result)
                case .none:
                    break
                }
            }
            return result
        }
    }

    /// Ocena nieobecności po pełnym przeczytaniu eksportu. `serverHasRides` — eksport niesie jazdy; bez tego nagrania, profile i ustawienia
    /// jazd nie są oceniane (decyzja A6).
    func finish(serverHasRides: Bool = false) async throws -> MergeResult {
        let present = await seen.all()
        return try await store.write { access in
            let live = try access.liveRecords()
            var result = MergeResult()
            for type in RecordType.allCases where serverHasRides || !RecordType.addedIn30.contains(type) {
                for (id, meta) in try access.metas(type) where !present.contains(RecordRef(type: type, id: id)) {
                    try Self.absent(RecordRef(type: type, id: id), meta: meta, live: live, access: access, result: &result)
                }
            }
            return result
        }
    }

    /// Eksport przyrostowy: rekordy z `trashed[]`/`purged[]` przechodzą tę samą tabelę co nieobecne w pełnym eksporcie. Rekord,
    /// który w tym samym eksporcie wrócił w `data` (przywrócony z kosza), nie jest usuwany.
    func applyRemovals(_ refs: [RecordRef]) async throws -> MergeResult {
        guard !refs.isEmpty else { return MergeResult() }
        let present = await seen.all()
        let wanted = Array(Set(refs.filter { !present.contains($0) }))
        return try await store.write { access in
            let live = try access.liveRecords()
            var result = MergeResult()
            for (type, group) in Dictionary(grouping: wanted, by: \.type) {
                let metas = try access.metas(type, ids: group.map(\.id))
                for ref in group {
                    guard let meta = metas[ref.id] else { continue }
                    try Self.absent(ref, meta: meta, live: live, access: access, result: &result)
                }
            }
            return result
        }
    }

    private static func absent(_ ref: RecordRef, meta: RecordMeta, live: Set<RecordRef>, access: RecordAccess, result: inout MergeResult) throws {
        try apply(SyncMerger.absent(local: meta, hasOperation: live.contains(ref), type: ref.type), ref, access: access, result: &result)
    }

    private static func apply(_ decision: SyncMerger.Absent, _ ref: RecordRef, access: RecordAccess, result: inout MergeResult) throws {
        switch decision {
        case .remove:
            try access.deleteHard(ref.type, id: ref.id)
            result.removed.append(ref)
        case .editDeleteConflict:
            result.editDeleteConflicts.append(ref)
        case .keep:
            break
        }
    }
}

/// Pobranie przyrostowe nagrań jazd (`RecordingsPull.kt` Androida): eksport przyrostowy nie niesie nowych kolekcji, więc nagrania
/// zmienione od ostatniego pobrania idą osobnym `GET training-recordings?updatedSince=<punkt>&page=N&pageSize=200` — strona po
/// stronie do końca. Nagranie wchodzi przez te same zasady co z eksportu (`ExportApplier`), **bez trasy** — dopobiera ją
/// `TrackFetcher`. Wpisy `deleted[]` (w całości na każdej stronie; brane z pierwszej) idą przez `applyRecordingDeletions`.
///
/// Punkt następnego pobrania to `nextUpdatedSince` z **pierwszej** strony: zmiana, która pojawiła się w czasie stronicowania, będzie
/// przeczytana drugi raz, a nie zgubiona. Punkt zapisuje się dopiero po udanym przeczytaniu wszystkiego.
struct RecordingsPull: Sendable {
    enum Outcome: Equatable, Sendable {
        /// Wszystkie strony przeczytane, zmiany i usunięcia zastosowane, punkt zapisany.
        case done
        /// Sieć albo odpowiedź zawiodły — zapisane strony zostają, punkt się nie przesuwa.
        case failed
        /// Brak punktu albo nagranie treningu, którego telefon nie zna — następne pobranie musi być pełne.
        case needsFull
    }

    /// Największa strona listy nagrań (`pageSize` ≤ 200).
    static let pageSize = 200
    /// Bezpiecznik pętli stron (200 × 100 nagrań).
    static let maxPages = 100
    /// Gdy program nie poda punktu: chwila odczytu cofnięta o 5 minut (nagrania przeczytane drugi raz są bez zmian).
    static let fallbackMargin: TimeInterval = 300

    let client: ApiClient
    let store: RecordStore
    let now: @Sendable () -> Date
    let log: @Sendable (String) -> Void
    let onRemoved: @Sendable ([RecordRef]) async -> Void

    func run() async -> (outcome: Outcome, merge: MergeResult) {
        guard let since = (try? await store.meta(SyncMetaKey.trainingRecordingsSince)) ?? nil else { return (.needsFull, MergeResult()) }
        let applier = ExportApplier(store: store)
        var merge = MergeResult()
        var page = 1
        var read = 0
        var firstNext: String?
        var deleted: [RecordingRemovalEntry] = []
        var unknownTrainings = 0
        do {
            while true {
                let path = "training-recordings?updatedSince=\(MatchSpec.encode(since))&page=\(page)&pageSize=\(Self.pageSize)"
                let response: ApiResponse
                switch await client.get(path) {
                case let .success(value): response = value
                case let .failure(failure):
                    // Do dziennika tylko rodzaj błędu — bez adresu i treści (nazwy, współrzędne).
                    log("odświeżanie: nie pobrano nagrań jazd (\(Self.kind(failure))) — kolejne pobranie od tego samego punktu")
                    return (.failed, merge)
                }
                guard let json = response.scaledJSON, let items = json["items"]?.arrayValue else { return unreadable(merge) }
                if page == 1 {
                    firstNext = json["nextUpdatedSince"]?.stringValue
                    for entry in json["deleted"]?.arrayValue ?? [] {
                        guard let id = entry["recordingId"]?.stringValue, let text = entry["deletedAt"]?.stringValue,
                              let at = InstantText.parse(text) else { return unreadable(merge) }
                        deleted.append(RecordingRemovalEntry(id: id, purged: entry["purged"] == .bool(true), at: InstantText.localDateTime(at)))
                    }
                }
                let ids = items.compactMap { $0["trainingId"]?.stringValue }
                let trainings = try await store.read { access in
                    var found: [String: LocalTraining] = [:]
                    for id in Set(ids) {
                        // Koń i data nagrania pochodzą z treningu; trening dochodzi eksportem przyrostowym tuż przed tym pobraniem.
                        if let row = try access.get(.training, id: id), !row.isDeleted, let training = try row.record(as: LocalTraining.self) {
                            found[id] = training
                        }
                    }
                    return found
                }
                var batch: [ExportedRecord] = []
                for item in items {
                    guard case var .object(fields) = item, let trainingId = fields["trainingId"]?.stringValue else { return unreadable(merge) }
                    guard let training = trainings[trainingId] else {
                        unknownTrainings += 1
                        continue
                    }
                    // Lista nie niesie punktów; gdyby niosła — trasa i tak idzie przez `TrackFetcher` (kontrola całości gzip).
                    fields.removeValue(forKey: "trackData")
                    guard let local = ApiRecordMapping.decodeRecording(.object(fields), horseId: training.horseId, trainingDate: training.trainingDate) else {
                        return unreadable(merge)
                    }
                    batch.append(ExportedRecord(record: local, dateKey: local.dateKey))
                }
                merge = merge + (try await applier.merge(batch))
                read += items.count
                let total = json["totalCount"]?.intValue ?? read
                if items.count < Self.pageSize || read >= total || page >= Self.maxPages { break }
                page += 1
            }
            let tail = try await applier.applyRecordingDeletions(deleted)
            merge = merge + tail
            if !tail.removed.isEmpty { await onRemoved(tail.removed) }
            if unknownTrainings > 0 {
                log("odświeżanie: \(unknownTrainings) nagrań jazd dotyczy treningów, których telefon nie ma — następne pobranie będzie pełne")
                return (.needsFull, merge)
            }
            let point = firstNext ?? RefreshPlan.formatInstant(now().addingTimeInterval(-Self.fallbackMargin))
            try await store.writeQuietly { try $0.setMeta(SyncMetaKey.trainingRecordingsSince, point) }
            return (.done, merge)
        } catch {
            log("odświeżanie: nie zapisano nagrań jazd — kolejne pobranie od tego samego punktu")
            return (.failed, merge)
        }
    }

    private func unreadable(_ merge: MergeResult) -> (outcome: Outcome, merge: MergeResult) {
        log("odświeżanie: nieczytelna lista nagrań jazd — kolejne pobranie od tego samego punktu")
        return (.failed, merge)
    }

    /// Nazwa rodzaju błędu bez skojarzonych wartości (te mogą nieść adres albo treść odpowiedzi).
    private static func kind(_ failure: ApiFailure) -> String {
        String(describing: failure).prefix { $0 != "(" }.description
    }
}

/// Rekordy widziane w bieżącym pobraniu.
actor SeenRecords {
    private var refs = Set<RecordRef>()

    func add(_ items: [RecordRef]) {
        refs.formUnion(items)
    }

    func all() -> Set<RecordRef> { refs }
}

/// Jedno odświeżenie naraz: kolejne wywołania dołączają do trwającego.
actor SyncGate {
    private var running: Task<SyncOutcome, Never>?

    func run(_ work: @escaping @Sendable () async -> SyncOutcome) async -> SyncOutcome {
        if let running { return await running.value }
        let task = Task { await work() }
        running = task
        let result = await task.value
        running = nil
        return result
    }
}
