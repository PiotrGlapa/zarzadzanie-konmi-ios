// Obliczenia szczegółów nagrania (STA-06): udziały chodów, szeregi wykresu i odcinki śladu w kolorach chodów — port testów
// z `RideStatsSectionTest.kt` i `TrackCanvasTest.kt` Androida 3.0.2.

import Foundation
import Testing
@testable import HorselyCore

@Suite struct RideDetailTests {
    private let start: Int64 = 1_700_000_000_000

    private func point(_ seconds: Int, _ lat: Double = 52, _ lon: Double = 21, alt: Double? = nil, speed: Double? = nil) -> TrackPoint {
        TrackPoint(tMillis: start + Int64(seconds) * 1000, lat: lat, lon: lon, altM: alt, speedMs: speed, hAccM: 5, cadence: nil, intensity: nil)
    }

    private func segment(_ seq: Int, _ gait: Gait, _ from: Int, _ to: Int) -> GaitSegment {
        GaitSegment(seq: seq, gait: gait, startOffsetSeconds: from, endOffsetSeconds: to, distanceMeters: 100, avgSpeedKmh: 5, maxSpeedKmh: 6)
    }

    private func pause(_ from: Int, _ to: Int) -> Pause {
        Pause(startMillis: start + Int64(from) * 1000, endMillis: start + Int64(to) * 1000)
    }

    /// Ślad na wschód: punkt co 10 s, 0,0001° długości geograficznej każdy.
    private func eastTrack(_ count: Int) -> Track {
        Track(startedAtMillis: start, points: (0 ..< count).map { point($0 * 10, 52, 21 + Double($0) * 0.0001) }, pauses: [])
    }

    // MARK: - Udziały chodów

    @Test func gaitSharesAddUpToExactlyOneHundredPercent() {
        #expect(RideDetail.percentShares([720, 3000, 1500, 300]) == [13, 54, 27, 6], "99 z części całkowitych + największa reszta (galop)")
        #expect(RideDetail.percentShares([0, 0, 0, 0]) == [0, 0, 0, 0], "jazda bez czasu nie dzieli przez zero")
        #expect(RideDetail.percentShares([0, 600, 0, 0]) == [0, 100, 0, 0])
        // Remisy: trzy równe części po 33,33 — brakujący punkt dostaje pierwszy na liście.
        #expect(RideDetail.percentShares([10, 10, 10, 0]) == [34, 33, 33, 0])
        // Zaokrąglanie osobno dałoby 101 (po 12,5 → 13): suma ma zostać 100.
        #expect(RideDetail.percentShares([1, 1, 2, 4]) == [13, 12, 25, 50])
        // Bardzo mały chód: 1 s z 3600 s to 0,03 % — dostaje 0, a resztę dopełnia największa reszta.
        #expect(RideDetail.percentShares([1, 1800, 1000, 799]) == [0, 50, 28, 22])
        for set in [[720, 3000, 1500, 300], [1, 1799, 1800, 0], [7, 7, 7, 7], [1, 2, 3, 3594], [5, 5, 5, 3], [1, 1, 1, 1], [1, 1800, 1000, 799]] {
            #expect(RideDetail.percentShares(set).reduce(0, +) == 100, "suma dla \(set)")
        }
    }

    @Test func brokenGaitTimesDoNotStopTheProgram() {
        #expect(RideDetail.percentShares([-5, 100, 0, 0]) == [0, 100, 0, 0])
        #expect(RideDetail.percentShares([Int.max, Int.max, 0, 0]) == [50, 50, 0, 0])
    }

    // MARK: - Wykres

    /// 400 s po 2,2 m/s z pauzą 100–160 s (w pauzie bez punktów).
    private func pausedRide() -> Track {
        let points = (0 ... 400).filter { $0 <= 100 || $0 >= 160 }.map { point($0, alt: 100, speed: 2.2) }
        return Track(startedAtMillis: start, points: points, pauses: [pause(100, 160)])
    }

    @Test func theChartIsDownsampledAndMeasuresTimeWithoutPauses() throws {
        let series = RideDetail.profileSeries(pausedRide(), maxPoints: 50)

        #expect(series.seconds.count <= 50, "najwyżej 50 punktów, jest \(series.seconds.count)")
        #expect(abs(series.totalSeconds - 340) <= 1, "400 s trasy bez 60 s pauzy")
        #expect(zip(series.seconds, series.seconds.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(series.speedKmh.count == series.seconds.count)
        let first = try #require(series.speedKmh.compactMap { $0 }.first)
        #expect(abs(first - 7.92) <= 0.05, "2,2 m/s to 7,92 km/h")
        #expect(series.hasSpeed && series.hasAltitude)
    }

    @Test func aTrackWithoutAltitudeHasOnlyTheSpeedSeries() {
        let track = Track(startedAtMillis: start, points: (0 ... 120).map { point($0, speed: 2.2) }, pauses: [])

        let series = RideDetail.profileSeries(track)

        #expect(!series.hasAltitude)
        #expect(series.hasSpeed)
    }

    @Test func aTrackWithOnePointHasNoChart() {
        let series = RideDetail.profileSeries(Track(startedAtMillis: start, points: [point(0, alt: 1, speed: 1)], pauses: []))

        #expect(series.seconds.isEmpty)
        #expect(!series.hasAltitude && !series.hasSpeed)
    }

    @Test func anExtremeStartTimeDoesNotStopTheProgram() {
        let track = Track(startedAtMillis: Int64.min, points: [point(0, speed: 1), point(1, speed: 1)], pauses: [pause(0, 1)])

        #expect(RideDetail.profileSeries(track).seconds.count == 2)
        #expect(RideDetail.gaitRuns(track, segments: [segment(1, .walk, 0, 10)]).isEmpty, "odcinek w pauzie")
    }

    // MARK: - Odcinki śladu

    @Test func theColourOfAStretchComesFromTheSegmentOfItsMiddleInTime() {
        let runs = RideDetail.gaitRuns(eastTrack(7), segments: [segment(1, .walk, 0, 30), segment(2, .trot, 30, 60)])

        #expect(runs == [GaitRun(gait: .walk, firstIndex: 0, lastIndex: 3), GaitRun(gait: .trot, firstIndex: 3, lastIndex: 6)])
    }

    @Test func withoutSegmentsTheWholeTrackIsOneStretch() {
        #expect(RideDetail.gaitRuns(eastTrack(5), segments: []) == [GaitRun(gait: nil, firstIndex: 0, lastIndex: 4)])
        #expect(RideDetail.gaitRuns(Track(startedAtMillis: start, points: [], pauses: []), segments: []).isEmpty)
    }

    @Test func aStretchAcrossAPauseIsNotDrawnAndSegmentSecondsDoNotCountThePause() {
        let points = [point(0), point(10, 52, 21.0001), point(20, 52, 21.0002), point(70, 52, 21.0003), point(80, 52, 21.0004)]
        let track = Track(startedAtMillis: start, points: points, pauses: [pause(20, 60)])

        // Czas jazdy: punkt 70 s ma 30 s jazdy (70 − 40 s pauzy), punkt 80 s — 40 s.
        let runs = RideDetail.gaitRuns(track, segments: [segment(1, .walk, 0, 30), segment(2, .canter, 30, 60)])

        #expect(runs == [GaitRun(gait: .walk, firstIndex: 0, lastIndex: 2), GaitRun(gait: .canter, firstIndex: 3, lastIndex: 4)])
        #expect(RideDetail.activeMillis(track, at: start + 70_000) == 30_000)
    }
}
