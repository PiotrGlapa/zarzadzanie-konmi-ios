import HorselyCore
import HorselyKit
import MapKit
import SwiftUI

// Sekcja „Mapa tras” raportu „Analiza jazd” (RAJ-02 p. 7; Android 3.0.2 `RideRoutesMap.kt`): wszystkie trasy filtra na jednej mapie
// MapKit, jednym półprzezroczystym kolorem, więc miejsca często odwiedzane wychodzą ciemniejsze. Mapa nie przyjmuje gestów, nie pokazuje
// pozycji użytkownika i nie prosi o lokalizację. Bez wpisów w dzienniku — współrzędne nie mogą tam trafić.

/// Trasy do narysowania: `lines` — polilinie wszystkich wczytanych tras (po uproszczeniu; ślad urywa się w pauzach); `loaded` z `total`
/// tras jest na mapie, a `remaining` brakujących w telefonie nie pobrano automatycznie (limit) — można je pobrać na żądanie.
struct RideRoutesDrawing: Equatable, Sendable {
    let lines: [[GeoPoint]]
    let loaded: Int
    let total: Int
    var remaining = 0

    var fitPoints: [GeoPoint] { lines.flatMap { $0 } }
}

/// Stan sekcji: raport nie ma tras, trasy się wczytują albo gotowe (także gdy żadnej nie udało się wczytać).
enum RideRoutesState: Equatable, Sendable {
    case hidden
    case loading(loaded: Int, total: Int)
    case ready(RideRoutesDrawing)
}

/// Wczytuje trasy raportu po kilka naraz, poza wątkiem głównym (Android `RideRoutesViewModel`). Trasa, której nie ma i nie da się pobrać,
/// jest pomijana (liczy się w `total`). Każda jest upraszczana od razu po wczytaniu do swojej części puli punktów, więc pamięć nie rośnie
/// z liczbą jazd.
///
/// Pobieranie z programu jest ograniczone: trasy obecne w telefonie wczytują się zawsze i nie liczą się do limitu, z brakujących sam
/// pobiera się najwyżej `autoDownloadLimit` NAJNOWSZYCH (raport podaje trasy rosnąco po dacie), resztę dopiero `downloadRest`. Wczytane
/// trasy model pamięta, a kolejne `show` z tą samą listą ponawia tylko brakujące.
@MainActor
@Observable
final class RideRoutesModel {
    static let autoDownloadLimit = 30
    /// Ile tras wczytuje się naraz (pobranie z programu to osobne żądania).
    private static let concurrency = 4
    /// Pula punktów wszystkich tras razem i granice dla jednej trasy: kilka tras — jak mapa jazdy, setki — kształt w zarysie.
    private static let maxTotalPoints = 20_000
    private static let minRoutePoints = 150
    private static let maxRoutePoints = 2_000

    private(set) var state = RideRoutesState.hidden

    @ObservationIgnored private let track: @Sendable (RideRoute) async -> Track?
    @ObservationIgnored private let isLocal: @Sendable (RideRoute) async -> Bool
    @ObservationIgnored private var shown: [RideRoute]?
    @ObservationIgnored private var downloadAll = false
    /// Brakujące trasy pobierane automatycznie, ustalone przy pierwszym wczytaniu listy (kolejne `show` nie dobierają następnych).
    @ObservationIgnored private var automatic: Set<String>?
    /// Wczytane trasy (uproszczone polilinie) według trasy raportu — klucz niesie wersję nagrania, więc nagranie zmienione w programie
    /// (np. przycięte) wczytuje się od nowa, a trasa poprzedniej wersji nie zostaje na mapie.
    @ObservationIgnored private var cache: [RideRoute: [[GeoPoint]]] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var running = false
    /// Numer wczytywania: wyniki przerwanego niczego nie zmieniają.
    @ObservationIgnored private var generation = 0

    /// `track` — trasa nagrania (z telefonu, a brakującą może pobrać z programu), `isLocal` — czy jest już w telefonie.
    init(track: @escaping @Sendable (RideRoute) async -> Track?, isLocal: @escaping @Sendable (RideRoute) async -> Bool) {
        self.track = track
        self.isLocal = isLocal
    }

    convenience init(recordings: RecordingRepository) {
        // `RecordingRepository.track` czyta aktualną trasę z telefonu, a brakującą albo starszą niż nagranie pobiera z programu
        // (`hasTrack` nie liczy starej trasy jako obecnej), więc limit i „Pobierz pozostałe trasy” działają także po zmianie nagrania.
        self.init(track: { await recordings.track($0.recordingId) }, isLocal: { await recordings.hasTrack($0.recordingId) })
    }

