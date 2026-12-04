import HorselyCore
import HorselyKit
import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import Horsely

// Sekcja „Statystyki jazdy” w szczegółach treningu, blokada konia i daty (NAG-25) i trasa na liście (Task 22 = Android 3.0.2
// `RideStatsSectionTest.kt` i `TrainingWithRecordingFormTest.kt`). Dotknięć przycisków SwiftUI testy jednostkowe nie wykonują —
// sprawdzają stan przycisków i działania modelu. Udziały chodów, szeregi wykresu i odcinki śladu: `RideDetailTests` w HorselyCore.

/// Dane testów szczegółów nagrania.
@MainActor
enum RideDetailFixtures {
    static let params: EffectiveRideParameters = RideParameters.resolve(RideDefaults.builtIn, nil)
    /// Inne progi konia: stęp do 9 km/h (jazda 7,9 km/h przestaje być kłusem).
    static var changedParams: EffectiveRideParameters {
        var changed = params
        changed.thresholds = GaitThresholds(stopMaxKmh: decimal("1.5"), walkMaxKmh: 9, trotMaxKmh: 15)
        return changed
    }

    static func decimal(_ text: String) -> Decimal { DecimalText.parse(text)! }

    /// Jazda `seconds` s jednostajnie na północ (domyślne 2,2 m/s, ok. 7,9 km/h), punkt co sekundę, jak `FinishedRideFixtures` Androida.
    static func ride(horseId: String = "h1", seconds: Int, altitude: (Int) -> Double? = { _ in 100 }) -> FinishedRide {
        let start = Int64(FinishRideFixtures.startedAt.timeIntervalSince1970 * 1000)
        let points = (0 ... seconds).map { second in
            TrackPoint(
                tMillis: start + Int64(second) * 1000, lat: 52 + 2.2 * Double(second) / 111_320, lon: 21, altM: altitude(second), speedMs: 2.2,
                hAccM: 5, cadence: nil, intensity: nil
            )
        }
        let track = Track(startedAtMillis: start, points: points, pauses: [])
        let ended = start + Int64(seconds) * 1000
        let stats = RideStatsCalculator.compute(track: track, endedAtMillis: ended, params: params)
        return FinishedRide(
            sessionId: "s1", horse: HorseRef(id: horseId, name: "Grom", passportNumber: nil), track: track, stats: stats,
            startedAt: FinishRideFixtures.startedAt, endedAt: Date(timeIntervalSince1970: TimeInterval(ended) / 1000), timeZone: "Europe/Warsaw",
            media: [], tooShort: false, params: params
        )
    }

    /// Nagranie z liczbami ze szkicu: 12,4 km, 1 h 32 min, 186 m, śr. 8,1 km/h, maks. 31 km/h, 142 pkt; stęp 3000 s, kłus 1500 s,
    /// galop 300 s, postój 720 s.
    static func sketch() -> Recording {
        var recording = ride(seconds: 60).toRecording(source: FinishedRide.source(appVersion: "test"))
        recording.id = "rec-1"
        recording.trainingId = "t-1"
        recording.version = 1
        recording.totalSeconds = 5520
        recording.movingSeconds = 4800
        recording.stoppedSeconds = 720
        recording.pausedSeconds = 0
        recording.distanceMeters = 12_400
        recording.avgMovingSpeedKmh = decimal("8.1")
        recording.maxSpeedKmh = decimal("31.0")
        recording.elevationGainM = 186
        recording.elevationLossM = 150
        recording.loadPoints = decimal("142.0")
        recording.walkSeconds = 3000
        recording.walkMeters = 6000
        recording.walkAvgSpeedKmh = decimal("7.2")
        recording.walkAvgCadence = decimal("110.0")
        recording.trotSeconds = 1500
        recording.trotMeters = 5000
        recording.trotAvgSpeedKmh = decimal("12.0")
        recording.trotAvgCadence = decimal("150.0")
        recording.canterSeconds = 300
        recording.canterMeters = 1400
        recording.canterAvgSpeedKmh = decimal("16.8")
        recording.canterAvgCadence = nil
        return recording
    }

    static func changed(_ change: (inout Recording) -> Void) -> Recording {
        var recording = sketch()
        change(&recording)
        return recording
    }

    /// Trening w trybie samodzielnym (koń „Grom”, ujeżdżenie, 01.10.2026), bez nagrania.
    static func seedTraining(_ environment: AppEnvironment) async throws -> (horseId: String, trainingId: String) {
        let horses = try await SnapshotHorses.seed(environment)
        let grom = try XCTUnwrap(horses.first { $0.name == "Grom" }?.id)
        try await environment.entries.seedDictionariesIfNeeded()
        let dictionary = try await environment.entries.allDictionaryItems()
        let type = try XCTUnwrap(dictionary.first { $0.dictionaryType == .trainingType && $0.value == "Ujeżdżenie" }?.id)
        var training = TrainingInput()
        training.horseId = grom
        training.trainingDate = LocalDate(year: 2026, month: 10, day: 1)
        training.trainingTypeId = type
        training.durationMinutes = 15
        let input = training
        let created = try await environment.entries.perform { $0.createTraining(input) }
        return (grom, try XCTUnwrap(created.saved?.record?.id))
    }

