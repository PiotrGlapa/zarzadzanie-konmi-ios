import Foundation
import HorselyCore

/// Zapis w magazynie po udanej wysyłce (`RecordReconciler.kt`): rekord dostaje odpowiedź programu (wersję) i stan `Synced`,
/// nowy rekord — `id` nadane przez program (telefon używał własnego UUID). Gdy rekord ma w kolejce kolejne niewysłane operacje,
/// zostaje `Pending` z lokalną treścią, a one dostają nową wersję bazową. Każda metoda — jedna transakcja.
struct RecordReconciler: Sendable {
    let store: RecordStore

    /// Po `POST`: `serverId` z odpowiedzi, `response` — rekord z programu (`nil`, gdy ustalono tylko `id`).
    func created(_ op: OutboxOperation, response: JSONValue?, serverId: String) async throws {
        guard let type = op.recordType, let localId = op.recordId else { return }
        try await store.write { access in
            let others = try Self.unsent(access, except: op, type: type, id: localId)
            let row = try access.get(type, id: localId)
            let server = response.flatMap { ApiRecordMapping.record(type, from: $0, parentId: RecordPaths.parentId(type, payload: op.payload)) }
            let version = server?.version ?? row?.version ?? 1
            if serverId != localId { try Self.remap(access, sentId: op.id, type: type, from: localId, to: serverId, version: version) }
            if type == .attachment, serverId != localId { try access.remapFiles(from: localId, to: serverId) }
            if let row {
                if serverId != localId { try access.deleteHard(type, id: localId) }
                try access.upsert([try Self.settled(row, server: server, id: serverId, version: version, final: others.isEmpty)])
            }
            try Self.rebase(access, others, id: serverId, version: version)
        }
    }

    /// Po `PUT` nagrania jazdy: rekord z odpowiedzi (koń i data z treningu). Serwer nadaje `id` nagrania, więc nowe nagranie zmienia
    /// `id` — razem z nim przenosi się trasa (usunięcie wiersza kasuje trasę starego `id`). Dalsze niewysłane zmiany nagrania zostają
    /// `Pending` z nową wersją bazową.
    func recordingPut(_ op: OutboxOperation, response: JSONValue?) async throws {
        guard let localId = op.recordId else { return }
        try await store.write { access in
            let others = try Self.unsent(access, except: op, type: .trainingRecording, id: localId)
            let row = try access.get(.trainingRecording, id: localId)
            let ownTraining = (try? row?.record(as: LocalTrainingRecording.self))?.recording.trainingId
            let trainingId = RecordPaths.parentId(.trainingRecording, payload: op.payload) ?? ownTraining
            let server = try response.flatMap { try Self.recording(access, from: $0.withoutTrack(), trainingId: trainingId) }
            let serverId = server?.id ?? localId
            let version = server?.version ?? ((op.baseVersion ?? 0) + 1)
            let track = try access.track(recordingId: localId)
            if serverId != localId { try Self.remap(access, sentId: op.id, type: .trainingRecording, from: localId, to: serverId, version: version) }
            if let row {
                if serverId != localId { try access.deleteHard(.trainingRecording, id: localId) }
                try access.upsert([try Self.settled(row, server: server, id: serverId, version: version, final: others.isEmpty)])
            }
            if var track {
                track.recordingId = serverId
                track.version = version
                try access.putTrack(track)
            }
            try Self.rebase(access, others, id: serverId, version: version)
        }
    }

    /// Nagranie z odpowiedzi serwera jako rekord magazynu (`recordingFrom` Androida). `RecordingDto` nie niesie konia ani daty treningu,
    /// więc pochodzą z treningu `trainingId`, a gdy go nie ma — z lokalnego wiersza nagrania o tym samym `id`. `nil`, gdy treść nie jest
    /// nagraniem albo nie da się ustalić konia i daty.
    static func recording(_ access: RecordAccess, from json: JSONValue, trainingId: String?) throws -> LocalTrainingRecording? {
        if let trainingId, let training = try access.get(.training, id: trainingId)?.record(as: LocalTraining.self) {
            return ApiRecordMapping.decodeRecording(json, horseId: training.horseId, trainingDate: training.trainingDate)
        }
        guard let id = json["id"]?.stringValue, let own = try access.get(.trainingRecording, id: id)?.record(as: LocalTrainingRecording.self) else { return nil }
        return ApiRecordMapping.decodeRecording(json, horseId: own.horseId, trainingDate: own.trainingDate)
    }

