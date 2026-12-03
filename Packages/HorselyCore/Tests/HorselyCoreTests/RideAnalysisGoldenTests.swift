// Pliki wzorcowe raportu „Analiza jazd” (`Resources/golden/ride-analysis/<przypadek>/{input.json,expected.json}`, kopie 1:1 z Androida
// 3.0.2 — te same pliki sprawdzają serwer) — port `RideAnalysisGoldenTest.kt`. Wejście powstaje z `input.json` (klucze zastępują
// identyfikatory), a wynik `RideAnalysisCalculator.compute` porównuje się z `expected.json` pole po polu: kolejność pól obiektów
// i elementów list, `null` jawnie, liczby ze skalą zapisu (`152.0` ≠ `152`). `podstawowy` ma też `expected.csv` — bajt w bajt.
// Opis przypadków i rozstrzygnięcia 1–10 — `README.md` obok plików.

import Foundation
import Testing
@testable import HorselyCore

struct RideAnalysisGoldenTests {
    private static let cases = ["jezdzcy", "ostrzezenie-obciazenia", "podstawowy", "pogoda", "profil-konia"]

    private struct GoldenCase {
        let today: LocalDate
        let defaults: RideDefaults
        let profiles: [String: RideProfile]
        let rides: [RideInput]
        let query: RideAnalysisQuery
    }

    // MARK: - Odczyt input.json

    private func field(_ value: JSONValue, _ key: String) throws -> JSONValue {
        try #require(value[key], "brak pola \(key)")
    }

    private func items(_ value: JSONValue, _ key: String) throws -> [JSONValue] {
        let list = try field(value, key).arrayValue
        return try #require(list, "pole \(key) nie jest tablicą")
    }

    private func text(_ value: JSONValue, _ key: String) throws -> String {
        try #require(optionalText(value, key), "pole \(key) nie jest tekstem")
    }

    private func optionalText(_ value: JSONValue, _ key: String) -> String? {
        if case let .string(text)? = value[key] { return text }
        return nil
    }

    private func optionalDecimal(_ value: JSONValue, _ key: String) -> Decimal? {
        if case let .number(number)? = value[key] { return number }
        return nil
    }

    private func decimal(_ value: JSONValue, _ key: String) throws -> Decimal {
        try #require(optionalDecimal(value, key), "pole \(key) nie jest liczbą")
    }

    private func date(_ text: String) throws -> LocalDate {
        try #require(LocalDate(text), "niepoprawna data \(text)")
    }

    private func profile(_ json: JSONValue) -> RideProfile {
        RideProfile(
            gaitStopMaxKmh: optionalDecimal(json, "gaitStopMaxKmh"),
            gaitWalkMaxKmh: optionalDecimal(json, "gaitWalkMaxKmh"),
            gaitTrotMaxKmh: optionalDecimal(json, "gaitTrotMaxKmh"),
            loadWeightWalk: optionalDecimal(json, "loadWeightWalk"),
            loadWeightTrot: optionalDecimal(json, "loadWeightTrot"),
            loadWeightCanter: optionalDecimal(json, "loadWeightCanter"),
            loadClimbPer10m: optionalDecimal(json, "loadClimbPer10m"),
            loadWarnPercent: json["loadWarnPercent"]?.intValue,
            heavyRidePoints: json["heavyRidePoints"]?.intValue
        )
    }

    private func whole(_ value: JSONValue, _ key: String) throws -> Int {
        let number = try field(value, key).intValue
        return try #require(number, "pole \(key) nie jest liczbą całkowitą")
    }

    private func defaults(_ json: JSONValue) throws -> RideDefaults {
        if json == .null { return .builtIn }
        return try RideDefaults(
            gaitStopMaxKmh: decimal(json, "gaitStopMaxKmh"), gaitWalkMaxKmh: decimal(json, "gaitWalkMaxKmh"),
            gaitTrotMaxKmh: decimal(json, "gaitTrotMaxKmh"), loadWeightWalk: decimal(json, "loadWeightWalk"),
            loadWeightTrot: decimal(json, "loadWeightTrot"), loadWeightCanter: decimal(json, "loadWeightCanter"),
            loadClimbPer10m: decimal(json, "loadClimbPer10m"), loadWarnPercent: whole(json, "loadWarnPercent"),
            heavyRidePoints: whole(json, "heavyRidePoints")
        )
    }

