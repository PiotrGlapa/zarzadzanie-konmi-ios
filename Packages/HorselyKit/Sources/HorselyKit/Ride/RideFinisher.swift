import Foundation
import HorselyCore

// Zakończenie jazdy (Task 21 = Android 3.0.2 `RideFinisher.kt`, NAG-10, NAG-20…23): z zapisanej sesji powstaje `FinishedRide` — trasa,
// statystyki i pliki z jazdy gotowe do formularza treningu. Czysta logika (poza odczytem sesji), bez ekranów i bez zapisu.

/// Jazda gotowa do zapisu jako trening z nagraniem: `track` to punkty i pauzy, `stats` — statystyki policzone z nich
/// (`RideStatsCalculator`), `params` — progi i wagi sprzed startu (potrzebne do przeliczenia po przycięciu). `tooShort` (NAG-10): krócej
/// niż minuta, mniej niż 100 m albo mniej niż 2 punkty. `trimmedStartSeconds` i `trimmedEndSeconds` zbierają przycięcia z ekranu
/// zakończenia (NAG-23).
public struct FinishedRide: Sendable, Hashable {
    public var sessionId: String
    public var horse: HorseRef
    public var track: Track
    public var stats: RideStats
    public var startedAt: Date
    public var endedAt: Date
    public var timeZone: String
    public var media: [RideMedia]
    public var tooShort: Bool
    public var params: EffectiveRideParameters
    public var trimmedStartSeconds: Int
    public var trimmedEndSeconds: Int

    public init(
        sessionId: String, horse: HorseRef, track: Track, stats: RideStats, startedAt: Date, endedAt: Date, timeZone: String, media: [RideMedia],
        tooShort: Bool, params: EffectiveRideParameters, trimmedStartSeconds: Int = 0, trimmedEndSeconds: Int = 0
    ) {
        self.sessionId = sessionId
        self.horse = horse
        self.track = track
        self.stats = stats
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.timeZone = timeZone
        self.media = media
        self.tooShort = tooShort
        self.params = params
        self.trimmedStartSeconds = trimmedStartSeconds
        self.trimmedEndSeconds = trimmedEndSeconds
    }

    /// Najmniej punktów, jakie przyjmuje serwer ([K] 4.1: `pointCount ≥ 2`).
    public static let minPoints = 2
    private static let minSeconds = 60
    private static let minMeters = 100

    /// Serwer przyjmuje nagranie od 2 punktów; z jednym punktem (albo samymi pauzami) można jazdę tylko odrzucić.
    public var canSave: Bool { track.points.count >= Self.minPoints }

    /// Dzień startu jazdy w strefie `zone` (zwykle telefonu) — data treningu (NAG-20).
    public func trainingDate(zone: TimeZone) -> LocalDate {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: startedAt)
        return LocalDate(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)!
    }

    /// Czas treningu w minutach: czas jazdy bez pauz zaokrąglony do pełnej minuty (HALF_UP); `nil` dla jazdy krótszej niż pół minuty.
    public var durationMinutes: Int? {
        let minutes = (max(stats.totalSeconds, 0) + 30) / 60
        return minutes > 0 ? minutes : nil
    }

    /// Przycina jazdę o `cutStartSeconds` s z początku i `cutEndSeconds` s z końca (oś czasu aktywnego, `TrackTrimmer.trim`), przelicza
    /// statystyki i dodaje cięcia do `trimmedStartSeconds`/`trimmedEndSeconds`. Punkty spoza zakresu znikają na stałe. Rzuca
    /// `TrackTrimError`, gdy cięcie jest niepoprawne albo zostaje mniej niż 2 punkty — wtedy jazda zostaje bez zmian.
    public func trimmed(cutStartSeconds: Int, cutEndSeconds: Int) throws -> FinishedRide {
        let cut = try TrackTrimmer.trim(track: track, endedAtMillis: Self.millis(endedAt), cutStartSeconds: cutStartSeconds, cutEndSeconds: cutEndSeconds)
        guard cut.track.points.count >= Self.minPoints else { throw TrackTrimError("Po przycięciu zostałoby mniej niż \(Self.minPoints) punkty trasy.") }
        let newStats = RideStatsCalculator.compute(track: cut.track, endedAtMillis: cut.endedAtMillis, params: params)
        var copy = self
        copy.track = cut.track
        copy.stats = newStats
        copy.startedAt = Self.date(cut.startedAtMillis)
        copy.endedAt = Self.date(cut.endedAtMillis)
        copy.tooShort = Self.isTooShort(newStats, pointCount: cut.track.points.count)
        copy.trimmedStartSeconds = trimmedStartSeconds + cutStartSeconds
        copy.trimmedEndSeconds = trimmedEndSeconds + cutEndSeconds
        return copy
    }

    /// Nagranie do zapisu (`id` i `trainingId` nada repozytorium). `weatherStatus` ustala zapis jazdy (pogoda — Task 25), `source` opisuje
    /// platformę i wersję aplikacji.
    public func toRecording(source: [String: JSONValue], weatherStatus: WeatherStatus = .none) -> Recording {
        Recording(
            id: "", trainingId: "", startedAt: startedAt, endedAt: endedAt, timeZone: timeZone, totalSeconds: stats.totalSeconds,
            movingSeconds: stats.movingSeconds, stoppedSeconds: stats.stoppedSeconds, pausedSeconds: stats.pausedSeconds,
            distanceMeters: stats.distanceMeters, avgMovingSpeedKmh: stats.avgMovingSpeedKmh, maxSpeedKmh: stats.maxSpeedKmh,
            elevationGainM: stats.elevationGainM, elevationLossM: stats.elevationLossM, minAltitudeM: stats.minAltitudeM,
            maxAltitudeM: stats.maxAltitudeM, walkSeconds: stats.walkSeconds, walkMeters: stats.walkMeters, trotSeconds: stats.trotSeconds,
            trotMeters: stats.trotMeters, canterSeconds: stats.canterSeconds, canterMeters: stats.canterMeters,
            walkAvgSpeedKmh: stats.walkAvgSpeedKmh, trotAvgSpeedKmh: stats.trotAvgSpeedKmh, canterAvgSpeedKmh: stats.canterAvgSpeedKmh,
            walkAvgCadence: stats.walkAvgCadence, trotAvgCadence: stats.trotAvgCadence, canterAvgCadence: stats.canterAvgCadence,
            canterCount: stats.canterCount, longestCanterSeconds: stats.longestCanterSeconds, longestCanterMeters: stats.longestCanterMeters,
            loadPoints: stats.loadPoints, gaitThresholdsUsed: params.thresholds, loadParamsUsed: params.load,
            accelerometerUsed: stats.accelerometerUsed, weatherStatus: weatherStatus, trimmedStartSeconds: trimmedStartSeconds,
            trimmedEndSeconds: trimmedEndSeconds, algorithmVersion: RideStatsCalculator.algorithmVersion, source: source,
            trackFormat: ZkTrack.format, pointCount: track.points.count, segments: stats.segments
        )
    }

    /// NAG-10: krócej niż minuta, mniej niż 100 m albo mniej niż 2 punkty.
    public static func isTooShort(_ stats: RideStats, pointCount: Int) -> Bool {
        stats.totalSeconds < minSeconds || stats.distanceMeters < minMeters || pointCount < minPoints
    }

    /// Opis platformy w polu `source` nagrania (bez danych osobowych): system i wersja aplikacji.
    public static func source(appVersion: String) -> [String: JSONValue] {
        ["platform": .string("ios"), "appVersion": .string(appVersion)]
    }

    static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    static func date(_ millis: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(millis) / 1000) }
}

