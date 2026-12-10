// Obliczenia sekcji „Statystyki jazdy” szczegółów treningu (STA-06) — port 1:1 funkcji z Androida 3.0.2
// (`RideStatsSection.kt`: `percentShares`, `profileSeries`; `TrackCanvas.kt`: `gaitRuns`, `gaitAt`, `activeMillis`). Czysta logika.
// Czasy aktywne liczone są na `Double`, więc uszkodzona trasa (skrajne `t0`) nie przerwie programu przepełnieniem.

import Foundation

// MARK: - Typy

/// Szeregi wykresu profilu jazdy: oś pozioma to czas jazdy BEZ pauz (`seconds`), wartości uśrednione w koszach. `nil` — kosz bez danych
/// (np. brak wysokości z GPS).
public struct ProfileSeries: Sendable, Equatable {
    public let seconds: [Double]
    public let altitudeM: [Double?]
    public let speedKmh: [Double?]
    public let totalSeconds: Double

    public var hasAltitude: Bool { altitudeM.lazy.compactMap { $0 }.count >= RideDetail.minChartPoints }
    public var hasSpeed: Bool { speedKmh.lazy.compactMap { $0 }.count >= RideDetail.minChartPoints }
}

/// Odcinek śladu w jednym chodzie: punkty od `firstIndex` do `lastIndex` włącznie; `gait` `nil` — ślad bez podziału na chody.
public struct GaitRun: Sendable, Equatable {
    public let gait: Gait?
    public let firstIndex: Int
    public var lastIndex: Int

    public init(gait: Gait?, firstIndex: Int, lastIndex: Int) {
        self.gait = gait
        self.firstIndex = firstIndex
        self.lastIndex = lastIndex
    }
}

// MARK: - RideDetail

/// Obliczenia widoku szczegółów nagrania.
public enum RideDetail {
    /// Najwięcej punktów wykresu (dekodowana trasa bywa duża).
    public static let chartMaxPoints = 240
    static let minChartPoints = 2

    /// Udziały czasów `seconds` w pełnych procentach, których suma to dokładnie 100 (metoda największych reszt liczona raz dla całej
    /// tabeli): część całkowita z dzielenia, a brakujące punkty procentowe dostają pozycje o największych resztach, przy remisie
    /// wcześniejsza na liście. Brak czasu (suma 0) — same zera.
    public static func percentShares(_ seconds: [Int]) -> [Int] {
        // Przycięcie do zakresu `Int32` (jak `Int` w Kotlinie) — rekord z programu z ujemnym albo ogromnym czasem nie przerwie programu.
        let values = seconds.map { min(max($0, 0), Int(Int32.max)) }
        let total = values.reduce(0, +)
        guard total > 0 else { return values.map { _ in 0 } }
        var shares = values.map { $0 * 100 / total }
        let missing = max(0, 100 - shares.reduce(0, +))
        let order = values.indices.sorted { a, b in
            let restA = values[a] * 100 % total, restB = values[b] * 100 % total
            return restA != restB ? restA > restB : a < b
        }
        for index in order.prefix(missing) { shares[index] += 1 }
        return shares
    }

    /// Czas jazdy bez pauz (ms od startu) w chwili `time`.
    static func activeMillis(_ track: Track, at time: Int64) -> Double {
        var paused = 0.0
        for pause in track.pauses where pause.startMillis < time {
            paused += max(0, Double(min(time, pause.endMillis)) - Double(pause.startMillis))
        }
        return Double(time) - Double(track.startedAtMillis) - paused
    }

    /// Szeregi wykresu: czas jazdy bez pauz i wartości uśrednione w koszach, żeby wykres miał najwyżej `maxPoints` punktów niezależnie
    /// od długości trasy.
    public static func profileSeries(_ track: Track, maxPoints: Int = chartMaxPoints) -> ProfileSeries {
        let points = track.points
        guard points.count >= minChartPoints, maxPoints > 0 else { return ProfileSeries(seconds: [], altitudeM: [], speedKmh: [], totalSeconds: 0) }
        // Czas aktywny punktów w jednym przebiegu (pauzy rosnąco; pauzy się nie nakładają).
        let pauses = track.pauses.sorted { $0.startMillis < $1.startMillis }
        var active = [Double](repeating: 0, count: points.count)
        var pausedBefore = 0.0
        var next = 0
        for (index, point) in points.enumerated() {
            let time = point.tMillis
            while next < pauses.count, pauses[next].endMillis <= time {
                pausedBefore += Double(pauses[next].endMillis) - Double(pauses[next].startMillis)
                next += 1
            }
            let inside = next < pauses.count && pauses[next].startMillis < time ? Double(time) - Double(pauses[next].startMillis) : 0
            active[index] = max(0, Double(time) - Double(track.startedAtMillis) - pausedBefore - inside)
        }
        let bucket = max(1, (points.count + maxPoints - 1) / maxPoints)
        var seconds: [Double] = []
        var altitude: [Double?] = []
        var speed: [Double?] = []
        var from = 0
        while from < points.count {
            let to = min(points.count, from + bucket)
            let slice = points[from ..< to]
            seconds.append(active[to - 1] / 1000)
            altitude.append(average(slice.compactMap(\.altM)))
            speed.append(average(slice.compactMap(\.speedMs)).map { $0 * 3.6 })
            from = to
        }
        return ProfileSeries(seconds: seconds, altitudeM: altitude, speedKmh: speed, totalSeconds: seconds.last ?? 0)
    }

    private static func average(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    /// Dzieli ślad na odcinki w jednym kolorze. Chód odcinka między punktami to chód z segmentu, w którym leży środek odcinka w czasie
    /// (czas jazdy bez pauz, jak `startOffsetSeconds` segmentów). Odcinek obejmujący pauzę nie jest rysowany, więc ślad się tam urywa.
    public static func gaitRuns(_ track: Track, segments: [GaitSegment]) -> [GaitRun] {
        let points = track.points
        guard points.count >= 2 else { return [] }
        let sorted = segments.sorted { $0.startOffsetSeconds < $1.startOffsetSeconds }
        var runs: [GaitRun] = []
        var current: GaitRun?
        for index in 0 ..< points.count - 1 {
            let from = points[index].tMillis
            let to = points[index + 1].tMillis
            if track.pauses.contains(where: { $0.startMillis < to && $0.endMillis > from }) {
                if let current { runs.append(current) }
                current = nil
                continue
            }
            let middle = (activeMillis(track, at: from) + activeMillis(track, at: to)) / 2
            let gait = gait(sorted, atSecond: (middle / 1000).rounded(.towardZero))
            if var open = current, open.gait == gait {
                open.lastIndex = index + 1
                current = open
            } else {
                if let current { runs.append(current) }
                current = GaitRun(gait: gait, firstIndex: index, lastIndex: index + 1)
            }
        }
        if let current { runs.append(current) }
        return runs
    }

    /// Chód w sekundzie jazdy: ostatni segment, który się w niej zaczął; przed pierwszym — pierwszy; brak segmentów — `nil`.
    /// `sorted` — rosnąco po `startOffsetSeconds`; szukanie połówkowe, bo ślad długiej jazdy pyta o chód dziesiątki tysięcy razy.
    static func gait(_ sorted: [GaitSegment], atSecond second: Double) -> Gait? {
        guard !sorted.isEmpty else { return nil }
        var low = 0, high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if Double(sorted[middle].startOffsetSeconds) <= second { low = middle + 1 } else { high = middle }
        }
        return sorted[max(low - 1, 0)].gait
    }
}
