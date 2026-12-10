// Czysta logika mapy jazdy (Task 23 = port `RideMapModel.kt` z Androida 3.0.2; MAP-01…MAP-03, NAG-08, ZAT-05): z trasy, odcinków chodów
// i załączników liczy polilinie, początek i koniec, pinezki, dopasowanie kamery oraz informację o punkcie śladu po dotknięciu.
// Bez MapKit i bez UI — ekran (`RideMapView.swift`) tylko to rysuje. Nic stąd nie trafia do dziennika (konstytucja II).

import Foundation

// MARK: - Typy

/// Punkt na mapie (WGS84, stopnie) — własny typ, żeby logika nie zależała od klas MapKit.
public struct GeoPoint: Sendable, Hashable {
    public var lat: Double
    public var lon: Double

    public init(lat: Double, lon: Double) {
        self.lat = lat
        self.lon = lon
    }
}

/// Odcinek śladu w jednym chodzie; `gait` `nil` — ślad bez podziału na chody (np. jazda jeszcze trwa).
public struct GaitPolyline: Sendable, Hashable {
    public var gait: Gait?
    public var points: [GeoPoint]

    public init(gait: Gait?, points: [GeoPoint]) {
        self.gait = gait
        self.points = points
    }
}

/// Pinezka zdjęcia lub filmu: `attachmentId` i `ownerId` (trening) wystarczą do otwarcia podglądu załącznika.
public struct MapPin: Sendable, Hashable {
    public let attachmentId: String
    public let ownerId: String
    public let video: Bool
    public let position: GeoPoint
    public let capturedAt: Date

    public init(attachmentId: String, ownerId: String, video: Bool, position: GeoPoint, capturedAt: Date) {
        self.attachmentId = attachmentId
        self.ownerId = ownerId
        self.video = video
        self.position = position
        self.capturedAt = capturedAt
    }
}

/// Co wiemy o punkcie śladu: `elapsedSeconds` to czas jazdy bez pauz od startu, `speedKmh` — prędkość z GPS albo z odległości do
/// sąsiedniego punktu (`nil`, gdy nie da się jej ustalić), `gait` — chód w tej sekundzie (`nil` bez odcinków chodów); `position` to
/// miejsce na śladzie najbliższe dotknięciu, `distanceMeters` — odległość dotknięcia od niego.
public struct PointInfo: Sendable, Hashable {
    public let elapsedSeconds: Int
    public let speedKmh: Double?
    public let gait: Gait?
    public let position: GeoPoint
    public let distanceMeters: Double

    public init(elapsedSeconds: Int, speedKmh: Double?, gait: Gait?, position: GeoPoint, distanceMeters: Double) {
        self.elapsedSeconds = elapsedSeconds
        self.speedKmh = speedKmh
        self.gait = gait
        self.position = position
        self.distanceMeters = distanceMeters
    }
}

private let metersPerDegree = 111_320.0

// MARK: - Model

/// Model mapy jazdy: `polylines` — kolejne odcinki w jednym chodzie (kolejne punkty tego samego chodu w jednej polilinii, na styku
/// chodów wspólny punkt); odcinek obejmujący pauzę nie jest rysowany, więc ślad się w pauzie urywa (NAG-08). `drawn` — te same polilinie
/// uproszczone do rysowania (do ok. `maxDrawnPoints` punktów, krańce polilinii — granice chodów i pauz — zostają). `pins` — pinezki
/// mediów z jazdy (`mapPinsFor`). Android liczy polilinie leniwie; tu liczą się od razu w `init` (długa jazda — poza wątkiem głównym).
public struct RideMapModel: Sendable, Equatable {
    /// Ile punktów najwyżej (z grubsza) trafia do mapy: dłuższe polilinie są upraszczane (`decimatePolylines`).
    public static let maxDrawnPoints = 2_000