    /// Trening z nagraniem jazdy `ride`.
    static func seedRecorded(_ environment: AppEnvironment, ride: FinishedRide? = nil) async throws -> (horseId: String, trainingId: String) {
        let seeded = try await seedTraining(environment)
        let jazda = ride ?? self.ride(seconds: 900)
        try await environment.recordings.create(
            trainingId: seeded.trainingId, recording: jazda.toRecording(source: FinishedRide.source(appVersion: "test")), track: jazda.track
        )
        return seeded
    }
}

/// Teksty, kafle, tabela, wykres i przyciski sekcji (Android `RideStatsSectionTest.kt`, część sekcji).
@MainActor
final class RideStatsPresentationTests: XCTestCase {
    func testStatsSectionShowsTilesAndGaitTable() {
        let recording = RideDetailFixtures.sketch()

        let tiles = RideStatsText.tiles(recording)
        XCTAssertEqual(tiles.map(\.value), ["12,4 km", "1 h 32 min", "1 h 20 min", "8,1 km/h", "31,0 km/h", "186 m", "142 pkt"])
        XCTAssertEqual(tr(tiles[2].labelKey), "Czas w ruchu")
        XCTAssertEqual(tr(tiles[5].labelKey), "Przewyższenie")

        let rows = RideStatsText.gaitRows(recording)
        XCTAssertEqual(rows.map(\.gait), [.stop, .walk, .trot, .canter])
        XCTAssertEqual(rows.map(\.percent), ["13%", "54%", "27%", "6%"])
        XCTAssertEqual(rows[1].kilometers, "6,0")
        XCTAssertEqual(rows[1].speed, "7,2")
        XCTAssertEqual(rows[1].cadence, "110/min")
        XCTAssertEqual([rows[0].kilometers, rows[0].speed, rows[0].cadence], ["—", "—", "—"])
        XCTAssertEqual(rows[3].cadence, "—")
    }

    func testMissingValuesAndFractionalPoints() {
        let recording = RideDetailFixtures.changed {
            $0.avgMovingSpeedKmh = nil
            $0.maxSpeedKmh = nil
            $0.elevationGainM = nil
            $0.loadPoints = RideDetailFixtures.decimal("14.50")
        }

        let values = RideStatsText.tiles(recording).map(\.value)

        XCTAssertEqual(Array(values[3...]), ["—", "—", "—", "14,5 pkt"])
    }

    func testTrimmedAmounts() {
        XCTAssertNil(RideStatsText.trimmed(RideDetailFixtures.sketch()))
        XCTAssertEqual(RideStatsText.trimmed(RideDetailFixtures.changed { $0.trimmedStartSeconds = 240 }), "Przycięto 4 min z początku")
        XCTAssertEqual(RideStatsText.trimmed(RideDetailFixtures.changed { $0.trimmedEndSeconds = 30 }), "Przycięto 30 s z końca")
        let both = RideDetailFixtures.changed {
            $0.trimmedStartSeconds = 3720
            $0.trimmedEndSeconds = 45
        }
        XCTAssertEqual(RideStatsText.trimmed(both), "Przycięto 1 h 02 min z początku i 45 s z końca")
    }

    func testWeatherTexts() {
        func weather(_ change: (inout Recording) -> Void) -> String? { RideStatsText.weather(RideDetailFixtures.changed(change)) }

        XCTAssertEqual(weather { $0.weatherStatus = .pending }, "Pogoda: czekam na połączenie")
        XCTAssertEqual(weather { $0.weatherStatus = .failed }, "Pogoda: niedostępna")
        XCTAssertNil(weather { $0.weatherStatus = WeatherStatus.none })
        XCTAssertNil(weather { $0.weatherStatus = .disabled })
        XCTAssertEqual(weather { $0.weatherStatus = .fetched }, "Pogoda: brak danych")
        XCTAssertEqual(
            weather {
                $0.weatherStatus = .fetched
                $0.weatherTempC = RideDetailFixtures.decimal("8.9")
                $0.weatherFeelsLikeC = RideDetailFixtures.decimal("6.2")
                $0.weatherWindKmh = RideDetailFixtures.decimal("14.3")
                $0.weatherPrecipMm = 0
            },
            "Pogoda: 9°C (odcz. 6°C), wiatr 14 km/h"
        )
        XCTAssertEqual(
            weather {
                $0.weatherStatus = .fetched
                $0.weatherTempC = 12
                $0.weatherPrecipMm = RideDetailFixtures.decimal("0.4")
                $0.weatherHumidityPct = 81
            },
            "Pogoda: 12°C, opad 0,4 mm, wilgotność 81%"
        )
    }

    func testLoadedTrackHasTheElevationAndSpeedChart() {
        let ride = RideDetailFixtures.ride(seconds: 300) { 100 + Double($0) / 10 }

        let chart = RideProfileModel(track: ride.track)

        XCTAssertEqual(tr("ride_stats_chart_title"), "Wysokość i prędkość w czasie")
        XCTAssertEqual(chart.altitude?.title, "Wysokość: 100–130 m")
        XCTAssertEqual(chart.speed?.title, "Prędkość: do 7,9 km/h")
        XCTAssertEqual(chart.startLabel, "00:00")
        XCTAssertEqual(chart.endLabel, "05:00")
        XCTAssertEqual(Set(chart.altitude?.points.map(\.run) ?? []), [0])
    }