    private func readCase(_ name: String) throws -> GoldenCase {
        let root = try JSONValue.parseKeepingScale(Fixtures.data("golden/ride-analysis/\(name)/input.json"))
        var horseNames: [String: String] = [:]
        var profiles: [String: RideProfile] = [:]
        for horse in try items(root, "horses") {
            let key = try text(horse, "key")
            horseNames[key] = try text(horse, "name")
            let own = try field(horse, "rideProfile")
            if own != .null { profiles[key] = profile(own) }
        }
        var riderNames: [String: String] = [:]
        for rider in try items(root, "riders") { riderNames[try text(rider, "key")] = try text(rider, "name") }

        let rides = try items(root, "rides").map { ride -> RideInput in
            let key = try text(ride, "key")
            let horse = try text(ride, "horse")
            let rider = optionalText(ride, "rider")
            // Wzorzec niesie nagranie „bez trackData”, bez `id`, `trainingId` i `version` — serwer nadaje je przy zapisie (wersja = 1).
            let body = try field(ride, "recording").objectValue
            var recording = try #require(body, "\(key): nagranie nie jest obiektem")
            recording["id"] = .string(key)
            recording["trainingId"] = .string(key)
            recording["version"] = .number(1)
            let horseName = try #require(horseNames[horse], "\(key): nieznany koń")
            #expect(rider.map { riderNames[$0] != nil } ?? true, "\(key): nieznany jeździec")
            return try RideInput(
                trainingId: key, recordingId: key, horseId: horse, horseName: horseName,
                riderContactId: rider, riderName: rider.flatMap { riderNames[$0] },
                trainingTypeId: text(ride, "type"), trainingDate: date(text(ride, "trainingDate")),
                recording: Recording(json: .object(recording))
            )
        }
        let query = try field(root, "query")
        return try GoldenCase(
            today: date(text(root, "today")),
            defaults: defaults(field(root, "rideDefaults")),
            profiles: profiles,
            rides: rides,
            query: RideAnalysisQuery(
                horseId: optionalText(query, "horse"), riderId: optionalText(query, "rider"),
                from: optionalText(query, "from").map { try date($0) }, to: optionalText(query, "to").map { try date($0) },
                trainingTypeId: optionalText(query, "type")
            )
        )
    }

    private func report(_ name: String) throws -> RideAnalysisReport {
        let golden = try readCase(name)
        return RideAnalysisCalculator.compute(
            rides: golden.rides, defaults: golden.defaults, profiles: golden.profiles, query: golden.query, today: golden.today
        )
    }

    // MARK: - Wzorce

    @Test func goldenDirectoryHoldsTheFiveCasesAndReadme() throws {
        let root = Fixtures.url("golden/ride-analysis")
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let directories = names.filter { name in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }.sorted()
        #expect(directories == Self.cases)
        #expect(names.contains("README.md"))
        for name in directories {
            for file in ["input.json", "expected.json"] {
                #expect(FileManager.default.fileExists(atPath: Fixtures.url("golden/ride-analysis/\(name)/\(file)").path), "\(name)/\(file)")
            }
        }
    }

    @Test(arguments: cases)
    func reportEqualsTheGoldenFileFieldByField(name: String) throws {
        let expected = try OrderedJSON.parse(Fixtures.string("golden/ride-analysis/\(name)/expected.json"))
        let actual = try OrderedJSON.reflecting(report(name))

        #expect(OrderedJSON.differences(expected, actual, name) == [])
    }

    /// Odpowiedź programu (ten sam JSON co wzorzec) czyta się do tego samego modelu co wynik liczony w telefonie.
    @Test(arguments: cases)
    func theServerAnswerDecodesIntoTheSameReport(name: String) throws {
        let decoded = try JSONDecoder().decode(RideAnalysisReport.self, from: Fixtures.data("golden/ride-analysis/\(name)/expected.json"))

        #expect(try report(name) == decoded)
    }

    @Test func csvOfTheBasicCaseIsByteForByteTheGoldenFile() throws {
        let expected = try Fixtures.data("golden/ride-analysis/podstawowy/expected.csv")
        // Straż przed zamianą końców linii przez Git: BOM i dwa wiersze zakończone CRLF.
        #expect(Array(expected.prefix(3)) == [0xEF, 0xBB, 0xBF])
        #expect(expected.filter { $0 == 0x0D }.count == 2)
        #expect(Array(expected.suffix(2)) == [0x0D, 0x0A])

        let csv = RideAnalysisCsv.write(try report("podstawowy"))

        #expect(String(decoding: csv, as: UTF8.self) == String(decoding: expected, as: UTF8.self))
        #expect(csv == expected)
    }

