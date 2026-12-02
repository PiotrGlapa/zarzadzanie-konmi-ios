// Statystyki jazdy i rozpoznanie chodów, algorytm wersja 1 (decyzja A8) — port 1:1 `RideStatsCalculator.kt` z Androida 3.0.2. Czysta
// logika bez systemu i bez zegara: te same punkty dają zawsze ten sam wynik. Algorytm jest umową z Androidem — opis krok po kroku
// i przypadki wzorcowe: `Tests/HorselyCoreTests/Resources/golden/ride-stats/README.md` (kopia 1:1 z repozytorium Androida).
// Liczby zmiennoprzecinkowe to `Double`; sumy liczy się po kolei w kolejności czasu (kolejność działań musi zostać jak w Kotlinie,
// żeby zaokrąglenia się zgadzały). Zaokrąglenia dziesiętne (HALF_UP „od zera”) nigdy nie są liczone w `Double`.

import Foundation

// MARK: - GaitBands

/// Pasma rytmu (kroków na minutę) korygujące chód w pobliżu progu kłusa (decyzja A8). Rytm z pasma `canter` w oknie o prędkości w
/// odległości najwyżej `nearTrotKmh` km/h od progu kłusa daje galop, rytm z pasma `trot` — kłus. Stałe będą strojone na nagraniach z
/// prawdziwych jazd (nowa wersja algorytmu podnosi wtedy `algorithmVersion` do 2).
public enum GaitBands {
    public static let trot: ClosedRange<Double> = 130.0 ... 170.0
    public static let canter: ClosedRange<Double> = 85.0 ... 125.0
    public static let nearTrotKmh = 3.0
}

// MARK: - RideStats

/// Wynik `RideStatsCalculator.compute` — pola jak w `Recording` (te same nazwy, jednostki i zaokrąglenia: metry i sekundy całkowite,
/// prędkości 2 miejsca, rytm 1 miejsce, punkty obciążenia 1 miejsce; liczby dziesiętne zachowują skalę, np. `5.00`). `segments` to
/// odcinki jednego chodu bez pauz; ostatni kończy się na `totalSeconds`. Gdy brak wysokości, pola wysokości (także w odcinkach) są
/// `nil`; gdy brak rytmu — średnie rytmu `nil`.
public struct RideStats: Hashable, Sendable {
    public var totalSeconds: Int
    public var movingSeconds: Int
    public var stoppedSeconds: Int
    public var pausedSeconds: Int
    public var distanceMeters: Int
    public var avgMovingSpeedKmh: Decimal?
    public var maxSpeedKmh: Decimal?
    public var elevationGainM: Int?
    public var elevationLossM: Int?
    public var minAltitudeM: Int?
    public var maxAltitudeM: Int?
    public var walkSeconds: Int
    public var walkMeters: Int
    public var trotSeconds: Int
    public var trotMeters: Int
    public var canterSeconds: Int
    public var canterMeters: Int
    public var walkAvgSpeedKmh: Decimal?
    public var trotAvgSpeedKmh: Decimal?
    public var canterAvgSpeedKmh: Decimal?
    public var walkAvgCadence: Decimal?
    public var trotAvgCadence: Decimal?
    public var canterAvgCadence: Decimal?
    public var canterCount: Int
    public var longestCanterSeconds: Int
    public var longestCanterMeters: Int
    public var loadPoints: Decimal
    public var accelerometerUsed: Bool
    public var segments: [GaitSegment]
}

// MARK: - RideStatsCalculator

