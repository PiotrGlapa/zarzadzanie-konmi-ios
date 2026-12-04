// Przypadki brzegowe raportu „Analiza jazd”, których pliki wzorcowe nie obejmują (pusty zbiór, jeździec bez jazd, dzielenie przez zero
// w średnich, filtry, granica progu ostrzeżenia, odpoczynek przy „dziś” przed końcem zakresu, remisy rekordów, przedziały pogody) oraz
// zasilanie z magazynu — port `RideAnalysisCalculatorTest.kt` z Androida 3.0.2. Kolejność nazw (`PolishNames`) sprawdzana jak
// `PolishNameOrderTest.kt` (oczekiwania serwera: .NET/ICU, pl-PL bez rozróżniania wielkości liter).
// Test miesiąca przy obcych ustawieniach regionalnych nie ma odpowiednika: klucz `yyyy-MM` powstaje bez ustawień regionalnych.

import Foundation
import Testing
@testable import HorselyCore

/// Budowniczy jazd testowych (`ride(...)` z testu Androida); wartości wbudowane: wagi 1 / 2 / 3, podjazd 1 pkt / 10 m, próg 30 %,
/// ciężka od 60 — minuta stępa to 1 punkt.
enum RideAnalysisSample {
    static let today = date("2026-09-30")

    static func decimal(_ text: String) -> Decimal { DecimalText.parse(text)! }

    static func date(_ text: String) -> LocalDate { LocalDate(text)! }

    static func ride(
        _ id: String, _ day: String, horse: String = "grom", horseName: String = "Grom", rider: String? = nil, riderName: String? = nil,
        type: String = "teren", walk: Int = 0, trot: Int = 0, canter: Int = 0, climb: Int? = nil, distance: Int = 1000,
        maxSpeed: String? = nil, longestCanter: Int = 0, trotSpeed: String? = nil, trotCadence: String? = nil, avgSpeed: String? = nil,
        weather: WeatherStatus = WeatherStatus.none, temperature: String? = nil, version: Int = 1
    ) -> RideInput {
        let total = walk + trot + canter
        // Zapisane punkty i wagi są celowo inne niż bieżące — raport liczy punkty od nowa.
        let recording = Recording(
            id: id, trainingId: id, version: version, startedAt: InstantText.epoch, endedAt: InstantText.epoch, timeZone: "Europe/Warsaw",
            totalSeconds: total, movingSeconds: total, stoppedSeconds: 0, pausedSeconds: 0, distanceMeters: distance,
            avgMovingSpeedKmh: avgSpeed.map(decimal), maxSpeedKmh: maxSpeed.map(decimal), elevationGainM: climb,
            walkSeconds: walk, walkMeters: 0, trotSeconds: trot, trotMeters: 0, canterSeconds: canter, canterMeters: 0,
            trotAvgSpeedKmh: trotSpeed.map(decimal), trotAvgCadence: trotCadence.map(decimal), canterCount: canter > 0 ? 1 : 0,
            longestCanterSeconds: longestCanter, longestCanterMeters: 0, loadPoints: decimal("999.0"),
            gaitThresholdsUsed: GaitThresholds(stopMaxKmh: decimal("1.5"), walkMaxKmh: decimal("7"), trotMaxKmh: decimal("15")),
            loadParamsUsed: LoadParams(weightWalk: 9, weightTrot: 9, weightCanter: 9, climbPer10m: 9),
            accelerometerUsed: false, weatherStatus: weather, weatherTempC: temperature.map(decimal), trimmedStartSeconds: 0,
            trimmedEndSeconds: 0, algorithmVersion: 1, source: [:], trackFormat: "zk-track/1", pointCount: 2, segments: []
        )
        return RideInput(
            trainingId: id, recordingId: id, horseId: horse, horseName: horseName, riderContactId: rider, riderName: riderName ?? rider,
            trainingTypeId: type, trainingDate: date(day), recording: recording
        )
    }

