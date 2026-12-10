import HorselyCore
import HorselyKit
import MapKit
import SwiftUI
// `MapKit` ma własny (przestarzały) typ `MapPin` — import typu rozstrzyga, o który chodzi.
import struct HorselyCore.MapPin

// Mapa jazdy w MapKit (Task 23 = Android 3.0.2 `RideMapScreen.kt`, MAP-01…MAP-04, NAG-08, ZAT-05): mały podgląd na ekranie nagrywania i na
// karcie nagrania, pełny ekran ze szczegółów treningu z przełącznikiem widoku, legendą chodów, pinezkami zdjęć i filmów oraz informacją
// o dotkniętym punkcie śladu. Mapa NIE pokazuje pozycji użytkownika i nie prosi o lokalizację — rysuje tylko zapisany ślad. Kafle to Apple
// Maps (MapKit), bez klucza. Obliczenia są w `HorselyCore/Ride/RideMapModel.swift`; nic stąd nie trafia do dziennika.

extension EnvironmentValues {
    /// Czy rysować kafle MapKit. Wyłączane w testach migawkowych (kafle z sieci nie są powtarzalne) — wtedy zamiast mapy stoi sam ślad
    /// (`RideTrackPreview`), jak na Androidzie bez mapy.
    @Entry var rideMapTiles: Bool = true
}

/// Rodzaje podkładu z przełącznika „Satelita / Teren / Mapa”; domyślny jest satelitarny (MAP-01).
enum MapKind: String, CaseIterable, Identifiable {
    case satellite, terrain, plain

    var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .satellite: "ride_map_satellite"
        case .terrain: "ride_map_terrain"
        case .plain: "ride_map_plain"
        }
    }

    var style: MapStyle {
        switch self {
        case .satellite: .imagery
        case .terrain: .hybrid(elevation: .realistic)
        case .plain: .standard
        }
    }
}

extension GeoPoint {
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}

extension RideRegion {
    var coordinateRegion: MKCoordinateRegion {
        MKCoordinateRegion(center: center.coordinate, span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: longitudeDelta))
    }
}

// MARK: - Mały podgląd

/// Podgląd trasy w ekranie jazdy i na karcie nagrania: mapa satelitarna bez przełącznika, pinezek i gestów (nie przechwytuje przewijania).
/// Przed pierwszym punktem (jazda dopiero ruszyła) mapy nie ma — nie ma czego pokazać, a kafle widoku świata byłyby pobierane na próżno.
struct RideMapView: View {
    let track: Track
    var segments: [GaitSegment] = []

    @Environment(\.rideMapTiles) private var tiles
    @State private var model: RideMapModel?

    private struct Source: Equatable {
        let track: Track
        let segments: [GaitSegment]
    }

    var body: some View {
        if !tiles || track.points.isEmpty {
            RideTrackPreview(track: track, segments: segments)
        } else {
            Group {
                // Do czasu policzenia modelu stoi sam ślad; przy odświeżaniu trasy zostaje poprzednia mapa, więc podgląd nie miga.
                if let model {
                    RideMapBody(model: model, kind: .satellite, preview: true)
                        .allowsHitTesting(false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(tr("ride_map_description"))
                        .accessibilityIdentifier("ride-map-preview")
                } else {
                    RideTrackPreview(track: track, segments: segments)
                }
            }
            .task(id: Source(track: track, segments: segments)) {
                let built = await Self.build(track, segments)
                if !Task.isCancelled { model = built }
            }
        }
    }

    /// Polilinie i ich uproszczenie — poza głównym wątkiem.
    private nonisolated static func build(_ track: Track, _ segments: [GaitSegment]) async -> RideMapModel {
        RideMapModel(track: track, segments: segments)
    }
}

// MARK: - Pełny ekran

/// Stan ekranu mapy: trasa się wczytuje, jest niedostępna („Trasa niedostępna”) albo gotowa do rysowania.
enum RideMapState: Equatable {
    case loading
    case unavailable
    case ready(RideMapModel)
}

/// Model ekranu mapy treningu (Android `RideMapViewModel`): nagranie, jego trasa (z telefonu, a z programem także pobranie) i pinezki
/// z zapisanych załączników treningu. `reload` woła się po każdej zmianie danych; trasa jest czytana ponownie tylko po zmianie nagrania
/// (przycięcie, nowa wersja), nie po zmianie kolejki. Błąd odczytu to „Trasa niedostępna”. Bez wpisów w dzienniku.
@MainActor
@Observable
final class RideMapScreenModel {
    private(set) var state = RideMapState.loading

