// Przycinanie trasy (NAG-23) i przeliczanie nagrania po zmianie trasy albo progów (STA-05) — port 1:1 `TrackTrimmer.kt`
// z Androida 3.0.2. Czysta logika — bez magazynu i sieci.

import Foundation

// MARK: - Wyniki i błąd

/// Wynik przycięcia: `track` bez punktów spoza zakresu i z przyciętymi pauzami (jego `startedAtMillis` to `startedAtMillis`),
/// `startedAtMillis` i `endedAtMillis` to nowy początek i koniec nagrania (epoka, ms).
public struct TrimResult: Sendable, Hashable {
    public var track: Track
    public var startedAtMillis: Int64
    public var endedAtMillis: Int64

    public init(track: Track, startedAtMillis: Int64, endedAtMillis: Int64) {
        self.track = track
        self.startedAtMillis = startedAtMillis
        self.endedAtMillis = endedAtMillis
    }
}

/// Nagranie po przycięciu razem z jego trasą (trasa leży w magazynie osobno od rekordu, decyzja A4).
public struct TrimmedRecording: Sendable, Hashable {
    public var recording: Recording
    public var track: Track

    public init(recording: Recording, track: Track) {
        self.recording = recording
        self.track = track
    }
}

/// Niedozwolone przycięcie albo trasa za krótka na nagranie (`message` po polsku; w Androidzie `IllegalArgumentException`).
public struct TrackTrimError: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    static let negativeCut = TrackTrimError("Przycięcie nie może być ujemne.")
    static let cutTooLong = TrackTrimError("Przycięcie zostawia mniej niż sekundę nagrania — wybierz mniejszy zakres.")

    /// Najdłuższy zakres `[początek trasy, koniec nagrania]`, z którego wolno liczyć statystyki: 7 dni. Nagrywanie kończy się samo po
    /// 8 h, więc poprawne nagrania (także z długimi pauzami) mieszczą się z dużym zapasem; dalsze `t0` (uszkodzone dane z programu
    /// albo kopii) dawałoby setki milionów okien 5 s i alokację, która zabiłaby aplikację. Android tego limitu nie ma (SPEC 12.15).
    public static let maxSpanMillis: Int64 = 7 * 24 * 60 * 60 * 1000

    /// Zakres `[początek trasy, koniec nagrania]` niemieszczący się w `Int64` ms (uszkodzone `t0` z serwera albo kopii) albo dłuższy
    /// niż `maxSpanMillis`. Android zawija takie odejmowanie, a Swift przerwałby program; błąd ma komunikat, który Android daje wtedy
    /// w `trim`.
    static func checkSpan(from start: Int64, to end: Int64) throws {
        let (span, overflow) = end.subtractingReportingOverflow(start)
        guard !overflow, span <= maxSpanMillis else { throw cutTooLong }
    }

    static func tooFewPoints(_ count: Int) -> TrackTrimError {
        TrackTrimError("Nagranie musi mieć co najmniej 2 punkty trasy (jest \(count)).")
    }
}

// MARK: - TrackTrimmer

/// Przycinanie trasy z początku i końca.
public enum TrackTrimmer {
    /// Górna granica sekund (jak `Int` w Kotlinie) — dzięki niej przeliczenie na milisekundy nie przepełnia `Int64`.
    private static let maxSeconds = Int(Int32.max)