    // MARK: - Rozstrzygnięcia z README, których pliki wzorcowe nie obejmują (albo obejmują tylko częściowo)

    private typealias Sample = RideAnalysisSample

    /// 1. Filtry jeźdźca i rodzaju treningu dotyczą także jazd okna obciążenia sprzed `from`.
    @Test func resolution1RiderAndTypeFiltersApplyToTheWindowBeforeFrom() throws {
        let rides = [
            Sample.ride("old", "2026-09-01", rider: "anna", type: "ujezdzenie", walk: 2400),
            Sample.ride("new", "2026-09-14", rider: "jan", walk: 6000),
        ]
        let from = Sample.date("2026-09-14")

        let unfiltered = Sample.compute(rides, RideAnalysisQuery(from: from))
        let byRider = Sample.compute(rides, RideAnalysisQuery(riderId: "jan", from: from))
        let byType = Sample.compute(rides, RideAnalysisQuery(from: from, trainingTypeId: "teren"))

        #expect(try #require(unfiltered.load.first).warnings.count == 1, "bez filtra jazda z okna tworzy średnią")
        #expect(try #require(byRider.load.first).warnings.isEmpty)
        #expect(try #require(byType.load.first).warnings.isEmpty)
    }

    /// 2. Tydzień częściowo przed `from` nie liczy jazd sprzed `from`.
    @Test func resolution2WeeksSumOnlyTheRidesOfTheRange() throws {
        let rides = [Sample.ride("pn", "2026-08-31", walk: 1800), Sample.ride("czw", "2026-09-03", walk: 600)]

        let load = try #require(Sample.compute(rides, RideAnalysisQuery(from: Sample.date("2026-09-02"))).load.first)

        #expect(load.weeks.map(\.weekStart) == [Sample.date("2026-08-31")])
        #expect(load.weeks.map { DecimalText.text($0.points) } == ["10.0"])
    }

    /// 3. Konie bez jazdy w zakresie nie wchodzą do `load` i `rest`; ciężka jazda sprzed `from` nie jest ostatnią ciężką.
    @Test func resolution3OnlyHorsesAndHeavyRidesOfTheRangeAreCounted() throws {
        let rides = [
            Sample.ride("heavy", "2026-09-05", walk: 6000),
            Sample.ride("light", "2026-09-12", walk: 600),
            Sample.ride("window", "2026-09-06", horse: "hebe", horseName: "Hebe", walk: 6000),
        ]

        let report = Sample.compute(rides, RideAnalysisQuery(from: Sample.date("2026-09-10")))

        #expect(report.load.map(\.horseId) == ["grom"])
        #expect(report.rest.map(\.horseId) == ["grom"])
        let rest = try #require(report.rest.first)
        #expect(rest.lastHeavyRideDate == nil)
        #expect(rest.daysSinceLastHeavyRide == nil)
    }

    /// 4. Bez `from` dni bez jazdy liczą się od pierwszej jazdy tego konia, nie od pierwszej jazdy w raporcie.
    @Test func resolution4DaysWithoutRideStartAtTheFirstRideOfEachHorse() {
        let rides = [Sample.ride("a", "2026-09-01", walk: 600), Sample.ride("b", "2026-09-20", horse: "hebe", horseName: "Hebe", walk: 600)]

        let report = Sample.compute(rides)

        #expect(report.rest.map(\.daysWithoutRide) == [29, 10])
    }

    /// 5. Przewyższenie miesiąca to suma `elevationGainM ?? 0` — liczba, nie `null`.
    @Test func resolution5MissingElevationCountsAsZero() {
        let rides = [
            Sample.ride("a", "2026-09-01", walk: 600), Sample.ride("b", "2026-09-02", walk: 600, climb: 7),
            Sample.ride("c", "2026-10-01", walk: 600),
        ]

        let report = Sample.compute(rides)

        #expect(report.months.map(\.elevationGainM) == [7, 0])
    }