    static func compute(
        _ rides: [RideInput], _ query: RideAnalysisQuery = RideAnalysisQuery(), profiles: [String: RideProfile] = [:],
        now: LocalDate = RideAnalysisSample.today
    ) -> RideAnalysisReport {
        RideAnalysisCalculator.compute(rides: rides, defaults: .builtIn, profiles: profiles, query: query, today: now)
    }
}

struct RideAnalysisCalculatorTests {
    private typealias Sample = RideAnalysisSample

    private func date(_ text: String) -> LocalDate { Sample.date(text) }

    private func minutes(_ count: Int) -> Int { count * 60 }

    private func text(_ value: Decimal?) -> String? { value.map(DecimalText.text) }

    private func csvBody(_ report: RideAnalysisReport) -> String {
        String(decoding: RideAnalysisCsv.write(report).dropFirst(3), as: UTF8.self)
    }

    @Test func anEmptySetOfRidesGivesAnEmptyReport() {
        let report = Sample.compute([])

        #expect(report.rideCount == 0)
        #expect(report.distanceMeters == 0)
        #expect(report.totalSeconds == 0)
        #expect(report.months.isEmpty && report.load.isEmpty && report.condition.isEmpty && report.rest.isEmpty)
        #expect(report.riders.isEmpty && report.routes.isEmpty && report.weather.isEmpty)
        #expect(report.records == RideRecords(longestDistance: nil, longestDuration: nil, longestCanter: nil, maxSpeed: nil))
    }