    /// Odcina `cutStartSeconds` s z początku i `cutEndSeconds` s z końca nagrania. Sekundy liczą się na osi czasu AKTYWNEGO — czasu
    /// jazdy bez pauz, tej samej, po której chodzi suwak „Przytnij” (pauza ma na niej zerową długość, więc nie da się jej przeciąć
    /// w połowie):
    /// - nowy początek to chwila rzeczywista, w której minęło `cutStartSeconds` s aktywnych — a gdy ta granica wypada tuż przed pauzą,
    ///   pauza odpada razem z odciętym początkiem (nowy początek po niej);
    /// - nowy koniec to chwila, w której do końca zostaje `cutEndSeconds` s aktywnych — pauza tuż za nią odpada (koniec przed pauzą);
    /// - przy cięciu 0 odpowiedniego końca nic się nie przesuwa;
    /// - punkty poza `[nowy początek, nowy koniec]` są usuwane NA STAŁE (NAG-23), pauzy poza zakresem znikają, pozostałe są
    ///   przycinane do zakresu;
    /// - punkty i pauzy poza pierwotnym `[początek trasy, endedAtMillis]` także odpadają.
    ///
    /// Rzuca `TrackTrimError`, gdy któreś cięcie jest ujemne, cięcia razem nie zostawiają ani jednej sekundy aktywnej albo odstęp
    /// między początkiem trasy a `endedAtMillis` nie mieści się w `Int64`.
    /// Czy zostało dość punktów, sprawdza dopiero `Recording.recalculated` (co najmniej 2).
    public static func trim(track: Track, endedAtMillis: Int64, cutStartSeconds: Int, cutEndSeconds: Int) throws -> TrimResult {
        guard cutStartSeconds >= 0, cutEndSeconds >= 0 else { throw TrackTrimError.negativeCut }
        guard cutStartSeconds <= maxSeconds, cutEndSeconds <= maxSeconds else { throw TrackTrimError.cutTooLong }
        let start = track.startedAtMillis
        try TrackTrimError.checkSpan(from: start, to: endedAtMillis)
        let pauses = normalizePauses(track.pauses, start: start, end: endedAtMillis, keepEmpty: false)
        let totalActive = endedAtMillis - start - pauses.reduce(Int64(0)) { $0 + ($1.endMillis - $1.startMillis) }
        let cutStartMs = Int64(cutStartSeconds) * 1000
        let cutEndMs = Int64(cutEndSeconds) * 1000
        guard cutStartMs + cutEndMs < totalActive else { throw TrackTrimError.cutTooLong }

        let newStart = cutStartSeconds == 0 ? start : realTime(pauses, start: start, activeMillis: cutStartMs, afterPause: true)
        let newEnd = cutEndSeconds == 0
            ? endedAtMillis
            : realTime(pauses, start: start, activeMillis: totalActive - cutEndMs, afterPause: false)

        let points = track.points.filter { $0.tMillis >= newStart && $0.tMillis <= newEnd }
        let keptPauses = pauses
            .map { Pause(startMillis: max($0.startMillis, newStart), endMillis: min($0.endMillis, newEnd)) }
            .filter { $0.startMillis < $0.endMillis }
        return TrimResult(
            track: Track(startedAtMillis: newStart, points: points, pauses: keptPauses),
            startedAtMillis: newStart,
            endedAtMillis: newEnd
        )
    }

    /// Chwila rzeczywista, w której czas aktywny od `start` osiąga `activeMillis`. Gdy ta wartość przypada dokładnie na początek pauzy
    /// (aktywny czas stoi w jej trakcie), `afterPause` = `true` wybiera koniec pauzy, `false` — jej początek.
    private static func realTime(_ pauses: [Pause], start: Int64, activeMillis: Int64, afterPause: Bool) -> Int64 {
        var cursor = start
        var remaining = activeMillis
        for pause in pauses {
            let activeBeforePause = pause.startMillis - cursor
            if remaining < activeBeforePause || (remaining == activeBeforePause && !afterPause) { return cursor + remaining }
            remaining -= activeBeforePause
            cursor = pause.endMillis
        }
        return cursor + remaining
    }
}

// MARK: - Przeliczanie nagrania

public extension Recording {
    /// Przelicza nagranie na trasie `track` z parametrami `params`: nowe statystyki, odcinki, `gaitThresholdsUsed`, `loadParamsUsed`,
    /// `algorithmVersion`, `pointCount` (liczba punktów w `track`) i `trackFormat` (`ZkTrack.format`). Pogoda, `source`, `trimmed*`,
    /// czasy i tożsamość nagrania zostają bez zmian; koniec nagrania do obliczeń to `endedAt` (pełne milisekundy). `trackData` jest
    /// zerowane — stara zawartość nie pasowałaby do nowych punktów, a zapis na serwer składa ją z magazynu tras (`toInput`).
    ///
    /// Rzuca `TrackTrimError`, gdy `track` ma mniej niż 2 punkty (takiego nagrania serwer nie przyjmie, `pointCount ≥ 2`) albo
    /// odstęp między początkiem trasy a `endedAt` nie mieści się w `Int64` — wywołujący (ekran przycinania) ma nie zapisywać
    /// wyniku i pokazać użytkownikowi błąd.
    func recalculated(track: Track, params: EffectiveRideParameters) throws -> Recording {
        guard track.points.count >= 2 else { throw TrackTrimError.tooFewPoints(track.points.count) }
        let endedAtMillis = InstantText.epochMillis(endedAt)
        try TrackTrimError.checkSpan(from: track.startedAtMillis, to: endedAtMillis)
        let stats = RideStatsCalculator.compute(track: track, endedAtMillis: endedAtMillis, params: params)
        var result = self
        result.totalSeconds = stats.totalSeconds
        result.movingSeconds = stats.movingSeconds
        result.stoppedSeconds = stats.stoppedSeconds
        result.pausedSeconds = stats.pausedSeconds
        result.distanceMeters = stats.distanceMeters
        result.avgMovingSpeedKmh = stats.avgMovingSpeedKmh
        result.maxSpeedKmh = stats.maxSpeedKmh
        result.elevationGainM = stats.elevationGainM
        result.elevationLossM = stats.elevationLossM
        result.minAltitudeM = stats.minAltitudeM
        result.maxAltitudeM = stats.maxAltitudeM
        result.walkSeconds = stats.walkSeconds
        result.walkMeters = stats.walkMeters
        result.trotSeconds = stats.trotSeconds
        result.trotMeters = stats.trotMeters
        result.canterSeconds = stats.canterSeconds
        result.canterMeters = stats.canterMeters
        result.walkAvgSpeedKmh = stats.walkAvgSpeedKmh
        result.trotAvgSpeedKmh = stats.trotAvgSpeedKmh
        result.canterAvgSpeedKmh = stats.canterAvgSpeedKmh
        result.walkAvgCadence = stats.walkAvgCadence
        result.trotAvgCadence = stats.trotAvgCadence
        result.canterAvgCadence = stats.canterAvgCadence
        result.canterCount = stats.canterCount
        result.longestCanterSeconds = stats.longestCanterSeconds
        result.longestCanterMeters = stats.longestCanterMeters
        result.loadPoints = stats.loadPoints
        result.gaitThresholdsUsed = params.thresholds
        result.loadParamsUsed = params.load
        result.accelerometerUsed = stats.accelerometerUsed
        result.algorithmVersion = RideStatsCalculator.algorithmVersion
        result.trackFormat = ZkTrack.format
        result.pointCount = track.points.count
        result.segments = stats.segments
        result.trackData = nil
        return result
    }