    @ObservationIgnored private let readRecording: @Sendable () async throws -> RecordingView?
    @ObservationIgnored private let readTrack: @Sendable (_ recordingId: String) async -> Track?
    @ObservationIgnored private let readAttachments: @Sendable () async throws -> [LocalAttachment]
    @ObservationIgnored private var recording: RecordingView?
    @ObservationIgnored private var attachments: [LocalAttachment] = []
    @ObservationIgnored private var track: Track?
    @ObservationIgnored private var trackKey: RideDetailModel.TrackKey?
    @ObservationIgnored private var hadTrack = false
    /// Należy do modelu, nie do zadania widoku: zapis pobranej trasy zmienia licznik danych i przerwałby zadanie widoku w połowie.
    @ObservationIgnored private var trackTask: Task<Void, Never>?
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private var buildGeneration = 0

    init(
        recording: @escaping @Sendable () async throws -> RecordingView?,
        track: @escaping @Sendable (_ recordingId: String) async -> Track?,
        attachments: @escaping @Sendable () async throws -> [LocalAttachment]
    ) {
        readRecording = recording
        readTrack = track
        readAttachments = attachments
    }

    convenience init(trainingId: String, recordings: RecordingRepository, attachments: AttachmentStore) {
        self.init(
            recording: { try await recordings.byTraining(trainingId) },
            track: { await recordings.track($0) },
            attachments: { try await attachments.savedAttachments(ownerId: trainingId) }
        )
    }

    /// Załącznik pinezki do podglądu.
    func attachment(_ id: String) -> LocalAttachment? { attachments.first { $0.id == id } }

    func reload() async {
        readGeneration += 1
        let mine = readGeneration
        let fresh: RecordingView?
        do {
            fresh = try await readRecording()
        } catch {
            if mine == readGeneration, !Task.isCancelled, state == .loading { state = .unavailable }
            return
        }
        // Nieudany odczyt załączników zostawia poprzednie pinezki.
        let files = (try? await readAttachments()) ?? attachments
        // Nowsze odczytanie już trwa albo się skończyło.
        guard mine == readGeneration, !Task.isCancelled else { return }
        recording = fresh
        attachments = files
        guard let fresh else {
            trackTask?.cancel()
            trackKey = nil
            track = nil
            hadTrack = false
            buildGeneration += 1
            state = .unavailable
            return
        }
        let key = RideDetailModel.TrackKey(fresh.recording)
        // Trasa, której brakowało, pojawiła się w telefonie — czytamy ją, choć nagranie się nie zmieniło.
        let arrived = state == .unavailable && fresh.hasTrack && !hadTrack
        hadTrack = fresh.hasTrack
        if key != trackKey || arrived {
            loadTrack(key)
        } else {
            await rebuild()
        }
    }

    /// Czeka na trwające wczytywanie trasy (testy).
    func waitForTrack() async {
        await trackTask?.value
    }

    private func loadTrack(_ key: RideDetailModel.TrackKey) {
        trackTask?.cancel()
        trackKey = key
        track = nil
        buildGeneration += 1
        state = .loading
        let read = readTrack
        trackTask = Task { [weak self] in
            let loaded = await read(key.recordingId)
            guard !Task.isCancelled, let self, self.trackKey == key else { return }
            guard let loaded, !loaded.points.isEmpty else {
                self.state = .unavailable
                return
            }
            self.track = loaded
            self.hadTrack = true
            await self.rebuild()
        }
    }

    /// Składa model z wczytanej trasy; sama zmiana załączników wymienia tylko pinezki.
    private func rebuild() async {
        guard let track, let recording else { return }
        let segments = recording.recording.segments
        let candidates = attachments.map { PinCandidate($0) }
        if case var .ready(model) = state, model.track == track, model.segments == segments {
            let pins = mapPinsFor(track, candidates)
            if pins != model.pins {
                model.pins = pins
                state = .ready(model)
            }
            return
        }
        buildGeneration += 1
        let mine = buildGeneration
        let model = await Self.build(track, segments, candidates)
        guard mine == buildGeneration else { return }
        state = .ready(model)
    }