    func testTrackWithoutAltitudeDrawsOnlyTheSpeedPanel() {
        let chart = RideProfileModel(track: RideDetailFixtures.ride(seconds: 120) { _ in nil }.track)

        XCTAssertNil(chart.altitude)
        XCTAssertNotNil(chart.speed)
        XCTAssertFalse(chart.isEmpty)
    }

    func testChartBreaksTheLineWhereDataIsMissing() {
        let ride = RideDetailFixtures.ride(seconds: 100) { (40 ... 60).contains($0) ? nil : 100 }

        let chart = RideProfileModel(track: ride.track)

        XCTAssertEqual(Set(chart.altitude?.points.map(\.run) ?? []).count, 2)
        XCTAssertEqual(Set(chart.speed?.points.map(\.run) ?? []).count, 1)
    }

    func testMapAndGpxButtonsAppearOnlyWhenTheirTargetsAreWired() {
        let unwired = RideStatsButtons(hasTrack: true, recalculateOffered: false, busy: false, actions: RideStatsActions())
        XCTAssertFalse(unwired.showsMap)
        XCTAssertFalse(unwired.showsShareGpx)
        XCTAssertFalse(unwired.showsRecalculate)

        let wired = RideStatsActions(onMap: {}, onShareGpx: {})
        let buttons = RideStatsButtons(hasTrack: true, recalculateOffered: true, busy: false, actions: wired)
        XCTAssertTrue(buttons.showsMap && buttons.showsShareGpx && buttons.shareGpxEnabled)
        XCTAssertTrue(buttons.showsRecalculate && buttons.recalculateEnabled)
        XCTAssertFalse(RideStatsButtons(hasTrack: false, recalculateOffered: false, busy: false, actions: wired).shareGpxEnabled)
    }

    func testTrimWaitsForTheTrackAndBusyDisablesChanges() {
        let missing = RideStatsButtons(hasTrack: false, recalculateOffered: true, busy: false, actions: RideStatsActions())
        XCTAssertFalse(missing.trimEnabled)
        XCTAssertFalse(missing.recalculateEnabled)
        XCTAssertTrue(missing.deleteEnabled)

        let busy = RideStatsButtons(hasTrack: true, recalculateOffered: true, busy: true, actions: RideStatsActions())
        XCTAssertFalse(busy.trimEnabled || busy.recalculateEnabled || busy.deleteEnabled)
    }

    func testResultMessagesAreTheAndroidOnes() {
        func message(_ action: RideRecordingAction, _ outcome: RideRecordingOutcome) -> String {
            RideRecordingResult(action: action, outcome: outcome).message
        }
        XCTAssertEqual(message(.delete, .queued), "Nagranie przeniesiono do kosza.")
        XCTAssertEqual(message(.recalculate, .saved), "Przeliczono nagranie.")
        XCTAssertEqual(message(.trim, .saved), "Zapisano")
        XCTAssertEqual(message(.trim, .queued), "Zapisano — wyślę po połączeniu z komputerem")
        XCTAssertEqual(message(.trim, .conflict), tr("common_saved_conflict"))
        XCTAssertEqual(message(.delete, .failed("Błąd.")), "Błąd.")
    }
}

/// Model szczegółów nagrania (Android `RideStatsSectionTest.kt`, część `EntryDetailViewModel`) — tryb samodzielny, baza w pamięci.
@MainActor
final class RideDetailModelTests: XCTestCase {
    private struct Boom: Error {}

    private func detail(
        _ environment: AppEnvironment, _ seeded: (horseId: String, trainingId: String), params: EffectiveRideParameters? = RideDetailFixtures.params,
        recordings: RecordingRepository? = nil, exporter: GpxExporter = GpxExporter()
    ) async -> RideDetailModel {
        let model = RideDetailModel(
            trainingId: seeded.trainingId, horseId: seeded.horseId, recordings: recordings ?? environment.recordings, parameters: { _ in params },
            exporter: exporter
        )
        await model.reload()
        await model.waitForTrack()
        return model
    }

    private func recorded() async throws -> (AppEnvironment, (horseId: String, trainingId: String)) {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        return (environment, try await RideDetailFixtures.seedRecorded(environment))
    }

    private func stored(_ environment: AppEnvironment, _ trainingId: String) async throws -> Recording? {
        try await environment.recordings.byTraining(trainingId)?.recording
    }