    /// Klucz w `local_meta`: `id` treningu albo nagrania nadane w telefonie → `id` nadane przez program po wysyłce.
    static let idMapPrefix = "idmap:"

    /// Aktualne `id` rekordu zapisanego w telefonie pod `id`: po wysyłce treningu albo nagrania program nadaje własne `id`, a wiersz
    /// zmienia klucz. Zwraca `id`, gdy go nie zmieniono; łańcuch przepięć (krótki, najwyżej 4) jest przechodzony do końca.
    static func currentId(_ access: RecordAccess, _ id: String) throws -> String {
        var current = id
        for _ in 0 ..< 4 {
            guard let next = try access.meta(idMapPrefix + current) else { return current }
            current = next
        }
        return current
    }

    /// Po `PUT` albo akcji na terminie: rekord z odpowiedzi programu. Parametry jazd to część zasobu konia (`PUT horses/{id}`), więc
    /// odpowiedź niesie też konia z jego nową wersją — dostaje ją wiersz konia (`settleHorse`).
    func updated(_ op: OutboxOperation, response: JSONValue?) async throws {
        guard let type = op.recordType, let id = op.recordId else { return }
        try await store.write { access in
            let others = try Self.unsent(access, except: op, type: type, id: id)
            let server = response.flatMap { ApiRecordMapping.record(type, from: $0, parentId: RecordPaths.parentId(type, payload: op.payload)) }
            // Odpowiedź bez rekordu: program zwiększa wersję o jeden przy każdej zmianie; pełne pobranie poprawi resztę.
            let version = server?.version ?? ((op.baseVersion ?? 0) + 1)
            if let row = try access.get(type, id: id), !row.isDeleted {
                try access.upsert([try Self.settled(row, server: server, id: id, version: version, final: others.isEmpty)])
            }
            try Self.rebase(access, others, id: id, version: version)
            if type == .horseRideProfile { try Self.settleHorse(access, op, response: response, id: id, version: version) }
        }
    }

    /// Wiersz konia po wysłanych parametrach jazd: odpowiedź programu daje jego aktualną wersję i treść; gdy w kolejce czekają dalsze
    /// zmiany konia, wiersz zostaje `Pending` z lokalną treścią i nową wersją bazową.
    private static func settleHorse(_ access: RecordAccess, _ op: OutboxOperation, response: JSONValue?, id: String, version: Int) throws {
        guard let row = try access.get(.horse, id: id), !row.isDeleted else { return }
        let server = response.flatMap { ApiRecordMapping.record(.horse, from: $0) }
        let pending = try access.operations().contains { $0.id != op.id && $0.recordType == .horse && $0.recordId == id && $0.state.isUnsent }
        try access.upsert([try settled(row, server: server, id: id, version: server?.version ?? version, final: !pending)])
    }

    /// `409` na zapisie parametrów jazd: koń z odpowiedzi programu zastępuje wiersz konia, o ile ten nie ma własnych niewysłanych zmian —
    /// dzięki temu ponowiona wysyłka składa treść konia z tego, co ma program.
    func horseRefreshed(_ horseId: String, current: JSONValue?) async throws {
        guard let current else { return }
        try await store.write { access in
            guard let server = ApiRecordMapping.record(.horse, from: current),
                  let row = try access.get(.horse, id: horseId), !row.isDeleted, row.syncState == .synced, row.version != server.version else { return }
            try access.upsert([try StoredRecord.of(server, syncState: .synced, dateKey: row.dateKey ?? server.dateKey)])
        }
    }