    public let track: Track
    public let segments: [GaitSegment]
    public var pins: [MapPin]
    public let polylines: [GaitPolyline]
    /// `polylines` po decymacji — to rysuje mapa (długa jazda ma ok. 28 800 punktów, mapa nie potrzebuje ich wszystkich).
    public let drawn: [GaitPolyline]
    /// Punkty, w które ma się zmieścić kamera: narysowane polilinie, a gdy ich brak (jeden punkt) — sam ślad.
    public let fitPoints: [GeoPoint]
    public let start: GeoPoint?
    public let finish: GeoPoint?
    /// Chody, które w ogóle występują na mapie — do legendy (kolejność: postój, stęp, kłus, galop).
    public let gaits: [Gait]
    private let sortedSegments: [GaitSegment]

    public init(track: Track, segments: [GaitSegment], pins: [MapPin] = []) {
        self.track = track
        self.segments = segments
        self.pins = pins
        let points = track.points
        let lines = RideDetail.gaitRuns(track, segments: segments).map { run in
            GaitPolyline(gait: run.gait, points: points[run.firstIndex ... run.lastIndex].map { GeoPoint(lat: $0.lat, lon: $0.lon) })
        }
        polylines = lines
        let simplified = decimatePolylines(lines, maxPoints: Self.maxDrawnPoints)
        drawn = simplified
        let fit = simplified.flatMap(\.points)
        fitPoints = fit.isEmpty ? points.prefix(Self.maxDrawnPoints).map { GeoPoint(lat: $0.lat, lon: $0.lon) } : fit
        start = points.first.map { GeoPoint(lat: $0.lat, lon: $0.lon) }
        finish = points.last.map { GeoPoint(lat: $0.lat, lon: $0.lon) }
        let present = Set(lines.compactMap(\.gait))
        gaits = Gait.allCases.filter { present.contains($0) }
        sortedSegments = segments.sorted { $0.startOffsetSeconds < $1.startOffsetSeconds }
    }

    /// Miejsce śladu najbliższe dotknięciu (`lat`, `lon`) — liczone względem ODCINKÓW między punktami (rzut dotknięcia na odcinek w
    /// lokalnym płaskim przybliżeniu), a nie tylko wierzchołków: punkty co kilka metrów przy kłusie i galopie leżą dalej od siebie niż
    /// tolerancja dotknięcia przy dużym przybliżeniu. Odcinek obejmujący pauzę nie jest brany pod uwagę (ślad się tam urywa); jego końce
    /// nadal można dotknąć jako wierzchołki. Przy podanym `maxMeters` dotknięcie dalej od śladu niż tyle metrów nic nie znajduje (`nil`).
    ///
    /// Wynik dla trafienia w odcinek: czas jazdy (bez pauz) interpolowany liniowo między jego końcami i zaokrąglony do sekundy, chód z tej
    /// sekundy, prędkość z BLIŻSZEGO końca odcinka (prędkość nie jest liniowa, a próbki są gęste), pozycja — rzut dotknięcia na odcinek.
    public func nearest(lat: Double, lon: Double, maxMeters: Double = .infinity) -> PointInfo? {
        let points = track.points
        guard !points.isEmpty else { return nil }
        let lonScale = cos(lat * .pi / 180) * metersPerDegree
        var best = Double.greatestFiniteMagnitude
        var bestIndex = 0
        var bestT = 0.0
        for index in points.indices {
            let ax = (points[index].lon - lon) * lonScale
            let ay = (points[index].lat - lat) * metersPerDegree
            let vertex = hypot(ax, ay)
            if vertex < best {
                best = vertex
                bestIndex = index
                bestT = 0
            }
            if index + 1 >= points.count || spansPause(points[index].tMillis, points[index + 1].tMillis) { continue }
            let dx = (points[index + 1].lon - lon) * lonScale - ax
            let dy = (points[index + 1].lat - lat) * metersPerDegree - ay
            let length2 = dx * dx + dy * dy
            if length2 == 0 { continue }
            let t = min(max(-(ax * dx + ay * dy) / length2, 0), 1)
            let distance = hypot(ax + t * dx, ay + t * dy)
            if distance < best {
                best = distance
                bestIndex = index
                bestT = t
            }
        }
        if best > maxMeters { return nil }
        let from = points[bestIndex]
        if bestT <= 0 { return vertexInfo(bestIndex, distance: best) }
        let to = points[bestIndex + 1]
        let fromMillis = RideDetail.activeMillis(track, at: from.tMillis)
        let seconds = Self.wholeSeconds(fromMillis + bestT * (RideDetail.activeMillis(track, at: to.tMillis) - fromMillis))
        return PointInfo(
            elapsedSeconds: seconds,
            speedKmh: speed(at: bestT < 0.5 ? bestIndex : bestIndex + 1),
            gait: RideDetail.gait(sortedSegments, atSecond: Double(seconds)),
            position: GeoPoint(lat: from.lat + bestT * (to.lat - from.lat), lon: from.lon + bestT * (to.lon - from.lon)),
            distanceMeters: best
        )
    }