    /// Pokazuje `routes`: nowa lista zaczyna od początku (limit pobierania liczy się od nowa), ta sama ponawia tylko brakujące trasy
    /// (bez zmiany stanu, gdy wczytywanie trwa albo nie ma czego próbować); pusta lista — brak mapy.
    func show(_ routes: [RideRoute]) {
        if routes != shown {
            shown = routes
            downloadAll = false
            automatic = nil
            cancel()
            let wanted = Set(routes)
            cache = cache.filter { wanted.contains($0.key) }
            if routes.isEmpty {
                state = .hidden
                return
            }
        } else if running || routes.allSatisfy({ cache[$0] != nil }) {
            return
        }
        load(routes)
    }

    /// Pobiera także brakujące trasy, które pominął limit („Pobierz pozostałe trasy”).
    func downloadRest() {
        guard let routes = shown, !routes.isEmpty else { return }
        downloadAll = true
        cancel()
        load(routes)
    }

    /// Czeka na trwające wczytywanie (testy).
    func wait() async {
        await task?.value
    }

    private func cancel() {
        generation += 1
        task?.cancel()
        running = false
    }

    private func load(_ routes: [RideRoute]) {
        generation += 1
        let mine = generation
        running = true
        let pending = routes.filter { cache[$0] == nil }
        let budget = min(max(Self.maxTotalPoints / routes.count, Self.minRoutePoints), Self.maxRoutePoints)
        let size = Self.concurrency
        let track = track
        let isLocal = isLocal
        // Zadanie trzyma model tylko między oczekiwaniami: po zamknięciu ekranu pobieranie kończy się na bieżącej porcji.
        task = Task { [weak self] in
            var local: [RideRoute] = []
            var remote: [RideRoute] = []
            for route in pending {
                if await isLocal(route) { local.append(route) } else { remote.append(route) }
            }
            guard let attempt = self?.begin(routes, local: local, remote: remote, generation: mine) else { return }
            var done = 0
            for start in stride(from: 0, to: attempt.routes.count, by: size) {
                let chunk = Array(attempt.routes[start ..< min(start + size, attempt.routes.count)])
                let results = await Self.simplified(chunk, budget: budget, track: track)
                done += chunk.count
                guard self?.store(results, done: done, of: attempt.routes.count, generation: mine) == true else { return }
            }
            self?.finish(routes, remaining: attempt.remaining, generation: mine)
        }
    }

    /// Które z brakujących tras teraz wczytać; `nil` — nie ma czego (stan jest już ustawiony) albo wczytywanie jest nieaktualne.
    private func begin(_ routes: [RideRoute], local: [RideRoute], remote: [RideRoute], generation mine: Int)
        -> (routes: [RideRoute], remaining: Int)?
    {
        guard mine == generation else { return nil }
        let allowed: Set<String>
        if let automatic {
            allowed = automatic
        } else {
            allowed = Set(remote.suffix(Self.autoDownloadLimit).map(\.recordingId))
            automatic = allowed
        }
        let download = downloadAll ? remote : remote.filter { allowed.contains($0.recordingId) }
        let attempt = local + download
        let remaining = remote.count - download.count
        if attempt.isEmpty, case .ready = state {
            finish(routes, remaining: remaining, generation: mine)
            return nil
        }
        state = .loading(loaded: 0, total: attempt.count)
        return (attempt, remaining)
    }

    private func store(_ results: [RideRoute: [[GeoPoint]]], done: Int, of total: Int, generation mine: Int) -> Bool {
        guard mine == generation else { return false }
        cache.merge(results) { _, new in new }
        if done < total { state = .loading(loaded: done, total: total) }
        return true
    }

    private func finish(_ routes: [RideRoute], remaining: Int, generation mine: Int) {
        guard mine == generation else { return }
        running = false
        state = .ready(RideRoutesDrawing(
            lines: routes.flatMap { cache[$0] ?? [] },
            loaded: routes.filter { cache[$0] != nil }.count,
            total: routes.count,
            remaining: remaining
        ))
    }

    /// Porcja tras równolegle, poza wątkiem głównym: odczyt, polilinie i uproszczenie.
    private nonisolated static func simplified(_ routes: [RideRoute], budget: Int, track: @escaping @Sendable (RideRoute) async -> Track?) async
        -> [RideRoute: [[GeoPoint]]]
    {
        await withTaskGroup(of: (RideRoute, [[GeoPoint]]?).self) { group in
            for route in routes {
                group.addTask {
                    guard let loaded = await track(route) else { return (route, nil) }
                    let lines = RideMapModel(track: loaded, segments: []).polylines
                    return (route, decimatePolylines(lines, maxPoints: budget).map(\.points))
                }
            }
            var results: [RideRoute: [[GeoPoint]]] = [:]
            for await (route, lines) in group {
                if let lines { results[route] = lines }
            }
            return results
        }
    }
}

// MARK: - Widok

/// Jeden półprzezroczysty kolor wszystkich tras (kolor chodu nie ma tu znaczenia).
enum RideRoutesStyle {
    static let color = Color(red: 216.0 / 255, green: 27.0 / 255, blue: 96.0 / 255)
    static let opacity = 0.5
    static let lineWidth: CGFloat = 3
    static let height: CGFloat = 260
}