    private nonisolated static func build(_ track: Track, _ segments: [GaitSegment], _ candidates: [PinCandidate]) async -> RideMapModel {
        RideMapModel(track: track, segments: segments, pins: mapPinsFor(track, candidates))
    }
}

/// „Mapa” ze szczegółów treningu: pełny ekran z modelem; dotknięcie pinezki otwiera podgląd załącznika.
struct RideMapCover: View {
    @Environment(AppEnvironment.self) private var environment
    let trainingId: String
    let onClose: () -> Void

    @State private var model: RideMapScreenModel?
    @State private var opened: LocalAttachment?

    var body: some View {
        NavigationStack {
            RideMapScreen(state: model?.state ?? .loading, onBack: onClose) { pin in opened = model?.attachment(pin.attachmentId) }
        }
        .task(id: environment.dataRevision) { await reload() }
        .sheet(item: $opened) { attachment in
            AttachmentViewer(attachment: attachment).environment(environment)
        }
    }

    private func reload() async {
        let current = model ?? RideMapScreenModel(trainingId: trainingId, recordings: environment.recordings, attachments: environment.attachments)
        model = current
        await current.reload()
    }
}

/// Ekran mapy bez źródeł danych (migawki podają stałe stany).
struct RideMapScreen: View {
    let state: RideMapState
    var onBack: () -> Void = {}
    var onOpenPin: (MapPin) -> Void = { _ in }

    var body: some View {
        Group {
            switch state {
            case .loading:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("ride_stats_track_loading").font(.body).foregroundStyle(HorselyColor.onBackground)
                }
            case .unavailable:
                Text("ride_stats_track_unavailable")
                    .font(.body)
                    .foregroundStyle(HorselyColor.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .padding(Spacing.screenEdge)
                    .accessibilityIdentifier("ride-map-unavailable")
            case let .ready(model):
                RideMapContent(model: model, onOpenPin: onOpenPin)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(HorselyColor.background)
        .navigationTitle("ride_map_title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { RideBackButton(action: onBack) }
        }
    }
}

/// Mapa na pełnym ekranie: ślad, pinezki, informacja o punkcie, przełącznik widoku i legenda.
struct RideMapContent: View {
    /// Nad mapą miejsca jest mało: przy największym tekście legenda i informacja o punkcie nie mogą zasłonić śladu (około 200%).
    private static let overlayTypeSizes = ...DynamicTypeSize.accessibility2

    let model: RideMapModel
    var onOpenPin: (MapPin) -> Void = { _ in }

    @Environment(\.rideMapTiles) private var tiles
    @State private var kind = MapKind.satellite
    @State private var selected: PointInfo?

    var body: some View {
        Group {
            if tiles {
                RideMapBody(model: model, kind: kind, preview: false, selected: selected, onOpenPin: onOpenPin) { selected = $0 }
                    .accessibilityIdentifier("ride-map")
            } else {
                RideTrackPreview(track: model.track, segments: model.segments)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(HorselyColor.surfaceVariant)
            }
        }
        // Przełącznik i legenda leżą nad mapą, a kamera dopasowuje ślad do miejsca pod nimi.
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: Spacing.between) {
                MapTypeSwitcher(selection: $kind)
                GaitLegend(gaits: model.gaits)
            }
            .padding(Spacing.screenEdge)
            .dynamicTypeSize(Self.overlayTypeSizes)
        }
        .overlay(alignment: .bottom) {
            if let selected {
                PointBalloon(info: selected)
                    .dynamicTypeSize(Self.overlayTypeSizes)
                    .padding(.horizontal, Spacing.screenEdge)
                    // Podpis map Apple w lewym dolnym rogu zostaje widoczny.
                    .padding(.bottom, 32)
            }
        }
        .onChange(of: model.track) { selected = nil }
        .onChange(of: model.segments) { selected = nil }
    }
}

// MARK: - Mapa

/// Wspólne ciało mapy pełnoekranowej i podglądu: polilinia na każdy odcinek chodu, znaczniki startu i mety, a na pełnym ekranie także
/// pinezki i zaznaczony punkt. Bez pozycji użytkownika (`UserAnnotation`) — mapa nie włącza lokalizacji.
struct RideMapBody: View {
    let model: RideMapModel
    let kind: MapKind
    let preview: Bool
    var selected: PointInfo?
    var onOpenPin: (MapPin) -> Void = { _ in }
    var onSelect: (PointInfo?) -> Void = { _ in }