    private func vertexInfo(_ index: Int, distance: Double) -> PointInfo {
        let point = track.points[index]
        let seconds = Self.wholeSeconds(RideDetail.activeMillis(track, at: point.tMillis))
        return PointInfo(
            elapsedSeconds: seconds, speedKmh: speed(at: index), gait: RideDetail.gait(sortedSegments, atSecond: Double(seconds)),
            position: GeoPoint(lat: point.lat, lon: point.lon), distanceMeters: distance
        )
    }

    /// Milisekundy na pełne sekundy (połówka w górę, jak `roundToInt`); skrajne dane uszkodzonej trasy nie przerwą programu.
    private static func wholeSeconds(_ millis: Double) -> Int {
        let seconds = (millis / 1000 + 0.5).rounded(.down)
        return seconds.isFinite ? Int(min(max(seconds, -1e12), 1e12)) : 0
    }

    private func spansPause(_ from: Int64, _ to: Int64) -> Bool {
        track.pauses.contains { $0.startMillis < to && $0.endMillis > from }
    }

    /// Prędkość punktu: z GPS; bez niej z odległości i czasu do poprzedniego (dla pierwszego — następnego) punktu, o ile odcinek nie
    /// obejmuje pauzy.
    private func speed(at index: Int) -> Double? {
        let points = track.points
        if let speed = points[index].speedMs { return speed * 3.6 }
        let other = index > 0 ? index - 1 : index + 1
        guard points.indices.contains(other) else { return nil }
        let from = points[min(index, other)]
        let to = points[max(index, other)]
        if spansPause(from.tMillis, to.tMillis) { return nil }
        let seconds = (Double(to.tMillis) - Double(from.tMillis)) / 1000
        guard seconds > 0 else { return nil }
        return haversineMeters(from.lat, from.lon, to.lat, to.lon) / seconds * 3.6
    }
}

// MARK: - Upraszczanie polilinii

/// Upraszcza polilinie tak, by razem miały najwyżej ok. `maxPoints` punktów (każda zachowuje oba krańce, więc granice chodów i przerwy
/// w pauzach zostają na miejscu; przy wielu polilinach ponad limit wychodzą najwyżej po 2 punkty na polilinię). Krótszy ślad zostaje
/// nietknięty. Pula punktów dzieli się proporcjonalnie do długości polilinii, a w każdej zostają punkty o największym odchyleniu
/// (Douglas–Peucker w lokalnym rzucie płaskim), więc kształt trasy jest wierny.
public func decimatePolylines(_ polylines: [GaitPolyline], maxPoints: Int) -> [GaitPolyline] {
    let total = polylines.reduce(0) { $0 + $1.points.count }
    guard total > maxPoints else { return polylines }
    return polylines.map { line in
        let budget = max(2, (line.points.count * maxPoints + total - 1) / total)
        guard line.points.count > budget else { return line }
        return GaitPolyline(gait: line.gait, points: simplify(line.points, budget: budget))
    }
}

/// Zakres punktów `lo..hi` polilinii razem z najdalszym od cięciwy punktem `index` (w metrach: `distance`).
private struct Span {
    let lo: Int
    let hi: Int
    let index: Int
    let distance: Double
}

/// Kolejka priorytetowa zakresów — na wierzchu największe odchylenie (kopiec binarny).
private struct SpanHeap {
    private var items: [Span] = []