    /// 6. Średnia prędkość przedziału pogody to średnia z jazd, które ją mają; `nil`, gdy żadna nie ma.
    @Test func resolution6WeatherSpeedAveragesOnlyTheRidesThatHaveIt() {
        let rides = [
            Sample.ride("a", "2026-09-01", walk: 600, avgSpeed: "6.00", weather: .fetched, temperature: "10.0"),
            Sample.ride("b", "2026-09-02", walk: 600, weather: .fetched, temperature: "11.0"),
            Sample.ride("c", "2026-09-03", walk: 600, weather: .fetched, temperature: "20.0"),
        ]

        let weather = Sample.compute(rides).weather

        #expect(weather.map(\.band) == ["5-15", "15-25"])
        #expect(weather.map { $0.avgMovingSpeedKmh.map(DecimalText.text) } == ["6.00", nil])
    }

    /// 7. Remis rekordów i tras po dacie: mniejszy identyfikator porównany tekstowo małymi literami.
    @Test func resolution7TiesGoToTheSmallerIdInLowerCase() {
        let rides = [
            Sample.ride("b-ride", "2026-09-02", walk: 600, distance: 5000),
            Sample.ride("C-ride", "2026-09-02", walk: 600, distance: 5000),
            Sample.ride("A-ride", "2026-09-03", walk: 600, distance: 5000),
        ]

        let report = Sample.compute(rides)

        #expect(report.routes.map(\.trainingId) == ["b-ride", "C-ride", "A-ride"])
        #expect(report.records.longestDistance?.trainingId == "b-ride")
    }

    /// 8. Jeźdźcy przy równym dystansie: po nazwie, potem po identyfikatorze.
    @Test func resolution8RidersWithEqualDistanceAndNameAreOrderedById() {
        let rides = [
            Sample.ride("a", "2026-09-01", rider: "r-b", riderName: "Jan", walk: 600),
            Sample.ride("b", "2026-09-02", rider: "r-a", riderName: "Jan", walk: 600),
            Sample.ride("c", "2026-09-03", rider: "r-c", riderName: "Ćma", walk: 600),
            Sample.ride("d", "2026-09-04", rider: "r-d", riderName: "Dorota", walk: 600),
        ]

        let report = Sample.compute(rides)

        #expect(report.riders.map(\.riderContactId) == ["r-c", "r-d", "r-a", "r-b"])
    }

    /// 9. Wartość rekordu: liczba całkowita dla metrów i sekund, dziesiętna z dwoma miejscami dla prędkości.
    @Test func resolution9RecordValuesAreWholeExceptTheSpeed() {
        let rides = [Sample.ride("a", "2026-09-01", walk: 600, canter: 100, distance: 1000, maxSpeed: "20.4", longestCanter: 100)]

        let records = Sample.compute(rides).records

        #expect(records.longestDistance.map { DecimalText.text($0.value) } == "1000")
        #expect(records.longestDuration.map { DecimalText.text($0.value) } == "700")
        #expect(records.longestCanter.map { DecimalText.text($0.value) } == "100")
        #expect(records.maxSpeed.map { DecimalText.text($0.value) } == "20.40")
    }

    /// 10. CSV: kilometry z jednym miejscem i całe minuty, zaokrąglone HALF_UP raz z metrów i sekund (12 949 m to 12,9, nie 13,0).
    @Test func resolution10CsvRoundsKilometresAndMinutesOnce() {
        let rides = [
            Sample.ride("a", "2026-09-01", walk: 90, trot: 89, canter: 30, climb: 7, distance: 12_949),
            Sample.ride("b", "2026-10-01", walk: 150, distance: 12_950),
        ]

        let lines = String(decoding: RideAnalysisCsv.write(Sample.compute(rides)).dropFirst(3), as: UTF8.self)
            .components(separatedBy: "\r\n")

        #expect(Array(lines.dropFirst()) == ["2026-09;1;12,9;3;7;2;1;1", "2026-10;1;13,0;3;0;3;0;0", ""])
    }
}

// MARK: - JSON z kolejnością pól

