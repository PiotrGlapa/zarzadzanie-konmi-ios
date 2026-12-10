import HorselyCore
import HorselyKit
import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import Horsely

// Raport „Analiza jazd” w aplikacji (Task 29 = Android 3.0.2 `RideAnalysisScreenTest.kt`): filtry, błędy, mapa tras, wzmianka „Z nagraniem”
// w innych raportach i zrzuty ekranu. Liczby raportu sprawdzają wzorce w HorselyCore, a program i pamięć — `ReportRepositoryRideTests`.
// Kafli map nie ma na zrzutach (`rideMapTiles` wyłączone — trasy rysuje płótno).

/// Jazdy do testów raportu (tryb samodzielny, dziś 2026-10-05): Grom z narastającym obciążeniem, Iskra z jedną jazdą skokową.
@MainActor
enum RideAnalysisSeed {
    struct Seeded {
        let grom: String
        let anna: String
        /// `id` treningów z nagraniem w kolejności `rides`.
        let trainingIds: [String]
    }

    private struct Ride {
        let horse: String
        let date: String
        let type: String
        let walk: Int
        let trot: Int
        let canter: Int
        let temperature: Int
    }

    private static let rides = [
        Ride(horse: "Grom", date: "2026-08-31", type: "Ujeżdżenie", walk: 900, trot: 300, canter: 0, temperature: 22),
        Ride(horse: "Grom", date: "2026-09-07", type: "Ujeżdżenie", walk: 900, trot: 300, canter: 0, temperature: 18),
        Ride(horse: "Iskra", date: "2026-09-10", type: "Skoki", walk: 1200, trot: 600, canter: 120, temperature: 17),
        Ride(horse: "Grom", date: "2026-09-14", type: "Ujeżdżenie", walk: 900, trot: 420, canter: 60, temperature: 14),
        Ride(horse: "Grom", date: "2026-09-28", type: "Skoki", walk: 3000, trot: 1500, canter: 300, temperature: 12),
        Ride(horse: "Grom", date: "2026-10-02", type: "Ujeżdżenie", walk: 3600, trot: 1800, canter: 420, temperature: 9),
    ]

    static func seed(_ env: AppEnvironment) async throws -> Seeded {
        let horses = try await SnapshotHorses.seed(env)
        try await env.entries.seedDictionariesIfNeeded()
        let dictionary = try await env.entries.allDictionaryItems()
        let saved = try await env.entries.saveContact(ContactInput(name: "Anna Nowak", types: [.rider]))
        let anna = try XCTUnwrap(saved.saved?.record?.id)
        var ids: [String] = []
        for (index, ride) in rides.enumerated() {
            let horse = try XCTUnwrap(horses.first { $0.name == ride.horse }?.id)
            let type = try XCTUnwrap(dictionary.first { $0.dictionaryType == .trainingType && $0.value == ride.type }?.id)
            let trainingId = try await training(env, horse: horse, date: ride.date, type: type, rider: anna)
            try await env.recordings.create(trainingId: trainingId, recording: recording(ride, index: index), track: track(index))
            ids.append(trainingId)
        }
        let grom = try XCTUnwrap(horses.first { $0.name == "Grom" }?.id)
        return Seeded(grom: grom, anna: anna, trainingIds: ids)
    }

    /// Trening bez nagrania (także jako trening pod nagranie).
    @discardableResult
    static func training(_ env: AppEnvironment, horse: String, date: String, type: String, rider: String) async throws -> String {
        var training = TrainingInput()
        training.horseId = horse
        training.riderContactId = rider
        training.trainingDate = LocalDate(date)
        training.trainingTypeId = type
        training.durationMinutes = 60
        let input = training
        let created = try await env.entries.perform { $0.createTraining(input) }
        return try XCTUnwrap(created.saved?.record?.id)
    }