    func testRecalculationIsOfferedOnlyForDifferentThresholdsAndClearsTheOffer() async throws {
        let (env, seeded) = try await recorded()
        let same = await detail(env, seeded)
        XCTAssertNotNil(same.track.track)
        XCTAssertFalse(same.recalculateOffered, "te same progi — bez oferty")

        let different = await detail(env, seeded, params: RideDetailFixtures.changedParams)
        XCTAssertTrue(different.recalculateOffered)
        let before = try XCTUnwrap(different.recording?.recording)
        XCTAssertEqual(before.walkSeconds, 0)
        XCTAssertGreaterThan(before.trotSeconds, 0)

        await different.recalculate()
        await different.waitForTrack()

        XCTAssertEqual(different.result?.action, .recalculate)
        XCTAssertEqual(different.result?.outcome, .saved)
        let after = try XCTUnwrap(different.recording?.recording)
        XCTAssertGreaterThan(after.walkSeconds, 0)
        XCTAssertEqual(after.trotSeconds, 0)
        XCTAssertEqual(after.gaitThresholdsUsed, RideDetailFixtures.changedParams.thresholds)
        XCTAssertFalse(different.recalculateOffered, "po przeliczeniu progi są zgodne")
        XCTAssertEqual(after.id, before.id, "to samo nagranie, nowa wersja")
        XCTAssertGreaterThan(after.version, before.version)
        XCTAssertEqual(different.track.track?.points.count, before.pointCount, "trasa bez zmian")
        XCTAssertFalse(different.busy)
    }

    /// Profil konia zapisany w aplikacji (Task 26): to jego progi biorą start i zapis jazdy, z nich powstaje oferta w szczegółach i nimi
    /// liczy się przeliczenie (STA-05); ekran zakończenia jazdy dostaje zapisane ustawienia domyślne.
    func testTheHorseProfileDrivesTheOfferTheRecalculationAndTheRideStart() async throws {
        let (env, seeded) = try await recorded()
        let inherited = await env.currentHorseParameters(seeded.horseId)
        XCTAssertEqual(inherited?.thresholds, RideDetailFixtures.params.thresholds, "bez profilu — ustawienia domyślne")

        try await env.rideSettings.saveProfile(horseId: seeded.horseId, profile: RideProfile(gaitWalkMaxKmh: 9))
        var defaults = RideDefaults.builtIn
        defaults.heavyRidePoints = 77
        try await env.rideSettings.saveDefaults(defaults)

        let atStart = await env.rideParameters(seeded.horseId)
        XCTAssertEqual(atStart.thresholds, RideDetailFixtures.changedParams.thresholds)
        XCTAssertEqual(atStart.heavyRidePoints, 77)
        XCTAssertEqual(atStart.ownFields, ["gaitWalkMaxKmh"])
        let atFinish = await AppRideFinishPorts(environment: env).rideDefaults(types: [])
        XCTAssertEqual(atFinish.heavyRidePoints, 77)

        let model = RideDetailModel(
            trainingId: seeded.trainingId, horseId: seeded.horseId, recordings: env.recordings, parameters: env.currentHorseParameters,
            exporter: GpxExporter()
        )
        await model.reload()
        await model.waitForTrack()
        XCTAssertTrue(model.recalculateOffered)

        await model.recalculate()
        await model.waitForTrack()

        XCTAssertEqual(model.result?.outcome, .saved)
        let after = try await stored(env, seeded.trainingId)
        XCTAssertEqual(after?.gaitThresholdsUsed, RideDetailFixtures.changedParams.thresholds)
        XCTAssertGreaterThan(after?.walkSeconds ?? 0, 0)
        XCTAssertEqual(after?.trotSeconds, 0)
        XCTAssertFalse(model.recalculateOffered, "po przeliczeniu progi są zgodne z profilem")
    }

    /// Gdy ustawień konia nie da się odczytać, przeliczenia nie ma: ani oferty, ani zapisu — wartości wbudowane nie udają ustawień konia
    /// i nie nadpisują statystyk (STA-05; Android `currentParams == null`).
    func testUnknownHorseSettingsOfferNothingAndRecalculationSavesNothing() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideDetailFixtures.seedTraining(env)
        // Nagranie z progami innymi niż wbudowane — jak z programu, gdzie koń ma własny profil.
        let ride = RideDetailFixtures.ride(seconds: 900)
        var recording = ride.toRecording(source: FinishedRide.source(appVersion: "test"))
        recording.gaitThresholdsUsed = RideDetailFixtures.changedParams.thresholds
        try await env.recordings.create(trainingId: seeded.trainingId, recording: recording, track: ride.track)
        let before = try await stored(env, seeded.trainingId)

        let model = await detail(env, seeded, params: nil)