    @Test func theCsvOfAnEmptyReportIsTheHeaderOnly() {
        let bytes = RideAnalysisCsv.write(Sample.compute([]))

        #expect(Array(bytes.prefix(3)) == [0xEF, 0xBB, 0xBF])
        #expect(
            String(decoding: bytes.dropFirst(3), as: UTF8.self)
                == "Miesiąc;Jazdy;Dystans (km);Czas (min);Przewyższenie (m);Stęp (min);Kłus (min);Galop (min)\r\n"
        )
    }

    @Test func csvRoundsDistanceToATenthOfAKmAndTimeToWholeMinutesHalfUp() {
        let rides = [Sample.ride("a", "2026-09-01", walk: 90, trot: 89, canter: 30, climb: 7, distance: 12_950)]

        // 12,95 km → 13,0 (połowa w górę); 209 s → 3 min; stęp 90 s → 2 min, kłus 89 s → 1 min, galop 30 s → 1 min
        #expect(csvBody(Sample.compute(rides)).components(separatedBy: "\r\n").dropFirst() == ["2026-09;1;13,0;3;7;2;1;1", ""])
    }

    @Test func theCsvTableHasTheTitleOfTheReport() {
        let table = RideAnalysisCsv.table(Sample.compute([]))

        #expect(table.title == "Analiza jazd")
        #expect(table.columns.map(\.kind) == [.text, .integer, .decimal1, .minutes, .integer, .minutes, .minutes, .minutes])
    }

    @Test func aRiderWithoutRidesInTheFilterGivesAnEmptyReport() {
        let rides = [Sample.ride("a", "2026-09-01", rider: "jan", walk: minutes(30)), Sample.ride("b", "2026-09-02", walk: minutes(20))]

        let report = Sample.compute(rides, RideAnalysisQuery(riderId: "anna"))

        #expect(report.rideCount == 0)
        #expect(report.load.isEmpty && report.riders.isEmpty && report.rest.isEmpty)
    }

    @Test func anUnknownHorseOrTrainingTypeGivesAnEmptyReportNotAnError() {
        let rides = [Sample.ride("a", "2026-09-01", walk: minutes(30))]

        #expect(Sample.compute(rides, RideAnalysisQuery(horseId: "nikt")).rideCount == 0)
        #expect(Sample.compute(rides, RideAnalysisQuery(trainingTypeId: "nic")).rideCount == 0)
    }

    @Test func aHorseWithRidesOnlyBeforeFromIsNotListedButItsRidesFeedTheWindowOfTheWarning() throws {
        let rides = [
            Sample.ride("old", "2026-08-20", walk: minutes(100)),
            Sample.ride("a", "2026-09-14", walk: minutes(131)),
            Sample.ride("b", "2026-09-14", horse: "hebe", horseName: "Hebe", walk: minutes(10)),
        ]

        let report = Sample.compute(rides, RideAnalysisQuery(from: date("2026-09-14"), to: date("2026-09-30")))

        #expect(report.load.map(\.horseName) == ["Grom", "Hebe"])
        #expect(try #require(report.load.first).warnings.map(\.date) == [date("2026-09-14")], "jazda 08-20 (D−25) liczy się do średniej")
        #expect(try #require(report.load.last).warnings.isEmpty)
    }

    @Test func conditionAndWeatherAveragesWithoutDataAreNilAndNeverDivideByZero() throws {
        // Prędkość kłusa wpisana, ale kłus trwał 0 s → suma wag 0; pogoda pobrana bez prędkości; pogoda bez temperatury pominięta.
        let rides = [
            Sample.ride("a", "2026-09-01", walk: minutes(10), trot: 0, trotSpeed: "12.00", trotCadence: "140.0", weather: .fetched, temperature: "10.0"),
            Sample.ride("b", "2026-09-02", walk: minutes(10), avgSpeed: "6.00", weather: .fetched),
        ]

        let report = Sample.compute(rides)

        #expect(report.condition == [RideCondition(month: "2026-09", trotAvgSpeedKmh: nil, trotAvgCadence: nil, canterAvgSpeedKmh: nil, canterAvgCadence: nil)])
        #expect(report.weather.count == 1)
        let weather = try #require(report.weather.first)
        #expect(weather.band == "5-15")
        #expect(weather.rideCount == 1)
        #expect(weather.avgMovingSpeedKmh == nil)
    }

    @Test func conditionWeightsByTheSecondsOfTheGaitAndRoundsHalfUpToTwoPlaces() throws {
        let rides = [
            Sample.ride("a", "2026-09-01", trot: 1, trotSpeed: "10.00", trotCadence: "100.00"),
            Sample.ride("b", "2026-09-02", trot: 2, trotSpeed: "11.00", trotCadence: "101.00"),
            Sample.ride("c", "2026-09-03", trot: 5), // bez wartości — nie wchodzi do średniej ani do wag
        ]

        let condition = try #require(Sample.compute(rides).condition.first)

        #expect(text(condition.trotAvgSpeedKmh) == "10.67") // (10·1 + 11·2) / 3 = 10,666…
        #expect(text(condition.trotAvgCadence) == "100.67")
    }

    @Test func filtersByDatesAreInclusiveAndByTrainingTypeHorseAndRider() {
        let rides = [
            Sample.ride("a", "2026-08-31", walk: minutes(10)),
            Sample.ride("b", "2026-09-01", rider: "jan", walk: minutes(10)),
            Sample.ride("c", "2026-09-30", rider: "jan", type: "ujezdzenie", walk: minutes(10)),
            Sample.ride("d", "2026-10-01", walk: minutes(10)),
            Sample.ride("e", "2026-09-15", horse: "hebe", horseName: "Hebe", rider: "jan", walk: minutes(10)),
        ]
        func ids(_ query: RideAnalysisQuery) -> [String] { Sample.compute(rides, query).routes.map(\.trainingId) }

        #expect(ids(RideAnalysisQuery(from: date("2026-09-01"), to: date("2026-09-30"))) == ["b", "e", "c"])
        #expect(ids(RideAnalysisQuery(trainingTypeId: "ujezdzenie")) == ["c"])
        #expect(ids(RideAnalysisQuery(horseId: "hebe")) == ["e"])
        #expect(ids(RideAnalysisQuery(riderId: "jan")) == ["b", "e", "c"], "jazda bez jeźdźca nie przechodzi filtra jeźdźca")
    }

    @Test func routesAndRidesAreOrderedByDateThenByTheIdOfTheTrainingInLowerCase() {
        let rides = [
            Sample.ride("b-ride", "2026-09-02", walk: minutes(10), version: 3),
            Sample.ride("A-ride", "2026-09-02", walk: minutes(10)),
            Sample.ride("c-ride", "2026-09-01", walk: minutes(10)),
        ]

        let routes = Sample.compute(rides).routes

        #expect(routes.map(\.trainingId) == ["c-ride", "A-ride", "b-ride"])
        #expect(routes.last?.version == 3)
    }

    @Test func theWarningIsNotRaisedWhenTheLast7DaysEqualTheLimitAndIsRaisedJustAboveIt() throws {
        // Średnia tygodniowa 100 (4 jazdy po 100 min w oknie [D−34, D−7]), próg 30 % → limit 130,0; D = poniedziałek 2026-09-14.
        let window = ["2026-08-12", "2026-08-19", "2026-08-26", "2026-09-02"].enumerated().map { index, day in
            Sample.ride("w\(index)", day, walk: minutes(100))
        }
        let query = RideAnalysisQuery(from: date("2026-09-14"), to: date("2026-09-14"))

        let atLimit = Sample.compute(window + [Sample.ride("d", "2026-09-14", walk: minutes(130))], query)
        let above = Sample.compute(window + [Sample.ride("d", "2026-09-14", walk: minutes(130) + 6)], query) // 130,1 pkt

        #expect(try #require(atLimit.load.first).warnings.isEmpty, "130,0 = limit → bez ostrzeżenia")
        #expect(try #require(above.load.first).warnings.count == 1)
        let warning = try #require(above.load.first?.warnings.first)
        #expect(text(warning.last7DaysPoints) == "130.1")
        #expect(text(warning.weeklyAverage28Days) == "100.0")
        #expect(text(warning.limit) == "130.0")
    }

    @Test func theBaselineWindowStarts34DaysBeforeTheDayAndEnds7DaysBeforeIt() throws {
        let query = RideAnalysisQuery(from: date("2026-09-14"), to: date("2026-09-14"))
        func warnings(_ day: String) throws -> Int {
            let rides = [Sample.ride("o", day, walk: minutes(40)), Sample.ride("d", "2026-09-14", walk: minutes(100))]
            return try #require(Sample.compute(rides, query).load.first).warnings.count
        }

        // D−35 = 08-10 poza oknem, D−34 = 08-11 w oknie; D−7 = 09-07 w oknie; D−6 = 09-08 to już „ostatnie 7 dni”.
        #expect(try warnings("2026-08-10") == 0)
        #expect(try warnings("2026-08-11") == 1)
        #expect(try warnings("2026-09-07") == 1)
        #expect(try warnings("2026-09-08") == 0, "D−6 jest w ostatnich 7 dniach, nie w średniej")
    }

    @Test func aWarningNeedsAPositiveBaseline() throws {
        let report = Sample.compute([Sample.ride("a", "2026-09-14", walk: minutes(500))])

        #expect(try #require(report.load.first).warnings.isEmpty)
    }

    @Test func pointsUseTheCurrentParametersOfTheHorseNotTheStoredOnes() throws {
        // Zapisane loadPoints 999 i wagi 9/9/9/9 nie wchodzą do liczenia; koń ma własną wagę kłusa 2,5 i próg ciężkiej jazdy 50.
        let rides = [Sample.ride("a", "2026-09-01", walk: minutes(30), trot: minutes(20), climb: 10)]

        let report = Sample.compute(rides, profiles: ["grom": RideProfile(loadWeightTrot: Sample.decimal("2.5"), heavyRidePoints: 50)])

        let load = try #require(report.load.first)
        #expect(load.weeks.map { text($0.points) } == ["81.0"]) // 30 + 20·2,5 + 1·1
        #expect(load.parameters.ownFields == ["loadWeightTrot", "heavyRidePoints"])
        #expect(text(load.parameters.weightTrot) == "2.5")
        #expect(load.parameters.heavyRidePoints == 50)
        #expect(report.rest.first?.lastHeavyRideDate == date("2026-09-01"), "81 ≥ 50 → ciężka")
    }

    @Test func restCountsUpToTodayWhenToLiesInTheFutureAndIgnoresRidesAfterToday() throws {
        let rides = [
            Sample.ride("a", "2026-09-01", walk: minutes(70)), Sample.ride("b", "2026-09-04", walk: minutes(10)),
            Sample.ride("c", "2026-09-08", walk: minutes(10)),
        ]

        let report = Sample.compute(rides, RideAnalysisQuery(from: date("2026-09-01"), to: date("2026-12-31")), now: date("2026-09-05"))

        let rest = try #require(report.rest.first)
        #expect(rest.lastHeavyRideDate == date("2026-09-01"))
        #expect(rest.daysSinceLastHeavyRide == 4)
        #expect(rest.daysWithoutRide == 3, "09-01…09-05 = 5 dni, jazdy 09-01 i 09-04; jazda 09-08 po „dziś” się nie liczy")
    }

    @Test func restCountsUpToTheEndOfTheRangeWhenItLiesInThePast() throws {
        let report = Sample.compute([Sample.ride("a", "2026-09-01", walk: minutes(70))], RideAnalysisQuery(to: date("2026-09-10")))

        let rest = try #require(report.rest.first)
        #expect(rest.daysSinceLastHeavyRide == 9)
        #expect(rest.daysWithoutRide == 9, "bez from początek to pierwsza jazda konia: 09-01…09-10 = 10 dni − 1")
    }

    @Test func restHasNoDaysWhenAllRidesOfTheHorseLieAfterToday() throws {
        let report = Sample.compute(
            [Sample.ride("a", "2026-09-12", walk: minutes(70))], RideAnalysisQuery(from: date("2026-09-10")), now: date("2026-09-05")
        )

        let rest = try #require(report.rest.first)
        #expect(rest.lastHeavyRideDate == nil)
        #expect(rest.daysSinceLastHeavyRide == nil)
        #expect(rest.daysWithoutRide == 0)
    }

    @Test func theLastHeavyRideIsTheLatestOneAtOrAboveTheThreshold() {
        let rides = [
            Sample.ride("a", "2026-09-01", walk: minutes(60)), Sample.ride("b", "2026-09-03", walk: minutes(59)),
            Sample.ride("c", "2026-09-02", walk: minutes(60)),
        ]

        #expect(Sample.compute(rides).rest.first?.lastHeavyRideDate == date("2026-09-02"), "60,0 = próg też jest ciężka; 59 nie")
    }

    @Test func aTieOfRecordsGoesToTheEarlierDateThenToTheSmallerIdAndValuesAtZeroGiveNoRecord() {
        let rides = [
            Sample.ride("b-ride", "2026-09-02", walk: minutes(10), distance: 5000, maxSpeed: "20.00"),
            Sample.ride("A-ride", "2026-09-02", walk: minutes(10), distance: 5000, maxSpeed: "20.00"),
            Sample.ride("late", "2026-09-05", walk: minutes(10), distance: 5000, maxSpeed: "20.00"),
            Sample.ride("early", "2026-09-01", walk: minutes(10), distance: 5000, maxSpeed: "19.99"),
        ]

        let records = Sample.compute(rides).records

        #expect(records.longestDistance?.trainingId == "early", "najwcześniejsza data")
        #expect(records.maxSpeed?.trainingId == "A-ride", "ta sama data i wartość → mniejszy id małymi literami")
        #expect(text(records.maxSpeed?.value) == "20.00")
        #expect(records.longestCanter == nil, "żadna jazda nie ma galopu")
    }

    @Test func theWeatherBandsSplitAt5And15And25DegreesAndKeepTheirOrder() {
        let rides = [
            Sample.ride("a", "2026-09-01", walk: minutes(10), avgSpeed: "5.00", weather: .fetched, temperature: "25.0"),
            Sample.ride("b", "2026-09-02", walk: minutes(10), weather: .fetched, temperature: "14.9"),
            Sample.ride("c", "2026-09-03", walk: minutes(10), weather: .fetched, temperature: "15.0"),
            Sample.ride("d", "2026-09-04", walk: minutes(10), weather: .fetched, temperature: "4.9"),
            Sample.ride("e", "2026-09-05", walk: minutes(10), weather: .fetched, temperature: "5.0"),
            Sample.ride("f", "2026-09-06", walk: minutes(10), weather: .pending, temperature: "30.0"),
            Sample.ride("g", "2026-09-07", walk: minutes(10), weather: .failed, temperature: "30.0"),
        ]

        let weather = Sample.compute(rides).weather

        #expect(weather.map(\.band) == ["<5", "5-15", "15-25", ">25"])
        #expect(weather.map(\.rideCount) == [1, 2, 1, 1])
        #expect(text(weather.last?.avgMovingSpeedKmh) == "5.00")
    }

    @Test func ridersWithEqualDistanceAreOrderedByNameWithRidesWithoutARiderAmongThem() {
        let rides = [
            Sample.ride("a", "2026-09-01", rider: "anna", riderName: "Żaneta", walk: minutes(10), distance: 3000),
            Sample.ride("b", "2026-09-02", rider: "jan", riderName: "Ola", walk: minutes(10), distance: 3000),
            Sample.ride("c", "2026-09-03", walk: minutes(10), distance: 3000),
        ]

        let riders = Sample.compute(rides).riders

        // Równy dystans → po nazwie w polskiej kolejności: „Bez jeźdźca” < „Ola” < „Żaneta”.
        #expect(riders.map(\.riderContactId) == [nil, "jan", "anna"])
        #expect(riders.first?.riderName == "Bez jeźdźca")
    }

    @Test func theWholeReportIsComputedFromTheSummaryAndATrimmedRecordingCountsAsSaved() {
        // Nagranie po przycięciu ma w podsumowaniu już przycięte czasy i dystans — raport ich nie koryguje.
        var trimmed = Sample.ride("a", "2026-09-01", walk: minutes(10), distance: 1500)
        trimmed.recording.trimmedStartSeconds = 120
        trimmed.recording.trimmedEndSeconds = 30

        let report = Sample.compute([trimmed])

        #expect(report.totalSeconds == 600)
        #expect(report.distanceMeters == 1500)
    }

    @Test func horsesAndRidersWithASpaceOrAHyphenAreOrderedLikeOnTheServerAndEqualNamesById() {
        let rides = [
            Sample.ride("a", "2026-09-01", horse: "h3", horseName: "Annabella Kowal", rider: "r2", riderName: "Olaf", walk: minutes(10)),
            Sample.ride("b", "2026-09-02", horse: "h2", horseName: "Anna Kowal", rider: "r1", riderName: "Ola-Maria", walk: minutes(10)),
            Sample.ride("c", "2026-09-03", horse: "h1", horseName: "Anna Kowal", walk: minutes(10)),
            Sample.ride("d", "2026-09-04", horse: "h4", horseName: "Ala Ma", walk: minutes(10)),
            Sample.ride("e", "2026-09-05", horse: "h5", horseName: "Alama", walk: minutes(10)),
        ]

        let report = Sample.compute(rides)

        #expect(report.load.map(\.horseId) == ["h4", "h5", "h1", "h2", "h3"])
        #expect(report.rest.map(\.horseId) == ["h4", "h5", "h1", "h2", "h3"])
        #expect(report.riders.map(\.riderContactId) == [nil, "r1", "r2"])
        #expect(report.riders.map(\.riderName) == ["Bez jeźdźca", "Ola-Maria", "Olaf"])
    }

    // MARK: - Kolejność nazw (jak na serwerze)

    @Test func namesSortLikeThePolishAlphabetWithoutRegardToCase() {
        let input = [
            "Żółtko", "Źrebak Łatek", "Ósemka", "ósemka", "Ola", "ola", "Ąbel", "Abel", "Zorro", "Źdźbło", "Żaba", "Łódź", "Lord", "Ćma",
            "Cezar", "Śnieżka", "Sara", "Ęga", "Ewa", "Ńuta", "Nuta", "Zorba", "Aaron", "ZZ top",
        ]
        // „ósemka”/„Ósemka” i „Ola”/„ola” są równe — sortowanie stabilne zostawia kolejność wejściową.
        let expected = [
            "Aaron", "Abel", "Ąbel", "Cezar", "Ćma", "Ewa", "Ęga", "Lord", "Łódź", "Nuta", "Ńuta", "Ola", "ola", "Ósemka", "ósemka", "Sara",
            "Śnieżka", "Zorba", "Zorro", "ZZ top", "Źdźbło", "Źrebak Łatek", "Żaba", "Żółtko",
        ]

        #expect(input.stableSorted { PolishNames.isOrdered($0, before: $1) } == expected)
        #expect(PolishNames.compare("ola", "OLA") == .orderedSame)
        #expect(PolishNames.compare("źrebak", "ŹREBAK") == .orderedSame)
    }

    @Test(arguments: [
        ("Ala", "Ala 2"), ("Ala 2", "Ala Ma"), ("Ala Ma", "Ala-Ma"), ("Ala-Ma", "Ala2"), ("Ala2", "AlaMa"),
        ("Anna Kowal", "Annabella Kowal"), ("Ala Ma", "Alama"), ("Ola-Maria", "Olaf"),
        ("Koń 2", "Koń A"), ("Koń 10", "Koń 2"), ("Koń 2", "Koń2"),
        ("Abel Zz", "Ąbel Z"), ("Ąbel", "Bela"), ("Abel", "Ąbel"),
    ])
    func spacesPunctuationAndDigitsOrderLikeOnTheServer(first: String, second: String) {
        #expect(PolishNames.compare(first, second) == .orderedAscending, "„\(first)” przed „\(second)”")
        #expect(PolishNames.compare(second, first) == .orderedDescending, "„\(second)” po „\(first)”")
    }

    // MARK: - Zasilanie z magazynu

    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!

    private func horse(_ id: String, _ name: String) -> LocalHorse {
        LocalHorse(id: id, createdAt: stamp, updatedAt: stamp, version: 1, name: name)
    }

    private func training(_ id: String, _ horseId: String, _ day: String, rider: String? = nil, type: String = "teren") -> LocalTraining {
        LocalTraining(
            id: id, createdAt: stamp, updatedAt: stamp, version: 1, horseId: horseId, trainingDate: date(day), trainingTypeId: type,
            riderContactId: rider
        )
    }

    private func recording(of training: LocalTraining, walk: Int, trot: Int = 0) -> LocalTrainingRecording {
        var recording = Sample.ride("rec-\(training.id)", training.trainingDate.description, walk: walk, trot: trot).recording
        recording.trainingId = training.id
        return LocalTrainingRecording(recording: recording, horseId: training.horseId, trainingDate: training.trainingDate)
    }

    private func source(_ records: [any LocalRecord], trashed: [any LocalRecord] = []) -> InMemoryRecordSource {
        InMemoryRecordSource(
            rows: records.map { SourceRow(record: $0, dateKey: $0.dateKey) }
                + trashed.map { SourceRow(record: $0, dateKey: $0.dateKey, isDeleted: true) }
        )
    }

    @Test func localReportsBuildTheRidesFromTheStoreWithNamesDefaultsAndProfiles() throws {
        let first = training("t1", "h1", "2026-09-01", rider: "c1")
        let second = training("t2", "h2", "2026-09-02")
        let trashed = training("t3", "h1", "2026-09-03", rider: "c1")
        var defaults = RideDefaults.builtIn
        defaults.loadWeightWalk = 2
        defaults.version = 4
        let store = source(
            [
                horse("h1", "Grom"), horse("h2", "Ćma"),
                LocalContact(id: "c1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Jan Kowalski"),
                first, second, recording(of: first, walk: minutes(10), trot: minutes(10)), recording(of: second, walk: minutes(10)),
                // Nagranie bez treningu nie wchodzi do raportu.
                recording(of: training("zniknal", "h1", "2026-09-04"), walk: minutes(30)),
                LocalHorseRideProfile(horseId: "h1", profile: RideProfile(loadWeightTrot: 3)),
                LocalRideDefaults(defaults: defaults),
            ],
            // Trening w koszu razem z nagraniem.
            trashed: [trashed, recording(of: trashed, walk: minutes(30))]
        )

        let report = try LocalReports(source: store).rideAnalysis(RideAnalysisQuery(), today: Sample.today)

        #expect(report.rideCount == 2)
        #expect(report.load.map(\.horseName) == ["Ćma", "Grom"], "polska kolejność nazw koni")
        let grom = try #require(report.load.first { $0.horseId == "h1" })
        #expect(grom.weeks.map { text($0.points) } == ["50.0"], "10 min stępa · 2 (ustawienia) + 10 min kłusa · 3 (profil konia)")
        #expect(grom.parameters.ownFields == ["loadWeightTrot"])
        #expect(report.riders.map(\.riderName).sorted() == ["Bez jeźdźca", "Jan Kowalski"])
        #expect(report.routes.map(\.trainingId) == ["t1", "t2"])
        #expect(report.routes.map(\.recordingId) == ["rec-t1", "rec-t2"])
    }

    @Test func localReportsWithNoSavedSettingsUseTheBuiltInValuesAndHonourTheFilters() throws {
        let first = training("t1", "h1", "2026-09-01")
        let second = training("t2", "h1", "2026-09-10", type: "ujezdzenie")
        let reports = LocalReports(source: source([
            horse("h1", "Grom"), first, second, recording(of: first, walk: minutes(10)), recording(of: second, walk: minutes(10)),
        ]))

        let fromDate = try reports.rideAnalysis(RideAnalysisQuery(horseId: "h1", from: date("2026-09-05")), today: Sample.today)
        let byType = try reports.rideAnalysis(RideAnalysisQuery(trainingTypeId: "teren"), today: Sample.today)

        #expect(fromDate.routes.map(\.trainingId) == ["t2"])
        #expect(fromDate.load.first?.weeks.map { text($0.points) } == ["10.0"])
        #expect(byType.routes.map(\.trainingId) == ["t1"])
        #expect(byType.rest.count == 1)
    }

    /// Okno obciążenia sięga 34 dni przed `from` także w zapytaniu do magazynu.
    @Test func localReportsReadTheWindowBeforeFromFromTheStore() throws {
        let old = training("old", "h1", "2026-08-11")
        let new = training("new", "h1", "2026-09-14")
        let reports = LocalReports(source: source([
            horse("h1", "Grom"), old, new, recording(of: old, walk: minutes(40)), recording(of: new, walk: minutes(100)),
        ]))

        let report = try reports.rideAnalysis(RideAnalysisQuery(from: date("2026-09-14")), today: Sample.today)

        #expect(report.rideCount == 1)
        #expect(report.load.first?.warnings.map(\.date) == [date("2026-09-14")])
    }
}