    private static func recording(_ ride: Ride, index: Int) -> Recording {
        var recording = RideDetailFixtures.ride(seconds: 60).toRecording(source: FinishedRide.source(appVersion: "test"))
        recording.walkSeconds = ride.walk
        recording.trotSeconds = ride.trot
        recording.canterSeconds = ride.canter
        recording.walkMeters = ride.walk * 3 / 2
        recording.trotMeters = ride.trot * 33 / 10
        recording.canterMeters = ride.canter * 47 / 10
        recording.distanceMeters = recording.walkMeters + recording.trotMeters + recording.canterMeters
        recording.movingSeconds = ride.walk + ride.trot + ride.canter
        recording.stoppedSeconds = 300
        recording.pausedSeconds = 0
        recording.totalSeconds = recording.movingSeconds + 300
        recording.avgMovingSpeedKmh = Decimal(80 + index * 2) / 10
        recording.maxSpeedKmh = Decimal(200 + index * 7) / 10
        recording.elevationGainM = 20 + index * 15
        recording.walkAvgSpeedKmh = Decimal(54) / 10
        recording.walkAvgCadence = nil
        recording.trotAvgSpeedKmh = Decimal(110 + index * 3) / 10
        recording.trotAvgCadence = Decimal(144 + index)
        recording.canterAvgSpeedKmh = ride.canter > 0 ? Decimal(170 + index) / 10 : nil
        recording.canterAvgCadence = nil
        recording.longestCanterSeconds = ride.canter / 2
        recording.longestCanterMeters = ride.canter * 47 / 20
        recording.weatherStatus = .fetched
        recording.weatherTempC = Decimal(ride.temperature)
        return recording
    }

    /// Pętla przesunięta dla każdej jazdy, więc trasy na mapie nakładają się tylko częściowo.
    private static func track(_ index: Int) -> Track {
        let base = FinishRideFixtures.ride(seconds: 900, pause: nil).track
        let shift = Double(index)
        let points = base.points.map { point in
            TrackPoint(
                tMillis: point.tMillis, lat: point.lat + 0.0004 * shift, lon: point.lon + 0.0009 * shift, altM: point.altM,
                speedMs: point.speedMs, hAccM: point.hAccM, cadence: nil, intensity: nil
            )
        }
        return Track(startedAtMillis: base.startedAtMillis, points: points, pauses: [])
    }
}

/// Co o trasy pytał model mapy; `missing` — których nie ma i nie da się pobrać.
private actor RouteLog {
    private(set) var requested: [String] = []
    private var missing: Set<String> = []

    func setMissing(_ ids: Set<String>) { missing = ids }

    func read(_ id: String) -> Bool {
        requested.append(id)
        return !missing.contains(id)
    }
}

/// Odpowiedź programu wstrzymana do `open()`.
@MainActor
private final class ResponseGate {
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }

    /// Czeka, aż ktoś poprosi o odpowiedź.
    func waitUntilAsked(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 1000 where continuation == nil { await Task.yield() }
        XCTAssertNotNil(continuation, "nikt nie czeka na odpowiedź", file: file, line: line)
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}

/// Filtry, błędy, treść raportu z danych w telefonie, wzmianka „Z nagraniem” i eksport.
@MainActor
final class RideAnalysisLogicTests: XCTestCase {
    func testDefaultFilterIsLastTwelveMonthsAndCarriedFilterIsCustom() throws {
        let today = try XCTUnwrap(LocalDate("2026-10-05"))
        let query = RideReportFilter().query(today: today)
        XCTAssertEqual(query, RideAnalysisQuery(from: LocalDate("2025-11-01"), to: LocalDate("2026-10-31")))

        let carried = RideAnalysisQuery(horseId: "h1", riderId: "c1", from: LocalDate("2026-09-01"), to: LocalDate("2026-09-30"))
        let filter = RideReportFilter(carried: carried)
        XCTAssertEqual(filter.period, .custom)
        XCTAssertEqual(filter.query(today: today), carried)
        // Przeniesiony zakres „wszystko” zostaje bez dat.
        XCTAssertEqual(RideReportFilter(carried: RideAnalysisQuery(horseId: "h1")).query(today: today), RideAnalysisQuery(horseId: "h1"))
    }

    func testFailureTexts() {
        let refused = RideReportFailure(ApiFailure.badResponse)
        XCTAssertNil(refused.titleKey)
        XCTAssertEqual(refused.message, tr("error_server"))

        let offline = RideReportFailure(ReportNeedsConnection())
        XCTAssertEqual(offline.titleKey, "reports_needs_connection_title")
        XCTAssertEqual(offline.message, tr("reports_needs_connection_hint"))
    }

