// Budowniczy tras testowych statystyk jazdy — port `RideFixtureGenerator.kt` z Androida 3.0.2 (obiekt `RideFixtures`). Trasa powstaje
// z odcinków „sekundy × km/h”: punkt co sekundę, a odległość od startu to suma prędkości kolejnych sekund (prędkość odcinka obowiązuje
// w całej sekundzie kończącej się w danym punkcie), więc granice odcinków wypadają dokładnie na punktach. Wartości są deterministyczne,
// a zgodność z `golden/ride-stats/<przypadek>/input.json` (co do bitu) sprawdza `RideStatsGoldenTests`.
// Generatora plików `input.json` nie portujemy — źródłem plików wzorcowych jest repozytorium Androida.

import Foundation
@testable import HorselyCore

/// Przypadek wzorcowy statystyk jazdy: `track` i `endedAtMillis` to wejście, `params` — progi i wagi. Wszystkie przypadki to punkty 1 Hz
/// na linii południka (długość geograficzna stała, zmienia się tylko szerokość), dokładność 5 m, o ile przypadek nie mówi inaczej.
struct RideFixtureCase {
    let name: String
    let track: Track
    let endedAtMillis: Int64
    let params: EffectiveRideParameters
}

enum RideFixtures {
    static let startMillis: Int64 = 1_767_225_600_000
    static let goodAccuracyM = 5.0
    private static let lat0 = 52.0
    private static let lon0 = 21.0

    static var defaultParams: EffectiveRideParameters { RideParameters.resolve(RideDefaults.builtIn, nil) }

    /// `Math.toDegrees` z JDK 9+: mnożenie przez stałą `180/π`.
    private static func toDegrees(_ radians: Double) -> Double { radians * 57.29577951308232 }

    /// Szerokość geograficzna punktu leżącego `meters` m na północ od początku trasy (R jak w `haversineMeters`).
    static func latAt(_ meters: Double) -> Double { lat0 + toDegrees(meters / earthRadiusMeters) }

    static var lonAt: Double { lon0 }

    /// `BigDecimal.valueOf(x).setScale(scale, HALF_UP).toDouble()`.
    private static func round(_ value: Double, scale: Int) -> Double {
        let unscaled = (try? ZkTrack.scaled(value, digits: scale, field: "test")) ?? 0
        return Double(unscaled) / pow(10.0, Double(scale))
    }

    /// Czas punktu po `seconds` s od startu.
    static func at(_ seconds: Int) -> Int64 { startMillis + Int64(seconds) * 1000 }

    /// Punkty 1 Hz od 0 do sumy sekund odcinków. `tweak` może zmienić punkt (np. dokładność, wysokość, rytm) o numerze sekundy `t`.
    static func ride(_ legs: (Int, Double)..., tweak: (Int, TrackPoint) -> TrackPoint = { _, p in p }) -> [TrackPoint] {
        let total = legs.reduce(0) { $0 + $1.0 }
        var speeds = [Double](repeating: 0.0, count: total + 1)
        var second = 1
        for (seconds, kmh) in legs {
            for _ in 0 ..< seconds {
                speeds[second] = kmh
                second += 1
            }
        }
        var points: [TrackPoint] = []
        points.reserveCapacity(total + 1)
        var meters = 0.0
        for t in 0 ... total {
            let kmh = speeds[min(max(t, 1), total)]
            if t > 0 { meters += kmh / 3.6 }
            let point = TrackPoint(
                tMillis: at(t), lat: latAt(meters), lon: lonAt, altM: nil, speedMs: round(kmh / 3.6, scale: 2), hAccM: goodAccuracyM,
                cadence: nil, intensity: nil
            )
            points.append(tweak(t, point))
        }
        return points
    }

    /// Przesuwa punkt o `meters` m na północ (błąd GPS).
    static func shiftedNorth(_ point: TrackPoint, _ meters: Double) -> TrackPoint {
        var moved = point
        moved.lat = point.lat + toDegrees(meters / earthRadiusMeters)
        return moved
    }