    @State private var position = MapCameraPosition.automatic
    @State private var size = CGSize.zero

    /// Szerokość dotknięcia palcem, z której mapa szuka punktu śladu (Android `TAP_DP`).
    private static let tapPoints: CGFloat = 24
    private static let pinHitPoints: CGFloat = 22

    var body: some View {
        let fit = cameraFit(model.fitPoints, width: size.width, height: size.height, padding: fitPadding(preview: preview))
        MapReader { proxy in
            Map(position: $position, interactionModes: interactionModes) {
                trackLines
                endMarkers
                if !preview {
                    pinMarkers
                    selectionMarker
                }
            }
            .mapStyle(kind.style)
            .mapControlVisibility(preview ? .hidden : .automatic)
            .onTapGesture(coordinateSpace: .local) { location in
                if !preview { tapped(location, proxy) }
            }
        }
        .onGeometryChange(for: CGSize.self) { geometry in geometry.size } action: { size = $0 }
        // Kamera przesuwa się tylko, gdy zmienia się dopasowanie (ślad albo rozmiar) — nie po każdej zmianie pinezek.
        .onChange(of: fit, initial: true) { _, fit in
            if let fit { position = .region(fit.region.coordinateRegion) }
        }
    }

    /// Podgląd bez gestów; pełny ekran bez pochylania (jak Android).
    private var interactionModes: MapInteractionModes { preview ? [] : [.pan, .zoom, .rotate] }

    @MapContentBuilder private var trackLines: some MapContent {
        ForEach(model.drawn.indices, id: \.self) { index in
            MapPolyline(coordinates: model.drawn[index].points.map(\.coordinate))
                .stroke(
                    model.drawn[index].gait.map(GaitColors.of) ?? HorselyColor.primary,
                    style: StrokeStyle(lineWidth: preview ? 3 : 5, lineCap: .round, lineJoin: .round)
                )
        }
    }

    @MapContentBuilder private var endMarkers: some MapContent {
        if let start = model.start {
            Annotation(tr("ride_map_start"), coordinate: start.coordinate) {
                RideMapMarker(color: GaitColors.mapStart, icon: "play_arrow").accessibilityLabel(tr("ride_map_start"))
            }
            .annotationTitles(.hidden)
        }
        if let finish = model.finish, finish != model.start {
            Annotation(tr("ride_map_finish"), coordinate: finish.coordinate) {
                RideMapMarker(color: GaitColors.mapFinish, icon: "stop").accessibilityLabel(tr("ride_map_finish"))
            }
            .annotationTitles(.hidden)
        }
    }

    @MapContentBuilder private var pinMarkers: some MapContent {
        ForEach(model.pins, id: \.attachmentId) { pin in
            Annotation(Self.title(pin), coordinate: pin.position.coordinate) {
                Button { onOpenPin(pin) } label: {
                    RideMapMarker(color: GaitColors.mapPin, icon: pin.video ? "videocam" : "photo_camera", size: 32)
                        .frame(width: Spacing.minTouchTarget, height: Spacing.minTouchTarget)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.title(pin))
                .accessibilityIdentifier("ride-map-pin")
            }
            .annotationTitles(.hidden)
        }
    }

    @MapContentBuilder private var selectionMarker: some MapContent {
        if let selected {
            Annotation(tr("ride_map_description"), coordinate: selected.position.coordinate) {
                RideMapMarker(color: GaitColors.mapSelected, size: 18).allowsHitTesting(false).accessibilityHidden(true)
            }
            .annotationTitles(.hidden)
        }
    }