    /// Po zmianie filtrów stary raport nie stoi pod nowym opisem (więc nie da się go też wyeksportować), a spóźniona odpowiedź
    /// poprzedniego zapytania niczego nie nadpisuje. Odświeżenie tego samego zapytania zostawia raport na ekranie.
    func testFilterChangeShowsProgressAndLateAnswerIsIgnored() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideAnalysisSeed.seed(env)
        let all = RideReportFilter().query(today: env.dates.today())
        var filter = RideReportFilter()
        filter.horseId = seeded.grom
        let grom = filter.query(today: env.dates.today())
        let allResult = try await env.reports.rideAnalysis(all)
        let gromResult = try await env.reports.rideAnalysis(grom)
        let model = RideReportModel()
        await model.reload(all) { _ in allResult }
        XCTAssertEqual(model.state(for: all).load.report?.rideCount, 6)
        XCTAssertEqual(model.state(for: all).pdfCharts.count, 5)

        // Nowe filtry bez odpowiedzi (jeszcze przed startem wczytywania i w jego trakcie): sam postęp, bez liczb i wykresów do PDF.
        XCTAssertTrue(model.state(for: grom).load.isLoading)
        XCTAssertTrue(model.state(for: grom).pdfCharts.isEmpty)
        let gate = ResponseGate()
        let slow = Task {
            await model.reload(grom) { _ in
                await gate.wait()
                return gromResult
            }
        }
        await gate.waitUntilAsked()
        XCTAssertTrue(model.state(for: grom).load.isLoading)
        XCTAssertNil(model.state(for: grom).load.report)
        XCTAssertTrue(model.state(for: grom).pdfCharts.isEmpty)

        // Powrót do poprzednich filtrów odpowiada pierwszy; spóźniony raport Groma jest odrzucany.
        await model.reload(all) { _ in allResult }
        gate.open()
        let late = await slow.value
        XCTAssertNil(late)
        XCTAssertEqual(model.state(for: all).load.report?.rideCount, 6)
        XCTAssertTrue(model.state(for: grom).load.isLoading)

        let refresh = Task {
            await model.reload(all) { _ in
                await gate.wait()
                return allResult
            }
        }
        await gate.waitUntilAsked()
        XCTAssertEqual(model.state(for: all).load.report?.rideCount, 6)
        gate.open()
        let refreshed = await refresh.value
        XCTAssertEqual(refreshed?.rideCount, 6)

        // Błąd nowych filtrów: karta błędu bez starych liczb; ponowienie znów pokazuje postęp.
        await model.reload(grom) { _ in throw ApiFailure.badResponse }
        XCTAssertEqual(model.state(for: grom).load.failure, tr("error_server"))
        XCTAssertNil(model.state(for: grom).failureTitleKey)
        XCTAssertTrue(model.state(for: grom).pdfCharts.isEmpty)
        let retry = Task {
            await model.reload(grom) { _ in
                await gate.wait()
                return gromResult
            }
        }
        await gate.waitUntilAsked()
        XCTAssertTrue(model.state(for: grom).load.isLoading)
        gate.open()
        let retried = await retry.value
        XCTAssertEqual(retried?.rideCount, 5)
        XCTAssertEqual(model.state(for: grom).load.report?.rideCount, 5)
    }

    /// Oś dat wykresów liniowych jak w Androidzie: najwcześniejsza i najpóźniejsza data, a jedyna data pośrodku.
    func testTrendChartDateAxis() throws {
        let first = try XCTUnwrap(LocalDate("2026-08-31"))
        let middle = try XCTUnwrap(LocalDate("2026-09-07"))
        let last = try XCTUnwrap(LocalDate("2026-10-05"))
        let axis = RideDateAxis([last, middle, first])
        XCTAssertEqual(axis.ticks.map(\.label), ["31.08.2026", "05.10.2026"])
        XCTAssertEqual(axis.ticks.map(\.anchor), [.topLeading, .topTrailing])
        XCTAssertLessThan(axis.domain.lowerBound, try XCTUnwrap(axis.ticks.first).date)
        XCTAssertGreaterThan(axis.domain.upperBound, try XCTUnwrap(axis.ticks.last).date)

        let single = RideDateAxis([first, first])
        XCTAssertEqual(single.ticks.map(\.label), ["31.08.2026"])
        let tick = try XCTUnwrap(single.ticks.first)
        XCTAssertEqual(tick.anchor, .top)
        XCTAssertEqual(tick.date.timeIntervalSince(single.domain.lowerBound), 86_400)
        XCTAssertEqual(single.domain.upperBound.timeIntervalSince(tick.date), 86_400)
    }

    func testReportShowsWarningAndRecordsLinkTrainings() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideAnalysisSeed.seed(env)
        let report = try await env.reports.rideAnalysis(RideReportFilter().query(today: env.dates.today())).report

        XCTAssertEqual(report.rideCount, 6)
        XCTAssertTrue(RideWarningCard(load: report.load).lines.contains { $0.hasPrefix("Grom — 02.10.2026:") })
        let records = RideAnalysisTexts.records(report)
        XCTAssertEqual(records.map(\.kind), [.distance, .duration, .canter, .speed])
        XCTAssertEqual(records.first?.record.trainingId, seeded.trainingIds.last)
        XCTAssertEqual(records.first?.horseName, "Grom")

        let images = RideChartView.images(report)
        XCTAssertEqual(images.count, 5)
        let pdf = PdfReportRenderer.render(RideAnalysisTexts.pdfTable(report), filterLines: [], dataLine: "", charts: images, appVersion: "test")
        XCTAssertFalse(pdf.isEmpty)
    }

    func testRecordedMentionTexts() {
        XCTAssertEqual(
            RecordedMentionCard(rides: RecordedRides(count: 2, distanceMeters: 12_900), total: 5).text, "Z nagraniem: 2 z 5 treningów · 12,9 km"
        )
        XCTAssertEqual(
            RecordedMentionCard(rides: RecordedRides(count: 1, distanceMeters: 8_500), total: 1).text, "Z nagraniem: 1 z 1 treningu · 8,5 km"
        )
    }
}