        XCTAssertNotNil(model.track.track)
        XCTAssertFalse(model.recalculateOffered)
        await model.recalculate()
        XCTAssertNil(model.result)
        XCTAssertFalse(model.busy)
        let after = try await stored(env, seeded.trainingId)
        XCTAssertEqual(after, before, "nic nie zapisano")
    }

    /// Pogoda zapisana w tle (Task 25) podnosi tylko wersję nagrania: trasa nie znika z ekranu (otwarte przycinanie zostaje), a klucz
    /// suwaków się nie zmienia.
    func testANewVersionOfTheSameRideKeepsTheRouteOnScreen() async throws {
        let (env, seeded) = try await recorded()
        let model = await detail(env, seeded)
        let before = try XCTUnwrap(model.recording?.recording)
        let route = try XCTUnwrap(model.track.track)
        let key = RideDetailModel.TrackKey(before)

        try await env.recordings.replace(recordingId: before.id, recording: before, track: route)
        await model.reload()

        XCTAssertNotNil(model.track.track, "trasa zostaje, zanim wczyta się ponownie")
        let after = try XCTUnwrap(model.recording?.recording)
        XCTAssertGreaterThan(after.version, before.version)
        XCTAssertNotEqual(RideDetailModel.TrackKey(after), key)
        XCTAssertEqual(RideDetailModel.TrackKey(after).ride, key.ride)
        await model.waitForTrack()
        XCTAssertEqual(model.track.track?.points.count, route.points.count)
    }

    // MARK: „Udostępnij trasę (GPX)” (Task 24 = Android `GpxShareTest.kt`)

    private let gpxInfo = RideGpxInfo(horse: "Grom", trainingType: "Ujeżdżenie", date: LocalDate(year: 2026, month: 10, day: 1)!)

    private func temporaryExporter() -> GpxExporter {
        GpxExporter(directory: FileManager.default.temporaryDirectory.appendingPathComponent("horsely-gpx-\(UUID().uuidString)", isDirectory: true))
    }

    func testSharingBuildsAGpxFileFromTheStoredRoute() async throws {
        let (env, seeded) = try await recorded()
        let exporter = temporaryExporter()
        defer { ExportDirectory.clear(exporter.directory) }
        let model = await detail(env, seeded, exporter: exporter)
        let recording = try XCTUnwrap(model.recording?.recording)

        let problem = await model.shareGpx(gpxInfo)

        XCTAssertNil(problem)
        let file = try XCTUnwrap(model.gpxShare?.url)
        XCTAssertEqual(file.lastPathComponent, "Grom_2026-10-01_Ujeżdżenie.gpx")
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, exporter.directory.lastPathComponent, "plik tymczasowy w katalogu eksportów")
        let xml = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(xml.components(separatedBy: "<trkpt ").count - 1, recording.pointCount, "każdy punkt trasy trafia do pliku")
        XCTAssertTrue(xml.contains("<name>Grom · Ujeżdżenie · 2026-10-01</name>"))
        XCTAssertTrue(xml.contains("<zk:gait>"))

        model.finishGpxShare()

        XCTAssertNil(model.gpxShare)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "po zamknięciu arkusza plik z trasą znika")
    }

    func testUnreadableRouteGivesRouteUnavailableAndNoFile() async throws {
        let (env, seeded) = try await recorded()
        let view = try await env.recordings.byTraining(seeded.trainingId)
        let recordingId = try XCTUnwrap(view?.recording.id)
        try await env.store.putTrack(StoredTrack(recordingId: recordingId, version: 1, format: ZkTrack.format, data: Data([1, 2, 3])))
        let exporter = temporaryExporter()
        defer { ExportDirectory.clear(exporter.directory) }
        let model = await detail(env, seeded, exporter: exporter)

        let problem = await model.shareGpx(gpxInfo)

        XCTAssertEqual(problem, tr("ride_stats_track_unavailable"))
        XCTAssertNil(model.gpxShare)
        XCTAssertFalse(FileManager.default.fileExists(atPath: exporter.directory.path), "bez trasy nie powstaje plik")
    }

    func testFailureWhileWritingTheGpxIsReported() async throws {
        let (env, seeded) = try await recorded()
        let exporter = temporaryExporter()
        defer { ExportDirectory.clear(exporter.directory) }
        // Zamiast katalogu leży zwykły plik — zapis nie ma gdzie powstać.
        try Data().write(to: exporter.directory)
        let model = await detail(env, seeded, exporter: exporter)

        let problem = await model.shareGpx(gpxInfo)

        XCTAssertEqual(problem, "Nie udało się przygotować pliku GPX. Spróbuj jeszcze raz.")
        XCTAssertNil(model.gpxShare)
    }

    func testTheShareSheetClosesAfterAnActionOrAPlainDismissalAndNamesTheFile() {
        XCTAssertTrue(GpxShareSheet.closes(activityChosen: true, completed: true))
        XCTAssertTrue(GpxShareSheet.closes(activityChosen: false, completed: false))
        XCTAssertFalse(GpxShareSheet.closes(activityChosen: true, completed: false), "porzucona czynność — arkusz i plik zostają")

        let file = URL(fileURLWithPath: "/tmp/Grom_2026-10-01_Teren.gpx")
        let item = GpxShareItem(file: file)
        let controller = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        XCTAssertEqual(item.activityViewController(controller, itemForActivityType: nil) as? URL, file)
        XCTAssertEqual(item.activityViewController(controller, subjectForActivityType: nil), "Grom_2026-10-01_Teren")
        XCTAssertEqual(item.activityViewControllerLinkMetadata(controller)?.title, "Udostępnij trasę")
    }

    /// „Cofnij” po tym, jak usunięcie zdążyło wyjść do programu: nagranie nie wraca, a użytkownik dostaje komunikat.
    func testRefusedUndoIsReported() async throws {
        let (env, seeded) = try await recorded()
        let view = try await env.recordings.byTraining(seeded.trainingId)
        let synced = LocalTrainingRecording(
            recording: try XCTUnwrap(view?.recording), horseId: seeded.horseId, trainingDate: LocalDate(year: 2026, month: 10, day: 1)!
        )
        try await env.store.upsert([try StoredRecord.of(synced, syncState: .synced)])
        // Tryb online bez wysyłania: usunięcie czeka w kolejce, więc „Cofnij” jest oferowane.
        let online = RecordingRepository(store: env.store, mode: { .online }, dates: env.dates)
        let model = await detail(env, seeded, recordings: online)

        model.requestDelete()
        await model.confirmDelete()
        let deletion = try XCTUnwrap(model.result?.deletion)
        // Operacja znika z kolejki przed dotknięciem „Cofnij” — jak po wysłaniu w tle.
        let operationIds = try XCTUnwrap(deletion.result.saved?.operationIds)
        XCTAssertFalse(operationIds.isEmpty)
        for id in operationIds { _ = await env.outbox.cancel(id) }
        model.consumeResult()

        await model.undoDelete(deletion)

        XCTAssertEqual(model.result?.action, .delete)
        XCTAssertEqual(model.result?.outcome, .failed(tr("error_invalid_state")))
        XCTAssertEqual(model.result?.message, "Ta czynność nie jest już możliwa — stan wpisu w programie się zmienił.")
        XCTAssertNil(model.result?.deletion)
        XCTAssertNil(model.recording)
    }

    func testDeleteAsksMovesToTrashAndCanBeUndone() async throws {
        let (env, seeded) = try await recorded()
        let model = await detail(env, seeded)
        let recordingId = try XCTUnwrap(model.recording?.recording.id)

        model.requestDelete()
        XCTAssertTrue(model.confirmingDelete, "najpierw pytanie")
        let kept = try await stored(env, seeded.trainingId)
        XCTAssertNotNil(kept, "przed potwierdzeniem nagranie zostaje")
        model.cancelDelete()
        XCTAssertFalse(model.confirmingDelete)

        model.requestDelete()
        await model.confirmDelete()

        XCTAssertEqual(model.result?.action, .delete)
        XCTAssertEqual(model.result?.outcome, .saved)
        XCTAssertNil(model.recording, "nagranie zniknęło z treningu")
        let row = try await env.store.get(.trainingRecording, id: recordingId)
        XCTAssertEqual(row?.isDeleted, true, "w koszu, nie usunięte na stałe")
        let training = try await env.entries.record(.training, id: seeded.trainingId)
        XCTAssertNotNil(training, "trening zostaje")

        let deletion = try XCTUnwrap(model.result?.deletion)
        await model.undoDelete(deletion)
        await model.waitForTrack()

        XCTAssertEqual(model.recording?.recording.id, recordingId)
        XCTAssertNotNil(model.track.track)
    }

    func testTrimmingKeepsTheStoredThresholdsAndSumsTheCut() async throws {
        let (env, seeded) = try await recorded()
        // Koń ma teraz inne progi — samo przycięcie nie może ich zastosować (STA-05).
        let model = await detail(env, seeded, params: RideDetailFixtures.changedParams)
        let before = try XCTUnwrap(model.recording?.recording)

        model.openTrim()
        XCTAssertTrue(model.trimming)
        await model.applyTrim(cutStartSeconds: 60, cutEndSeconds: 30)
        await model.waitForTrack()

        XCTAssertEqual(model.result?.action, .trim)
        XCTAssertEqual(model.result?.outcome, .saved)
        XCTAssertFalse(model.trimming, "po zapisie ekran przycinania się zamyka")
        let after = try XCTUnwrap(model.recording?.recording)
        XCTAssertEqual(after.trimmedStartSeconds, 60)
        XCTAssertEqual(after.trimmedEndSeconds, 30)
        XCTAssertEqual(after.totalSeconds, before.totalSeconds - 90)
        XCTAssertLessThan(after.pointCount, before.pointCount)
        XCTAssertEqual(after.gaitThresholdsUsed, before.gaitThresholdsUsed, "progi z nagrania, nie obecne ustawienia konia")
        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(model.track.track?.points.count, after.pointCount, "trasa zastąpiona przyciętą")
        XCTAssertTrue(model.recalculateOffered, "obecne progi nadal różnią się od zapisanych")
    }

    func testTrimLeavingTooLittleRouteIsRefusedAndTheScreenStaysOpen() async throws {
        let (env, seeded) = try await recorded()
        let model = await detail(env, seeded)
        let before = try XCTUnwrap(model.recording?.recording)

        model.openTrim()
        await model.applyTrim(cutStartSeconds: 450, cutEndSeconds: 450)

        XCTAssertTrue(model.trimRefused)
        XCTAssertTrue(model.trimming)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.busy)
        let after = try await stored(env, seeded.trainingId)
        XCTAssertEqual(after, before, "nic nie zapisano")
    }

    func testUnexpectedErrorReleasesTheBusyFlagAndIsReported() async throws {
        let (env, seeded) = try await recorded()
        let model = await detail(env, seeded)
        let before = try XCTUnwrap(model.recording?.recording)

        await model.change(.recalculate) { _, _, _ in throw Boom() }

        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.result?.action, .recalculate)
        XCTAssertEqual(model.result?.outcome, .failed(tr("ride_stats_failed")))
        let unchanged = try await stored(env, seeded.trainingId)
        XCTAssertEqual(unchanged, before, "nic nie zapisano")

        // Przycinanie też: błąd inny niż „za mało trasy” to komunikat, nie `trimRefused`.
        model.consumeResult()
        model.openTrim()
        await model.change(.trim) { _, _, _ in throw Boom() }
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.trimRefused)
        XCTAssertTrue(model.trimming)
        XCTAssertEqual(model.trimFailure, tr("ride_stats_failed"))
        XCTAssertEqual(model.result?.outcome, .failed(tr("ride_stats_failed")))
    }

    func testDamagedRouteShowsRouteUnavailable() async throws {
        let (env, seeded) = try await recorded()
        let recording = try await stored(env, seeded.trainingId)
        let recordingId = try XCTUnwrap(recording?.id)
        try await env.store.putTrack(StoredTrack(recordingId: recordingId, version: 1, format: ZkTrack.format, data: Data([1, 2, 3])))

        let model = await detail(env, seeded)

        XCTAssertEqual(model.track, .unavailable)
        XCTAssertEqual(model.recording?.recording.id, recordingId, "statystyki z nagrania zostają")
        model.openTrim()
        XCTAssertFalse(model.trimming, "bez trasy nie ma przycinania")
    }

    func testTrainingWithoutARecordingHasNoSection() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let model = await detail(env, try await RideDetailFixtures.seedTraining(env))

        XCTAssertNil(model.recording)
        XCTAssertFalse(model.recalculateOffered)
        model.requestDelete()
        XCTAssertFalse(model.confirmingDelete)
    }

    func testListLoadsTheSummariesInOneMap() async throws {
        let (env, seeded) = try await recorded()
        let trainings = try await env.entries.records(.training, as: LocalTraining.self)
        let type = try XCTUnwrap(trainings.first?.trainingTypeId)
        var input = TrainingInput()
        input.horseId = seeded.horseId
        input.trainingDate = LocalDate(year: 2026, month: 9, day: 2)
        input.trainingTypeId = type
        let value = input
        let created = try await env.entries.perform { $0.createTraining(value) }
        let plain = try XCTUnwrap(created.saved?.record?.id)

        let summaries = try await env.recordings.summaries([seeded.trainingId, plain])

        XCTAssertEqual(Array(summaries.keys), [seeded.trainingId], "tylko trening z nagraniem ma wpis")
        XCTAssertEqual(summaries[seeded.trainingId]?.distanceMeters, RideDetailFixtures.ride(seconds: 900).stats.distanceMeters)
    }
}

