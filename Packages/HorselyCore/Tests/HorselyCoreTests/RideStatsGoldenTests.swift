// Pliki wzorcowe statystyk jazdy (`Resources/golden/ride-stats/<przypadek>/{input.json,expected.json}`, kopie 1:1 z Androida 3.0.2) —
// port `RideStatsGoldenTest.kt`. Wynik kalkulatora porównuje się z `expected.json` pole po polu (liczby dziesiętne z zachowaniem skali,
// np. `5.00` ≠ `5.0`). Opis algorytmu i przypadków — `golden/ride-stats/README.md`.
// Generatora `expected.json` (na Androidzie `@Disabled`) nie portujemy: źródłem plików wzorcowych jest repozytorium Androida.

import Foundation
import Testing
@testable import HorselyCore

struct RideStatsGoldenTests {
    private static let expectedCases = [
        "chody", "pauza", "postoj", "przesuniecie", "rytm-koryguje", "skok-gps", "slaby-sygnal", "wysokosc",
    ]

    /// Katalogi przypadków w `golden/ride-stats` (posortowane).
    static func caseDirectories() -> [String] {
        let root = Fixtures.url("golden/ride-stats")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { name in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }.sorted()
    }

    // MARK: - Odczyt input.json

    private struct Input {
        let track: Track
        let endedAtMillis: Int64
        let params: EffectiveRideParameters
    }

    private func field(_ value: JSONValue, _ key: String) throws -> JSONValue {
        try #require(value[key], "brak pola \(key)")
    }

    private func decimal(_ value: JSONValue, _ key: String) throws -> Decimal {
        guard case let .number(number) = try field(value, key) else { throw GoldenError.notNumber(key) }
        return number
    }

    private func long(_ value: JSONValue, _ key: String) throws -> Int64 {
        let text = DecimalText.text(try decimal(value, key))
        return try #require(Int64(text), "pole \(key) nie jest liczbą całkowitą")
    }

    private func double(_ value: JSONValue, _ key: String) throws -> Double {
        let text = DecimalText.text(try decimal(value, key))
        return try #require(Double(text), "pole \(key) nie jest liczbą")
    }

    private func optionalDouble(_ value: JSONValue, _ key: String) throws -> Double? {
        if try field(value, key) == .null { return nil }
        return try double(value, key)
    }

    private func array(_ value: JSONValue, _ key: String) throws -> [JSONValue] {
        let items = try field(value, key).arrayValue
        return try #require(items, "pole \(key) nie jest tablicą")
    }

    private func readInput(_ name: String) throws -> Input {
        let root = try JSONValue.parseKeepingScale(Fixtures.data("golden/ride-stats/\(name)/input.json"))
        let params = try field(root, "params")
        let thresholds = try field(params, "thresholds")
        let load = try field(params, "load")
        let points = try array(root, "points").map { o -> TrackPoint in
            try TrackPoint(
                tMillis: long(o, "tMillis"), lat: double(o, "lat"), lon: double(o, "lon"),
                altM: optionalDouble(o, "altM"), speedMs: optionalDouble(o, "speedMs"), hAccM: optionalDouble(o, "hAccM"),
                cadence: optionalDouble(o, "cadence"), intensity: optionalDouble(o, "intensity")
            )
        }
        let pauses = try array(root, "pauses").map { o -> Pause in
            try Pause(startMillis: long(o, "startMillis"), endMillis: long(o, "endMillis"))
        }
        let gaitThresholds = try GaitThresholds(
            stopMaxKmh: decimal(thresholds, "stopMaxKmh"), walkMaxKmh: decimal(thresholds, "walkMaxKmh"),
            trotMaxKmh: decimal(thresholds, "trotMaxKmh")
        )
        let loadParams = try LoadParams(
            weightWalk: decimal(load, "weightWalk"), weightTrot: decimal(load, "weightTrot"),
            weightCanter: decimal(load, "weightCanter"), climbPer10m: decimal(load, "climbPer10m")
        )
        return try Input(
            track: Track(startedAtMillis: long(root, "startedAtMillis"), points: points, pauses: pauses),
            endedAtMillis: long(root, "endedAtMillis"),
            params: EffectiveRideParameters(thresholds: gaitThresholds, load: loadParams, warnPercent: 30, heavyRidePoints: 60, ownFields: [])
        )
    }

    private func compute(_ name: String) throws -> RideStats {
        let input = try readInput(name)
        return RideStatsCalculator.compute(track: input.track, endedAtMillis: input.endedAtMillis, params: input.params)
    }

    // MARK: - Zapis wyniku do JSON (ten sam zapis ma `expected.json`)

    private func value(_ number: Int?) -> String { number.map { String($0) } ?? "null" }

    private func value(_ number: Decimal?) -> String { number.map { DecimalText.text($0) } ?? "null" }

