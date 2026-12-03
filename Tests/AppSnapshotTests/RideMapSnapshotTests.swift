import HorselyCore
import HorselyKit
import SwiftUI
import XCTest
@testable import Horsely

// Mapa jazdy (Task 23 = Android 3.0.2 `RideMapUiTest.kt`): model ekranu (trasa, pinezki, odświeżanie), przełącznik widoku i migawki
// przełącznika, legendy, informacji o punkcie i ekranu bez kafli. Samej mapy MapKit migawki nie rysują (kafle z sieci nie są
// powtarzalne) — `rideMapTiles` je wyłącza. Polilinie, pinezki, kamera i dotknięty punkt: `RideMapModelTests` w HorselyCore.

/// Źródła danych ekranu mapy podstawiane w testach (liczy odczyty trasy).
private actor RideMapSources {
    private(set) var recording: RecordingView?
    private(set) var track: Track?
    private(set) var files: [LocalAttachment] = []
    private(set) var recordingFails = false
    private(set) var trackReads = 0

    init(recording: RecordingView?, track: Track?) {
        self.recording = recording
        self.track = track
    }

    func set(recording: RecordingView?) { self.recording = recording }
    func set(track: Track?) { self.track = track }
    func set(files: [LocalAttachment]) { self.files = files }
    func failRecording() { recordingFails = true }

    func readRecording() throws -> RecordingView? {
        if recordingFails { throw CancellationError() }
        return recording
    }

    func readTrack() -> Track? {
        trackReads += 1
        return track
    }
}

/// Model ekranu mapy.
@MainActor
final class RideMapScreenModelTests: XCTestCase {
    private var ride: FinishedRide { RideDetailFixtures.ride(seconds: 60) }

    private func view(version: Int = 1, hasTrack: Bool = true) -> RecordingView {
        var recording = RideDetailFixtures.sketch()
        recording.version = version
        return RecordingView(recording: recording, hasTrack: hasTrack, pendingUpload: false)
    }

    private func attachment(_ id: String, second: Int, located: Bool = true, type: String = "image/jpeg") -> LocalAttachment {
        LocalAttachment(
            id: id, createdAt: FinishRideFixtures.stamp, updatedAt: FinishRideFixtures.stamp, ownerType: .training, ownerId: "t-1",
            fileName: "\(id).jpg", contentType: type, sizeBytes: 10, sha256: "x",
            capturedAt: FinishRideFixtures.startedAt.addingTimeInterval(TimeInterval(second)),
            latitude: located ? 52 : nil, longitude: located ? 21 : nil
        )
    }

    private func screenModel(_ sources: RideMapSources) -> RideMapScreenModel {
        RideMapScreenModel(
            recording: { try await sources.readRecording() }, track: { _ in await sources.readTrack() }, attachments: { await sources.files }
        )
    }

    private func load(_ model: RideMapScreenModel) async {
        await model.reload()
        await model.waitForTrack()
    }

    private func ready(_ model: RideMapScreenModel, file: StaticString = #filePath, line: UInt = #line) throws -> RideMapModel {
        guard case let .ready(map) = model.state else {
            XCTFail("mapa nie jest gotowa: \(model.state)", file: file, line: line)
            throw CancellationError()
        }
        return map
    }

    /// Android: `the model loads the track and pins of saved media inside the ride time`.
    func testLoadsTheTrackAndPinsOfSavedMediaInsideTheRideTime() async throws {
        let sources = RideMapSources(recording: view(), track: ride.track)
        await sources.set(files: [attachment("inside", second: 30), attachment("late", second: 500), attachment("no-place", second: 20, located: false)])
        let model = screenModel(sources)
        XCTAssertEqual(model.state, .loading)

        await load(model)

        let map = try ready(model)
        XCTAssertEqual(map.pins.map(\.attachmentId), ["inside"])
        XCTAssertEqual(map.pins.first?.ownerId, "t-1")
        XCTAssertEqual(map.track.points.count, ride.track.points.count)
        XCTAssertEqual(map.segments, view().recording.segments)
        XCTAssertEqual(model.attachment("inside")?.fileName, "inside.jpg")
        XCTAssertNil(model.attachment("missing"))
    }