/// Podgląd przycięcia o `cutStartSeconds` z początku i `cutEndSeconds` z końca (oś czasu aktywnego): `track` i `stats` po przycięciu albo
/// `nil` i `tooLittle`, gdy zostałoby mniej niż 2 punkty (albo cięcie jest niepoprawne) — takiego nagrania serwer nie przyjmie. Liczony tym
/// samym `TrackTrimmer` i kalkulatorem, które potem zapisują wynik, więc zgadza się z zapisanym nagraniem (Android `trimPreview`). Wspólny
/// dla ekranu zakończenia jazdy i szczegółów treningu (Task 22).
public struct TrimPreview: Sendable, Hashable {
    public let cutStartSeconds: Int
    public let cutEndSeconds: Int
    public let track: Track?
    public let stats: RideStats?
    public let tooLittle: Bool

    public var isCut: Bool { cutStartSeconds > 0 || cutEndSeconds > 0 }
    public var canApply: Bool { isCut && !tooLittle }

    public init(track source: Track, endedAtMillis: Int64, params: EffectiveRideParameters, cutStartSeconds: Int, cutEndSeconds: Int) {
        self.cutStartSeconds = cutStartSeconds
        self.cutEndSeconds = cutEndSeconds
        if let cut = try? TrackTrimmer.trim(track: source, endedAtMillis: endedAtMillis, cutStartSeconds: cutStartSeconds, cutEndSeconds: cutEndSeconds),
           cut.track.points.count >= FinishedRide.minPoints {
            track = cut.track
            stats = RideStatsCalculator.compute(track: cut.track, endedAtMillis: cut.endedAtMillis, params: params)
            tooLittle = false
        } else {
            track = nil
            stats = nil
            tooLittle = true
        }
    }
}

/// Zamyka sesję jazdy do zapisu: wczytuje ją i liczy statystyki. Koniec jazdy to `endedAt` zapisany przy zakończeniu (nie wcześniej niż
/// ostatnia aktywność); gdy go nie ma, liczy się go z trasy (ostatni punkt albo koniec ostatniej pauzy) — jazda odzyskana po zabiciu procesu
/// nie ma doliczać czasu od przerwania do zapisu.
public struct RideFinisher: Sendable {
    private let sessions: RideSessionStore

    public init(sessions: RideSessionStore) {
        self.sessions = sessions
    }

    /// Rzuca `RideSessionError.sessionNotFound`, gdy sesji nie ma, i `.corruptSession`, gdy wiersz jest uszkodzony (wołający pokazuje
    /// błąd i „Odrzuć”, które działa zawsze).
    public func finish(sessionId: String) async throws -> FinishedRide {
        let loaded = try await sessions.load(sessionId: sessionId)
        let track = loaded.track
        let lastActivity = track.lastActivityMillis
        let endedAt = loaded.session.endedAt.map { max(FinishedRide.millis($0), lastActivity) } ?? lastActivity
        let stats = RideStatsCalculator.compute(track: track, endedAtMillis: endedAt, params: loaded.params)
        return FinishedRide(
            sessionId: sessionId, horse: loaded.session.horse, track: track, stats: stats, startedAt: FinishedRide.date(track.startedAtMillis),
            endedAt: FinishedRide.date(endedAt), timeZone: loaded.session.timeZone, media: loaded.media,
            tooShort: FinishedRide.isTooShort(stats, pointCount: track.points.count), params: loaded.params
        )
    }
}
