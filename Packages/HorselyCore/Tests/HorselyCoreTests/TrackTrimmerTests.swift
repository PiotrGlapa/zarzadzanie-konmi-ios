// Przycinanie trasy (NAG-23) i przeliczanie nagrania (STA-05): oś czasu AKTYWNEGO, usunięcie punktów na stałe, sumowanie
// przycięć — port `TrackTrimmerTest.kt` z Androida 3.0.2 (wszystkie 11 testów) oraz testy mapowania statystyk na nagranie
// i pełnych milisekund chwil.

import Foundation
import Testing
@testable import HorselyCore

@Suite struct TrackTrimmerTests {
    private var params: EffectiveRideParameters { RideFixtures.defaultParams }

    private func at(_ seconds: Int) -> Int64 { RideFixtures.at(seconds) }

    /// Liczba dziesiętna ze skalą zapisu (`1.50` zostaje 150·10⁻²), jak `BigDecimal("1.50")`.
    private func dec(_ text: String) -> Decimal { DecimalText.parse(text)! }

    private func text(_ value: Decimal?) -> String? { value.map { DecimalText.text($0) } }

    private func track(_ points: [TrackPoint], pauses: [Pause] = []) -> Track {
        Track(startedAtMillis: RideFixtures.startMillis, points: points, pauses: pauses)
    }

    /// Nagranie z umowy serwera (z pogodą `Fetched`, `source`, przycięciem 0 i niepustymi wysokością i rytmem) przestawione na
    /// czasy trasy testowej, jeszcze nieprzeliczone.
    private func template(_ track: Track, endedAtMillis: Int64) throws -> Recording {
        var recording = try Recording(json: JSONValue.parseKeepingScale(Fixtures.data("v3/recording.json")))
        recording.startedAt = InstantText.date(epochMillis: track.startedAtMillis)
        recording.endedAt = InstantText.date(epochMillis: endedAtMillis)
        recording.trimmedStartSeconds = 0
        recording.trimmedEndSeconds = 0
        recording.trackData = nil
        return recording
    }

    private func recording(for track: Track, endedAtMillis: Int64) throws -> Recording {
        try template(track, endedAtMillis: endedAtMillis).recalculated(track: track, params: params)
    }

    /// Jazda z `chody` (720 s: stęp, kłus, galop 18 km/h) i 600 s jazdy samochodem 60 km/h na końcu — łącznie 1320 s.
    private func withCarTail() -> Track {
        track(RideFixtures.ride((300, 5.0), (300, 11.0), (120, 18.0), (600, 60.0)))
    }

    private func trim(_ track: Track, _ endedAtMillis: Int64, _ cutStart: Int, _ cutEnd: Int) throws -> TrimResult {
        try TrackTrimmer.trim(track: track, endedAtMillis: endedAtMillis, cutStartSeconds: cutStart, cutEndSeconds: cutEnd)
    }

    // MARK: - Przycinanie

    @Test func trimRemovesCarTail() throws {
        let source = withCarTail()
        let endedAt = at(1320)
        let before = RideStatsCalculator.compute(track: source, endedAtMillis: endedAt, params: params)
        #expect(before.canterSeconds > 600, "przed przycięciem odcinek samochodowy liczy się jako galop")
        let maxBefore = try #require(before.maxSpeedKmh)
        #expect(maxBefore > Decimal(50))

        let result = try trim(source, endedAt, 0, 600)
        let after = RideStatsCalculator.compute(track: result.track, endedAtMillis: result.endedAtMillis, params: params)

        #expect(result.startedAtMillis == at(0))
        #expect(result.endedAtMillis == at(720))
        #expect(after.canterSeconds == 120)
        #expect(after.totalSeconds == 720)
        let maxSpeed = try #require(after.maxSpeedKmh)
        #expect(maxSpeed < Decimal(20), "max = \(maxSpeed)")
    }

    @Test func trimmedPointsAreGoneFromEncodedTrack() throws {
        let source = track(RideFixtures.ride((400, 5.0)))

        let result = try trim(source, at(400), 100, 50)
        let decoded = try ZkTrack.decode(ZkTrack.encode(result.track))

        #expect(result.startedAtMillis == at(100))
        #expect(result.endedAtMillis == at(350))
        #expect(decoded.startedAtMillis == at(100))
        #expect(decoded.points.count == 251, "punkty od 100. do 350. sekundy włącznie")
        #expect(decoded.points.first?.tMillis == at(100))
        #expect(decoded.points.last?.tMillis == at(350))
        #expect(decoded.points.allSatisfy { $0.tMillis >= at(100) && $0.tMillis <= at(350) })
    }