/// Edycja treningu z nagraniem (Android `TrainingWithRecordingFormTest.kt`): koń i data zablokowane, blokada idzie za nagraniem.
@MainActor
final class TrainingWithRecordingFormLogicTests: XCTestCase {
    private let now = LocalDateTime("2026-10-05T14:30:00")!

    private func form(_ environment: AppEnvironment, _ trainingId: String, kind: FormKind = .training) async throws -> EntryFormModel {
        let record = try await environment.entries.record(.training, id: trainingId)
        let model = EntryFormModel(kind: kind, editing: try XCTUnwrap(record), today: environment.dates.today(), now: now)
        await model.load(using: environment)
        return model
    }

    func testHorseAndDateAreLockedAndTheLockFollowsTheRecording() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideDetailFixtures.seedRecorded(env)

        let model = try await form(env, seeded.trainingId)

        XCTAssertTrue(model.recordingLocked)
        XCTAssertTrue(model.horseAndDateLocked)

        let view = try await env.recordings.byTraining(seeded.trainingId)
        _ = try await env.recordings.delete(recordingId: try XCTUnwrap(view?.recording.id))
        await model.refreshRecordingLock(using: env)

        XCTAssertFalse(model.horseAndDateLocked, "po usunięciu nagrania pola wracają do edycji")
    }

    func testNewTrainingAndTrainingWithoutRecordingAreNotLocked() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideDetailFixtures.seedTraining(env)

        let plain = try await form(env, seeded.trainingId)
        XCTAssertFalse(plain.horseAndDateLocked)

        let fresh = EntryFormModel(kind: .training, horseId: seeded.horseId, today: env.dates.today(), now: now)
        await fresh.load(using: env)
        XCTAssertFalse(fresh.horseAndDateLocked)
    }

    func testTheRecordingLockAppliesOnlyToTrainings() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideDetailFixtures.seedRecorded(env)

        let other = try await form(env, seeded.trainingId, kind: .note)

        XCTAssertFalse(other.recordingLocked)
        XCTAssertFalse(other.horseAndDateLocked)
    }

    /// NAG-20: trening z jazdy ma konia i datę z nagrania.
    func testTheFormOfARecordedRideLocksHorseAndDate() {
        let model = EntryFormModel.forRide(
            RideDetailFixtures.ride(seconds: 120), zone: TimeZone(identifier: "Europe/Warsaw")!, defaults: RideDefaults.builtIn, types: [], now: now
        ) { _, _ in throw RideSaveError.unavailable }

        XCTAssertTrue(model.horseAndDateLocked)
        XCTAssertFalse(model.recordingLocked, "podpowiedź o usunięciu nagrania jest tylko przy edycji")
    }
}