    private static func make(_ name: String, _ points: [TrackPoint], pauses: [Pause] = [], endedAt: Int64? = nil) -> RideFixtureCase {
        RideFixtureCase(
            name: name,
            track: Track(startedAtMillis: startMillis, points: points, pauses: pauses),
            endedAtMillis: endedAt ?? points.last?.tMillis ?? startMillis,
            params: defaultParams
        )
    }

    /// 300 s stępa 5 km/h, 300 s kłusa 11 km/h, 120 s galopu 18 km/h (720 s, 1933 m).
    private static func chody() -> RideFixtureCase {
        make("chody", ride((300, 5.0), (300, 11.0), (120, 18.0)))
    }

    /// 60 s postoju, potem 120 s stępa 5 km/h (180 s, 167 m).
    private static func postoj() -> RideFixtureCase {
        make("postoj", ride((60, 0.0), (120, 5.0)))
    }

    /// Jazda jak `chody`, ale po 452,5 s czasu aktywnego pauza 300 s (w środku kłusa, w środku okna 5 s). Punkty pauzy nie istnieją
    /// (jak w nagrywaniu), czas aktywny punktu po wznowieniu to czas rzeczywisty minus pauza.
    private static func pauza() -> RideFixtureCase {
        let active = ride((300, 5.0), (300, 11.0), (120, 18.0))
        var points: [TrackPoint] = []
        for t in 0 ... 1020 {
            let a: Int
            if t <= 452 {
                a = t
            } else if t >= 753 {
                a = t - 300
            } else {
                continue
            }
            var point = active[a]
            point.tMillis = at(t)
            points.append(point)
        }
        return make("pauza", points, pauses: [Pause(startMillis: startMillis + 452_500, endMillis: startMillis + 752_500)], endedAt: at(1020))
    }

    /// 300 s stępa 5 km/h; punkt w 150. sekundzie przesunięty o 200 m (pojedynczy skok).
    private static func skokGps() -> RideFixtureCase {
        make("skok-gps", ride((300, 5.0)) { t, p in t == 150 ? shiftedNorth(p, 200.0) : p })
    }

    /// 150 s stępa 5 km/h; ostatnie 30 s (punkty 121–150) z dokładnością 40 m i błędnymi współrzędnymi.
    private static func slabySygnal() -> RideFixtureCase {
        make("slaby-sygnal", ride((150, 5.0)) { t, p in
            if t <= 120 { return p }
            var poor = p
            poor.hAccM = 40.0
            return shiftedNorth(poor, t % 2 == 0 ? 35.0 : -35.0)
        })
    }

    /// 120 s ruchu 14 km/h z rytmem 100/min w każdym oknie 5 s.
    private static func rytmKoryguje() -> RideFixtureCase {
        make("rytm-koryguje", ride((120, 14.0)) { t, p in
            if t <= 0 || t % 5 != 0 { return p }
            var moving = p
            moving.cadence = 100.0
            moving.intensity = 1.5
            return moving
        })
    }

    /// 300 s stępa 5 km/h pod górę: wysokość od 100 do 140 m z szumem ±1 m.
    private static func wysokosc() -> RideFixtureCase {
        make("wysokosc", ride((300, 5.0)) { t, p in
            let noise = Double((t * 37) % 21 - 10) / 10.0
            var high = p
            high.altM = round(100.0 + 40.0 * Double(t) / 300.0 + noise, scale: 1)
            return high
        })
    }

    /// 300 s stępa 5 km/h; od 150. sekundy wszystkie współrzędne przesunięte trwale o 200 m (zimny start GPS).
    private static func przesuniecie() -> RideFixtureCase {
        make("przesuniecie", ride((300, 5.0)) { t, p in t >= 150 ? shiftedNorth(p, 200.0) : p })
    }

    static func cases() -> [RideFixtureCase] {
        [chody(), postoj(), pauza(), skokGps(), slabySygnal(), rytmKoryguje(), wysokosc(), przesuniecie()]
    }

    static func fixture(_ name: String) throws -> RideFixtureCase {
        guard let found = cases().first(where: { $0.name == name }) else { throw RideFixtureError.unknownCase(name) }
        return found
    }
}

enum RideFixtureError: Error {
    case unknownCase(String)
}