    /// Android: `new attachments and a changed recording refresh the map`.
    func testNewAttachmentsAndAChangedRecordingRefreshTheMap() async throws {
        let sources = RideMapSources(recording: view(), track: ride.track)
        let model = screenModel(sources)
        await load(model)
        XCTAssertTrue(try ready(model).pins.isEmpty)

        await sources.set(files: [attachment("new", second: 10)])
        await load(model)
        XCTAssertEqual(try ready(model).pins.map(\.attachmentId), ["new"])

        // Przycięcie: nowa wersja nagrania i krótsza trasa — pinezka spoza przyciętego zakresu znika.
        let from = ride.track.startedAtMillis + 20_000
        await sources.set(track: Track(startedAtMillis: from, points: ride.track.points.filter { $0.tMillis >= from }, pauses: []))
        await sources.set(recording: view(version: 2))
        await load(model)
        XCTAssertTrue(try ready(model).pins.isEmpty)
        XCTAssertEqual(try ready(model).track.startedAtMillis, from)
    }

    /// Android: `an upload only changes the queue and does not reload the track`.
    func testAnUnchangedRecordingDoesNotReloadTheTrack() async throws {
        let sources = RideMapSources(recording: view(), track: ride.track)
        let model = screenModel(sources)
        await load(model)
        await load(model)
        let once = await sources.trackReads
        XCTAssertEqual(once, 1)

        await sources.set(recording: view(version: 2))
        await load(model)
        let twice = await sources.trackReads
        XCTAssertEqual(twice, 2, "nowa wersja wczytuje trasę ponownie")
    }

    /// Android: `a missing recording or a track that cannot be read is unavailable`.
    func testAMissingRecordingOrAnUnreadableTrackIsUnavailable() async {
        let missing = screenModel(RideMapSources(recording: nil, track: ride.track))
        await load(missing)
        XCTAssertEqual(missing.state, .unavailable)

        let unreadable = screenModel(RideMapSources(recording: view(), track: nil))
        await load(unreadable)
        XCTAssertEqual(unreadable.state, .unavailable)

        let empty = screenModel(RideMapSources(recording: view(), track: Track(startedAtMillis: 0, points: [], pauses: [])))
        await load(empty)
        XCTAssertEqual(empty.state, .unavailable)

        let broken = RideMapSources(recording: view(), track: ride.track)
        await broken.failRecording()
        let failing = screenModel(broken)
        await load(failing)
        XCTAssertEqual(failing.state, .unavailable)
    }

    /// Android: `a removed recording turns a ready map into unavailable`.
    func testARemovedRecordingTurnsAReadyMapIntoUnavailable() async throws {
        let sources = RideMapSources(recording: view(), track: ride.track)
        let model = screenModel(sources)
        await load(model)
        _ = try ready(model)

        await sources.set(recording: nil)
        await load(model)

        XCTAssertEqual(model.state, .unavailable)
    }

    func testATrackThatArrivesLaterIsRead() async throws {
        let sources = RideMapSources(recording: view(hasTrack: false), track: nil)
        let model = screenModel(sources)
        await load(model)
        XCTAssertEqual(model.state, .unavailable)

        await sources.set(track: ride.track)
        await sources.set(recording: view(hasTrack: true))
        await load(model)

        XCTAssertEqual(try ready(model).track.points.count, ride.track.points.count)
    }

    /// Android: `the map type switcher offers satellite terrain and plain map and reports the choice` (domyślny — satelitarny).
    func testTheSwitcherOffersSatelliteTerrainAndPlainMap() {
        XCTAssertEqual(MapKind.allCases, [.satellite, .terrain, .plain])
        XCTAssertEqual(MapKind.allCases.map { tr($0.labelKey) }, ["Satelita", "Teren", "Mapa"])
    }