    @Test func cutsCountActiveTimeSoPausedTimeIsNotCutAndTrimmedPausesDisappear() throws {
        // Pauza 100–160 s (czas rzeczywisty); czas aktywny: 0–100 s, potem od 100 s aktywnych = 160 s rzeczywistych.
        let points = RideFixtures.ride((500, 5.0)).filter { $0.tMillis < at(100) || $0.tMillis >= at(160) }
        let pause = Pause(startMillis: at(100), endMillis: at(160))
        let source = track(points, pauses: [pause])
        let endedAt = at(500)

        // 150 s aktywnych od początku = 210 s rzeczywistych (pauza 60 s mieści się w odciętym fragmencie i znika razem z nim).
        let front = try trim(source, endedAt, 150, 0)
        #expect(front.startedAtMillis == at(210))
        #expect(front.track.pauses.isEmpty)
        #expect(!front.track.points.isEmpty)
        #expect(front.track.points.allSatisfy { $0.tMillis >= at(210) })

        // Granica dokładnie na pauzie: początek obejmuje pauzę (nowy start po pauzie), koniec też (nowy koniec przed pauzą).
        let frontAtPause = try trim(source, endedAt, 100, 0)
        #expect(frontAtPause.startedAtMillis == at(160))
        #expect(frontAtPause.track.pauses.isEmpty)
        let backAtPause = try trim(source, endedAt, 0, 340)
        #expect(backAtPause.endedAtMillis == at(100), "aktywne 100 s = tuż przed pauzą, pauza odpada")
        #expect(backAtPause.track.pauses.isEmpty)

        // Pauza w zachowanym środku zostaje; koniec liczony po czasie aktywnym (60 s aktywnych od końca = 60 s rzeczywistych).
        let middle = try trim(source, endedAt, 20, 60)
        #expect(middle.startedAtMillis == at(20))
        #expect(middle.endedAtMillis == at(440))
        #expect(middle.track.pauses == [pause])

        // Brak cięcia: nic się nie zmienia (także pauza na samym początku nie przesuwa startu).
        let none = try trim(source, endedAt, 0, 0)
        #expect(none.startedAtMillis == at(0))
        #expect(none.endedAtMillis == endedAt)
        #expect(none.track.points == source.points)
    }

    @Test func totalSecondsAfterTrimmingEqualsActiveTimeInWholeSecondsAlsoWithMiddleAndTrailingPause() throws {
        // Czas aktywny 600 s: pauza w środku (200 s do 260 s rzeczywistych) i pauza końcowa (660 s do 700 s); punkty nie istnieją w pauzach.
        let active = RideFixtures.ride((300, 5.0), (300, 11.0))
        let points = (0 ... 700).compactMap { t -> TrackPoint? in
            let index: Int
            if t < 200 {
                index = t
            } else if t >= 260, t <= 659 {
                index = t - 60
            } else {
                return nil
            }
            var point = active[index]
            point.tMillis = at(t)
            return point
        }
        let source = track(points, pauses: [Pause(startMillis: at(200), endMillis: at(260)), Pause(startMillis: at(660), endMillis: at(700))])
        let cuts = [(0, 0), (0, 10), (0, 100), (0, 400), (200, 0), (250, 0), (50, 30), (200, 400 - 1), (120, 250)]

        // Koniec nagrania równo na końcu pauzy albo pół sekundy po niej (czas aktywny 600,5 s — wynik w pełnych sekundach, floor).
        for (endedAt, extraMs) in [(at(700), Int64(0)), (at(700) + 500, Int64(500))] {
            for (cutStart, cutEnd) in cuts {
                let result = try trim(source, endedAt, cutStart, cutEnd)
                let stats = RideStatsCalculator.compute(track: result.track, endedAtMillis: result.endedAtMillis, params: params)

                let label: Comment = "przycięcie \(cutStart)/\(cutEnd), koniec +\(extraMs) ms"
                let expected = Int((600_000 + extraMs - Int64(cutStart) * 1000 - Int64(cutEnd) * 1000) / 1000)
                #expect(stats.totalSeconds == expected, label)
                #expect(stats.totalSeconds == stats.walkSeconds + stats.trotSeconds + stats.canterSeconds + stats.stoppedSeconds, label)
            }
        }
    }