    /// Po `DELETE`: lokalnie rekordu już nie ma; porządkujemy ewentualny wiersz `Synced`.
    func deleted(_ op: OutboxOperation) async throws {
        guard let type = op.recordType, let id = op.recordId else { return }
        try await store.write { access in
            if let row = try access.get(type, id: id), !row.isDeleted, row.syncState == .synced { try access.deleteHard(type, id: id) }
        }
    }

    /// Zmienia `id` rekordu `from` na `to` w niewysłanych wierszach i operacjach.
    static func remap(_ access: RecordAccess, sentId: String?, type: RecordType, from: String, to: String, version: Int?) throws {
        // Trening i nagranie dostają `id` od programu — ekran, który zapisał je pod starym `id`, odnajduje nowe przez `currentId`.
        if type == .training || type == .trainingRecording { try access.setMeta(idMapPrefix + from, to) }
        let rows = try access.withState(.pending) + access.withState(.projected) + access.withState(.conflict)
        var rewritten: [StoredRecord] = []
        for row in rows where !(row.type == type && row.id == from) && row.body.contains(from) {
            let record = try RecordCodec.decode(row.type, from: row.body.replacingOccurrences(of: from, with: to))
            rewritten.append(try StoredRecord.of(record, syncState: row.syncState, baseVersion: row.baseVersion, dateKey: row.dateKey, deletedAt: row.deletedAt, deletionBatchId: row.deletionBatchId))
        }
        // Profil jazd ma `id` konia: pod nowym `id` powstaje nowy wiersz, więc stary trzeba usunąć.
        for row in rows where row.type != type && row.id == from { try access.deleteHard(row.type, id: row.id) }
        if !rewritten.isEmpty { try access.upsert(rewritten) }
        for operation in try access.operations() where operation.id != sentId && operation.state.isUnsent {
            guard operation.payload.containsString(from) || operation.recordId == from else { continue }
            try access.updateOperation(operation.id, expected: Set(OutboxState.allCases)) { current in
                var next = current
                let same = current.recordId == from
                next.payload = current.payload.replacingValues(from, with: to)
                if same {
                    next.recordId = to
                    if current.kind.isChange || current.kind.isRecordingPut { next.baseVersion = version }
                }
                return next
            }
        }
    }

    /// Niewysłane operacje tego samego zasobu programu: rekordu albo — dla konia i jego parametrów jazd — obu (wspólna wersja).
    private static func unsent(_ access: RecordAccess, except op: OutboxOperation, type: RecordType, id: String) throws -> [OutboxOperation] {
        try access.operations().filter { $0.id != op.id && $0.recordId == id && $0.recordType?.isSameResource(as: type) == true && $0.state.isUnsent }
    }

    /// Wiersz po wysyłce: z odpowiedzi programu (`Synced`), z lokalną treścią i wersją programu (`Synced`, gdy odpowiedzi nie ma)
    /// albo — gdy czekają dalsze zmiany — z lokalną treścią jako `Pending` z nową wersją bazową.
    private static func settled(_ row: StoredRecord, server: (any LocalRecord)?, id: String, version: Int, final: Bool) throws -> StoredRecord {
        if final, let server { return try StoredRecord.of(server, syncState: .synced, dateKey: row.dateKey ?? server.dateKey) }
        let body = row.id == id ? row.body : row.body.replacingOccurrences(of: row.id, with: id)
        let decoded = try RecordCodec.decode(row.type, from: body)
        let record = decoded.withAudit(version: version, updatedAt: decoded.updatedAt)
        return final
            ? try StoredRecord.of(record, syncState: .synced, dateKey: row.dateKey)
            : try StoredRecord.of(record, syncState: .pending, baseVersion: version, dateKey: row.dateKey)
    }

    /// Operacje czekające za wysłaną dostają wersję bazową z odpowiedzi programu.
    private static func rebase(_ access: RecordAccess, _ others: [OutboxOperation], id: String, version: Int) throws {
        for operation in others {
            try access.updateOperation(operation.id, expected: Set(OutboxState.allCases)) { current in
                var next = current
                next.recordId = id
                if current.kind.isChange || current.kind.isRecordingPut { next.baseVersion = version }
                return next
            }
        }
    }
}