    func testPinsAreNamedAfterTheKindOfTheFile() throws {
        let pins = mapPinsFor(ride.track, [attachment("foto", second: 10), attachment("film", second: 20, type: "video/mp4")].map { PinCandidate($0) })

        let titles = pins.map { RideMapBody.title($0) }

        XCTAssertEqual(titles.count, 2)
        XCTAssertTrue(titles[0].hasPrefix("Zdjęcie, "), titles[0])
        XCTAssertTrue(titles[1].hasPrefix("Film, "), titles[1])
    }

    func testTheMapButtonOpensTheFullScreenMapOnlyForATrainingWithARecording() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let seeded = try await RideDetailFixtures.seedRecorded(env)
        let model = RideDetailModel(
            trainingId: seeded.trainingId, horseId: seeded.horseId, recordings: env.recordings, parameters: { _ in nil }
        )
        model.openMap()
        XCTAssertFalse(model.showingMap, "przed odczytem nagrania nie ma czego otwierać")

        await model.reload()
        await model.waitForTrack()
        model.openMap()
        XCTAssertTrue(model.showingMap)
        model.closeMap()
        XCTAssertFalse(model.showingMap)

        // Prawdziwe źródła: trasa z telefonu.
        let screen = RideMapScreenModel(trainingId: seeded.trainingId, recordings: env.recordings, attachments: env.attachments)
        await load(screen)
        XCTAssertFalse(try ready(screen).polylines.isEmpty)
    }
}

/// Migawki. Nazwa klasy sortuje ją po klasach z dużymi tytułami (pułapka opisana w `TrainingsRideFlowSnapshotTests`); ekrany mają tylko
/// tytuł w linii.
@MainActor
final class TrainingsRideMapSnapshotTests: XCTestCase {
    private var model: RideMapModel {
        let ride = FinishRideFixtures.ride()
        return RideMapModel(track: ride.track, segments: ride.stats.segments)
    }

    private func screen(_ state: RideMapState) -> some View {
        NavigationStack { RideMapScreen(state: state) }.environment(\.rideMapTiles, false)
    }

    /// Przełącznik widoku, legenda, znaczniki (start, meta, zdjęcie, film, dotknięty punkt) i informacja o punkcie. Przewijane od góry,
    /// żeby przy tekście 200 % przełącznik i legenda nie wypadły poza ekran.
    func testSwitcherLegendAndPointInfo() {
        let stack = VStack(spacing: Spacing.screenEdge) {
            MapTypeSwitcher(selection: .constant(.satellite))
            GaitLegend(gaits: [.stop, .walk, .trot, .canter])
            HStack(spacing: Spacing.screenEdge) {
                RideMapMarker(color: GaitColors.mapStart, icon: "play_arrow")
                RideMapMarker(color: GaitColors.mapFinish, icon: "stop")
                RideMapMarker(color: GaitColors.mapPin, icon: "photo_camera", size: 32)
                RideMapMarker(color: GaitColors.mapPin, icon: "videocam", size: 32)
                RideMapMarker(color: GaitColors.mapSelected, size: 18)
            }
            PointBalloon(info: PointInfo(elapsedSeconds: 125, speedKmh: 7.9, gait: .trot, position: GeoPoint(lat: 52, lon: 21), distanceMeters: 1))
            PointBalloon(info: PointInfo(elapsedSeconds: 5, speedKmh: nil, gait: nil, position: GeoPoint(lat: 52, lon: 21), distanceMeters: 1))
        }
        .padding(Spacing.screenEdge)
        let controls = ScrollView { stack.frame(maxWidth: .infinity) }.background(HorselyColor.surfaceVariant)
        for variant in SnapshotVariant.allCases {
            assertScreen(controls, name: "ride-map-controls", variant: variant)
        }
    }

    /// Ekran mapy z przełącznikiem i legendą nad śladem; przy tekście 200 % napisy nad mapą są ograniczone i ślad zostaje widoczny.
    func testMapScreenWithoutTiles() {
        for variant in SnapshotVariant.allCases {
            assertScreen(screen(.ready(model)), name: "ride-map-screen", variant: variant)
        }
    }

    func testUnavailableRoute() {
        assertScreen(screen(.unavailable), name: "ride-map-unavailable", variant: .light)
    }
}