    @Test func invalidCutsAreRejectedWithAClearError() {
        let source = track(RideFixtures.ride((100, 5.0)))
        let negative = TrackTrimError("Przycięcie nie może być ujemne.")
        let tooLong = TrackTrimError("Przycięcie zostawia mniej niż sekundę nagrania — wybierz mniejszy zakres.")

        #expect(throws: negative) { try trim(source, at(100), -1, 0) }
        #expect(throws: negative) { try trim(source, at(100), 0, -5) }
        #expect(throws: tooLong) { try trim(source, at(100), 60, 40) }
        #expect(throws: tooLong) { try trim(source, at(100), 100, 0) }
        // Ogromne cięcie nie przepełnia arytmetyki milisekund.
        #expect(throws: tooLong) { try trim(source, at(100), Int.max, Int.max) }
    }

    // MARK: - Przycinanie nagrania

    @Test func secondTrimAddsToTrimmedSeconds() throws {
        let source = withCarTail()
        let original = try recording(for: source, endedAtMillis: at(1320))

        let first = try original.trimmed(track: source, cutStartSeconds: 10, cutEndSeconds: 600, params: params)
        let second = try first.recording.trimmed(track: first.track, cutStartSeconds: 30, cutEndSeconds: 20, params: params)

        #expect(first.recording.trimmedStartSeconds == 10)
        #expect(first.recording.trimmedEndSeconds == 600)
        #expect(second.recording.trimmedStartSeconds == 40)
        #expect(second.recording.trimmedEndSeconds == 620)
        #expect(second.recording.startedAt == InstantText.parse("2026-01-01T00:00:40Z"))
        #expect(second.recording.endedAt == InstantText.parse("2026-01-01T00:11:40Z"))
        #expect(second.recording.totalSeconds == 660)
        #expect(second.recording.pointCount == second.track.points.count)
        #expect(second.recording.pointCount == 661)
        #expect(second.track.startedAtMillis == at(40))
    }