/// Wynik rozpoznania konfliktu przy wysyłce zmiany.
enum Detection: Sendable {
    /// Prawdziwy konflikt — do zapisania i rozstrzygnięcia.
    case found(Conflict)
    /// Program ma już dokładnie moją treść (powtórzona wysyłka po zerwaniu) — operacja wysłana.
    case sameAsMine(JSONValue)
    /// Nie udało się ustalić — operacja czeka na kolejną próbę.
    case failed(ApiFailure)
}

/// Rozpoznanie konfliktów (research R6, contracts/android/mode-and-sync.md §3; `ConflictDetector.kt`):
/// `409` na `PUT` → zmiana–zmiana; `404` na `PUT` → zmiana–usunięcie (z partią kosza, gdy rekord tam jest); przed `DELETE`
/// wersja w programie wyższa niż bazowa → usunięcie–zmiana.
struct ConflictDetector: Sendable {
    let client: ApiClient
    let store: RecordStore
    let now: @Sendable () -> Date
    let newId: @Sendable () -> String


    func editEdit(_ op: OutboxOperation, current: JSONValue?) async -> Detection {
        var theirs = current?.recordWithoutTrack(op)
        if theirs == nil || theirs == .null {
            switch await fetch(op) {
            case let .record(json): theirs = json
            case .gone: return await editDelete(op)
            case let .failed(failure): return .failed(failure)
            }
        }
        guard let theirs, let type = op.recordType, let recordId = op.recordId else { return .failed(.badResponse) }
        if await matchesPayload(op, theirs: theirs) { return .sameAsMine(theirs) }
        let record = await decode(op, theirs)
        return .found(Conflict(
            id: newId(), operationId: op.id, recordType: type, recordId: recordId, kind: .editEdit, mine: await mine(op),
            theirs: record.flatMap { try? RecordCodec.encodeString($0) }, theirsVersion: record?.version ?? theirs["version"]?.intValue, detectedAt: now()
        ))
    }

    func editDelete(_ op: OutboxOperation) async -> Detection {
        guard let type = op.recordType, let recordId = op.recordId else { return .failed(.badResponse) }
        let row = try? await store.get(type, id: recordId)
        var candidates: Set<String> = [recordId]
        if let row {
            if let horse = row.horseId { candidates.insert(horse) }
            if let owner = row.ownerId { candidates.insert(owner) }
            candidates.formUnion(row.horseIds)
        }
        let trash: [JSONValue]
        switch await client.get("trash") {
        case let .success(response): trash = response.json?.arrayValue ?? []
        case let .failure(failure): return .failed(failure)
        }
        let batch = trash.first { $0["id"]?.stringValue.map(candidates.contains) ?? false }
        return .found(Conflict(
            id: newId(), operationId: op.id, recordType: type, recordId: recordId, kind: .editDelete, mine: await mine(op), theirs: nil, theirsVersion: nil,
            trashBatchId: batch?["id"]?.stringValue, trashBatchSize: batch.map { ($0["dependentCount"]?.intValue ?? 0) + 1 }, detectedAt: now()
        ))
    }

    func deleteEdit(_ op: OutboxOperation, theirs: JSONValue) async -> Detection {
        guard let type = op.recordType, let recordId = op.recordId else { return .failed(.badResponse) }
        let record = await decode(op, theirs.recordWithoutTrack(op))
        return .found(Conflict(
            id: newId(), operationId: op.id, recordType: type, recordId: recordId, kind: .deleteEdit, mine: nil,
            theirs: record.flatMap { try? RecordCodec.encodeString($0) }, theirsVersion: record?.version ?? theirs["version"]?.intValue, detectedAt: now()
        ))
    }

    enum Fetched {
        case record(JSONValue)
        case gone
        case failed(ApiFailure)
    }