/// Wartość JSON z zachowaną kolejnością pól i zapisem liczb (`JSONValue` trzyma pola w słowniku) — tylko do porównania z `expected.json`.
private indirect enum OrderedJSON: Equatable {
    struct Field: Equatable {
        let name: String
        let value: OrderedJSON
    }

    case null
    case bool(Bool)
    case number(String)
    case string(String)
    case array([OrderedJSON])
    case object([Field])

    struct Failure: Error {
        let message: String
    }

    /// Model raportu jako JSON: pola w kolejności deklaracji (`Mirror`), `nil` jako `null`, liczby ze skalą `Decimal`.
    static func reflecting(_ value: Any) throws -> OrderedJSON {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first else { return .null }
            return try reflecting(wrapped.value)
        }
        if type(of: value) == String.self, let text = value as? String { return .string(text) }
        if type(of: value) == Int.self, let number = value as? Int { return .number(String(number)) }
        if type(of: value) == Decimal.self, let number = value as? Decimal { return .number(DecimalText.text(number)) }
        if let date = value as? LocalDate { return .string(date.description) }
        switch mirror.displayStyle {
        case .collection:
            return .array(try mirror.children.map { try reflecting($0.value) })
        case .struct:
            return .object(try mirror.children.map { Field(name: $0.label ?? "?", value: try reflecting($0.value)) })
        default:
            throw Failure(message: "nieobsługiwany typ \(type(of: value))")
        }
    }

    static func differences(_ expected: OrderedJSON, _ actual: OrderedJSON, _ path: String) -> [String] {
        switch (expected, actual) {
        case let (.object(left), .object(right)):
            guard left.map(\.name) == right.map(\.name) else {
                return ["\(path): pola (kolejność ma znaczenie) — oczekiwane \(left.map(\.name)), są \(right.map(\.name))"]
            }
            return zip(left, right).flatMap { differences($0.value, $1.value, "\(path).\($0.name)") }
        case let (.array(left), .array(right)):
            guard left.count == right.count else { return ["\(path): długość listy — oczekiwana \(left.count), jest \(right.count)"] }
            return zip(left, right).enumerated().flatMap { item in differences(item.element.0, item.element.1, "\(path)[\(item.offset)]") }
        default:
            return expected == actual ? [] : ["\(path): oczekiwano \(expected), jest \(actual)"]
        }
    }

    static func parse(_ text: String) throws -> OrderedJSON {
        var parser = Parser(characters: Array(text.unicodeScalars))
        let value = try parser.value()
        parser.skipSpace()
        guard parser.index == parser.characters.count else { throw Failure(message: "nadmiarowa treść") }
        return value
    }

    /// Prosty parser plików wzorcowych (bez sekwencji `\u`).
    private struct Parser {
        let characters: [Unicode.Scalar]
        var index = 0

        mutating func skipSpace() {
            while index < characters.count, " \n\r\t".unicodeScalars.contains(characters[index]) { index += 1 }
        }

        private mutating func peek() throws -> Unicode.Scalar {
            skipSpace()
            guard index < characters.count else { throw Failure(message: "nieoczekiwany koniec") }
            return characters[index]
        }

        private mutating func take(_ expected: Unicode.Scalar) throws {
            guard try peek() == expected else { throw Failure(message: "oczekiwano \(expected) w pozycji \(index)") }
            index += 1
        }

        mutating func value() throws -> OrderedJSON {
            switch try peek() {
            case "{":
                index += 1
                var fields: [Field] = []
                while try peek() != "}" {
                    if !fields.isEmpty { try take(",") }
                    let name = try string()
                    try take(":")
                    fields.append(Field(name: name, value: try value()))
                }
                index += 1
                return .object(fields)
            case "[":
                index += 1
                var items: [OrderedJSON] = []
                while try peek() != "]" {
                    if !items.isEmpty { try take(",") }
                    items.append(try value())
                }
                index += 1
                return .array(items)
            case "\"":
                return .string(try string())
            default:
                var word = String.UnicodeScalarView()
                while index < characters.count, !",}] \n\r\t".unicodeScalars.contains(characters[index]) {
                    word.append(characters[index])
                    index += 1
                }
                switch String(word) {
                case "null": return .null
                case "true": return .bool(true)
                case "false": return .bool(false)
                default: return .number(String(word))
                }
            }
        }

        private mutating func string() throws -> String {
            try take("\"")
            var out = String.UnicodeScalarView()
            while index < characters.count, characters[index] != "\"" {
                if characters[index] == "\\" {
                    index += 1
                    guard index < characters.count, characters[index] == "\"" || characters[index] == "\\" else {
                        throw Failure(message: "nieobsługiwana sekwencja ucieczki")
                    }
                }
                out.append(characters[index])
                index += 1
            }
            try take("\"")
            return String(out)
        }
    }
}