/// „Mapa tras” (Android `RideRoutesViewModel`): limit pobierania, ponawianie brakujących, trasy z magazynu.
@MainActor
final class RideRoutesModelTests: XCTestCase {
    private func routes(_ ids: [String]) throws -> [RideRoute] {
        let items = ids.map { #"{"recordingId":"\#($0)","trainingId":"t-\#($0)","version":1}"# }
        return try JSONDecoder().decode([RideRoute].self, from: Data("[\(items.joined(separator: ","))]".utf8))
    }

    private nonisolated static func sample() -> Track {
        let points = (0 ... 2).map { second in
            TrackPoint(tMillis: Int64(second) * 1000, lat: 52 + Double(second) * 0.0001, lon: 21, altM: nil, speedMs: nil, hAccM: nil, cadence: nil, intensity: nil)
        }
        return Track(startedAtMillis: 0, points: points, pauses: [])
    }

    private func model(_ log: RouteLog, local: Set<String> = []) -> RideRoutesModel {
        RideRoutesModel(
            track: { route in await log.read(route.recordingId) ? Self.sample() : nil },
            isLocal: { local.contains($0.recordingId) }
        )
    }

    private func drawing(_ model: RideRoutesModel, file: StaticString = #filePath, line: UInt = #line) -> RideRoutesDrawing? {
        guard case let .ready(drawing) = model.state else {
            XCTFail("trasy nie są gotowe", file: file, line: line)
            return nil
        }
        return drawing
    }

    func testOnlyNewestMissingRoutesDownloadByThemselves() async throws {
        let ids = (1 ... 45).map { "r\($0)" }
        let log = RouteLog()
        let model = model(log)
        model.show(try routes(ids))
        await model.wait()

        XCTAssertEqual(drawing(model)?.loaded, 30)
        XCTAssertEqual(drawing(model)?.total, 45)
        XCTAssertEqual(drawing(model)?.remaining, 15)
        let first = await log.requested
        XCTAssertEqual(Set(first), Set(ids.suffix(30)))

        model.downloadRest()
        await model.wait()
        XCTAssertEqual(drawing(model)?.loaded, 45)
        XCTAssertEqual(drawing(model)?.remaining, 0)
        let all = await log.requested
        XCTAssertEqual(all.count, 45)
    }

    func testLocalRoutesDoNotCountToTheLimit() async throws {
        let local = (1 ... 10).map { "l\($0)" }
        let missing = (1 ... 45).map { "r\($0)" }
        let model = model(RouteLog(), local: Set(local))
        model.show(try routes(local + missing))
        await model.wait()

        XCTAssertEqual(drawing(model)?.loaded, 40)
        XCTAssertEqual(drawing(model)?.remaining, 15)
    }

    func testSameListRetriesOnlyMissingRoutes() async throws {
        let log = RouteLog()
        await log.setMissing(["b"])
        let model = model(log)
        let list = try routes(["a", "b"])
        model.show(list)
        await model.wait()
        XCTAssertEqual(drawing(model)?.loaded, 1)
        XCTAssertEqual(drawing(model)?.lines.count, 1)

        await log.setMissing([])
        model.show(list)
        await model.wait()
        XCTAssertEqual(drawing(model)?.loaded, 2)
        model.show(list)
        await model.wait()
        let requested = await log.requested
        XCTAssertEqual(requested.sorted(), ["a", "b", "b"])

        model.show([])
        XCTAssertEqual(model.state, .hidden)
    }

    /// Task 30: nagranie zmienione w programie (nowa wersja, np. przycięte) nie zostaje na mapie z trasą poprzedniej wersji.
    func testANewVersionOfARecordingLoadsItsRouteAgain() async throws {
        let log = RouteLog()
        let model = model(log)
        let first = try routes(["a"])
        model.show(first)
        await model.wait()
        XCTAssertEqual(drawing(model)?.loaded, 1)

        let changed = try JSONDecoder().decode([RideRoute].self, from: Data(#"[{"recordingId":"a","trainingId":"t-a","version":2}]"#.utf8))
        model.show(changed)
        await model.wait()
        XCTAssertEqual(drawing(model)?.loaded, 1)
        let requested = await log.requested
        XCTAssertEqual(requested, ["a", "a"], "nowa wersja wczytuje trasę od nowa")
    }

    func testRoutesComeFromTheStore() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        _ = try await RideAnalysisSeed.seed(env)
        let report = try await env.reports.rideAnalysis(RideReportFilter().query(today: env.dates.today())).report
        let model = RideRoutesModel(recordings: env.recordings)
        model.show(report.routes)
        await model.wait()

        XCTAssertEqual(drawing(model)?.loaded, 6)
        XCTAssertEqual(drawing(model)?.remaining, 0)
        XCTAssertEqual(drawing(model)?.lines.count, 6)
    }
}

/// Zrzuty ekranu. Nazwa klasy sortuje się po `SectionsSnapshotTests` i `ShellSnapshotTests` (kolejność uruchamiania w jednym procesie).
@MainActor
final class TrainingsRideAnalysisSnapshotTests: XCTestCase {
    private func seeded(_ variant: SnapshotVariant) async throws -> (env: AppEnvironment, data: RideAnalysisSeed.Seeded) {
        let env = makeEnvironment(mode: .standalone, variant: variant)
        return (env, try await RideAnalysisSeed.seed(env))
    }

    private func report(_ env: AppEnvironment) async throws -> RideAnalysisReport {
        try await env.reports.rideAnalysis(RideReportFilter().query(today: env.dates.today())).report
    }

    private func section(_ content: some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.between) { content }
                .padding(Spacing.screenEdge)
        }
        .background(HorselyColor.background)
        .environment(\.rideMapTiles, false)
    }

