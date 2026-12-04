// Statystyki jazdy i rozpoznanie chodów (algorytm v1, decyzja A8) — port `RideStatsCalculatorTest.kt` z Androida 3.0.2 (wszystkie 31
// testów). Wartości oczekiwane liczone są ręcznie z geometrii przypadków (np. 300 s · 5 km/h + 300 s · 11 km/h + 120 s · 18 km/h =
// 416,67 + 916,67 + 600 = 1933,33 m), nie z implementacji. Liczby dziesiętne porównuje się z zapisem skali (`5.00` ≠ `5.0`),
// jak `BigDecimal.equals` w Androidzie.

import Foundation
import Testing
@testable import HorselyCore

@Suite struct RideStatsCalculatorTests {
    private var params: EffectiveRideParameters { RideFixtures.defaultParams }

    private func at(_ seconds: Int) -> Int64 { RideFixtures.at(seconds) }

    private func compute(_ name: String) throws -> RideStats {
        let c = try RideFixtures.fixture(name)
        return RideStatsCalculator.compute(track: c.track, endedAtMillis: c.endedAtMillis, params: c.params)
    }

    private func compute(
        _ points: [TrackPoint], pauses: [Pause] = [], endedAt: Int64? = nil, p: EffectiveRideParameters? = nil
    ) -> RideStats {
        RideStatsCalculator.compute(
            track: Track(startedAtMillis: RideFixtures.startMillis, points: points, pauses: pauses),
            endedAtMillis: endedAt ?? points.last?.tMillis ?? RideFixtures.startMillis,
            params: p ?? params
        )
    }

    /// Zapis liczby dziesiętnej ze skalą (`nil` bez wartości).
    private func text(_ value: Decimal?) -> String? { value.map { DecimalText.text($0) } }

