// Czysta logika mapy jazdy (`RideMapModel`, MAP-01…MAP-03, NAG-08, ZAT-05) — port testów `RideMapScreenTest.kt` Androida 3.0.2.

import Foundation
import Testing
@testable import HorselyCore

@Suite struct RideMapModelTests {
    private let start: Int64 = 1_700_000_000_000

    /// Punkt śladu: `seconds` od startu, jazda na wschód co 0,0001° długości; `speedMs` — opcjonalna prędkość z GPS.
    private func point(_ seconds: Int, _ index: Int, speedMs: Double? = nil) -> TrackPoint {
        TrackPoint(
            tMillis: start + Int64(seconds) * 1000, lat: 52, lon: 21 + Double(index) * 0.0001, altM: nil, speedMs: speedMs, hAccM: 5,
            cadence: nil, intensity: nil
        )
    }

    private func segment(_ seq: Int, _ gait: Gait, _ from: Int, _ to: Int) -> GaitSegment {
        GaitSegment(seq: seq, gait: gait, startOffsetSeconds: from, endOffsetSeconds: to, distanceMeters: 100, avgSpeedKmh: 5, maxSpeedKmh: 6)
    }

    private func pause(_ from: Int, _ to: Int) -> Pause {
        Pause(startMillis: start + Int64(from) * 1000, endMillis: start + Int64(to) * 1000)
    }

    /// Sześć punktów co 10 s (0…50 s).
    private func track(pauses: [Pause] = [], speedMs: Double? = nil) -> Track {
        Track(startedAtMillis: start, points: (0 ... 5).map { point($0 * 10, $0, speedMs: speedMs) }, pauses: pauses)
    }

    private var empty: Track { Track(startedAtMillis: start, points: [], pauses: []) }

    private func lons(_ line: GaitPolyline) -> [Double] { line.points.map { ($0.lon * 10_000).rounded() / 10_000 } }

    // MARK: - Polilinie

    @Test func polylinesBreakAtPauses() {
        // Pauza 20–30 s leży dokładnie na odcinku między punktami 2 i 3 — przez nią nie ma linii (NAG-08).
        let model = RideMapModel(track: track(pauses: [pause(20, 30)]), segments: [segment(1, .walk, 0, 40)])

        #expect(model.polylines.count == 2)
        #expect(lons(model.polylines[0]) == [21.0, 21.0001, 21.0002])
        #expect(lons(model.polylines[1]) == [21.0003, 21.0004, 21.0005])
        #expect(model.polylines.allSatisfy { $0.gait == .walk })
    }

    @Test func aPauseShorterThanTheGapBetweenPointsStillBreaksTheLine() {
        let model = RideMapModel(track: track(pauses: [pause(24, 26)]), segments: [segment(1, .trot, 0, 50)])

        #expect(model.polylines.map { $0.points.count } == [3, 3])
    }

    @Test func consecutiveSameGaitPointsShareOnePolyline() {
        let oneGait = RideMapModel(track: track(), segments: [segment(1, .walk, 0, 50)])
        #expect(oneGait.polylines.count == 1)
        #expect(oneGait.polylines.first?.points.count == 6)
        #expect(oneGait.polylines.first?.gait == .walk)

        // Stęp do 30. sekundy, potem kłus: dwie polilinie stykają się w punkcie zmiany chodu (bez dziury na mapie).
        let twoGaits = RideMapModel(track: track(), segments: [segment(1, .walk, 0, 30), segment(2, .trot, 30, 50)])
        #expect(twoGaits.polylines.map(\.gait) == [.walk, .trot])
        #expect(twoGaits.polylines.map { $0.points.count } == [4, 3])
        #expect(twoGaits.polylines[0].points.last == twoGaits.polylines[1].points.first)
        #expect(twoGaits.gaits == [.walk, .trot])
    }

    @Test func theLegendListsOnlyGaitsThatAppearInTheRideOrder() {
        let model = RideMapModel(track: track(), segments: [segment(1, .canter, 0, 20), segment(2, .stop, 20, 50)])

        #expect(model.gaits == [.stop, .canter])
    }

    @Test func aTrackWithoutSegmentsIsOnePolylineWithoutAGait() {
        let model = RideMapModel(track: track(), segments: [])

        #expect(model.polylines.count == 1)
        #expect(model.polylines.first?.gait == nil)
        #expect(model.gaits.isEmpty)
    }

