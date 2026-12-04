// Teksty, wykresy i tabela PDF raportu „Analiza jazd” na plikach wzorcowych serwera (`golden/ride-analysis/<przypadek>/expected.json`)
// — port `export/RideAnalysisExportTest.kt` i oczekiwań `RideAnalysisScreenTest.kt` z Androida 3.0.2.

import Foundation
import Testing
@testable import HorselyCore

struct RideAnalysisExportTests {
    private func golden(_ name: String) throws -> RideAnalysisReport {
        try JSONDecoder().decode(RideAnalysisReport.self, from: Fixtures.data("golden/ride-analysis/\(name)/expected.json"))
    }

    private var empty: RideAnalysisReport {
        RideAnalysisCalculator.compute(rides: [], defaults: .builtIn, profiles: [:], query: RideAnalysisQuery(), today: LocalDate("2026-09-06")!)
    }

    // MARK: Filtry i wartości

    @Test func theDescriptionNamesTheFiltersOrSaysAllOfThem() {
        let query = RideAnalysisQuery(horseId: "grom", from: LocalDate("2026-09-01"), to: LocalDate("2026-09-30"))

        #expect(RideAnalysisTexts.description(query, horseName: "Grom", riderName: nil, typeName: "Teren")
            == ["Koń: Grom", "Jeździec: Wszyscy jeźdźcy", "Okres: 01.09.2026 – 30.09.2026", "Rodzaj treningu: Teren"])
        #expect(RideAnalysisTexts.description(RideAnalysisQuery(), horseName: nil, riderName: nil, typeName: nil)
            == ["Koń: Wszystkie konie", "Jeździec: Wszyscy jeźdźcy", "Okres: — – —", "Rodzaj treningu: Wszystkie rodzaje"])
    }

    @Test func valuesHaveUnitsAndPolishCommas() {
        #expect(RideAnalysisTexts.duration(seconds: 45) == "45 s")
        #expect(RideAnalysisTexts.duration(seconds: 90) == "2 min")
        #expect(RideAnalysisTexts.duration(seconds: 6300) == "1 h 45 min")
        #expect(RideAnalysisTexts.distance(meters: 12_850) == "12,9 km")
        #expect(RideAnalysisTexts.speed(DecimalText.parse("16.20")!) == "16,2 km/h")
        #expect(RideAnalysisTexts.cadence(DecimalText.parse("150.0")!) == "150 kr./min")
        #expect(RideAnalysisTexts.gait(seconds: 4200, meters: 5400) == "1 h 10 min · 5,4 km")
        #expect(RideAnalysisTexts.points(DecimalText.parse("131")!) == "131,0")
        #expect(RideAnalysisTexts.weatherBand("<5") == "poniżej 5 °C")
        #expect(RideAnalysisTexts.weatherBand("5-15") == "5–15 °C")
        #expect(RideAnalysisTexts.weatherBand(">25") == "powyżej 25 °C")
        #expect(RideAnalysisTexts.monthTitle("2026-09") == "Wrzesień 2026")
        #expect(RideAnalysisTexts.monthTitle("?") == "?")
    }

    // MARK: Ostrzeżenia, parametry, rekordy

    @Test func theWarningNamesTheDayTheSumAndTheLimit() throws {
        let loads = try golden("ostrzezenie-obciazenia").load
        let load = try #require(loads.first)
        let lines = load.warnings.map { "\(load.horseName) — \(RideAnalysisTexts.warning($0))" }

        #expect(lines.contains { $0.hasPrefix("Burza — 14.09.2026: 131,0 pkt w 7 dni, limit 130,0 pkt") })
        #expect(lines.contains { $0.hasPrefix("Burza — 18.09.2026: 153,1 pkt w 7 dni, limit 153,1 pkt") })
    }

    @Test func ownParametersOfTheHorseAreNamedWithTheirValues() throws {
        let basicLoads = try golden("podstawowy").load
        let ownLoads = try golden("profil-konia").load
        let basic = try #require(basicLoads.first)
        let own = try #require(ownLoads.first { $0.horseName == "Grom" })

        #expect(RideAnalysisTexts.parameters(horseName: basic.horseName, basic.parameters) == "Grom: parametry domyślne")
        #expect(RideAnalysisTexts.parameters(horseName: own.horseName, own.parameters) == "Grom: własne wagi — kłus 2,5; próg ostrzeżenia 20 %")
    }

    @Test func recordsLeadToTheirTrainings() throws {
        let report = try golden("ostrzezenie-obciazenia")

        let records = RideAnalysisTexts.records(report)

        #expect(records.map(\.kind).first == .distance)
        let distance = try #require(records.first { $0.kind == .distance })
        #expect(distance.value == "8,8 km")
        #expect(distance.detail == "18.09.2026 · Burza")
        #expect(distance.record.trainingId == "b7")
        #expect(distance.record.horseId == "burza")
        #expect(records.first { $0.kind == .speed }?.value == "16,2 km/h")
    }

    @Test func aRecordOfAHorseOutsideTheRestSectionTakesTheNameFromThePhone() throws {
        let records = try golden("ostrzezenie-obciazenia").records
        let record = try #require(records.longestDistance)
        let report = RideAnalysisReport(
            rideCount: 1, distanceMeters: 1, totalSeconds: 1, months: [], load: [], condition: [], rest: [], riders: [],
            records: RideRecords(longestDistance: record, longestDuration: nil, longestCanter: nil, maxSpeed: nil), routes: [], weather: []
        )

        #expect(RideAnalysisTexts.records(report) { _ in "Z telefonu" }.map(\.horseName) == ["Z telefonu"])
        #expect(RideAnalysisTexts.records(report).map(\.horseName) == ["burza"])
    }

    // MARK: PDF

    @Test func thePdfTableCarriesTheOtherSectionsAsNotesAndTheCsvDoesNot() throws {
        let report = try golden("ostrzezenie-obciazenia")

        let table = RideAnalysisTexts.pdfTable(report)

        let notes = table.notes
        #expect(notes.contains { $0.hasPrefix("Gwałtowny wzrost obciążenia — Burza, 14.09.2026: 131,0 pkt w 7 dni, limit 130,0 pkt") })
        #expect(notes.contains("Obciążenie — Burza: parametry domyślne"))
        #expect(notes.contains { $0.hasPrefix("Odpoczynek — Burza: 2 dni od ostatniej ciężkiej jazdy (18.09.2026)") && $0.hasSuffix("dni bez jazdy: 5") })
        #expect(notes.contains { $0.hasPrefix("Jeździec — Bez jeźdźca: jazdy 2, 14,3 km") })
        #expect(notes.contains("Rekord — najdłuższa jazda: 8,8 km (18.09.2026, Burza)"))
        #expect(table.rows == RideAnalysisCsv.table(report).rows)
        #expect(RideAnalysisCsv.table(report).notes.isEmpty)
        #expect(!String(decoding: RideAnalysisCsv.write(report), as: UTF8.self).contains("Gwałtowny"))
    }

    @Test func theWeatherBandsAndTheOwnParametersAreNamedInTheNotes() throws {
        #expect(try RideAnalysisTexts.notes(golden("pogoda")).contains { $0.hasPrefix("Pogoda ") && $0.contains(" °C — jazdy: ") })
        #expect(try RideAnalysisTexts.notes(golden("profil-konia")).contains("Obciążenie — Grom: własne wagi — kłus 2,5; próg ostrzeżenia 20 %"))
    }

    // MARK: Wykresy

    @Test func theBasicCaseHasAllFiveChartsInTheOrderOfTheSections() throws {
        #expect(try RideAnalysisCharts.all(golden("podstawowy")).map(\.title) == [
            "Czas w chodach według miesięcy", "Dystans w chodach według miesięcy", "Obciążenie tygodniowe (punkty)", "Postęp kondycji: prędkość",
            "Postęp kondycji: rytm",
        ])
    }

    @Test func theGaitBarsKeepTheGaitOrderAndDescribeValuesWithUnits() throws {
        let report = try golden("podstawowy")
        let minutes = try #require(RideAnalysisCharts.gaitMinutes(report))
        let kilometers = try #require(RideAnalysisCharts.gaitKilometers(report))

        #expect(minutes.gaits == [.walk, .trot, .canter])
        #expect(minutes.unit == "min")
        #expect(kilometers.unit == "km")
        #expect(minutes.description == "Czas w chodach według miesięcy, 1 mies.: Stęp — 70 min; Kłus — 30 min; Galop — 5 min")
        #expect(kilometers.description == "Dystans w chodach według miesięcy, 1 mies.: Stęp — 5,4 km; Kłus — 6 km; Galop — 1,5 km")
    }

    @Test func aTrendChartDescribesItsSeriesWithValuesAndUnits() throws {
        let report = try golden("podstawowy")

        #expect(RideAnalysisCharts.weeklyLoad(report)?.description == "Obciążenie tygodniowe (punkty): Grom — 1 pomiarów, od 152 pkt do 152 pkt")
        #expect(RideAnalysisCharts.conditionSpeed(report)?.description
            == "Postęp kondycji: prędkość: Kłus — 1 pomiarów, od 12 km/h do 12 km/h; Galop — 1 pomiarów, od 18 km/h do 18 km/h")
    }

    @Test func chartsWithoutDataAreNotCreatedAndEmptySeriesAreSkipped() throws {
        #expect(RideAnalysisCharts.all(empty).isEmpty)
        #expect(RideAnalysisCharts.conditionCadence(empty) == nil)
        #expect(try RideAnalysisCharts.conditionSpeed(golden("ostrzezenie-obciazenia"))?.series.map(\.name) == ["Kłus"])
    }
}