    func testScreenWithData() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, _) = try await seeded(variant)
            await assertSettledScreen(
                NavigationStack { RideAnalysisReportView() }.environment(env).environment(\.rideMapTiles, false), name: "ride-analysis", variant: variant
            )
        }
    }

    func testScreenWithoutRides() async throws {
        for variant in SnapshotVariant.allCases {
            let env = makeEnvironment(mode: .standalone, variant: variant)
            try await SnapshotHorses.seed(env)
            await assertSettledScreen(NavigationStack { RideAnalysisReportView() }.environment(env), name: "ride-analysis-empty", variant: variant)
        }
    }

    /// Online przed pierwszą synchronizacją: raportu nie ma z czego policzyć.
    func testScreenNeedsConnection() async throws {
        for variant in SnapshotVariant.allCases {
            let env = makeEnvironment(mode: .online, variant: variant)
            await assertSettledScreen(
                NavigationStack { RideAnalysisReportView() }.environment(env), name: "ride-analysis-needs-connection", variant: variant
            )
        }
    }

    func testLoadSectionWithWarning() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, _) = try await seeded(variant)
            let report = try await report(env)
            await assertSettledScreen(section(RideLoadSection(report: report)), name: "ride-analysis-load", variant: variant)
        }
    }

    func testRestAndRecords() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, _) = try await seeded(variant)
            let report = try await report(env)
            let content = VStack(alignment: .leading, spacing: Spacing.between) {
                RideRecordsSection(records: RideAnalysisTexts.records(report))
                RideRestSection(report: report)
            }
            await assertSettledScreen(section(content), name: "ride-analysis-records", variant: variant)
        }
    }

    func testRoutesAndWeather() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, _) = try await seeded(variant)
            let report = try await report(env)
            let routes = RideRoutesModel(recordings: env.recordings)
            routes.show(report.routes)
            await routes.wait()
            guard case let .ready(drawing) = routes.state else { return XCTFail("trasy nie są gotowe") }
            let partial = RideRoutesDrawing(lines: drawing.lines, loaded: 6, total: 24, remaining: 18)
            let content = VStack(alignment: .leading, spacing: Spacing.between) {
                RideRoutesSection(state: .ready(partial))
                RideWeatherSection(report: report)
            }
            await assertSettledScreen(section(content), name: "ride-analysis-routes", variant: variant)
        }
    }

    func testMonthsAndCondition() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, _) = try await seeded(variant)
            let report = try await report(env)
            let minutes = try XCTUnwrap(RideAnalysisCharts.gaitMinutes(report))
            let load = try XCTUnwrap(RideAnalysisCharts.weeklyLoad(report))
            let content = VStack(alignment: .leading, spacing: Spacing.beforeSection) {
                RideBarChartView(chart: minutes)
                RideTrendChartView(chart: load)
            }
            await assertSettledScreen(section(content), name: "ride-analysis-charts", variant: variant)
        }
    }

    /// Postęp kondycji z jednym miesiącem (sam październik) — jedna data pośrodku osi, nie godziny — i z trzech miesięcy (podpisane
    /// pierwsza i ostatnia data). Te same widoki są obrazami w PDF.
    func testConditionProgress() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, _) = try await seeded(variant)
            let year = try await report(env)
            let query = RideAnalysisQuery(from: LocalDate("2026-10-01"), to: LocalDate("2026-10-31"))
            let october = try await env.reports.rideAnalysis(query).report
            XCTAssertEqual(october.condition.count, 1)
            let oneSpeed = try XCTUnwrap(RideAnalysisCharts.conditionSpeed(october))
            let speed = try XCTUnwrap(RideAnalysisCharts.conditionSpeed(year))
            let oneCadence = try XCTUnwrap(RideAnalysisCharts.conditionCadence(october))
            let content = VStack(alignment: .leading, spacing: Spacing.beforeSection) {
                RideTrendChartView(chart: oneSpeed)
                RideTrendChartView(chart: speed)
                RideTrendChartView(chart: oneCadence)
            }
            await assertSettledScreen(section(content), name: "ride-analysis-condition", variant: variant)
        }
    }

    /// „Podsumowanie treningów” ze wzmianką „Z nagraniem: 1 z 2 treningów” (w październiku jedna jazda z nagraniem i trening bez).
    func testTrainingSummaryWithRecordedMention() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, data) = try await seeded(variant)
            let dictionary = try await env.entries.allDictionaryItems()
            let type = try XCTUnwrap(dictionary.first { $0.dictionaryType == .trainingType && $0.value == "Skoki" }?.id)
            try await RideAnalysisSeed.training(env, horse: data.grom, date: "2026-10-04", type: type, rider: data.anna)
            let rides = try await env.reports.recordedRides(horseId: data.grom, from: LocalDate("2026-10-01"), to: LocalDate("2026-10-31"))
            XCTAssertEqual(rides.count, 1)
            await assertSettledScreen(
                NavigationStack { TrainingSummaryReportView(horseId: data.grom) }.environment(env), name: "report-training-summary-recorded",
                variant: variant
            )
        }
    }

    func testRiderTrainingsWithRecordedMention() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, data) = try await seeded(variant)
            await assertSettledScreen(
                NavigationStack { RiderTrainingsReportView(riderId: data.anna) }.environment(env), name: "report-rider-trainings-recorded",
                variant: variant
            )
        }
    }
}