    @Test func trimmingDownToFewerThanTwoPointsIsRejected() throws {
        // Rzadka trasa: punkty co 50 s. Po odcięciu 60 s z początku zostaje jeden punkt (100. sekunda).
        let sparse = RideFixtures.ride((100, 5.0)).filter { $0.tMillis == at(0) || $0.tMillis == at(50) || $0.tMillis == at(100) }
        let source = track(sparse)
        let original = try recording(for: source, endedAtMillis: at(100))

        let twoLeft = try original.trimmed(track: source, cutStartSeconds: 30, cutEndSeconds: 0, params: params)
        #expect(twoLeft.recording.pointCount == 2)
        #expect(throws: TrackTrimError("Nagranie musi mieć co najmniej 2 punkty trasy (jest 1).")) {
            try original.trimmed(track: source, cutStartSeconds: 60, cutEndSeconds: 0, params: params)
        }
    }

    // MARK: - Przeliczanie

    @Test func recalculateWithNewWalkThresholdChangesSplitAndKeepsWeather() throws {
        let source = track(RideFixtures.ride((300, 5.0), (300, 11.0), (120, 18.0)))
        let original = try recording(for: source, endedAtMillis: at(720))
        #expect(original.walkSeconds == 300)
        #expect(original.trotSeconds == 300)

        var higherWalk = params
        higherWalk.thresholds.walkMaxKmh = dec("12")
        var withTrackData = original
        withTrackData.trackData = "QUJD"
        let changed = try withTrackData.recalculated(track: source, params: higherWalk)

        #expect(changed.walkSeconds == 600, "11 km/h jest teraz stępem")
        #expect(changed.trotSeconds == 0)
        #expect(changed.canterSeconds == 120)
        #expect(changed.segments.map(\.gait) == [.walk, .canter])
        #expect(changed.gaitThresholdsUsed.walkMaxKmh == dec("12"))
        #expect(changed.loadParamsUsed == higherWalk.load)
        // 10 min stępa · 1 + 2 min galopu · 3.
        #expect(text(changed.loadPoints) == "16.0")
        #expect(changed.algorithmVersion == RideStatsCalculator.algorithmVersion)
        #expect(changed.pointCount == source.points.count)
        #expect(changed.trackFormat == ZkTrack.format)
        #expect(changed.trackData == nil, "stare punkty w polu trackData byłyby nieaktualne")
        // Bez zmian: pogoda, źródło, przycięcie, tożsamość i czasy.
        #expect(changed.weatherStatus == .fetched)
        #expect(text(changed.weatherTempC) == "17.4")
        #expect(changed.weatherTempC == original.weatherTempC)
        #expect(changed.weatherFeelsLikeC == original.weatherFeelsLikeC)
        #expect(changed.weatherPrecipMm == original.weatherPrecipMm)
        #expect(changed.weatherWindKmh == original.weatherWindKmh)
        #expect(changed.weatherHumidityPct == original.weatherHumidityPct)
        #expect(changed.weatherCode == original.weatherCode)
        #expect(changed.source == original.source)
        #expect(changed.trimmedStartSeconds == original.trimmedStartSeconds)
        #expect(changed.trimmedEndSeconds == original.trimmedEndSeconds)
        #expect(changed.id == original.id)
        #expect(changed.trainingId == original.trainingId)
        #expect(changed.version == original.version)
        #expect(changed.createdAt == original.createdAt)
        #expect(changed.updatedAt == original.updatedAt)
        #expect(changed.startedAt == original.startedAt)
        #expect(changed.endedAt == original.endedAt)
        #expect(changed.timeZone == original.timeZone)
    }

    @Test func recalculatedRejectsATrackWithFewerThanTwoPoints() throws {
        let source = track(RideFixtures.ride((100, 5.0)))
        let original = try recording(for: source, endedAtMillis: at(100))
        let single = track(Array(source.points.prefix(1)))

        #expect(throws: TrackTrimError("Nagranie musi mieć co najmniej 2 punkty trasy (jest 1).")) {
            try original.recalculated(track: single, params: params)
        }
        #expect(throws: TrackTrimError("Nagranie musi mieć co najmniej 2 punkty trasy (jest 0).")) {
            try original.recalculated(track: track([]), params: params)
        }
    }

    /// Każde pole statystyk nagrania pochodzi z kalkulatora (trasa z wysokością i rytmem, więc żadne pole opcjonalne nie jest puste),
    /// a progi i wagi zachowują skalę zapisu.
    @Test func recalculatedTakesEveryStatFieldFromTheCalculator() throws {
        let points = RideFixtures.ride((300, 5.0), (300, 11.0), (120, 18.0)) { t, p in
            var point = p
            point.altM = 100.0 + Double(t) / 10.0
            if t > 0, t % 5 == 0 {
                point.cadence = t <= 300 ? 100.0 : t <= 600 ? 150.0 : 110.0
                point.intensity = 1.5
            }
            return point
        }
        // Pauza końcowa tuż za ostatnim punktem (punkt na początku pauzy byłby pominięty).
        let source = track(points, pauses: [Pause(startMillis: at(720) + 1, endMillis: at(750) + 1)])
        let custom = EffectiveRideParameters(
            thresholds: GaitThresholds(stopMaxKmh: dec("1.50"), walkMaxKmh: dec("7.0"), trotMaxKmh: dec("15.00")),
            load: LoadParams(weightWalk: dec("1.0"), weightTrot: dec("2.50"), weightCanter: dec("3"), climbPer10m: dec("0.5")),
            warnPercent: 30, heavyRidePoints: 60, ownFields: []
        )
        var old = try template(source, endedAtMillis: at(750) + 1)
        old.algorithmVersion = 99
        old.trackFormat = "inny"
        old.pointCount = 1

        let result = try old.recalculated(track: source, params: custom)
        let stats = RideStatsCalculator.compute(track: source, endedAtMillis: at(750) + 1, params: custom)

        #expect(result.totalSeconds == stats.totalSeconds)
        #expect(result.totalSeconds == 720)
        #expect(result.movingSeconds == stats.movingSeconds)
        #expect(result.stoppedSeconds == stats.stoppedSeconds)
        #expect(result.pausedSeconds == 30)
        #expect(result.distanceMeters == stats.distanceMeters)
        #expect(text(result.avgMovingSpeedKmh) == text(stats.avgMovingSpeedKmh))
        #expect(text(result.maxSpeedKmh) == text(stats.maxSpeedKmh))
        #expect(result.elevationGainM == stats.elevationGainM)
        #expect(result.elevationLossM == stats.elevationLossM)
        #expect(result.minAltitudeM == stats.minAltitudeM)
        #expect(result.maxAltitudeM == stats.maxAltitudeM)
        #expect(result.walkSeconds == stats.walkSeconds)
        #expect(result.walkMeters == stats.walkMeters)
        #expect(result.trotSeconds == stats.trotSeconds)
        #expect(result.trotMeters == stats.trotMeters)
        #expect(result.canterSeconds == stats.canterSeconds)
        #expect(result.canterMeters == stats.canterMeters)
        #expect(text(result.walkAvgSpeedKmh) == text(stats.walkAvgSpeedKmh))
        #expect(text(result.trotAvgSpeedKmh) == text(stats.trotAvgSpeedKmh))
        #expect(text(result.canterAvgSpeedKmh) == text(stats.canterAvgSpeedKmh))
        #expect(text(result.walkAvgCadence) == "100.0")
        #expect(text(result.trotAvgCadence) == "150.0")
        #expect(text(result.canterAvgCadence) == "110.0")
        #expect(result.canterCount == 1)
        #expect(result.longestCanterSeconds == stats.longestCanterSeconds)
        #expect(result.longestCanterMeters == stats.longestCanterMeters)
        #expect(text(result.loadPoints) == text(stats.loadPoints))
        #expect(result.accelerometerUsed)
        #expect(result.segments == stats.segments)
        #expect(result.algorithmVersion == 1)
        #expect(result.trackFormat == "zk-track/1")
        #expect(result.pointCount == 721)
        #expect(result.elevationGainM != nil)
        #expect(result.minAltitudeM == 100)
        #expect(text(result.gaitThresholdsUsed.stopMaxKmh) == "1.50")
        #expect(text(result.gaitThresholdsUsed.walkMaxKmh) == "7.0")
        #expect(text(result.gaitThresholdsUsed.trotMaxKmh) == "15.00")
        #expect(text(result.loadParamsUsed.weightWalk) == "1.0")
        #expect(text(result.loadParamsUsed.weightTrot) == "2.50")
        #expect(text(result.loadParamsUsed.weightCanter) == "3")
        #expect(text(result.loadParamsUsed.climbPer10m) == "0.5")
    }

    /// Stare wartości opcjonalne nie mogą przetrwać przeliczenia: trasa bez wysokości i rytmu czyści je do `nil`.
    @Test func recalculatedClearsOptionalValuesMissingInTheNewStats() throws {
        let source = track(RideFixtures.ride((100, 5.0)))
        let old = try template(source, endedAtMillis: at(100))
        #expect(old.elevationGainM != nil && old.trotAvgSpeedKmh != nil && old.walkAvgCadence != nil)

        let result = try old.recalculated(track: source, params: params)

        #expect(result.elevationGainM == nil)
        #expect(result.elevationLossM == nil)
        #expect(result.minAltitudeM == nil)
        #expect(result.maxAltitudeM == nil)
        #expect(result.trotAvgSpeedKmh == nil)
        #expect(result.canterAvgSpeedKmh == nil)
        #expect(result.walkAvgCadence == nil)
        #expect(result.trotAvgCadence == nil)
        #expect(result.canterAvgCadence == nil)
        #expect(result.canterCount == 0)
        #expect(result.longestCanterSeconds == 0)
        #expect(!result.accelerometerUsed)
        #expect(text(result.walkAvgSpeedKmh) == "5.00")
        #expect(result.segments.map(\.gait) == [.walk])
    }

    // MARK: - Progi

    @Test func thresholdsDifferComparesValuesNotScale() throws {
        let source = track(RideFixtures.ride((100, 5.0)))
        let original = try recording(for: source, endedAtMillis: at(100))
        func thresholds(_ stop: String, _ walk: String, _ trot: String) -> GaitThresholds {
            GaitThresholds(stopMaxKmh: dec(stop), walkMaxKmh: dec(walk), trotMaxKmh: dec(trot))
        }
        let rescaled = thresholds("1.50", "7.0", "15.00")
        #expect(text(rescaled.stopMaxKmh) == "1.50", "skala zapisu jest inna niż w nagraniu")
        #expect(text(original.gaitThresholdsUsed.stopMaxKmh) == "1.5")

        #expect(!original.thresholdsDiffer(current: rescaled), "1,5 i 1,50 to ta sama wartość")
        #expect(!original.thresholdsDiffer(current: RideDefaults.builtIn.thresholds))
        #expect(original.thresholdsDiffer(current: thresholds("1.5", "7.5", "15")))
        #expect(original.thresholdsDiffer(current: thresholds("2", "7", "15")))
        #expect(original.thresholdsDiffer(current: thresholds("1.5", "7", "16")))
    }

    @Test func usedParametersReproduceTheStoredThresholdsSoTrimmingAloneKeepsThem() throws {
        let source = track(RideFixtures.ride((400, 5.0)))
        // Nagranie policzone z progami innymi niż domyślne (stęp do 6), jak po zmianie ustawień konia.
        let custom = EffectiveRideParameters(
            thresholds: GaitThresholds(stopMaxKmh: dec("1.5"), walkMaxKmh: dec("6"), trotMaxKmh: dec("15")),
            load: params.load, warnPercent: params.warnPercent, heavyRidePoints: params.heavyRidePoints, ownFields: []
        )
        let original = try recording(for: source, endedAtMillis: at(400)).recalculated(track: source, params: custom)

        let used = original.usedParameters()
        let trimmed = try original.trimmed(track: source, cutStartSeconds: 60, cutEndSeconds: 0, params: used).recording

        #expect(used.thresholds == custom.thresholds)
        #expect(used.load == custom.load)
        #expect(used.warnPercent == 30)
        #expect(used.heavyRidePoints == 60)
        #expect(used.ownFields.isEmpty)
        #expect(trimmed.gaitThresholdsUsed == custom.thresholds, "samo przycięcie nie zmienia progów")
        #expect(!trimmed.thresholdsDiffer(current: custom.thresholds))
        #expect(trimmed.thresholdsDiffer(current: params.thresholds))
    }

    // MARK: - Skrajne czasy (uszkodzone dane z serwera albo kopii)

    @Test(arguments: [Int64.min, Int64.min + 1])
    func extremeStartTimeIsRejectedByTrimAndRecalculatedInsteadOfTrapping(t0: Int64) throws {
        let healthy = track(RideFixtures.ride((100, 5.0)))
        let original = try recording(for: healthy, endedAtMillis: at(100))
        let broken = Track(startedAtMillis: t0, points: healthy.points, pauses: [])
        // Komunikat, który Android daje w `trim` po zawinięciu odejmowania (ujemny czas aktywny).
        let badRange = TrackTrimError("Przycięcie zostawia mniej niż sekundę nagrania — wybierz mniejszy zakres.")

        #expect(throws: badRange) { try trim(broken, at(100), 0, 0) }
        #expect(throws: badRange) { try trim(broken, at(100), 10, 10) }
        #expect(throws: badRange) { try original.recalculated(track: broken, params: params) }
        #expect(throws: badRange) { try original.trimmed(track: broken, cutStartSeconds: 10, cutEndSeconds: 0, params: params) }
    }

    /// Task 30: `t0` dużo wcześniejsze niż koniec nagrania (dane z programu albo kopii) bez przepełnienia `Int64` — przycięcie
    /// i przeliczenie odmawiają, zamiast alokować setki milionów okien 5 s; nagranie z 7 dni bez jednej milisekundy przechodzi.
    @Test func aSpanLongerThanSevenDaysIsRejectedBeforeAnyWindowIsAllocated() throws {
        let healthy = track(RideFixtures.ride((100, 5.0)))
        let original = try recording(for: healthy, endedAtMillis: at(100))
        let tenYears = Track(startedAtMillis: at(100) - 10 * 365 * 24 * 3_600_000, points: healthy.points, pauses: [])
        let badRange = TrackTrimError("Przycięcie zostawia mniej niż sekundę nagrania — wybierz mniejszy zakres.")

        #expect(throws: badRange) { try original.recalculated(track: tenYears, params: params) }
        #expect(throws: badRange) { try original.trimmed(track: tenYears, cutStartSeconds: 0, cutEndSeconds: 1, params: params) }
        #expect(throws: badRange) { try trim(tenYears, at(100), 0, 0) }

        let week = Track(startedAtMillis: at(100) - TrackTrimError.maxSpanMillis, points: healthy.points, pauses: [])
        #expect(throws: Never.self) { try TrackTrimError.checkSpan(from: week.startedAtMillis, to: at(100)) }
        #expect(throws: badRange) { try TrackTrimError.checkSpan(from: week.startedAtMillis - 1, to: at(100)) }
        // Poprawna jazda liczy się jak dotąd.
        #expect(throws: Never.self) { try original.recalculated(track: healthy, params: params) }
    }

    /// Bezpośrednie wywołanie kalkulatora (np. podgląd) daje to samo co Android: czas 0 i brak odcinków, a dystans z punktów.
    @Test(arguments: [Int64.min, Int64.min + 1])
    func computeWithExtremeStartTimeGivesZeroTimeLikeAndroid(t0: Int64) {
        let points = RideFixtures.ride((100, 5.0)).filter { $0.tMillis < at(10) || $0.tMillis >= at(20) }
        var broken = track(points, pauses: [Pause(startMillis: at(10), endMillis: at(20))])
        broken.startedAtMillis = t0

        let stats = RideStatsCalculator.compute(track: broken, endedAtMillis: at(100), params: params)

        #expect(stats.totalSeconds == 0)
        #expect(stats.movingSeconds == 0)
        #expect(stats.stoppedSeconds == 0)
        #expect(stats.pausedSeconds == 10)
        #expect(stats.walkSeconds == 0 && stats.trotSeconds == 0 && stats.canterSeconds == 0)
        #expect(stats.distanceMeters == 124, "9 s przed pauzą i 80 s po niej")
        #expect(stats.avgMovingSpeedKmh == nil)
        #expect(stats.maxSpeedKmh == nil)
        #expect(stats.segments.isEmpty)
        #expect(text(stats.loadPoints) == "0.0")
    }

    /// Punkty odległe w czasie o więcej niż `Int64` — trasa przechodzi przez `zk-track/1`, a punkt pośredni ze złą dokładnością
    /// nie przesuwa kotwicy, więc filtr skoków odejmuje czasy z dwóch końców zakresu.
    @Test func computeSurvivesPointTimesFurtherApartThanInt64() throws {
        let ride = RideFixtures.ride((1, 5.0))
        var first = ride[0]
        first.tMillis = Int64.min + 1
        var poor = ride[0]
        poor.tMillis = -1
        poor.hAccM = 100.0
        var broken = track([first, poor, ride[0], ride[1]])
        broken.startedAtMillis = Int64.min
        let decoded = try ZkTrack.decode(ZkTrack.encode(broken))
        #expect(decoded.startedAtMillis == Int64.min)
        #expect(decoded.points.map(\.tMillis) == [Int64.min + 1, -1, at(0), at(1)])

        let stats = RideStatsCalculator.compute(track: decoded, endedAtMillis: at(1), params: params)

        #expect(stats.totalSeconds == 0)
        #expect(stats.distanceMeters == 0, "dwa „skoki wstecz” — trzeci punkt jest nową kotwicą bez dystansu")
        #expect(stats.segments.isEmpty)
    }

    /// Pauza dłuższa niż `Int64` ms: sumy zawijają się jak w Kotlinie, więc czas po pauzie wychodzi poprawnie, a `pausedSeconds`
    /// to ta sama (bezsensowna) liczba co po `Long.toInt()` w Androidzie.
    @Test func computeWithPauseLongerThanInt64KeepsTheRemainingTime() {
        var broken = track(RideFixtures.ride((100, 5.0)), pauses: [Pause(startMillis: Int64.min, endMillis: at(95))])
        broken.startedAtMillis = Int64.min

        let stats = RideStatsCalculator.compute(track: broken, endedAtMillis: at(100), params: params)

        #expect(stats.totalSeconds == 5)
        #expect(stats.walkSeconds == 5)
        #expect(stats.distanceMeters == 7)
        #expect(stats.pausedSeconds == -1_015_913_112)
        #expect(stats.segments.map(\.gait) == [.walk])
    }

    // MARK: - Chwile w pełnych milisekundach

    @Test func epochMillisFloorsLikeJavaInstant() throws {
        let start = RideFixtures.startMillis
        for (instant, millis) in [("00Z", Int64(0)), ("00.482113Z", Int64(482)), ("00.999999Z", Int64(999))] {
            let date = try #require(InstantText.parse("2026-01-01T00:00:" + instant))
            #expect(InstantText.epochMillis(date) == start + millis, "\(instant)")
        }
        #expect(InstantText.date(epochMillis: start + 500) == InstantText.parse("2026-01-01T00:00:00.500Z"))
        // Każda milisekunda wraca bez strat mimo `Double` w `Date`.
        let lost = (start ..< start + 5000).filter { InstantText.epochMillis(InstantText.date(epochMillis: $0)) != $0 }
        #expect(lost.isEmpty)
    }
}