/// Migawki sekcji, zablokowanego formularza i wiersza listy z trasą. Nazwa klasy sortuje ją po klasach z dużymi tytułami; widoki nie
/// używają dużych tytułów (pułapka opisana w `TrainingsRideFlowSnapshotTests`).
@MainActor
final class TrainingsRideStatsSnapshotTests: XCTestCase {
    /// Sekcja z nagraniem w kolorach wszystkich chodów, przycięciem, pogodą i ofertą przeliczenia.
    private func section(_ track: RideTrackState? = nil) -> RideStatsSection {
        let ride = FinishRideFixtures.ride()
        var recording = ride.toRecording(source: FinishedRide.source(appVersion: "test"), weatherStatus: .fetched)
        recording.id = "rec-1"
        recording.trainingId = "t-1"
        recording.version = 1
        recording.elevationGainM = 186
        recording.trimmedStartSeconds = 240
        recording.weatherTempC = 9
        recording.weatherFeelsLikeC = 6
        recording.weatherWindKmh = 14
        // Falująca wysokość — wykres ma co pokazać.
        var route = ride.track
        route.points = route.points.enumerated().map { index, point in
            var changed = point
            changed.altM = 100 + 15 * sin(Double(index) / 60)
            return changed
        }
        return RideStatsSection(
            view: RecordingView(recording: recording, hasTrack: true, pendingUpload: false), track: track ?? .ready(route),
            recalculateOffered: true, actions: RideStatsActions(onMap: {}, onShareGpx: {})
        )
    }