/// Stan wczytywania, mapa tras i informacje o trasach, których nie udało się pobrać.
struct RideRoutesSection: View {
    let state: RideRoutesState
    var onDownloadRest: () -> Void = {}

    @Environment(\.rideMapTiles) private var tiles

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            switch state {
            case .hidden:
                EmptyView()
            case let .loading(loaded, total):
                HStack(spacing: Spacing.cardPadding) {
                    ProgressView()
                    Text(tr("ride_analysis_routes_loading", loaded, total)).font(.subheadline)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("ride-routes-loading")
            case let .ready(drawing):
                ready(drawing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func ready(_ drawing: RideRoutesDrawing) -> some View {
        if drawing.lines.isEmpty {
            notice(tr("ride_analysis_routes_none"))
        } else {
            Group {
                if tiles {
                    RideRoutesMap(drawing: drawing)
                } else {
                    RideRoutesCanvas(lines: drawing.lines)
                }
            }
            .frame(height: RideRoutesStyle.height)
            .clipShape(RoundedRectangle(cornerRadius: Spacing.cardRadius))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tr("ride_analysis_routes_description", drawing.loaded))
            .accessibilityIdentifier("ride-routes-map")
            if drawing.loaded < drawing.total { notice(tr("ride_analysis_routes_partial", drawing.loaded, drawing.total)) }
        }
        if drawing.remaining > 0 {
            Button(tr("ride_analysis_routes_download_rest", drawing.remaining), action: onDownloadRest)
                .buttonStyle(.bordered)
                .tint(HorselyColor.primary)
                .frame(minHeight: Spacing.minTouchTarget)
                .accessibilityIdentifier("ride-routes-download")
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(HorselyColor.onSurfaceVariant).accessibilityIdentifier("ride-routes-notice")
    }
}

/// Mapa satelitarna bez gestów (nie przechwytuje przewijania raportu), kamera dopasowana do wszystkich tras.
private struct RideRoutesMap: View {
    let drawing: RideRoutesDrawing

    @State private var position = MapCameraPosition.automatic
    @State private var size = CGSize.zero

    var body: some View {
        let fit = cameraFit(drawing.fitPoints, width: size.width, height: size.height, padding: fitPadding(preview: true))
        Map(position: $position, interactionModes: []) {
            ForEach(drawing.lines.indices, id: \.self) { index in
                MapPolyline(coordinates: drawing.lines[index].map(\.coordinate))
                    .stroke(
                        RideRoutesStyle.color.opacity(RideRoutesStyle.opacity),
                        style: StrokeStyle(lineWidth: RideRoutesStyle.lineWidth, lineCap: .round, lineJoin: .round)
                    )
            }
        }
        .mapStyle(.imagery)
        .mapControlVisibility(.hidden)
        .allowsHitTesting(false)
        .onGeometryChange(for: CGSize.self) { geometry in geometry.size } action: { size = $0 }
        .onChange(of: fit, initial: true) { _, fit in
            if let fit { position = .region(fit.region.coordinateRegion) }
        }
    }
}

/// Trasy bez kafli (testy migawkowe): wszystkie w jednym rzucie równoodległościowym, z tą samą półprzezroczystością.
struct RideRoutesCanvas: View {
    let lines: [[GeoPoint]]

    var body: some View {
        Canvas { context, size in
            let points = lines.flatMap { $0 }
            guard let first = points.first else { return }
            let inset: CGFloat = 16
            let minLat = points.map(\.lat).min() ?? first.lat, maxLat = points.map(\.lat).max() ?? first.lat
            let minLon = points.map(\.lon).min() ?? first.lon, maxLon = points.map(\.lon).max() ?? first.lon
            let lonScale = cos((minLat + maxLat) / 2 * .pi / 180)
            let spanX = max((maxLon - minLon) * lonScale, 1e-9)
            let spanY = max(maxLat - minLat, 1e-9)
            let width = max(size.width - 2 * inset, 1), height = max(size.height - 2 * inset, 1)
            let scale = min(width / spanX, height / spanY)
            let offsetX = inset + (width - spanX * scale) / 2
            let offsetY = inset + (height - spanY * scale) / 2
            func position(_ point: GeoPoint) -> CGPoint {
                CGPoint(x: offsetX + (point.lon - minLon) * lonScale * scale, y: offsetY + (maxLat - point.lat) * scale)
            }
            for line in lines {
                guard let start = line.first else { continue }
                var path = Path()
                path.move(to: position(start))
                for point in line.dropFirst() { path.addLine(to: position(point)) }
                context.stroke(
                    path, with: .color(RideRoutesStyle.color.opacity(RideRoutesStyle.opacity)),
                    style: StrokeStyle(lineWidth: RideRoutesStyle.lineWidth, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .background(HorselyColor.surfaceVariant)
    }
}