/// Kalkulator statystyk jazdy. Algorytm v1 (kroki w tej kolejności; szczegóły i przypadki wzorcowe w `golden/ride-stats/README.md`):
/// 1. **Czas.** Pauzy przycina się do `[start, koniec]` nagrania i scala. `totalSeconds = floor((koniec − start − pauzy) / 1000)`,
///    `pausedSeconds` = pauzy w sekundach (HALF_UP). Czas aktywny punktu = `t − start − pauzy sprzed t`. Punkty przed startem, po końcu,
///    w pauzie (`początek ≤ t < koniec pauzy`) i niemonotoniczne (`t` nie większe od poprzedniego przyjętego) są pomijane.
/// 2. **Filtry i dystans.** Do dystansu i prędkości liczą się tylko punkty z `hAccM ≤ 25` (brak dokładności = punkt zły). Skok powyżej
///    70 km/h względem kotwicy odrzuca punkt; kotwica przesuwa się jak w `RideRecorder` (wspólna reguła `JumpAnchorFilter`). Odcinek
///    przez pauzę nie liczy się do dystansu (kotwica jest kasowana).
/// 3. **Okna.** Czas aktywny dzieli się na okna po 5 s `(5k, 5k+5]` (zamknięte z prawej strony, ostatnie krótsze — kończy się na
///    `totalSeconds`). Dystans odcinka między zachowanymi punktami należy do okna punktu końcowego; prędkość okna = dystans / długość
///    okna. Prędkość wygładzona = mediana prędkości okien `k−1, k, k+1` (na brzegach okno brzegowe powtarza się). Luka w GPS dłuższa
///    niż ok. 10 s: okna luki nie mają dystansu, więc są postojem.
/// 4. **Chód okna.** Z prędkości wygładzonej: `< stop` postój, `< stęp` stęp, `< kłus` kłus, inaczej galop. Okno z rytmem i
///    `|v − próg kłusa| ≤` `GaitBands.nearTrotKmh`: rytm w `GaitBands.canter` → galop, w `GaitBands.trot` → kłus, inaczej bez zmian.
///    Rytm okna to dane ostatniego punktu okna z danymi ruchu (punkt bez rytmu = okno bez rytmu). `accelerometerUsed` = co najmniej
///    10 % okien ma rytm.
/// 5. **Odcinki.** Pojedyncze okno otoczone z obu stron tym samym, innym chodem przejmuje chód sąsiadów (po kolei od lewej, z już
///    poprawionym lewym sąsiadem). Kolejne okna tego samego chodu to odcinek (`seq` od 1, przesunięcia w sekundach aktywnych). Gdy
///    odcinków byłoby więcej niż 20 000 (limit serwera), najkrótsze łączą się z sąsiadami (`limitSegments`).
/// 6. **Wysokość, średnie.** Wysokość wygładzona: średnia z 5 zachowanych punktów z wysokością (`i−2..i+2`); przewyższenie i spadek z
///    histerezą 3 m; `nil` bez wysokości. Prędkość maksymalna = maksimum prędkości wygładzonej. Średnie chodu = metry / sekundy chodu,
///    rytm chodu = średnia ważona długością okien z rytmem. `loadPoints` jak `RideParameters.loadPoints`.
/// 7. **Zaokrąglenia** ([K] 0.2, HALF_UP): metry i sekundy całkowite, prędkości 2 miejsca, rytm 1 miejsce.
///
/// Sumy chodów i postoju są zawsze równe `totalSeconds`, `movingSeconds = totalSeconds − stoppedSeconds` — nagranie spełnia
/// niezmienniki serwera dokładnie.
public enum RideStatsCalculator {
    public static let algorithmVersion = 1

    private static let windowSecondsLength = 5
    private static let windowMillis: Int64 = 5_000
    private static let maxSegments = 20_000 // limit serwera
    private static let rhythmSharePercent = 10
    private static let altitudeHalfWindow = 2
    private static let elevationHysteresisM = 3.0
    private static let kmhPerMs = 3.6

    /// Punkt przyjęty do obliczeń: czas aktywny i liczba pauz zakończonych do jego czasu (do wykrywania odcinków przez pauzę).
    private struct Sample {
        let point: TrackPoint
        let activeMillis: Int64
        let pausesEnded: Int
    }

    /// Punkt zachowany po filtrach: `meters` to dystans od poprzedniego zachowanego (0 dla kotwicy bez dystansu przez lukę).
    private struct Kept {
        let activeMillis: Int64
        let meters: Double
        let altM: Double?
    }

