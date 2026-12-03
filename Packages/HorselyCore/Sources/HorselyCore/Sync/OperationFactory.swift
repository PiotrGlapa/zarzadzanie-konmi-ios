import Foundation

/// Operacje kolejki, których treść nie powstaje z rekordu magazynu (`OperationFactory.kt` Androida 3.0.2): ustawienia domyślne jazd
/// i parametry jazd konia. Pozostałe operacje składa `OnlineWrites` (HorselyKit).
public enum OperationFactory {
    /// Zapis ustawień domyślnych jazd (`PUT settings/ride-defaults`): treść bez `version`; `baseVersion` to wersja, od której zaczęła się
    /// zmiana (`0` przy pierwszym zapisie — nagłówek `If-Match: "0"`).
    public static func putRideDefaults(_ defaults: RideDefaults, baseVersion: Int, now: Date, id: String = newId()) -> OutboxOperation {
        OutboxOperation(
            id: id, kind: .putRideDefaults, localRef: LocalRideDefaults.ID, payload: defaults.toJSON().removing("version"),
            summary: OperationKind.putRideDefaults.label, createdAt: now, updatedAt: now,
            recordType: .rideDefaults, recordId: LocalRideDefaults.ID, baseVersion: baseVersion
        )
    }

    /// Zapis parametrów jazd konia (`PUT horses/{id}`): `input` — pełny `HorseInput` konia z `rideProfile`; `baseVersion` to wersja konia.
    /// Kolejne zapisy czekające w kolejce zlewają się w jedną operację.
    public static func putHorseRideProfile(
        _ horse: HorseRef, input: JSONValue, baseVersion: Int, now: Date, dependsOn: [String] = [], id: String = newId()
    ) -> OutboxOperation {
        OutboxOperation(
            id: id, kind: .putHorseRideProfile, localRef: horse.id, payload: input, dependsOn: dependsOn, horseRefs: [horse],
            summary: "\(OperationKind.putHorseRideProfile.label) · \(horse.name)", createdAt: now, updatedAt: now,
            recordType: .horseRideProfile, recordId: horse.id, baseVersion: baseVersion
        )
    }

    /// Klucz `local_meta` z profilem konia sprzed pierwszej niewysłanej zmiany — do rozpoznania `409`, w którym program zmienił tylko inne
    /// pola konia (`PROFILE_BASE_PREFIX` Androida).
    public static func rideProfileBaseKey(_ horseId: String) -> String { "rideProfileBase:" + horseId }

    public static func newId() -> String { UUID().uuidString.lowercased() }
}