    mutating func push(_ span: Span) {
        items.append(span)
        var child = items.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard items[child].distance > items[parent].distance else { break }
            items.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> Span? {
        guard !items.isEmpty else { return nil }
        items.swapAt(0, items.count - 1)
        let top = items.removeLast()
        var parent = 0
        while true {
            let left = 2 * parent + 1
            guard left < items.count else { break }
            let right = left + 1
            let larger = right < items.count && items[right].distance > items[left].distance ? right : left
            guard items[larger].distance > items[parent].distance else { break }
            items.swapAt(parent, larger)
            parent = larger
        }
        return top
    }
}

/// Douglas–Peucker z limitem punktów: kolejno dokłada punkt o największym odchyleniu, aż zostanie `budget` punktów albo ślad się
/// wyprostuje.
private func simplify(_ points: [GeoPoint], budget: Int) -> [GeoPoint] {
    let count = points.count
    guard count > 2 else { return points }
    let origin = points[0]
    let lonScale = cos(origin.lat * .pi / 180) * metersPerDegree
    let xs = points.map { ($0.lon - origin.lon) * lonScale }
    let ys = points.map { ($0.lat - origin.lat) * metersPerDegree }

    func span(_ lo: Int, _ hi: Int) -> Span {
        let dx = xs[hi] - xs[lo]
        let dy = ys[hi] - ys[lo]
        let length2 = dx * dx + dy * dy
        var farthest = lo + 1
        var distance = -1.0
        for k in (lo + 1) ..< hi {
            let t = length2 == 0 ? 0 : min(max(((xs[k] - xs[lo]) * dx + (ys[k] - ys[lo]) * dy) / length2, 0), 1)
            let d = hypot(xs[k] - (xs[lo] + t * dx), ys[k] - (ys[lo] + t * dy))
            if d > distance {
                distance = d
                farthest = k
            }
        }
        return Span(lo: lo, hi: hi, index: farthest, distance: distance)
    }

    var kept = [Bool](repeating: false, count: count)
    kept[0] = true
    kept[count - 1] = true
    var keptCount = 2
    var queue = SpanHeap()
    queue.push(span(0, count - 1))
    while keptCount < budget {
        guard let top = queue.pop(), top.distance > 0 else { break }
        kept[top.index] = true
        keptCount += 1
        if top.index - top.lo > 1 { queue.push(span(top.lo, top.index)) }
        if top.hi - top.index > 1 { queue.push(span(top.index, top.hi)) }
    }
    return points.indices.filter { kept[$0] }.map { points[$0] }
}

// MARK: - Dopasowanie kamery

/// Gdzie ustawić kamerę, żeby pokazać ślad: ramka z zadanym rozmiarem widoku i marginesem albo zbliżenie na punkt (bardzo krótki ślad).
public enum CameraFit: Sendable, Equatable {
    case bounds(south: Double, west: Double, north: Double, east: Double, width: Double, height: Double, padding: Double)
    case point(GeoPoint)

    /// Obszar mapy (środek i rozpiętość w stopniach) odpowiadający dopasowaniu: ramka poszerzona o margines po każdej stronie; punkt —
    /// kwadrat o boku ok. 150 m (przybliżenie 18 mapy Google na Androidzie).
    public var region: RideRegion {
        switch self {
        case let .point(center):
            let delta = Self.pointSpanMeters / metersPerDegree
            return RideRegion(center: center, latitudeDelta: delta, longitudeDelta: delta / max(cos(center.lat * .pi / 180), 0.01))
        case let .bounds(south, west, north, east, width, height, padding):
            let latitude = max(north - south, tinySpanDegrees) * height / max(height - 2 * padding, 1)
            let longitude = max(east - west, tinySpanDegrees) * width / max(width - 2 * padding, 1)
            // Mapa odrzuca obszary większe niż cały świat (uszkodzona trasa albo widok mniejszy od marginesów).
            return RideRegion(
                center: GeoPoint(lat: (south + north) / 2, lon: (west + east) / 2),
                latitudeDelta: min(latitude, 170), longitudeDelta: min(longitude, 350)
            )
        }
    }

    private static let pointSpanMeters = 150.0
}

/// Obszar mapy: środek i rozpiętość w stopniach.
public struct RideRegion: Sendable, Equatable {
    public let center: GeoPoint
    public let latitudeDelta: Double
    public let longitudeDelta: Double