    /// Pauzy po przycięciu i scaleniu: rosnące, rozłączne; `prefix[i]` to suma długości pierwszych `i` pauz.
    private struct Pauses {
        let starts: [Int64]
        let ends: [Int64]
        let prefix: [Int64]

        init(_ merged: [Pause]) {
            starts = merged.map(\.startMillis)
            ends = merged.map(\.endMillis)
            var sums: [Int64] = [0]
            sums.reserveCapacity(merged.count + 1)
            var sum: Int64 = 0
            for pause in merged {
                sum &+= pause.endMillis &- pause.startMillis
                sums.append(sum)
            }
            prefix = sums
        }

        var total: Int64 { prefix[prefix.count - 1] }

        /// Liczba pauz zakończonych najpóźniej w `t` (koniec ≤ t).
        func endedBy(_ t: Int64) -> Int {
            var lo = 0
            var hi = ends.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if ends[mid] <= t { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
    }

    /// Statystyki i odcinki chodów nagrania `track` zakończonego w `endedAtMillis`, z progami i wagami `params`.
    ///
    /// Działania na czasach zawijają się jak `Long` w Kotlinie (`&-`, `&+`): trasa z uszkodzonym, skrajnym `t0` nie przerywa programu,
    /// tylko daje wynik jak w Androidzie (czas 0, bez odcinków).
    public static func compute(track: Track, endedAtMillis: Int64, params: EffectiveRideParameters) -> RideStats {
        let start = track.startedAtMillis
        let pauses = Pauses(normalizePauses(track.pauses, start: start, end: endedAtMillis, keepEmpty: true))
        let totalMillis = max(0, endedAtMillis &- start &- pauses.total)
        let totalSeconds = Int(totalMillis / 1000)
        let pausedSeconds = Int(Int32(truncatingIfNeeded: (pauses.total &+ 500) / 1000)) // `Long.toInt()` w Kotlinie

        let accepted = samples(track, pauses: pauses, endedAtMillis: endedAtMillis)
        let kept = keepGoodPoints(accepted)
        let windowCount = (totalSeconds + windowSecondsLength - 1) / windowSecondsLength

        // Okna: dystans i rytm.
        var distance = [Double](repeating: 0.0, count: windowCount)
        var rhythm = [Double?](repeating: nil, count: windowCount)
        for k in kept where windowCount > 0 && k.meters > 0.0 {
            distance[windowOf(k.activeMillis, windowCount)] += k.meters
        }
        for s in accepted {
            if windowCount == 0 || (s.point.cadence == nil && s.point.intensity == nil) { continue }
            rhythm[windowOf(s.activeMillis, windowCount)] = s.point.cadence.flatMap { $0.isFinite ? $0 : nil }
        }
        let windowSeconds = (0 ..< windowCount).map { windowLength($0, windowCount, totalSeconds) }
        let speed = (0 ..< windowCount).map { k -> Double in distance[k] / Double(windowSeconds[k]) * kmhPerMs }
        let smooth = (0 ..< windowCount).map { k -> Double in median(speed[max(k - 1, 0)], speed[k], speed[min(k + 1, windowCount - 1)]) }

        let gaits = classify(smooth, rhythm: rhythm, thresholds: params.thresholds)
        let finalGaits = limitSegments(absorbSingles(gaits), maxSegments: maxSegments)

        let rhythmWindows = rhythm.reduce(0) { $0 + ($1 == nil ? 0 : 1) }
        let accelerometerUsed = rhythmWindows > 0 && rhythmWindows * 100 >= windowCount * rhythmSharePercent

        // Wysokość: przewyższenie rozdzielone na okna, żeby odcinki miały własne.
        let elevation = Self.elevation(kept, windowCount: windowCount)

        // Sumy chodów.
        var walk = GaitTotals()
        var trot = GaitTotals()
        var canter = GaitTotals()
        var stop = GaitTotals()
        for k in 0 ..< windowCount {
            switch finalGaits[k] {
            case .stop: stop.add(seconds: windowSeconds[k], meters: distance[k], cadence: rhythm[k])
            case .walk: walk.add(seconds: windowSeconds[k], meters: distance[k], cadence: rhythm[k])
            case .trot: trot.add(seconds: windowSeconds[k], meters: distance[k], cadence: rhythm[k])
            case .canter: canter.add(seconds: windowSeconds[k], meters: distance[k], cadence: rhythm[k])
            }
        }

        // Odcinki.
        var segments: [GaitSegment] = []
        var canterCount = 0
        var longestCanterSeconds = 0
        var longestCanterMeters = 0.0
        var first = 0
        while first < windowCount {
            var last = first
            while last + 1 < windowCount && finalGaits[last + 1] == finalGaits[first] { last += 1 }
            var totals = GaitTotals()
            var segMax = 0.0
            var segGain = 0.0
            for k in first ... last {
                totals.add(seconds: windowSeconds[k], meters: distance[k], cadence: rhythm[k])
                segMax = max(segMax, smooth[k])
                if let elevation { segGain += elevation.gainByWindow[k] }
            }
            let gait = finalGaits[first]
            segments.append(GaitSegment(
                seq: segments.count + 1,
                gait: gait,
                startOffsetSeconds: first * windowSecondsLength,
                endOffsetSeconds: last == windowCount - 1 ? totalSeconds : (last + 1) * windowSecondsLength,
                distanceMeters: roundInt(totals.meters),
                avgSpeedKmh: round(totals.meters / Double(totals.seconds) * kmhPerMs, scale: 2),
                maxSpeedKmh: round(segMax, scale: 2),
                avgCadence: totals.avgCadence,
                elevationGainM: elevation == nil ? nil : roundInt(segGain)
            ))
            if gait == .canter {
                canterCount += 1
                if totals.seconds > longestCanterSeconds {
                    longestCanterSeconds = totals.seconds
                    longestCanterMeters = totals.meters
                }
            }
            first = last + 1
        }

        let stopped = stop.seconds
        let moving = totalSeconds - stopped
        let movingMeters = walk.meters + trot.meters + canter.meters
        var totalMeters = 0.0
        for k in kept { totalMeters += k.meters }
        let gainM = elevation.map { roundInt($0.gain) }
        let maxSpeed: Decimal? = kept.count >= 2 ? smooth.max().map { round($0, scale: 2) } : nil

        return RideStats(
            totalSeconds: totalSeconds,
            movingSeconds: moving,
            stoppedSeconds: stopped,
            pausedSeconds: pausedSeconds,
            distanceMeters: roundInt(totalMeters),
            avgMovingSpeedKmh: moving > 0 ? round(movingMeters / Double(moving) * kmhPerMs, scale: 2) : nil,
            maxSpeedKmh: maxSpeed,
            elevationGainM: gainM,
            elevationLossM: elevation.map { roundInt($0.loss) },
            minAltitudeM: elevation.map { roundInt($0.min) },
            maxAltitudeM: elevation.map { roundInt($0.max) },
            walkSeconds: walk.seconds,
            walkMeters: roundInt(walk.meters),
            trotSeconds: trot.seconds,
            trotMeters: roundInt(trot.meters),
            canterSeconds: canter.seconds,
            canterMeters: roundInt(canter.meters),
            walkAvgSpeedKmh: walk.avgSpeedKmh,
            trotAvgSpeedKmh: trot.avgSpeedKmh,
            canterAvgSpeedKmh: canter.avgSpeedKmh,
            walkAvgCadence: walk.avgCadence,
            trotAvgCadence: trot.avgCadence,
            canterAvgCadence: canter.avgCadence,
            canterCount: canterCount,
            longestCanterSeconds: longestCanterSeconds,
            longestCanterMeters: roundInt(longestCanterMeters),
            loadPoints: RideParameters.loadPoints(
                walkSeconds: walk.seconds, trotSeconds: trot.seconds, canterSeconds: canter.seconds, elevationGainM: gainM,
                load: params.load
            ),
            accelerometerUsed: accelerometerUsed,
            segments: segments
        )
    }

    /// Sumy okien jednego chodu albo odcinka: sekundy, metry i rytm ważony długością okien z rytmem (dodawane w kolejności czasu).
    private struct GaitTotals {
        var seconds = 0
        var meters = 0.0
        private var cadenceSum = 0.0
        private var cadenceWeight = 0.0

        mutating func add(seconds windowSeconds: Int, meters windowMeters: Double, cadence: Double?) {
            seconds += windowSeconds
            meters += windowMeters
            if let cadence {
                cadenceSum += cadence * Double(windowSeconds)
                cadenceWeight += Double(windowSeconds)
            }
        }

        /// Metry / sekundy · 3,6 (2 miejsca); `nil` bez czasu.
        var avgSpeedKmh: Decimal? {
            seconds > 0 ? RideStatsCalculator.round(meters / Double(seconds) * RideStatsCalculator.kmhPerMs, scale: 2) : nil
        }

        /// Średnia ważona rytmu (1 miejsce); `nil` bez okien z rytmem.
        var avgCadence: Decimal? {
            cadenceWeight > 0.0 ? RideStatsCalculator.round(cadenceSum / cadenceWeight, scale: 1) : nil
        }
    }

    // MARK: Krok 1: czas

    private static func samples(_ track: Track, pauses: Pauses, endedAtMillis: Int64) -> [Sample] {
        let start = track.startedAtMillis
        var out: [Sample] = []
        out.reserveCapacity(track.points.count)
        var lastMillis = Int64.min
        for p in track.points {
            if p.tMillis < start || p.tMillis > endedAtMillis || p.tMillis <= lastMillis { continue }
            let ended = pauses.endedBy(p.tMillis)
            if ended < pauses.starts.count && p.tMillis >= pauses.starts[ended] { continue } // punkt w pauzie
            lastMillis = p.tMillis
            out.append(Sample(point: p, activeMillis: p.tMillis &- start &- pauses.prefix[ended], pausesEnded: ended))
        }
        return out
    }

    // MARK: Krok 2: filtry i dystans (reguła kotwicy: `JumpAnchorFilter`, ta sama co w `RideRecorder`)

    private static func keepGoodPoints(_ samples: [Sample]) -> [Kept] {
        var kept: [Kept] = []
        kept.reserveCapacity(samples.count)
        var filter = JumpAnchorFilter()
        var anchorPausesEnded = 0
        for s in samples {
            guard let accuracy = s.point.hAccM, accuracy <= RideRecorder.maxGoodAccuracyM else { continue }
            // Od kotwicy zakończyła się pauza: odcinek przez pauzę się nie liczy (nowa kotwica bez dystansu).
            if filter.anchor != nil && anchorPausesEnded != s.pausesEnded { filter.reset() }
            switch filter.accept(s.point) {
            case let .counted(meters, _): kept.append(Kept(activeMillis: s.activeMillis, meters: meters, altM: s.point.altM))
            case .anchored: kept.append(Kept(activeMillis: s.activeMillis, meters: 0.0, altM: s.point.altM))
            case .rejected: continue
            }
            anchorPausesEnded = s.pausesEnded
        }
        return kept
    }

    // MARK: Kroki 3–5: okna, chody, odcinki

    /// Okno `(5k, 5k+5]` czasu aktywnego; punkt w czasie 0 należy do okna 0, a punkt po końcu (ułamek sekundy) do ostatniego.
    private static func windowOf(_ activeMillis: Int64, _ windowCount: Int) -> Int {
        activeMillis <= 0 ? 0 : min(Int((activeMillis + windowMillis - 1) / windowMillis - 1), windowCount - 1)
    }

    private static func windowLength(_ k: Int, _ windowCount: Int, _ totalSeconds: Int) -> Int {
        k < windowCount - 1 ? windowSecondsLength : totalSeconds - windowSecondsLength * (windowCount - 1)
    }

    /// Mediana trzech liczb bez arytmetyki (wynik jest zawsze jedną z nich).
    private static func median(_ a: Double, _ b: Double, _ c: Double) -> Double {
        max(min(a, b), min(max(a, b), c))
    }

    /// `Decimal` → najbliższy `Double` (jak `BigDecimal.toDouble()`): przez zapis dziesiętny, bo `NSDecimalNumber.doubleValue` bywa
    /// niedokładne o ostatnią cyfrę.
    private static func exactDouble(_ value: Decimal) -> Double {
        Double(DecimalText.text(value)) ?? .nan
    }

    private static func classify(_ smooth: [Double], rhythm: [Double?], thresholds: GaitThresholds) -> [Gait] {
        let stop = exactDouble(thresholds.stopMaxKmh)
        let walk = exactDouble(thresholds.walkMaxKmh)
        let trot = exactDouble(thresholds.trotMaxKmh)
        return smooth.indices.map { k -> Gait in
            let v = smooth[k]
            if let cadence = rhythm[k], abs(v - trot) <= GaitBands.nearTrotKmh {
                if GaitBands.canter.contains(cadence) { return .canter }
                if GaitBands.trot.contains(cadence) { return .trot }
            }
            if v < stop { return .stop }
            if v < walk { return .walk }
            if v < trot { return .trot }
            return .canter
        }
    }

    /// Pojedyncze okno otoczone z obu stron tym samym, innym chodem przejmuje chód sąsiadów (od lewej, z poprawionym lewym sąsiadem).
    private static func absorbSingles(_ gaits: [Gait]) -> [Gait] {
        var out = gaits
        if out.count < 3 { return out }
        for i in 1 ..< out.count - 1 where out[i - 1] == gaits[i + 1] && out[i] != out[i - 1] {
            out[i] = out[i - 1]
        }
        return out
    }

    /// Ogranicza liczbę odcinków (kolejnych okien tego samego chodu) do `maxSegments`: dopóki jest ich więcej, najkrótszy (przy remisie
    /// pierwszy) przejmuje chód dłuższego sąsiada (przy remisie poprzedniego; skrajny — jedynego) i zlewa się z nim. Sumy czasów chodów
    /// liczone z wyniku pozostają równe czasowi aktywnemu (relabelowane są okna). Przy ≤ 20 000 odcinków (ponad 27 h jazdy) nic nie robi.
    static func limitSegments(_ gaits: [Gait], maxSegments: Int) -> [Gait] {
        var gait: [Gait] = []
        var length: [Int] = []
        for g in gaits {
            if let last = gait.last, last == g {
                length[length.count - 1] += 1
            } else {
                gait.append(g)
                length.append(1)
            }
        }
        if gait.count <= maxSegments { return gaits }
        while gait.count > max(maxSegments, 1) {
            var shortest = 0
            for i in 1 ..< gait.count where length[i] < length[shortest] { shortest = i }
            let target: Int
            if shortest == 0 {
                target = 1
            } else if shortest == gait.count - 1 {
                target = shortest - 1
            } else if length[shortest - 1] >= length[shortest + 1] {
                target = shortest - 1
            } else {
                target = shortest + 1
            }
            length[target] += length[shortest]
            gait.remove(at: shortest)
            length.remove(at: shortest)
            let merged = target > shortest ? target - 1 : target
            // Po zlaniu sąsiedzi mogą mieć ten sam chód.
            if merged + 1 < gait.count && gait[merged + 1] == gait[merged] {
                length[merged] += length[merged + 1]
                gait.remove(at: merged + 1)
                length.remove(at: merged + 1)
            }
            if merged > 0 && gait[merged - 1] == gait[merged] {
                length[merged - 1] += length[merged]
                gait.remove(at: merged)
                length.remove(at: merged)
            }
        }
        var out: [Gait] = []
        out.reserveCapacity(gaits.count)
        for (g, count) in zip(gait, length) { out.append(contentsOf: repeatElement(g, count: count)) }
        return out
    }

    // MARK: Krok 6: wysokość

    private struct Elevation {
        let gain: Double
        let loss: Double
        let min: Double
        let max: Double
        let gainByWindow: [Double]
    }

    /// Wysokość z zachowanych punktów z wysokością: średnia krocząca z 5 punktów (`i−2..i+2`, na brzegach z dostępnych), potem
    /// zygzak z histerezą 3 m: kierunek zmienia się dopiero po odwrocie o co najmniej 3 m od ostatniego ekstremum, a każdy przebieg liczy
    /// się w całości do ekstremum. Przewyższenie przebiegu jest rozdzielone na punkty, w których wysokość osiąga nowe maksimum
    /// przebiegu (do odcinków). `nil`, gdy żaden zachowany punkt nie ma wysokości.
    private static func elevation(_ kept: [Kept], windowCount: Int) -> Elevation? {
        var times: [Int64] = []
        var altitudes: [Double] = []
        for k in kept {
            if let alt = k.altM, alt.isFinite {
                times.append(k.activeMillis)
                altitudes.append(alt)
            }
        }
        if altitudes.isEmpty { return nil }
        let n = altitudes.count
        let s = (0 ..< n).map { i -> Double in
            let from = Swift.max(0, i - altitudeHalfWindow)
            let to = Swift.min(n - 1, i + altitudeHalfWindow)
            var sum = 0.0
            for j in from ... to { sum += altitudes[j] }
            return sum / Double(to - from + 1)
        }
        // Pierwszy przebieg: ekstrema potwierdzone odwrotem o ≥ 3 m.
        var turns: [Int] = [0]
        var last = 0
        var candidate = 0
        var direction = 0
        for i in s.indices.dropFirst() {
            let v = s[i]
            switch direction {
            case 0:
                if v - s[last] >= elevationHysteresisM {
                    direction = 1
                    candidate = i
                } else if s[last] - v >= elevationHysteresisM {
                    direction = -1
                    candidate = i
                }
            case 1:
                if v > s[candidate] {
                    candidate = i
                } else if s[candidate] - v >= elevationHysteresisM {
                    turns.append(candidate)
                    last = candidate
                    candidate = i
                    direction = -1
                }
            default:
                if v < s[candidate] {
                    candidate = i
                } else if v - s[candidate] >= elevationHysteresisM {
                    turns.append(candidate)
                    last = candidate
                    candidate = i
                    direction = 1
                }
            }
        }
        if direction != 0 { turns.append(candidate) }
        // Drugi przebieg: przewyższenie i spadek każdego przebiegu rozdzielone na punkty nowych ekstremów.
        var gain = 0.0
        var loss = 0.0
        var gainByWindow = [Double](repeating: 0.0, count: windowCount)
        for (from, to) in zip(turns, turns.dropFirst()) {
            var extreme = s[from]
            if s[to] > s[from] {
                for i in stride(from: from + 1, through: to, by: 1) where s[i] > extreme {
                    let increment = s[i] - extreme
                    extreme = s[i]
                    gain += increment
                    if windowCount > 0 { gainByWindow[windowOf(times[i], windowCount)] += increment }
                }
            } else {
                for i in stride(from: from + 1, through: to, by: 1) where s[i] < extreme {
                    loss += extreme - s[i]
                    extreme = s[i]
                }
            }
        }
        return Elevation(
            gain: gain, loss: loss, min: s.reduce(s[0]) { Swift.min($0, $1) }, max: s.reduce(s[0]) { Swift.max($0, $1) },
            gainByWindow: gainByWindow
        )
    }

    // MARK: Krok 7: zaokrąglenia

    /// `BigDecimal.valueOf(value).scaleByPowerOfTen(scale)` zaokrąglone HALF_UP do całości — liczone na dziesiętnym zapisie liczby
    /// (jak w `zk-track/1`). Liczby nieskończone i spoza zakresu nie powstają z poprawnej trasy (Android rzuca wtedy wyjątek) — dają 0.
    private static func unscaled(_ value: Double, scale: Int) -> Int64 {
        (try? ZkTrack.scaled(value, digits: scale, field: "statystyki")) ?? 0
    }

    private static func roundInt(_ value: Double) -> Int {
        Int(unscaled(value, scale: 0))
    }

    /// `BigDecimal.valueOf(value).setScale(scale, HALF_UP)`: wynik zachowuje skalę (`5.00`).
    private static func round(_ value: Double, scale: Int) -> Decimal {
        HalfUp.decimal(unscaled: unscaled(value, scale: scale), scale: scale)
    }
}