    private func scrolled(_ content: some View, anchor: UnitPoint = .top) -> some View {
        ScrollView { content.padding(.horizontal, Spacing.screenEdge).padding(.bottom, Spacing.screenEdge) }
            .defaultScrollAnchor(anchor)
            .background(HorselyColor.background)
    }

    func testStatsSection() async {
        for variant in SnapshotVariant.allCases {
            await assertSettledScreen(scrolled(section()), name: "ride-stats-top", variant: variant)
            await assertSettledScreen(scrolled(section(), anchor: .bottom), name: "ride-stats-bottom", variant: variant)
        }
    }

    /// Tabela chodów i wykres przy tekście 200 % (w całej sekcji wypadają między górą a dołem).
    func testGaitTableAtTheLargestText() async {
        let rows = RideStatsText.gaitRows(RideDetailFixtures.sketch())
        await assertSettledScreen(scrolled(RideGaitTable(rows: rows)), name: "ride-stats-gaits", variant: .xxxl)
    }

    func testRouteUnavailableAndWaitingForUpload() async {
        let recording = RideDetailFixtures.changed { $0.weatherStatus = .pending }
        let view = RideStatsSection(
            view: RecordingView(recording: recording, hasTrack: false, pendingUpload: true), track: .unavailable, recalculateOffered: false
        )
        for variant in [SnapshotVariant.light, .dark] {
            await assertSettledScreen(scrolled(view), name: "ride-stats-unavailable", variant: variant)
        }
    }

    func testTrainingDetailWithARecording() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideDetailFixtures.seedRecorded(env)
        let view = NavigationStack { EntryDetailView(route: EntryRoute(recordType: .training, id: seeded.trainingId)) }
        await assertSettledScreen(view.environment(env), name: "training-detail-recording", variant: .light)
    }

    /// Bez wariantu XXL: wiersz daty (`DateField`) przy tekście 200 % łamie tytuł po literze — istniejący układ wszystkich formularzy,
    /// którego nie utrwalamy jako wzorca.
    func testEditFormOfATrainingWithARecording() async throws {
        for variant in [SnapshotVariant.light, .dark] {
            let env = makeEnvironment(mode: .standalone, variant: variant)
            let seeded = try await RideDetailFixtures.seedRecorded(env)
            let record = try await env.entries.record(.training, id: seeded.trainingId)
            let model = EntryFormModel(kind: .training, editing: try XCTUnwrap(record), today: env.dates.today(), now: env.dates.now())
            await assertSettledScreen(EntryFormView(model: model) { _, _ in }.environment(env), name: "training-locked-form", variant: variant)
        }
    }

    func testHorseTrainingsRowWithARoute() async throws {
        for variant in SnapshotVariant.allCases {
            let env = makeEnvironment(mode: .standalone, variant: variant)
            let seeded = try await RideDetailFixtures.seedRecorded(env)
            // Bez stosu nawigacji wiersze (`NavigationLink`) rysują się jak nieaktywne; pasek ukryty, więc bez dużego tytułu.
            let view = NavigationStack { scrolled(TrainingsTab(horseId: seeded.horseId)).toolbar(.hidden, for: .navigationBar) }
            await assertSettledScreen(view.environment(env), name: "trainings-tab-route", variant: variant)
        }
    }
}