    /// „Zdjęcie, 14:05” / „Film, 14:05” (strefa telefonu).
    static func title(_ pin: MapPin) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "pl_PL")
        formatter.dateFormat = "HH:mm"
        return tr(pin.video ? "ride_card_media_video" : "ride_card_media_photo", formatter.string(from: pin.capturedAt))
    }

    /// Dotknięcie pinezki otwiera załącznik; inne miejsce szuka punktu śladu w promieniu palca (daleko od śladu — nic nie zaznacza).
    private func tapped(_ location: CGPoint, _ proxy: MapProxy) {
        let hit = model.pins.first { pin in
            guard let at = proxy.convert(pin.position.coordinate, to: .local) else { return false }
            return hypot(at.x - location.x, at.y - location.y) <= Self.pinHitPoints
        }
        if let hit {
            onOpenPin(hit)
            return
        }
        guard let here = proxy.convert(location, from: .local),
              let edge = proxy.convert(CGPoint(x: location.x + Self.tapPoints, y: location.y), from: .local)
        else {
            onSelect(nil)
            return
        }
        let tolerance = haversineMeters(here.latitude, here.longitude, edge.latitude, edge.longitude)
        onSelect(model.nearest(lat: here.latitude, lon: here.longitude, maxMeters: tolerance))
    }
}

/// Znacznik na mapie: kropka w kolorze z białą obwódką i opcjonalną ikoną.
struct RideMapMarker: View {
    let color: Color
    var icon: String?
    var size: CGFloat = 28

    var body: some View {
        ZStack {
            Circle().fill(color)
            Circle().strokeBorder(.white, lineWidth: 2)
            if let icon { HIcon(name: icon, size: size * 0.6).foregroundStyle(.white) }
        }
        .frame(width: size, height: size)
        .accessibilityElement()
    }
}

// MARK: - Przełącznik, legenda, informacja o punkcie

/// Przełącznik „Satelita / Teren / Mapa” (MAP-01).
struct MapTypeSwitcher: View {
    @Binding var selection: MapKind

    var body: some View {
        Picker(tr("ride_map_title"), selection: $selection) {
            ForEach(MapKind.allCases) { kind in
                Text(tr(kind.labelKey)).tag(kind)
            }
        }
        .pickerStyle(.segmented)
        .background(HorselyColor.background.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("ride-map-type")
    }
}

/// Legenda chodów występujących na trasie: kolor i nazwa (kolor nigdy nie jest jedynym nośnikiem informacji).
struct GaitLegend: View {
    let gaits: [Gait]

    var body: some View {
        if !gaits.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.screenEdge) { items }
                VStack(alignment: .leading, spacing: 4) { items }
            }
            .padding(.horizontal, Spacing.cardPadding)
            .padding(.vertical, Spacing.between)
            .background(HorselyColor.background.opacity(0.9), in: RoundedRectangle(cornerRadius: Spacing.cardRadius))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("ride-map-legend")
        }
    }

    @ViewBuilder private var items: some View {
        ForEach(gaits, id: \.self) { gait in
            HStack(spacing: 6) {
                Circle().fill(GaitColors.of(gait)).frame(width: 12, height: 12)
                Text(RideText.gait(gait)).font(.subheadline).foregroundStyle(HorselyColor.onBackground).lineLimit(1)
            }
        }
    }
}

/// Informacja po dotknięciu śladu: czas jazdy, prędkość i chód w tym punkcie (MAP-03).
struct PointBalloon: View {
    let info: PointInfo

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top) {
                time
                Spacer(minLength: Spacing.between)
                speed
                Spacer(minLength: Spacing.between)
                gait
            }
            VStack(alignment: .leading, spacing: Spacing.between) {
                time
                speed
                gait
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Spacing.cardPadding)
        .frame(maxWidth: .infinity)
        .background(HorselyColor.background, in: RoundedRectangle(cornerRadius: Spacing.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Spacing.cardRadius).stroke(HorselyColor.outlineVariant))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ride-map-point")
    }

    private var time: some View { value("ride_time", RideStartPolicy.clock(info.elapsedSeconds)) }
    private var speed: some View { value("ride_speed", info.speedKmh.map(RideText.speed) ?? tr("ride_value_none")) }
    private var gait: some View { value("ride_gait", info.gait.map(RideText.gait) ?? tr("ride_value_none")) }

    private func value(_ label: LocalizedStringKey, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(HorselyColor.onSurfaceVariant)
            Text(text).font(.headline).foregroundStyle(HorselyColor.onBackground).lineLimit(1)
        }
    }
}