    @Test func startAndFinishAreTheFirstAndTheLastPoint() {
        let model = RideMapModel(track: track(), segments: [])

        #expect(model.start == GeoPoint(lat: 52, lon: 21))
        #expect(model.finish?.lon == 21 + 5 * 0.0001)
        #expect(RideMapModel(track: empty, segments: []).start == nil)
        #expect(RideMapModel(track: empty, segments: []).finish == nil)
        #expect(RideMapModel(track: empty, segments: []).fitPoints.isEmpty)
    }

    @Test func oneSavedPointHasNoLineButCanBeShownAndTouched() throws {
        let single = Track(startedAtMillis: start, points: [point(0, 0)], pauses: [])
        let model = RideMapModel(track: single, segments: [])

        #expect(model.polylines.isEmpty)
        #expect(model.start == model.finish)
        #expect(model.fitPoints == [GeoPoint(lat: 52, lon: 21)])
        #expect(cameraFit(model.fitPoints, width: 300, height: 160, padding: 16) == .point(GeoPoint(lat: 52, lon: 21)))
        let info = try #require(model.nearest(lat: 52, lon: 21))
        #expect(info.elapsedSeconds == 0)
        #expect(info.speedKmh == nil)
        #expect(info.gait == nil)
    }

    @Test func aRideMadeOfPausesOnlyHasNoLineButKeepsItsPoints() {
        // Każdy odcinek między punktami obejmuje pauzę.
        let model = RideMapModel(track: track(pauses: [pause(1, 9), pause(11, 19), pause(21, 29), pause(31, 39), pause(41, 49)]), segments: [])

        #expect(model.polylines.isEmpty)
        #expect(model.fitPoints.count == 6)
        #expect(model.start != model.finish)
    }

    // MARK: - Dotknięcie śladu

    @Test func nearestPointInfo() throws {
        let model = RideMapModel(track: track(speedMs: 2), segments: [segment(1, .walk, 0, 30), segment(2, .trot, 30, 50)])

        // Dotknięcie tuż obok punktu 4 (40. sekunda jazdy, kłus), prędkość 2 m/s = 7,2 km/h.
        let info = try #require(model.nearest(lat: 52.00001, lon: 21.0004))

        #expect(info.elapsedSeconds == 40)
        #expect(info.gait == .trot)
        let speed = try #require(info.speedKmh)
        #expect(abs(speed - 7.2) < 1e-9)
        #expect(abs(info.position.lat - 52) < 1e-7)
        #expect(abs(info.position.lon - 21.0004) < 1e-7)
        #expect(info.distanceMeters < 2, "dotknięcie leży ok. 1 m od punktu: \(info.distanceMeters)")
    }

    @Test func nearestPointCountsRideTimeWithoutPausesAndFallsBackToSpeedBetweenPoints() throws {
        // Pauza 10 s między punktami 2 i 3: punkt 4 (40. sekunda zegarowa) to 30. sekunda jazdy. Brak prędkości z GPS → z odległości i czasu.
        let model = RideMapModel(track: track(pauses: [pause(20, 30)]), segments: [segment(1, .walk, 0, 50)])

        let info = try #require(model.nearest(lat: 52, lon: 21.0004))

        #expect(info.elapsedSeconds == 30)
        let speed = try #require(info.speedKmh)
        // 0,0001° długości na 52° szerokości ≈ 6,85 m w 10 s ≈ 2,47 km/h.
        #expect(abs(speed - 2.47) < 0.05)
    }

    @Test func aTapFarFromTheTrackFindsNothingWhenAToleranceIsGiven() {
        let model = RideMapModel(track: track(), segments: [])

        #expect(model.nearest(lat: 52.001, lon: 21.0002, maxMeters: 20) == nil)
        #expect(model.nearest(lat: 52.001, lon: 21.0002) != nil)
        #expect(model.nearest(lat: 52.0001, lon: 21.0002, maxMeters: 20) != nil)
        #expect(RideMapModel(track: empty, segments: []).nearest(lat: 52, lon: 21) == nil)
    }

