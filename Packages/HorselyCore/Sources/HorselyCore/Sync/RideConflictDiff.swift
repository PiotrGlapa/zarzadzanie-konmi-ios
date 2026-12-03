// Porównanie „Moja” / „Z programu” dla rekordów jazd (ustawienia jazd, parametry jazd konia, nagranie) czytelne jak w Androidzie 3.0.2
// (`ui/conflicts/ConflictDiff.kt`): pola w kolejności rekordu, pola techniczne pominięte także w środku, obiekty jako „klucz: wartość; …”,
// identyfikatory (koń, rodzaj treningu) jako nazwy, tak/nie, daty po polsku, różnice na początku.

import Foundation

public extension ConflictDiff {
    /// Rekordy jazd — ich porównanie robi `rideFields`.
    static func isRideRecord(_ type: RecordType) -> Bool {
        type == .rideDefaults || type == .horseRideProfile || type == .trainingRecording
    }

    /// - Parameters:
    ///   - names: `id` → nazwa (konie, pozycje słowników) do zamiany identyfikatorów na tekst.
    ///   - yes: tekst dla `true`; `no` — dla `false`.
    static func rideFields(mine: String?, theirs: String?, names: [String: String], yes: String, no: String) -> [ConflictFieldDiff] {
        let left = mine.flatMap { parsed($0) }
        let right = theirs.flatMap { parsed($0) }
        let keys = ordered(Set((left ?? [:]).keys).union((right ?? [:]).keys), in: "")
        let style = RideValueStyle(names: names, yes: yes, no: no)
        let rows = keys.map { key in
            ConflictFieldDiff(field: key, mine: style.text(left?[key], key: key), theirs: style.text(right?[key], key: key))
        }
        return rows.filter(\.differs) + rows.filter { !$0.differs }
    }

    private static func parsed(_ text: String) -> [String: JSONValue]? {
        (try? JSONValue.parseKeepingScale(text))?.objectValue
    }

    /// Pola techniczne pomijane w porównaniu rekordów jazd (jak `technical` w Androidzie).
    internal static let technical: Set<String> = [
        "id", "version", "createdAt", "updatedAt", "sourceType", "sourceId", "completedById", "completedAt", "photoAttachmentId"
    ]

    /// Kolejność pól obiektu (klucz obiektu nadrzędnego; `""` — sam rekord), jak w modelach Androida; nieznane pola alfabetycznie na końcu.
    private static let order: [String: [String]] = [
        "": ["defaults", "recording", "horseId", "profile", "trainingDate"],
        "defaults": profileOrder + ["recordedRideTrainingTypeId"],
        "profile": profileOrder,
        "recording": [
            "trainingId", "startedAt", "endedAt", "timeZone", "totalSeconds", "movingSeconds", "stoppedSeconds", "pausedSeconds",
            "distanceMeters", "avgMovingSpeedKmh", "maxSpeedKmh", "elevationGainM", "elevationLossM", "minAltitudeM", "maxAltitudeM",
            "walkSeconds", "walkMeters", "trotSeconds", "trotMeters", "canterSeconds", "canterMeters", "walkAvgSpeedKmh", "trotAvgSpeedKmh",
            "canterAvgSpeedKmh", "walkAvgCadence", "trotAvgCadence", "canterAvgCadence", "canterCount", "longestCanterSeconds",
            "longestCanterMeters", "loadPoints", "gaitThresholdsUsed", "loadParamsUsed", "accelerometerUsed", "weatherStatus", "weatherTempC",
            "weatherFeelsLikeC", "weatherPrecipMm", "weatherWindKmh", "weatherHumidityPct", "weatherCode", "trimmedStartSeconds",
            "trimmedEndSeconds", "algorithmVersion", "source", "trackFormat", "pointCount", "segments", "trackData"
        ],
        "gaitThresholdsUsed": ["stopMaxKmh", "walkMaxKmh", "trotMaxKmh"],
        "loadParamsUsed": ["weightWalk", "weightTrot", "weightCanter", "climbPer10m"],
        "segments": ["seq", "gait", "startOffsetSeconds", "endOffsetSeconds", "distanceMeters", "avgSpeedKmh", "maxSpeedKmh", "avgCadence", "elevationGainM"]
    ]

    private static let profileOrder = RideField.allCases.map(\.rawValue)

    fileprivate static func ordered(_ keys: Set<String>, in parent: String) -> [String] {
        let known = (order[parent] ?? []).filter(keys.contains)
        let rest = keys.subtracting(known)
        return known.filter { !technical.contains($0) } + rest.subtracting(technical).sorted()
    }
}

/// Zapis wartości porównania rekordów jazd.
private struct RideValueStyle {
    let names: [String: String]
    let yes: String
    let no: String

    func text(_ value: JSONValue?, key: String) -> String {
        guard let value else { return Formats.dash }
        switch value {
        case .null: return Formats.dash
        case let .bool(flag): return flag ? yes : no
        case let .number(number): return DecimalText.text(number)
        case let .string(content):
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Formats.dash }
            return names[content] ?? date(content) ?? content
        case let .array(items):
            let joined = items.map { text($0, key: key) }.joined(separator: ", ")
            return joined.isEmpty ? Formats.dash : joined
        case let .object(fields):
            let joined = ConflictDiff.ordered(Set(fields.keys), in: key).map { "\($0): \(text(fields[$0], key: $0))" }.joined(separator: "; ")
            return joined.isEmpty ? Formats.dash : joined
        }
    }

    private func date(_ content: String) -> String? {
        if content.count == 10 { return LocalDate(content).map { Formats.date($0) } }
        guard content.count >= 16, content.dropFirst(10).first == "T" else { return nil }
        return LocalDateTime(String(content.prefix(19))).map { Formats.dateTime($0) }
    }
}