    /// Przycina `track` tego nagrania (`TrackTrimmer.trim`, oś czasu aktywnego) i przelicza nagranie na wyniku z `params`. Nowe
    /// `startedAt` i `endedAt` pochodzą z przycięcia, a `trimmedStartSeconds` / `trimmedEndSeconds` rosną o odcięte sekundy — kolejne
    /// przycięcia sumują się (dostępne w szczegółach treningu także po zapisie). Rzuca `TrackTrimError` jak `TrackTrimmer.trim`
    /// i `recalculated` (m.in. gdy po przycięciu zostaje mniej niż 2 punkty); wtedy nic nie jest zwracane. `params` zwykle odtwarza
    /// progi zapisane w nagraniu (`usedParameters()`), żeby samo przycięcie nie zmieniało progów (STA-05).
    func trimmed(track: Track, cutStartSeconds: Int, cutEndSeconds: Int, params: EffectiveRideParameters) throws -> TrimmedRecording {
        let cut = try TrackTrimmer.trim(
            track: track, endedAtMillis: InstantText.epochMillis(endedAt), cutStartSeconds: cutStartSeconds, cutEndSeconds: cutEndSeconds
        )
        var moved = self
        moved.startedAt = InstantText.date(epochMillis: cut.startedAtMillis)
        moved.endedAt = InstantText.date(epochMillis: cut.endedAtMillis)
        moved.trimmedStartSeconds = try Self.addingTrimmed(trimmedStartSeconds, cutStartSeconds)
        moved.trimmedEndSeconds = try Self.addingTrimmed(trimmedEndSeconds, cutEndSeconds)
        return TrimmedRecording(recording: try moved.recalculated(track: cut.track, params: params), track: cut.track)
    }

    /// Parametry, z którymi policzono to nagranie (`gaitThresholdsUsed`, `loadParamsUsed`) — dla `trimmed` i podglądu przycinania
    /// w szczegółach treningu: samo przycięcie nie ma zmieniać progów (STA-05). Próg ostrzeżenia i „ciężką jazdę” bierze z
    /// `defaults` — kalkulator statystyk ich nie używa (liczy je raport).
    func usedParameters(defaults: RideDefaults = .builtIn) -> EffectiveRideParameters {
        EffectiveRideParameters(
            thresholds: gaitThresholdsUsed, load: loadParamsUsed, warnPercent: defaults.loadWarnPercent,
            heavyRidePoints: defaults.heavyRidePoints, ownFields: []
        )
    }

    /// Czy progi chodów użyte w nagraniu różnią się od bieżących `current` (STA-05: baner „Zmieniono progi — przelicz”). Porównanie
    /// po wartości (`Decimal`, jak `BigDecimal.compareTo` w Androidzie, nie `equals`) — `1.5` i `1.50` to ta sama wartość (serwer
    /// zachowuje skalę).
    func thresholdsDiffer(current: GaitThresholds) -> Bool {
        let used = gaitThresholdsUsed
        return used.stopMaxKmh != current.stopMaxKmh || used.walkMaxKmh != current.walkMaxKmh || used.trotMaxKmh != current.trotMaxKmh
    }

    /// Suma przycięć w zakresie `Int` z Kotlina (`Math.addExact` w Androidzie).
    private static func addingTrimmed(_ previous: Int, _ cut: Int) throws -> Int {
        let (sum, overflow) = previous.addingReportingOverflow(cut)
        guard !overflow, sum <= Int(Int32.max) else { throw TrackTrimError.cutTooLong }
        return sum
    }
}