    /// `GET` rekordu z programu (nagranie — bez trasy; `GET …/recording` niesie `trackData`).
    func fetch(_ op: OutboxOperation) async -> Fetched {
        guard let type = op.recordType, let id = op.recordId,
              let path = RecordPaths.item(type, id: id, parentId: RecordPaths.parentId(type, payload: op.payload))
        else { return .gone }
        switch await client.get(path) {
        case let .success(response):
            // Nagranie, parametry i ustawienia jazd ze skalą zapisu liczb (`24.60`) — trafiają do magazynu i porównań jak w Androidzie.
            let scaled = type == .trainingRecording || type == .horseRideProfile || type == .rideDefaults
            let parsed = scaled ? response.scaledJSON : response.json
            guard let json = parsed, json.objectValue != nil else { return .failed(.badResponse) }
            return .record(json.recordWithoutTrack(op))
        case .failure(.notFound):
            return .gone
        case let .failure(failure):
            return .failed(failure)
        }
    }

    /// Czy treść nagrania z wiersza (`op`) i rekord z programu (`theirs`) są takie same poza polami `ignored` (i polami tylko-odpowiedzi
    /// oraz trasą) — w obie strony, więc dodatkowe pole po którejkolwiek stronie też jest różnicą.
    func differsOnlyIn(_ op: OutboxOperation, theirs: JSONValue, ignored: [String]) async -> Bool {
        guard let mine = await recordingRow(op) else { return false }
        return RecordingCompare.differsOnlyIn(mine: mine.inputWithoutTrack(), theirs: theirs, ignored: ignored)
    }

    /// Rekord z programu jako rekord magazynu; nagranie potrzebuje konia i daty z treningu (`RecordingDto` ich nie niesie).
    private func decode(_ op: OutboxOperation, _ json: JSONValue) async -> (any LocalRecord)? {
        guard let type = op.recordType else { return nil }
        let parent = RecordPaths.parentId(type, payload: op.payload)
        if type == .trainingRecording {
            let recording: LocalTrainingRecording? = try? await store.read { access in try RecordReconciler.recording(access, from: json, trainingId: parent) }
            return recording.map { $0 as any LocalRecord }
        }
        return ApiRecordMapping.record(type, from: json, parentId: parent)
    }

    /// Program ma już moją treść. Treść nagrania leży w wierszu magazynu (operacja niesie tylko `trainingId`); trasa nie jest porównywana.
    private func matchesPayload(_ op: OutboxOperation, theirs: JSONValue) async -> Bool {
        if op.recordType == .trainingRecording {
            guard let mine = await recordingRow(op) else { return false }
            return RecordingCompare.matches(mine: mine, theirs: theirs)
        }
        if op.recordType == .horseRideProfile {
            // Zapis parametrów jazd zmienia tylko profil: porównanie dokładne (brak pola = „dziedziczy” po obu stronach), nie podzbiór —
            // profil wyczyszczony w telefonie, a ustawiony w programie, to różnica.
            guard let mine = Self.rideProfile(of: op.payload) else { return false }
            return mine.sameValues(Self.rideProfile(of: theirs) ?? RideProfile())
        }
        // Pola pomocnicze operacji (zawody startu) nie należą do treści rekordu.
        return op.payload.removing("competitionId").isSubset(of: theirs)
    }

    /// `rideProfile` z treści konia (`HorseInput` albo odpowiedź programu); `nil` bez obiektu.
    private static func rideProfile(of horse: JSONValue) -> RideProfile? {
        guard let value = horse["rideProfile"], case .object = value else { return nil }
        return try? RideProfile(json: value)
    }

    private func recordingRow(_ op: OutboxOperation) async -> LocalTrainingRecording? {
        guard let id = op.recordId, let row = try? await store.get(.trainingRecording, id: id), !row.isDeleted else { return nil }
        return try? row.record(as: LocalTrainingRecording.self)
    }

    private func mine(_ op: OutboxOperation) async -> String? {
        guard let type = op.recordType, let id = op.recordId, let row = try? await store.get(type, id: id), !row.isDeleted else { return nil }
        return row.body
    }
}

private extension JSONValue {
    /// Rekord nagrania bez trasy; inne rodzaje bez zmian.
    func recordWithoutTrack(_ op: OutboxOperation) -> JSONValue {
        op.recordType == .trainingRecording ? withoutTrack() : self
    }
}