    @Test func aTouchInTheMiddleOfASegmentHitsItWithASmallTolerance() throws {
        let model = RideMapModel(track: track(speedMs: 2), segments: [segment(1, .walk, 0, 30), segment(2, .trot, 30, 50)])

        // Środek odcinka między punktami 1 (10 s) i 2 (20 s): do wierzchołków ok. 3,4 m, do odcinka ok. 1,1 m; tolerancja 3 m.
        let info = try #require(model.nearest(lat: 52.00001, lon: 21.00015, maxMeters: 3), "dotknięcie linii między wierzchołkami trafia")

        #expect(info.elapsedSeconds == 15, "czas interpolowany między punktami")
        #expect(abs(info.position.lon - 21.00015) < 1e-7, "pozycja to rzut dotknięcia na odcinek")
        #expect(info.gait == .walk)
        let speed = try #require(info.speedKmh)
        #expect(abs(speed - 7.2) < 1e-9)
        #expect(info.distanceMeters < 2, "odległość do odcinka: \(info.distanceMeters)")
    }

    @Test func aTouchOutsideTheToleranceOfEverySegmentFindsNothing() {
        let model = RideMapModel(track: track(), segments: [segment(1, .walk, 0, 50)])

        // 20 m na północ od środka odcinka — poza tolerancją 3 m.
        #expect(model.nearest(lat: 52.0002, lon: 21.00015, maxMeters: 3) == nil)
    }

    @Test func aSegmentAcrossAPauseIsNotHitButItsEndPointsStillAre() {
        let model = RideMapModel(track: track(pauses: [pause(20, 30)]), segments: [segment(1, .walk, 0, 50)])

        // Środek odcinka 2→3 obejmuje pauzę: ślad się tam urywa, więc dotknięcie w pustce nic nie znajduje.
        #expect(model.nearest(lat: 52, lon: 21.00025, maxMeters: 1) == nil)
        // Wierzchołki (koniec jazdy przed pauzą i początek po niej) nadal można dotknąć.
        #expect(model.nearest(lat: 52, lon: 21.0002, maxMeters: 1)?.elapsedSeconds == 20)
        #expect(model.nearest(lat: 52, lon: 21.0003, maxMeters: 1)?.elapsedSeconds == 20)
    }

    // MARK: - Pinezki

    private func candidate(
        _ id: String, _ second: Int?, lat: Double? = 52, lon: Double? = 21.0002, contentType: String = "image/jpeg"
    ) -> PinCandidate {
        PinCandidate(
            attachmentId: id, ownerId: "training-1", contentType: contentType,
            capturedAt: second.map { Date(timeIntervalSince1970: Double(start + Int64($0) * 1000) / 1000) }, latitude: lat, longitude: lon
        )
    }

    @Test func pinsOnlyForMediaWithLocationInsideRideTime() {
        let pins = mapPinsFor(
            track(), // 0…50 s
            [
                candidate("inside", 25),
                candidate("video", 30, contentType: "video/mp4"),
                candidate("no-location", 25, lat: nil, lon: nil),
                candidate("half-location", 25, lon: nil),
                candidate("no-time", nil),
                candidate("before", -5),
                candidate("after", 55),
                candidate("document", 25, contentType: "application/pdf"),
            ]
        )

        #expect(pins.map(\.attachmentId) == ["inside", "video"])
        #expect(pins.map(\.video) == [false, true])
        #expect(pins.first?.position == GeoPoint(lat: 52, lon: 21.0002))
        #expect(pins.first?.ownerId == "training-1")
    }

    @Test func mediaOnTheEdgeOfTheRideTimeCountAndATrimmedRideDropsMediaOutsideOfIt() {
        let ride = track()
        #expect(mapPinsFor(ride, [candidate("start", 0), candidate("end", 50)]).map(\.attachmentId) == ["start", "end"])

        // Po przycięciu ślad zaczyna się w 20. sekundzie (jak `TrackTrimmer`: nowy `startedAtMillis` i punkty od tej chwili).
        let trimmed = Track(startedAtMillis: start + 20_000, points: ride.points.filter { $0.tMillis >= start + 20_000 }, pauses: [])
        #expect(mapPinsFor(trimmed, [candidate("early", 10), candidate("late", 30)]).map(\.attachmentId) == ["late"])
    }

    @Test func aPauseAtTheEndStillBelongsToTheRideTime() {
        let ride = Track(startedAtMillis: start, points: (0 ... 2).map { point($0 * 10, $0) }, pauses: [pause(20, 60)])

        #expect(mapPinsFor(ride, [candidate("during-pause", 45), candidate("after", 61)]).map(\.attachmentId) == ["during-pause"])
    }

    @Test func aTrackWithoutPointsHasNoPins() {
        #expect(mapPinsFor(empty, [candidate("x", 5)]).isEmpty)
    }