    public init(center: GeoPoint, latitudeDelta: Double, longitudeDelta: Double) {
        self.center = center
        self.latitudeDelta = latitudeDelta
        self.longitudeDelta = longitudeDelta
    }
}

private let tinySpanDegrees = 0.0002

/// Margines ramki (pt): mały podgląd (160 pt wysokości) ma 16, pełny ekran 48.
public func fitPadding(preview: Bool) -> Double { preview ? 16 : 48 }

/// Dopasowanie kamery do `points` w widoku `width`×`height` z marginesem `padding`: `nil`, gdy widok nie ma jeszcze rozmiaru (nie liczymy
/// ramki na pustym) albo nie ma punktów; jeden punkt lub bardzo krótki ślad → zbliżenie na punkt zamiast ramki o zerowej powierzchni;
/// margines nigdy nie przekracza połowy mniejszego boku widoku. Współrzędne spoza zakresu WGS84 (uszkodzona trasa) są pomijane.
public func cameraFit(_ points: [GeoPoint], width: Double, height: Double, padding: Double) -> CameraFit? {
    guard width > 0, height > 0 else { return nil }
    var south = Double.infinity, north = -Double.infinity, west = Double.infinity, east = -Double.infinity
    for point in points where abs(point.lat) <= 90 && abs(point.lon) <= 180 {
        south = min(south, point.lat)
        north = max(north, point.lat)
        west = min(west, point.lon)
        east = max(east, point.lon)
    }
    guard south <= north else { return nil }
    if north - south < tinySpanDegrees && east - west < tinySpanDegrees {
        return .point(GeoPoint(lat: (south + north) / 2, lon: (west + east) / 2))
    }
    let limit = max((min(width, height) - 1) / 2, 0)
    return .bounds(south: south, west: west, north: north, east: east, width: width, height: height, padding: min(max(padding, 0), limit))
}

// MARK: - Pinezki

/// Załącznik treningu jako kandydat na pinezkę: współrzędne i chwila wykonania, jeśli są.
public struct PinCandidate: Sendable, Hashable {
    public let attachmentId: String
    public let ownerId: String
    public let contentType: String
    public let capturedAt: Date?
    public let latitude: Double?
    public let longitude: Double?

    public init(attachmentId: String, ownerId: String, contentType: String, capturedAt: Date?, latitude: Double?, longitude: Double?) {
        self.attachmentId = attachmentId
        self.ownerId = ownerId
        self.contentType = contentType
        self.capturedAt = capturedAt
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Zapisany załącznik jako kandydat na pinezkę.
    public init(_ attachment: LocalAttachment) {
        self.init(
            attachmentId: attachment.id, ownerId: attachment.ownerId, contentType: attachment.contentType, capturedAt: attachment.capturedAt,
            latitude: attachment.latitude.map { NSDecimalNumber(decimal: $0).doubleValue },
            longitude: attachment.longitude.map { NSDecimalNumber(decimal: $0).doubleValue }
        )
    }
}

/// Pinezki mediów na trasie (ZAT-05): tylko zdjęcia i filmy z miejscem i chwilą wykonania, które mieszczą się w czasie jazdy
/// (`Track.startedAtMillis` do końca ostatniego punktu lub pauzy, krańce włącznie). Po przycięciu nagrania media spoza zakresu nie dają
/// pinezek.
public func mapPinsFor(_ track: Track, _ candidates: [PinCandidate]) -> [MapPin] {
    guard let last = track.points.last else { return [] }
    let from = track.startedAtMillis
    let to = max(last.tMillis, track.pauses.map(\.endMillis).max() ?? Int64.min)
    return candidates.compactMap { candidate in
        let video = candidate.contentType.hasPrefix("video/")
        guard video || candidate.contentType.hasPrefix("image/"), let lat = candidate.latitude, let lon = candidate.longitude,
              let captured = candidate.capturedAt
        else { return nil }
        let millis = InstantText.epochMillis(captured)
        guard millis >= from, millis <= to else { return nil }
        return MapPin(
            attachmentId: candidate.attachmentId, ownerId: candidate.ownerId, video: video, position: GeoPoint(lat: lat, lon: lon),
            capturedAt: captured
        )
    }
}