    /// Tekst `expected.json`: pola w kolejności `RideStats` (jak w `Recording`), odcinki po jednym w wierszu.
    private func statsJSON(_ s: RideStats) -> String {
        let head: [(String, String)] = [
            ("totalSeconds", value(s.totalSeconds)), ("movingSeconds", value(s.movingSeconds)),
            ("stoppedSeconds", value(s.stoppedSeconds)), ("pausedSeconds", value(s.pausedSeconds)),
            ("distanceMeters", value(s.distanceMeters)), ("avgMovingSpeedKmh", value(s.avgMovingSpeedKmh)),
            ("maxSpeedKmh", value(s.maxSpeedKmh)), ("elevationGainM", value(s.elevationGainM)),
            ("elevationLossM", value(s.elevationLossM)), ("minAltitudeM", value(s.minAltitudeM)),
            ("maxAltitudeM", value(s.maxAltitudeM)),
            ("walkSeconds", value(s.walkSeconds)), ("walkMeters", value(s.walkMeters)), ("trotSeconds", value(s.trotSeconds)),
            ("trotMeters", value(s.trotMeters)), ("canterSeconds", value(s.canterSeconds)), ("canterMeters", value(s.canterMeters)),
            ("walkAvgSpeedKmh", value(s.walkAvgSpeedKmh)), ("trotAvgSpeedKmh", value(s.trotAvgSpeedKmh)),
            ("canterAvgSpeedKmh", value(s.canterAvgSpeedKmh)), ("walkAvgCadence", value(s.walkAvgCadence)),
            ("trotAvgCadence", value(s.trotAvgCadence)), ("canterAvgCadence", value(s.canterAvgCadence)),
            ("canterCount", value(s.canterCount)), ("longestCanterSeconds", value(s.longestCanterSeconds)),
            ("longestCanterMeters", value(s.longestCanterMeters)), ("loadPoints", value(s.loadPoints)),
            ("accelerometerUsed", String(s.accelerometerUsed)),
        ]
        var out = "{\n"
        for (key, text) in head { out += "  \"\(key)\": \(text),\n" }
        out += "  \"segments\": [\n"
        for (i, segment) in s.segments.enumerated() {
            let fields: [(String, String)] = [
                ("seq", value(segment.seq)), ("gait", "\"\(segment.gait.rawValue)\""),
                ("startOffsetSeconds", value(segment.startOffsetSeconds)), ("endOffsetSeconds", value(segment.endOffsetSeconds)),
                ("distanceMeters", value(segment.distanceMeters)), ("avgSpeedKmh", value(segment.avgSpeedKmh)),
                ("maxSpeedKmh", value(segment.maxSpeedKmh)), ("avgCadence", value(segment.avgCadence)),
                ("elevationGainM", value(segment.elevationGainM)),
            ]
            let line = fields.map { "\"\($0.0)\": \($0.1)" }.joined(separator: ", ")
            out += "    {\(line)}" + (i < s.segments.count - 1 ? ",\n" : "\n")
        }
        out += "  ]\n}\n"
        return out
    }

    private func expectSame(_ expected: JSONValue, _ actual: JSONValue, _ place: String) throws {
        let e = try #require(expected.objectValue, "\(place): oczekiwany obiekt")
        let a = try #require(actual.objectValue, "\(place): wynik nie jest obiektem")
        #expect(a.keys.sorted() == e.keys.sorted(), "pola \(place)")
        for key in e.keys.sorted() {
            if key == "segments" {
                let es = try #require(e[key]?.arrayValue, "odcinki \(place)")
                let ac = try #require(a[key]?.arrayValue, "odcinki wyniku \(place)")
                #expect(ac.count == es.count, "liczba odcinków \(place)")
                for (i, pair) in zip(es, ac).enumerated() { try expectSame(pair.0, pair.1, "\(place), odcinek \(i + 1)") }
            } else {
                // Porównanie tekstu liczby: `5.00` ≠ `5.0` (skala jest częścią umowy z Androidem).
                #expect(a[key]?.textKeepingScale() == e[key]?.textKeepingScale(), "\(key) \(place)")
            }
        }
    }

    // MARK: - Testy

    @Test func goldenDirectoryHoldsTheEightCasesAndReadme() {
        #expect(Self.caseDirectories() == Self.expectedCases)
        #expect(RideFixtures.cases().map(\.name).sorted() == Self.expectedCases)
        #expect(FileManager.default.fileExists(atPath: Fixtures.url("golden/ride-stats/README.md").path))
    }

    /// Budowniczy tras z testów daje co do bitu te same dane co `input.json` (na Androidzie porównywany jest tekst pliku).
    @Test(arguments: caseDirectories())
    func inputFileIsInSyncWithTheFixtureBuilder(name: String) throws {
        let input = try readInput(name)
        let built = try RideFixtures.fixture(name)
        #expect(built.track.startedAtMillis == input.track.startedAtMillis)
        #expect(built.endedAtMillis == input.endedAtMillis)
        #expect(built.params.thresholds == input.params.thresholds)
        #expect(built.params.load == input.params.load)
        #expect(built.track.pauses == input.track.pauses)
        #expect(built.track.points.count == input.track.points.count)
        let different = zip(built.track.points, input.track.points).enumerated().filter { $0.element.0 != $0.element.1 }
        #expect(different.isEmpty, "różnych punktów: \(different.count), pierwszy: \(String(describing: different.first))")
    }

    @Test(arguments: caseDirectories())
    func statsEqualExpectedJsonFieldByField(name: String) throws {
        let expected = try JSONValue.parseKeepingScale(Fixtures.data("golden/ride-stats/\(name)/expected.json"))
        let actual = try JSONValue.parseKeepingScale(statsJSON(try compute(name)))
        try expectSame(expected, actual, "przypadek \(name)")
    }

    @Test(arguments: caseDirectories())
    func expectedFileHasTheCanonicalTextForm(name: String) throws {
        let expected = try Fixtures.string("golden/ride-stats/\(name)/expected.json")
        #expect(statsJSON(try compute(name)) == expected, "expected.json: \(name)")
    }
}

private enum GoldenError: Error {
    case notNumber(String)
}