    @Test func aSavedAttachmentBecomesACandidateWithItsPlaceAndTime() {
        let time = Date(timeIntervalSince1970: Double(start + 25_000) / 1000)
        let attachment = LocalAttachment(
            id: "a1", createdAt: InstantText.localDateTime(time), updatedAt: InstantText.localDateTime(time), ownerType: .training,
            ownerId: "training-1", fileName: "a.jpg", contentType: "image/jpeg", sizeBytes: 1, sha256: "x", capturedAt: time,
            latitude: DecimalText.parse("52.0000100"), longitude: DecimalText.parse("21.0002000")
        )

        let pins = mapPinsFor(track(), [PinCandidate(attachment)])

        #expect(pins.map(\.attachmentId) == ["a1"])
        #expect(abs((pins.first?.position.lat ?? 0) - 52.00001) < 1e-9)
        #expect(abs((pins.first?.position.lon ?? 0) - 21.0002) < 1e-9)
    }

    // MARK: - Upraszczanie polilinii

    /// Długi, kręty ślad: 28 800 punktów (8 h co 1 s), sinusoida o amplitudzie 200 m; stęp, kłus, galop i pauza w środku stępa.
    private func longRide() -> RideMapModel {
        let points = (0 ..< 28_800).map { i -> TrackPoint in
            let along = Double(i) // metry na wschód
            let lon = 21 + along / (111_320 * cos(52 * .pi / 180))
            let lat = 52 + 200 * sin(along * 2 * .pi / 2_000) / 111_320
            return TrackPoint(tMillis: start + Int64(i) * 1000, lat: lat, lon: lon, altM: nil, speedMs: 1, hAccM: 5, cadence: nil, intensity: nil)
        }
        let segments = [segment(1, .walk, 0, 9_000), segment(2, .trot, 9_000, 20_000), segment(3, .canter, 20_000, 28_800)]
        return RideMapModel(track: Track(startedAtMillis: start, points: points, pauses: [pause(5_000, 5_100)]), segments: segments)
    }

    @Test func aLongTrackIsDecimatedToTheDrawingLimit() {
        let model = longRide()

        let drawn = model.drawn.reduce(0) { $0 + $1.points.count }

        #expect(model.polylines.reduce(0) { $0 + $1.points.count } > 28_000, "pełne polilinie zostają w modelu")
        #expect(drawn <= 2_000 + model.drawn.count, "do rysowania najwyżej ok. 2000 punktów, jest \(drawn)")
        #expect(drawn > 200, "decymacja nie wycina śladu do kresek: \(drawn)")
        #expect(model.fitPoints.count == drawn)
    }

    @Test func decimationKeepsGaitBoundariesAndPauseBreaks() {
        let model = longRide()

        // Polilinie: stęp przed pauzą, stęp po pauzie, kłus, galop — tyle samo po decymacji, z tymi samymi krańcami i chodami.
        #expect(model.polylines.map(\.gait) == [.walk, .walk, .trot, .canter])
        #expect(model.drawn.map(\.gait) == model.polylines.map(\.gait))
        for (full, drawn) in zip(model.polylines, model.drawn) {
            #expect(full.points.first == drawn.points.first)
            #expect(full.points.last == drawn.points.last)
        }
    }

    @Test func decimationKeepsTheShapeWithinATolerance() {
        let model = longRide()
        let lonScale = 111_320 * cos(52 * Double.pi / 180)

        func meters(_ p: GeoPoint) -> (x: Double, y: Double) { ((p.lon - 21) * lonScale, (p.lat - 52) * 111_320) }

        var worst = 0.0
        for (full, drawn) in zip(model.polylines, model.drawn) {
            let line = drawn.points.map(meters)
            // Punkty pełnej polilinii idą po kolei, a uproszczona to ich podzbiór — wystarczy iść razem z nią.
            var segmentIndex = 0
            for point in full.points {
                let (px, py) = meters(point)
                while segmentIndex < line.count - 2 && px > line[segmentIndex + 1].x { segmentIndex += 1 }
                let a = line[segmentIndex], b = line[segmentIndex + 1]
                let dx = b.x - a.x, dy = b.y - a.y
                let length2 = dx * dx + dy * dy
                let t = length2 == 0 ? 0 : min(max(((px - a.x) * dx + (py - a.y) * dy) / length2, 0), 1)
                worst = max(worst, hypot(px - (a.x + t * dx), py - (a.y + t * dy)))
            }
        }

        #expect(worst < 1, "najgorsze odchylenie od uproszczonej linii: \(worst) m")
    }

