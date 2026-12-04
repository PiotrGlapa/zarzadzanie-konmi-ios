import Foundation
import HorselyCore

/// Odświeżenie ustawień jazd i parametrów jazd koni z programu 3.0 po zmianie stempla danych (decyzje A4, D7; `RideSettingsRefresh.kt`
/// Androida): `GET settings/ride-defaults` i `rideProfile` z `GET horses?status=all`.
///
/// Eksport przyrostowy nie wystarcza: zmiana samego profilu konia ani ustawień domyślnych nie podnosi wersji konia, więc koń nie wchodzi
/// do zmian od punktu, mimo że stempel danych się zmienił. Pełny eksport 1.6 niesie jedno i drugie sam, dlatego odświeżenie jest
/// potrzebne tylko po pobraniu przyrostowym.
///
/// Zasady zapisu jak przy uzgadnianiu: rekord z niewysłaną zmianą w kolejce zostaje, reszta dostaje wartości z programu (`Synced`).
/// Program zwraca `rideProfile` zawsze — koń bez własnych wartości ma obiekt z samymi `null`; taki profil nie tworzy rekordu (i usuwa
/// nieaktualny, wysłany), więc stajnia bez własnych parametrów nie ma w telefonie ani jednego rekordu profilu. Koń bez `rideProfile`
/// w odpowiedzi (serwer `/api/v1`) — telefon zostawia to, co ma.
struct RideSettingsRefresh: Sendable {
    /// Największa strona listy koni (`pageSize` ≤ 200).
    static let pageSize = 200
    /// Bezpiecznik pętli stron.
    static let maxPages = 50

    let client: ApiClient
    let store: RecordStore
    let now: @Sendable () -> Date
    let log: @Sendable (String) -> Void

    /// `true`, gdy ustawienia i profile są odświeżone; `false` przy błędzie sieci albo odpowiedzi (stan w telefonie zostaje bez zmian).
    func run() async -> Bool {
        let defaults: RideDefaults?
        switch await client.rideDefaults() {
        case let .success(response):
            guard let json = response.scaledJSON, let value = try? RideDefaults(json: json) else { return failed("ustawienia") }
            defaults = value
        case .failure(.notFound):
            defaults = nil
        case .failure:
            return failed("ustawienia")
        }
        var horses: [JSONValue] = []
        var page = 1
        while true {
            guard case let .success(response) = await client.get("horses?status=all&page=\(page)&pageSize=\(Self.pageSize)"),
                  let json = response.scaledJSON, let items = json["items"]?.arrayValue else { return failed("konie") }
            horses += items
            let total = json["totalCount"]?.intValue ?? horses.count
            if items.count < Self.pageSize || horses.count >= total || page >= Self.maxPages { break }
            page += 1
        }
        var profiles: [(horseId: String, profile: RideProfile)] = []
        for horse in horses {
            guard let id = horse["id"]?.stringValue, let value = horse["rideProfile"], case .object = value else { continue }
            guard let profile = try? RideProfile(json: value) else { return failed("konie") }
            profiles.append((id, profile))
        }
        let fetched = profiles
        let moment = now()
        do {
            try await store.write { access in
                let live = try access.liveRecords()
                if let defaults { try Self.apply(defaults, live: live, stamp: InstantText.localDateTime(moment), access: access) }
                for item in fetched { try Self.apply(item.profile, horseId: item.horseId, live: live, access: access) }
            }
        } catch {
            return failed("zapis")
        }
        return true
    }

    private func failed(_ what: String) -> Bool {
        log("odświeżanie: nie pobrano (\(what)) jazd — pełne pobranie przy następnym odświeżeniu")
        return false
    }

    private static func apply(_ defaults: RideDefaults, live: Set<RecordRef>, stamp: LocalDateTime, access: RecordAccess) throws {
        let id = LocalRideDefaults.ID
        let row = try access.get(.rideDefaults, id: id)
        if let row, row.syncState.isUnsent, live.contains(RecordRef(type: .rideDefaults, id: id)) { return }
        if defaults.version == 0 {
            // Program nie ma zapisanych ustawień (wartości wbudowane): nieaktualny, wysłany rekord znika.
            if row?.syncState == .synced { try access.deleteHard(.rideDefaults, id: id) }
            return
        }
        var existing: LocalRideDefaults?
        if let row, !row.isDeleted { existing = try row.record(as: LocalRideDefaults.self) }
        if row?.syncState == .synced, let existing, existing.defaults.version == defaults.version, existing.defaults.sameValues(defaults) { return }
        let created = existing.flatMap { $0.createdAt == .unknownTime ? nil : $0.createdAt } ?? stamp
        try access.upsert([try StoredRecord.of(LocalRideDefaults(defaults: defaults, createdAt: created, updatedAt: stamp), syncState: .synced)])
    }

    private static func apply(_ profile: RideProfile, horseId: String, live: Set<RecordRef>, access: RecordAccess) throws {
        // Konia nie ma jeszcze w telefonie — profil wejdzie z pełnym pobraniem.
        guard let horseRow = try access.get(.horse, id: horseId), !horseRow.isDeleted, let horse = try horseRow.record(as: LocalHorse.self) else { return }
        let row = try access.get(.horseRideProfile, id: horseId)
        if let row, row.syncState.isUnsent, live.contains(RecordRef(type: .horseRideProfile, id: horseId)) { return }
        if profile.isEmpty {
            if row?.syncState == .synced { try access.deleteHard(.horseRideProfile, id: horseId) }
            return
        }
        var existing: LocalHorseRideProfile?
        if let row, !row.isDeleted { existing = try row.record(as: LocalHorseRideProfile.self) }
        if row?.syncState == .synced, let existing, existing.profile.sameValues(profile) { return }
        let record = LocalHorseRideProfile(
            horseId: horseId, profile: profile, createdAt: horse.createdAt, updatedAt: horse.updatedAt, version: horseRow.version
        )
        try access.upsert([try StoredRecord.of(record, syncState: .synced)])
    }
}