    private func expectNear(
        _ expected: Double, _ actual: Int?, _ tolerance: Double, _ message: String = "",
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let actual else {
            Issue.record("brak wartości, oczekiwano \(expected) \(message)", sourceLocation: sourceLocation)
            return
        }
        #expect(abs(Double(actual) - expected) <= tolerance + 1e-9, "jest \(actual), oczekiwano \(expected) ±\(tolerance) \(message)",
                sourceLocation: sourceLocation)
    }

    /// Niezmienniki, które serwer sprawdza dla nagrania (`RecordingValidator`), spełnione dokładnie (serwer dopuszcza ±1 s).
    private func expectServerInvariants(_ s: RideStats, _ label: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(s.totalSeconds == s.walkSeconds + s.trotSeconds + s.canterSeconds + s.stoppedSeconds, "suma chodów \(label)",
                sourceLocation: sourceLocation)
        #expect(s.totalSeconds - s.stoppedSeconds == s.movingSeconds, "movingSeconds \(label)", sourceLocation: sourceLocation)
        let numbers = [
            s.totalSeconds, s.movingSeconds, s.stoppedSeconds, s.pausedSeconds, s.distanceMeters, s.walkSeconds, s.walkMeters,
            s.trotSeconds, s.trotMeters, s.canterSeconds, s.canterMeters, s.canterCount, s.longestCanterSeconds, s.longestCanterMeters,
        ]
        #expect(numbers.allSatisfy { $0 >= 0 }, "liczba ujemna \(label)", sourceLocation: sourceLocation)
        #expect([s.elevationGainM, s.elevationLossM].compactMap { $0 }.allSatisfy { $0 >= 0 }, "przewyższenie ujemne \(label)",
                sourceLocation: sourceLocation)
        let decimals: [Decimal?] = [
            s.avgMovingSpeedKmh, s.maxSpeedKmh, s.walkAvgSpeedKmh, s.trotAvgSpeedKmh, s.canterAvgSpeedKmh,
            s.walkAvgCadence, s.trotAvgCadence, s.canterAvgCadence,
        ]
        #expect(decimals.compactMap { $0 }.allSatisfy { $0 >= Decimal(0) }, "wartość ujemna \(label)", sourceLocation: sourceLocation)
        #expect(s.segments.count <= 20_000, "za dużo odcinków \(label)", sourceLocation: sourceLocation)
        if s.totalSeconds == 0 {
            #expect(s.segments.isEmpty, "odcinki bez czasu \(label)", sourceLocation: sourceLocation)
        } else {
            #expect(!s.segments.isEmpty, "brak odcinków \(label)", sourceLocation: sourceLocation)
        }
        var previousEnd = 0
        for (i, segment) in s.segments.enumerated() {
            #expect(segment.seq == i + 1, "seq \(label)", sourceLocation: sourceLocation)
            #expect(segment.startOffsetSeconds == previousEnd, "ciągłość \(label)", sourceLocation: sourceLocation)
            #expect(segment.startOffsetSeconds < segment.endOffsetSeconds, "start < koniec \(label)", sourceLocation: sourceLocation)
            #expect(segment.distanceMeters >= 0 && segment.avgSpeedKmh >= Decimal(0) && segment.maxSpeedKmh >= Decimal(0),
                    "liczby odcinka \(label)", sourceLocation: sourceLocation)
            if let gain = segment.elevationGainM { #expect(gain >= 0, "przewyższenie odcinka \(label)", sourceLocation: sourceLocation) }
            if i > 0 {
                #expect(segment.gait != s.segments[i - 1].gait, "sąsiednie odcinki tego samego chodu \(label)", sourceLocation: sourceLocation)
            }
            previousEnd = segment.endOffsetSeconds
        }
        if !s.segments.isEmpty { #expect(previousEnd == s.totalSeconds, "koniec ostatniego odcinka \(label)", sourceLocation: sourceLocation) }
    }

    // MARK: - Przypadki z briefu

    @Test func gaitsSplitExactlyAtLegBorders() throws {
        let s = try compute("chody")
        #expect(s.totalSeconds == 720)
        #expect(s.walkSeconds == 300)
        #expect(s.trotSeconds == 300)
        #expect(s.canterSeconds == 120)
        #expect(s.stoppedSeconds == 0)
        expectNear(1933.0, s.distanceMeters, 3.0)
        #expect(s.segments.count == 3)
        #expect(s.totalSeconds == s.walkSeconds + s.trotSeconds + s.canterSeconds + s.stoppedSeconds)

        // Odcinki: granice w sekundach aktywnych dokładnie na granicach nóg, ostatni kończy się na totalSeconds.
        #expect(s.segments.map(\.gait) == [.walk, .trot, .canter])
        #expect(s.segments.map(\.startOffsetSeconds) == [0, 300, 600])
        #expect(s.segments.map(\.endOffsetSeconds) == [300, 600, 720])
        // Metry z geometrii: 300·5/3,6 = 416,67; 300·11/3,6 = 916,67; 120·18/3,6 = 600.
        #expect(s.segments.map(\.distanceMeters) == [417, 917, 600])
        #expect(s.segments.map { text($0.avgSpeedKmh) } == ["5.00", "11.00", "18.00"])
        #expect(s.segments.map { text($0.maxSpeedKmh) } == ["5.00", "11.00", "18.00"])
        #expect(s.walkMeters == 417)
        #expect(s.trotMeters == 917)
        #expect(s.canterMeters == 600)
        #expect(text(s.walkAvgSpeedKmh) == "5.00")
        #expect(text(s.trotAvgSpeedKmh) == "11.00")
        #expect(text(s.canterAvgSpeedKmh) == "18.00")
        // 1933,33 m / 720 s · 3,6 = 9,6667 km/h; maksimum to prędkość galopu (bez zawyżeń na brzegach okien).
        #expect(text(s.avgMovingSpeedKmh) == "9.67")
        #expect(text(s.maxSpeedKmh) == "18.00")
        #expect(s.movingSeconds == 720)
        #expect(s.pausedSeconds == 0)
        #expect(s.canterCount == 1)
        #expect(s.longestCanterSeconds == 120)
        #expect(s.longestCanterMeters == 600)
        #expect(!s.accelerometerUsed)
        #expect(s.walkAvgCadence == nil)
        #expect(s.elevationGainM == nil)
        #expect(s.elevationLossM == nil)
        #expect(s.minAltitudeM == nil)
        #expect(s.maxAltitudeM == nil)
        expectServerInvariants(s)
    }

    @Test func pauseAcrossWindowBoundaryKeepsSums() throws {
        let s = try compute("pauza")
        #expect(s.pausedSeconds == 300)
        #expect(s.totalSeconds == 720)
        #expect(s.walkSeconds == 300)
        #expect(s.trotSeconds == 300)
        #expect(s.canterSeconds == 120)
        #expect(s.segments.count == 3)
        #expect(s.segments.map(\.endOffsetSeconds) == [300, 600, 720])
        // Dystans jak w `chody` bez odcinka przez pauzę (1 s kłusa 11 km/h = 3,06 m): 1933,33 − 3,06 = 1930,28.
        expectNear(1930.28, s.distanceMeters, 1.0)
        expectServerInvariants(s)
    }

    @Test func pauseOnAWindowBoundaryAndFractionalPauseKeepSums() {
        // Jazda 100 s po 5 km/h; pauza zaczyna się dokładnie na granicy okna (aktywne 50 s) i trwa 12,345 s; koniec nagrania 100,9 s po
        // starcie + pauza.
        let active = RideFixtures.ride((100, 5.0))
        let pauseStart = at(50)
        let pauseEnd = pauseStart + 12_345
        var points = active.filter { $0.tMillis < pauseStart }
        for i in 51 ... 100 {
            var point = active[i]
            point.tMillis = at(i) + 12_345
            points.append(point)
        }
        let s = compute(points, pauses: [Pause(startMillis: pauseStart, endMillis: pauseEnd)], endedAt: at(100) + 12_345 + 900)
        // (100 900 − 0 + 12 345 − 12 345) ms aktywnych = 100,9 s → 100; pauza 12,345 s → 12 (HALF_UP).
        #expect(s.totalSeconds == 100)
        #expect(s.pausedSeconds == 12)
        #expect(s.walkSeconds == 100)
        expectServerInvariants(s)
    }

    @Test func gpsJumpIsDropped() throws {
        let s = try compute("skok-gps")
        let max = try #require(s.maxSpeedKmh)
        #expect(max < Decimal(7), "maxSpeedKmh = \(max)")
        #expect(s.canterSeconds == 0)
        #expect(s.trotSeconds == 0)
        #expect(s.walkSeconds == 300)
        // Skok odrzuca tylko jeden punkt, a następny jest liczony od poprzedniego zachowanego (2 s zamiast 1 s) — dystans pełny: 416,67 m.
        expectNear(416.67, s.distanceMeters, 1.0)
        // Okna: 4 · 1,39 m (okno przed punktem) i 2,78 + 4 · 1,39 m (okno po) → 4,0 i 6,0 km/h; mediana z trzech daje 5,00.
        #expect(text(s.maxSpeedKmh) == "5.00")
        expectServerInvariants(s)
    }

    @Test func poorAccuracyPointsAreIgnored() throws {
        let s = try compute("slaby-sygnal")
        // Pierwsze 120 s po 5 km/h = 166,67 m; ostatnie 30 s (dokładność 40 m, błędne współrzędne ±35 m) nie wpływa na dystans.
        expectNear(166.67, s.distanceMeters, 3.0)
        #expect(s.totalSeconds == 150)
        #expect(s.trotSeconds + s.canterSeconds == 0)
        // Okna bez żadnego dobrego punktu nie mają prędkości — liczą się jako postój.
        #expect(s.walkSeconds == 120)
        #expect(s.stoppedSeconds == 30)
        #expect(text(s.maxSpeedKmh) == "5.00")
        expectServerInvariants(s)
    }

    @Test func poorAccuracyInTheMiddleIsBridgedLikeTheLiveDistance() {
        // Stęp 5 km/h przez 150 s; punkty 61–90 mają dokładność 40 m i błędne współrzędne. Dystans mostkuje lukę (jak na żywo).
        let points = RideFixtures.ride((150, 5.0)) { t, p in
            if !(61 ... 90).contains(t) { return p }
            var poor = p
            poor.hAccM = 40.0
            return RideFixtures.shiftedNorth(poor, t % 2 == 0 ? 35.0 : -35.0)
        }
        let s = compute(points)
        expectNear(208.33, s.distanceMeters, 1.0)
        expectServerInvariants(s)
    }

    @Test func gpsGapKeepsAllMetersInTheEndWindowWhileGapWindowsBecomeStop() {
        // ZACHOWANIE v1 (jak na Androidzie; zmiana dopiero w zadaniu 32): kłus 11 km/h przez 150 s, bez żadnych punktów w sekundach 61–90.
        // Dystans po luce (31 s · 3,06 m = 94,72 m) wchodzi CAŁY do okna punktu końcowego (91–95 s: 77 km/h z surowego okna), a odrzucana
        // jest tylko prędkość (mediana z trzech). Okna luki (61–90 s) nie mają dystansu, więc są Stop — chód punktu końcowego ma więc metry
        // bez odpowiadających sekund: kłus 120 s / 458 m = 13,75 km/h, choć jazda była równa 11 km/h.
        let gap = at(61) ... at(90)
        let points = RideFixtures.ride((150, 11.0)).filter { !gap.contains($0.tMillis) }
        let s = compute(points)
        #expect(s.totalSeconds == 150)
        #expect(s.stoppedSeconds == 30)
        #expect(s.trotSeconds == 120)
        // 150 s · 11/3,6 = 458,33 m — pełny dystans (luka mostkowana), cały w oknach kłusa.
        #expect(s.distanceMeters == 458)
        #expect(s.trotMeters == 458)
        #expect(text(s.trotAvgSpeedKmh) == "13.75")
        #expect(text(s.maxSpeedKmh) == "11.00")
        #expect(s.segments.map(\.gait) == [.trot, .stop, .trot])
        #expect(s.segments.map(\.startOffsetSeconds) == [0, 60, 90])
        expectServerInvariants(s)
    }

    @Test func missingAccuracyCountsAsPoor() {
        let points = RideFixtures.ride((60, 5.0)) { _, p in
            var unknown = p
            unknown.hAccM = nil
            return unknown
        }
        let s = compute(points)
        #expect(s.distanceMeters == 0)
        expectServerInvariants(s)
    }

    @Test func cadenceNearTrotThresholdTurnsTrotIntoCanter() throws {
        let s = try compute("rytm-koryguje")
        #expect(s.canterSeconds == 120)
        #expect(s.trotSeconds == 0)
        #expect(s.segments.count == 1)
        let segment = try #require(s.segments.first)
        #expect(segment.gait == .canter)
        #expect(s.accelerometerUsed)
        #expect(text(s.canterAvgCadence) == "100.0")
        #expect(text(segment.avgCadence) == "100.0")
        #expect(text(s.canterAvgSpeedKmh) == "14.00")
        expectNear(466.67, s.distanceMeters, 1.0)
        // 120 s galopu po 3 pkt/min = 6,0.
        #expect(text(s.loadPoints) == "6.0")
        expectServerInvariants(s)

        // Ten sam ruch bez rytmu zostaje kłusem.
        let withoutCadence = compute(RideFixtures.ride((120, 14.0)))
        #expect(withoutCadence.trotSeconds == 120)
        #expect(withoutCadence.canterSeconds == 0)
        #expect(!withoutCadence.accelerometerUsed)
    }

    private func trotWithCadence(_ kmh: Double, _ seconds: Int, _ cadenceAt: (Int) -> Double?) -> RideStats {
        compute(
            RideFixtures.ride((seconds, kmh)) { t, p in
                if t <= 0 || t % 5 != 0 { return p }
                var moving = p
                moving.cadence = cadenceAt(t / 5 - 1)
                moving.intensity = 1.0
                return moving
            }
        )
    }

    /// Punkt z danymi ruchu (rytm i intensywność okna zamykanego tym punktem).
    private func moving(_ point: TrackPoint, cadence: Double?, intensity: Double?) -> TrackPoint {
        var out = point
        out.cadence = cadence
        out.intensity = intensity
        return out
    }

    @Test func cadenceInTrotBandTurnsCanterIntoTrot() {
        // 16 km/h to galop z prędkości, ale rytm 150/min (pasmo kłusa) w paśmie ±3 km/h od progu 15 → kłus.
        let s = trotWithCadence(16.0, 100) { _ in 150.0 }
        #expect(s.trotSeconds == 100)
        #expect(s.canterSeconds == 0)
        #expect(text(s.trotAvgCadence) == "150.0")
    }

    @Test func cadenceFarFromTrotThresholdOrOutsideBandsChangesNothing() {
        // 8 km/h: |8 − 15| = 7 > 3 — rytm z pasma galopu nie działa.
        let far = trotWithCadence(8.0, 100) { _ in 100.0 }
        #expect(far.trotSeconds == 100)
        #expect(far.canterSeconds == 0)
        // 13 km/h z rytmem 60/min (poza pasmami) zostaje kłusem; 16 km/h z rytmem 140 → kłus, ale z 127/min (między pasmami) zostaje galopem.
        let outside = trotWithCadence(13.0, 100) { _ in 60.0 }
        #expect(outside.trotSeconds == 100)
        let between = trotWithCadence(16.0, 100) { _ in 127.0 }
        #expect(between.canterSeconds == 100)
        // Poza pasmem ±3 km/h (11,5 km/h: różnica 3,5) rytm nie zmienia chodu.
        let outsideBand = trotWithCadence(11.5, 100) { _ in 100.0 }
        #expect(outsideBand.trotSeconds == 100)
    }

    @Test func singleWindowFlippedByCadenceIsAbsorbedByNeighbours() {
        // Tylko jedno okno (nr 10: sekundy 51–55) ma rytm z pasma galopu, reszta kłus 13 km/h bez rytmu.
        let single = compute(RideFixtures.ride((100, 13.0)) { t, p in t == 55 ? moving(p, cadence: 100.0, intensity: 1.0) : p })
        #expect(single.trotSeconds == 100)
        #expect(single.canterSeconds == 0)
        #expect(single.segments.count == 1)
        // Dwa sąsiednie okna z rytmem to już odcinek galopu.
        let pair = compute(RideFixtures.ride((100, 13.0)) { t, p in t == 55 || t == 60 ? moving(p, cadence: 100.0, intensity: 1.0) : p })
        #expect(pair.canterSeconds == 10)
        #expect(pair.trotSeconds == 90)
        #expect(pair.segments.map(\.gait) == [.trot, .canter, .trot])
        #expect(pair.segments.map(\.startOffsetSeconds) == [0, 50, 60])
        #expect(pair.canterCount == 1)
        #expect(pair.longestCanterSeconds == 10)
        expectServerInvariants(pair)
    }

    @Test func accelerometerIsUsedFromTenPercentOfWindows() {
        func withRhythm(in windows: Int) -> RideStats {
            compute(RideFixtures.ride((100, 5.0)) { t, p in
                t > 0 && t % 5 == 0 && t / 5 <= windows ? moving(p, cadence: 100.0, intensity: 1.0) : p
            })
        }
        #expect(!withRhythm(in: 1).accelerometerUsed, "1 z 20 okien")
        #expect(withRhythm(in: 2).accelerometerUsed, "2 z 20 okien = 10 %")
        // Dane ruchu bez rytmu (cadence = nil) nie liczą się jako rytm.
        let noRhythm = compute(RideFixtures.ride((100, 5.0)) { t, p in t > 0 && t % 5 == 0 ? moving(p, cadence: nil, intensity: 0.2) : p })
        #expect(!noRhythm.accelerometerUsed)
        #expect(noRhythm.walkAvgCadence == nil)
    }

    @Test func averageCadenceIsWeightedByWindowLengthIncludingTheShortLastWindow() {
        // 103 s: okna po 5 s i ostatnie 3-sekundowe (101–103 s). Rytm 100 w oknach 0–19, 130 w ostatnim: (100·100 + 130·3) / 103 = 100,87 → 100,9.
        let points = RideFixtures.ride((103, 5.0)) { t, p in
            if t > 0 && t <= 100 && t % 5 == 0 { return moving(p, cadence: 100.0, intensity: 1.0) }
            if t == 103 { return moving(p, cadence: 130.0, intensity: 1.0) }
            return p
        }
        let s = compute(points)
        #expect(s.totalSeconds == 103)
        #expect(s.walkSeconds == 103)
        #expect(text(s.walkAvgCadence) == "100.9")
        expectServerInvariants(s)
    }

    @Test func hysteresisIgnoresNoise() throws {
        let s = try compute("wysokosc")
        expectNear(40.0, s.elevationGainM, 2.0)
        let loss = try #require(s.elevationLossM)
        #expect(loss <= 2, "elevationLossM = \(loss)")
        expectNear(100.0, s.minAltitudeM, 1.0)
        expectNear(140.0, s.maxAltitudeM, 1.0)
        #expect(s.segments.count == 1)
        let gain = try #require(s.elevationGainM)
        #expect(s.segments.first?.elevationGainM == gain)
        // Punkty: 300/60 · 1 + przewyższenie/10 · 1 — w dziesiątych częściach 50 + przewyższenie, skala 1.
        #expect(text(s.loadPoints) == "\((50 + gain) / 10).\((50 + gain) % 10)")
        expectServerInvariants(s)
    }

    @Test func elevationCountsBothClimbAndDescentAndFlatNoiseGivesNothing() throws {
        func altitude(_ point: TrackPoint, _ value: Double) -> TrackPoint {
            var out = point
            out.altM = value
            return out
        }
        // 200 s: 100 s pod górę o 20 m, 100 s w dół o 20 m (bez szumu).
        let hill = compute(RideFixtures.ride((200, 5.0)) { t, p in
            altitude(p, t <= 100 ? 100.0 + Double(t) * 0.2 : 120.0 - Double(t - 100) * 0.2)
        })
        expectNear(20.0, hill.elevationGainM, 1.5)
        expectNear(20.0, hill.elevationLossM, 1.5)
        expectNear(120.0, hill.maxAltitudeM, 1.0)
        // Płasko z szumem ±1 m: histereza 3 m nie liczy nic.
        let flat = compute(RideFixtures.ride((200, 5.0)) { t, p in altitude(p, 100.0 + (t % 2 == 0 ? 1.0 : -1.0)) })
        #expect(flat.elevationGainM == 0)
        #expect(flat.elevationLossM == 0)
        // Bez wysokości: wszystko `nil`, a punkty obciążenia liczą przewyższenie jak 0.
        let none = compute(RideFixtures.ride((200, 5.0)))
        #expect(none.elevationGainM == nil)
        #expect(none.elevationLossM == nil)
        #expect(none.minAltitudeM == nil)
        #expect(none.maxAltitudeM == nil)
        let segment = try #require(none.segments.first)
        #expect(segment.elevationGainM == nil)
    }

    @Test func segmentElevationFollowsTheGaitOfItsTime() throws {
        // 150 s stępa i 150 s kłusa, cały czas pod górę o 40 m (po 20 m na odcinek).
        let s = compute(RideFixtures.ride((150, 5.0), (150, 11.0)) { t, p in
            var out = p
            out.altM = 100.0 + 40.0 * Double(t) / 300.0
            return out
        })
        try #require(s.segments.count == 2)
        expectNear(20.0, s.segments[0].elevationGainM, 2.0)
        expectNear(20.0, s.segments[1].elevationGainM, 2.0)
        let total = try #require(s.elevationGainM)
        let first = try #require(s.segments[0].elevationGainM)
        let second = try #require(s.segments[1].elevationGainM)
        expectNear(Double(total), first + second, 1.0)
    }

    @Test func singlePointRideIsTooShort() {
        let one = Array(RideFixtures.ride((0, 0.0)).prefix(1))
        let s = compute(one, endedAt: at(30))
        #expect(s.distanceMeters == 0)
        #expect(s.maxSpeedKmh == nil)
        #expect(s.avgMovingSpeedKmh == nil)
        #expect(s.walkMeters + s.trotMeters + s.canterMeters == 0)
        expectServerInvariants(s)
    }

    @Test func noUsablePointsStillGivesConsistentTimeSums() {
        let s = compute([], endedAt: at(100))
        #expect(s.totalSeconds == 100)
        #expect(s.distanceMeters == 0)
        #expect(s.maxSpeedKmh == nil)
        expectServerInvariants(s)

        // Wszystkie punkty ze słabą dokładnością: dystans 0 mimo punktów.
        let poor = compute(RideFixtures.ride((60, 5.0)) { _, p in
            var out = p
            out.hAccM = 60.0
            return out
        })
        #expect(poor.distanceMeters == 0)
        #expect(poor.maxSpeedKmh == nil)
        expectServerInvariants(poor)
    }

    @Test func wholeRecordingPausedGivesZeroTime() {
        let points = RideFixtures.ride((10, 5.0))
        let s = compute(points, pauses: [Pause(startMillis: at(0), endMillis: at(10))], endedAt: at(10))
        #expect(s.totalSeconds == 0)
        #expect(s.pausedSeconds == 10)
        #expect(s.segments.isEmpty)
        #expect(s.distanceMeters == 0)
        #expect(s.maxSpeedKmh == nil)
        expectServerInvariants(s)
    }

    @Test func shortLastWindowDoesNotInflateSpeed() {
        // 723,4 s: 144 okien po 5 s i ostatnie 3-sekundowe — prędkość ostatniego okna liczy się z jego długości.
        let s = compute(RideFixtures.ride((723, 5.0)), endedAt: at(723) + 400)
        #expect(s.totalSeconds == 723)
        #expect(s.walkSeconds == 723)
        #expect(text(s.maxSpeedKmh) == "5.00")
        #expect(text(s.avgMovingSpeedKmh) == "5.00")
        expectServerInvariants(s)
    }

    @Test func postojSplitsStopAndWalkExactly() throws {
        let s = try compute("postoj")
        #expect(s.totalSeconds == 180)
        #expect(s.stoppedSeconds == 60)
        #expect(s.walkSeconds == 120)
        #expect(s.movingSeconds == 120)
        expectNear(166.67, s.distanceMeters, 1.0)
        #expect(s.segments.map(\.gait) == [.stop, .walk])
        #expect(s.segments.map(\.startOffsetSeconds) == [0, 60])
        #expect(text(s.segments.first?.avgSpeedKmh) == "0.00")
        #expect(text(s.avgMovingSpeedKmh) == "5.00")
        #expect(text(s.walkAvgSpeedKmh) == "5.00")
        #expect(s.trotAvgSpeedKmh == nil)
        #expect(text(s.loadPoints) == "2.0")
        expectServerInvariants(s)
    }

    @Test func permanentCoordinateShiftDoesNotLeaveAHoleInDistance() throws {
        let s = try compute("przesuniecie")
        // 300 s po 5 km/h = 416,67 m; tracimy tylko dwie sekundy ruchu wokół przesunięcia (2 · 1,39 m): 413,89 m. Bez ponownego zakotwiczenia
        // dystans po przesunięciu przepadłby (≈ 206 m).
        expectNear(413.89, s.distanceMeters, 1.0)
        let max = try #require(s.maxSpeedKmh)
        #expect(max < Decimal(7), "maxSpeedKmh = \(max)")
        #expect(s.walkSeconds == 300)
        #expect(text(s.maxSpeedKmh) == "5.00")
        expectServerInvariants(s)
    }

    @Test func threeConsecutiveJumpsMoveTheAnchorLikeTheLiveRecorder() {
        // Każdy kolejny punkt dalej od poprzedniego o ponad 70 km/h (20 m/s = 72 km/h przy kroku 20 m) — żaden nie jest spójny z poprzednio
        // odrzuconym, więc dopiero trzecie kolejne odrzucenie przesuwa kotwicę.
        var points: [TrackPoint] = []
        var meters = 0.0
        for t in 0 ... 40 {
            meters += (11 ... 13).contains(t) ? 21.0 : 1.0
            points.append(TrackPoint(
                tMillis: at(t), lat: RideFixtures.latAt(meters), lon: RideFixtures.lonAt, altM: nil, speedMs: nil, hAccM: 5.0,
                cadence: nil, intensity: nil
            ))
        }
        let stats = compute(points)
        // Ręcznie: 10 kroków po 1 m przed skokiem i 27 po ponownym zakotwiczeniu w 13. sekundzie (punkty 11–13 odrzucone bez dystansu).
        #expect(stats.distanceMeters == 37)
        let recorder = RideRecorder(startedAtMillis: RideFixtures.startMillis, thresholds: params.thresholds)
        for point in points { recorder.onLocation(point) }
        #expect(recorder.snapshot().distanceMeters == stats.distanceMeters)
    }

    @Test func loadPointsFollowPar02() throws {
        let s = try compute("chody")
        // 300/60·1 + 300/60·2 + 120/60·3 = 5 + 10 + 6 = 21,0.
        #expect(text(s.loadPoints) == "21.0")
        // Własne wagi z parametrów konia: stęp 2, kłus 1, galop 0,5 → 10 + 5 + 1 = 16,0.
        var custom = params
        let half = try #require(Decimal(string: "0.5"))
        custom.load = LoadParams(weightWalk: Decimal(2), weightTrot: Decimal(1), weightCanter: half, climbPer10m: Decimal(1))
        let c = try RideFixtures.fixture("chody")
        #expect(text(RideStatsCalculator.compute(track: c.track, endedAtMillis: c.endedAtMillis, params: custom).loadPoints) == "16.0")
    }

    @Test func customThresholdsChangeGaits() throws {
        // Prędkość 5 km/h przy progu stępa 4 km/h to kłus.
        var custom = params
        let stop = try #require(Decimal(string: "1.5"))
        custom.thresholds = GaitThresholds(stopMaxKmh: stop, walkMaxKmh: Decimal(4), trotMaxKmh: Decimal(15))
        let s = compute(RideFixtures.ride((100, 5.0)), p: custom)
        #expect(s.trotSeconds == 100)
        #expect(s.walkSeconds == 0)
    }

    @Test func pointsOutsideTheRecordingOrInsidePausesOrOutOfOrderAreIgnored() {
        let clean = RideFixtures.ride((100, 5.0))
        let base = compute(clean)
        var extra = clean
        var early = clean[0]
        early.tMillis = RideFixtures.startMillis - 5000
        extra.insert(early, at: 0)
        var backwards = clean[50]
        backwards.tMillis = at(30)
        extra.append(backwards)
        var late = clean[100]
        late.tMillis = at(150)
        late.lat = clean[100].lat + 0.01
        extra.append(late)
        let s = compute(extra, endedAt: at(100))
        #expect(s == base)
    }

    @Test func serverInvariantsHoldForEveryFixtureAndOddLengths() {
        for c in RideFixtures.cases() {
            expectServerInvariants(RideStatsCalculator.compute(track: c.track, endedAtMillis: c.endedAtMillis, params: c.params), c.name)
        }
        for seconds in [1, 2, 4, 5, 6, 9, 10, 11, 59, 61, 301] {
            let s = compute(RideFixtures.ride((seconds, 5.0), (1, 12.0)))
            expectServerInvariants(s, "\(seconds) s")
        }
        // Czas końca nie jest wielokrotnością sekundy.
        for extra: Int64 in [0, 1, 499, 500, 999] {
            let s = compute(RideFixtures.ride((33, 8.0)), endedAt: at(33) + extra)
            expectServerInvariants(s, "+\(extra) ms")
            #expect(s.totalSeconds == 33)
        }
    }

    @Test func algorithmVersionIs1AndBandsAreConstants() {
        #expect(RideStatsCalculator.algorithmVersion == 1)
        #expect(GaitBands.trot == 130.0 ... 170.0)
        #expect(GaitBands.canter == 85.0 ... 125.0)
        #expect(GaitBands.nearTrotKmh == 3.0)
    }

    // MARK: - Spójność z liczeniem na żywo (R17)

    private func liveDistance(_ c: RideFixtureCase) -> Int {
        let recorder = RideRecorder(startedAtMillis: c.track.startedAtMillis, thresholds: c.params.thresholds)
        let pause = c.track.pauses.first
        var paused = false
        for point in c.track.points {
            if let pause, !paused, point.tMillis >= pause.endMillis {
                recorder.pause(tMillis: pause.startMillis)
                recorder.resume(tMillis: pause.endMillis)
                paused = true
            }
            recorder.onLocation(point)
        }
        return recorder.snapshot().distanceMeters
    }

    @Test func finalDistanceMatchesTheLiveRecorderDistance() {
        for c in RideFixtures.cases() {
            let stats = RideStatsCalculator.compute(track: c.track, endedAtMillis: c.endedAtMillis, params: c.params)
            #expect(stats.distanceMeters == liveDistance(c), "dystans na żywo i końcowy: \(c.name)")
        }
    }

    // MARK: - Ograniczenie liczby odcinków

    @Test func segmentLimitMergesTheShortestRunsAndKeepsSums() {
        let w = Gait.walk
        let t = Gait.trot
        let c = Gait.canter
        let limited = RideStatsCalculator.limitSegments([w, w, w, t, c, c, c, c], maxSegments: 2)
        #expect(limited == [w, w, w, c, c, c, c, c])
        // Remis długości: najkrótszy odcinek (pierwszy) łączy się z jedynym sąsiadem.
        #expect(RideStatsCalculator.limitSegments([w, t, c], maxSegments: 2) == [t, t, c])
        // Poniżej limitu nic się nie zmienia.
        #expect(RideStatsCalculator.limitSegments([w, t, c], maxSegments: 3) == [w, t, c])
        // Po łączeniu sąsiednie odcinki tego samego chodu zlewają się: W T W T W (po jednym oknie) przy limicie 1 → jeden chód.
        let one = RideStatsCalculator.limitSegments([w, t, w, t, w], maxSegments: 1)
        #expect(Set(one).count == 1)
        #expect(one.first != nil)
    }
}