    @Test func aSmallTrackIsDrawnUntouched() {
        let model = RideMapModel(track: track(), segments: [segment(1, .walk, 0, 30), segment(2, .trot, 30, 50)])

        #expect(model.drawn == model.polylines)
    }

    @Test func manyShortPolylinesKeepBothEndsEach() {
        // Chód zmienia się co 2 punkty: ok. 3000 polilinii po 3 punkty — ponad limit zostają po 2 punkty na polilinię.
        let points = (0 ... 6_000).map { point($0, $0) }
        let segments = (0 ..< 3_000).map { segment($0 + 1, $0.isMultiple(of: 2) ? .walk : .trot, $0 * 2, $0 * 2 + 2) }
        let model = RideMapModel(track: Track(startedAtMillis: start, points: points, pauses: []), segments: segments)

        #expect(model.polylines.count == 3_000)
        #expect(model.drawn.count == 3_000)
        #expect(model.drawn.allSatisfy { $0.points.count == 2 })
    }

    // MARK: - Dopasowanie kamery

    private let line = [GeoPoint(lat: 52, lon: 21), GeoPoint(lat: 52.001, lon: 21.002), GeoPoint(lat: 52.002, lon: 21.001)]

    @Test func noCameraFitWithoutASizeOrWithoutPoints() {
        #expect(cameraFit(line, width: 0, height: 400, padding: 16) == nil)
        #expect(cameraFit(line, width: 400, height: 0, padding: 16) == nil)
        #expect(cameraFit([], width: 400, height: 400, padding: 16) == nil)
        #expect(cameraFit([GeoPoint(lat: .nan, lon: 21), GeoPoint(lat: 95, lon: 21)], width: 400, height: 400, padding: 16) == nil)
    }

    @Test func onePointOrATinyTrackZoomsOnThePointInsteadOfAZeroArea() throws {
        #expect(cameraFit([GeoPoint(lat: 52, lon: 21)], width: 400, height: 400, padding: 16) == .point(GeoPoint(lat: 52, lon: 21)))

        let tiny = try #require(cameraFit([GeoPoint(lat: 52, lon: 21), GeoPoint(lat: 52.00005, lon: 21.00005)], width: 400, height: 400, padding: 16))
        guard case let .point(center) = tiny else {
            Issue.record("bardzo krótki ślad ma być zbliżeniem na punkt")
            return
        }
        #expect(abs(center.lat - 52.000025) < 1e-9)
        #expect(abs(tiny.region.latitudeDelta * 111_320 - 150) < 1e-6, "bok ok. 150 m")
    }

    @Test func aNormalTrackFitsItsBoundsWithTheGivenPaddingAndSize() throws {
        let fit = try #require(cameraFit(line, width: 800, height: 400, padding: 40))

        #expect(fit == .bounds(south: 52, west: 21, north: 52.002, east: 21.002, width: 800, height: 400, padding: 40))
        // Obszar mapy: ramka poszerzona tak, by po każdej stronie zostało 40 pt.
        #expect(abs(fit.region.center.lat - 52.001) < 1e-9)
        #expect(abs(fit.region.center.lon - 21.001) < 1e-9)
        #expect(abs(fit.region.latitudeDelta - 0.002 * 400 / 320) < 1e-9)
        #expect(abs(fit.region.longitudeDelta - 0.002 * 800 / 720) < 1e-9)
    }

    @Test func aStraightNorthSouthTrackStillHasAnAreaOnBothAxes() throws {
        let fit = try #require(cameraFit([GeoPoint(lat: 52, lon: 21), GeoPoint(lat: 52.01, lon: 21)], width: 300, height: 300, padding: 0))

        #expect(fit.region.longitudeDelta > 0)
        #expect(abs(fit.region.latitudeDelta - 0.01) < 1e-9)
    }

    @Test func paddingIsSmallerForThePreviewThanForTheFullScreenAndNeverExceedsHalfOfTheView() throws {
        #expect(fitPadding(preview: true) == 16)
        #expect(fitPadding(preview: false) == 48)

        let squeezed = try #require(cameraFit(line, width: 300, height: 120, padding: 500))
        guard case let .bounds(_, _, _, _, _, _, padding) = squeezed else {
            Issue.record("zwykły ślad ma być ramką")
            return
        }
        #expect(padding * 2 < 120, "margines \(padding) musi zostawić miejsce w widoku 120 pt")
        #expect(squeezed.region.latitudeDelta <= 170)
    }
}
