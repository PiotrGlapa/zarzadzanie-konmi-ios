import Charts
import HorselyCore
import HorselyKit
import SwiftUI

// Sekcja „Statystyki jazdy” szczegółów treningu z nagraniem (Task 22 = Android 3.0.2 `RideStatsSection.kt`, STA-05, STA-06): ślad w kolorach
// chodów, przycięcie, pogoda, kafle, pasek i tabela chodów, wykres wysokości i prędkości w czasie oraz przyciski.

/// Działania sekcji. `onMap` (mapa jazdy na pełnym ekranie) i `onShareGpx` („Udostępnij trasę (GPX)”, MAP-06): przycisk pojawia się
/// tylko, gdy odpowiednie wywołanie jest podane.
struct RideStatsActions {
    var onMap: (() -> Void)?
    var onShareGpx: (() -> Void)?
    var onTrim: () -> Void = {}
    var onDelete: () -> Void = {}
    var onRecalculate: () -> Void = {}
}

/// Które przyciski sekcji są widoczne i aktywne.
struct RideStatsButtons: Equatable {
    let showsRecalculate: Bool
    let recalculateEnabled: Bool
    let showsMap: Bool
    let showsShareGpx: Bool
    let shareGpxEnabled: Bool
    let trimEnabled: Bool
    let deleteEnabled: Bool

    init(hasTrack: Bool, recalculateOffered: Bool, busy: Bool, actions: RideStatsActions) {
        showsRecalculate = recalculateOffered
        recalculateEnabled = !busy && hasTrack
        showsMap = actions.onMap != nil
        showsShareGpx = actions.onShareGpx != nil
        shareGpxEnabled = hasTrack
        trimEnabled = !busy && hasTrack
        deleteEnabled = !busy
    }
}

// MARK: - Teksty

/// Wartości i teksty sekcji — te same formy co w Androidzie.
enum RideStatsText {
    struct Tile: Equatable, Identifiable {
        let labelKey: String
        let value: String
        var id: String { labelKey }
    }

    /// Wiersz tabeli chodów; chód „postój” nie ma dystansu, prędkości ani rytmu w nagraniu.
    struct GaitRow: Equatable, Identifiable {
        let gait: Gait
        let time: String
        let kilometers: String
        let percent: String
        let speed: String
        let cadence: String
        var id: Gait { gait }
    }

    static func tiles(_ recording: Recording) -> [Tile] {
        let none = tr("ride_value_none")
        return [
            Tile(labelKey: "ride_distance", value: RideText.distance(recording.distanceMeters)),
            Tile(labelKey: "ride_time", value: RideText.duration(recording.totalSeconds)),
            Tile(labelKey: "ride_stats_moving_time", value: RideText.duration(recording.movingSeconds)),
            Tile(labelKey: "ride_stats_avg_speed", value: recording.avgMovingSpeedKmh.map { RideText.speed(double($0)) } ?? none),
            Tile(labelKey: "ride_stats_max_speed", value: recording.maxSpeedKmh.map { RideText.speed(double($0)) } ?? none),
            Tile(labelKey: "ride_stats_elevation", value: recording.elevationGainM.map { tr("ride_stats_elevation_value", $0) } ?? none),
            Tile(labelKey: "ride_stats_points", value: tr("ride_stats_points_value", plain(recording.loadPoints))),
        ]
    }

    /// Cztery wiersze: postój, stęp, kłus, galop; procenty czasu sumują się do 100.
    static func gaitRows(_ recording: Recording) -> [GaitRow] {
        let none = tr("ride_value_none")
        let values: [(gait: Gait, seconds: Int, meters: Int?, speed: Decimal?, cadence: Decimal?)] = [
            (.stop, recording.stoppedSeconds, nil, nil, nil),
            (.walk, recording.walkSeconds, recording.walkMeters, recording.walkAvgSpeedKmh, recording.walkAvgCadence),
            (.trot, recording.trotSeconds, recording.trotMeters, recording.trotAvgSpeedKmh, recording.trotAvgCadence),
            (.canter, recording.canterSeconds, recording.canterMeters, recording.canterAvgSpeedKmh, recording.canterAvgCadence),
        ]
        let percents = RideDetail.percentShares(values.map(\.seconds))
        return zip(values, percents).map { value, percent in
            GaitRow(
                gait: value.gait,
                time: RideText.duration(value.seconds),
                kilometers: value.meters.map { oneDecimal(Decimal($0) / 1000) } ?? none,
                percent: tr("ride_stats_percent_value", percent),
                speed: value.speed.map { oneDecimal($0) } ?? none,
                cadence: value.cadence.map { tr("ride_stats_cadence_value", rounded($0)) } ?? none
            )
        }
    }

    /// „Przycięto 4 min z początku” / „… z końca” / „… z początku i … z końca”; `nil`, gdy nic nie przycięto.
    static func trimmed(_ recording: Recording) -> String? {
        let start = recording.trimmedStartSeconds
        let end = recording.trimmedEndSeconds
        if start > 0 && end > 0 { return tr("ride_stats_trimmed_both", amount(start), amount(end)) }
        if start > 0 { return tr("ride_stats_trimmed_start", amount(start)) }
        if end > 0 { return tr("ride_stats_trimmed_end", amount(end)) }
        return nil
    }

    /// Ile odcięto: poniżej minuty w sekundach („45 s”), inaczej „4 min” / „1 h 05 min”.
    private static func amount(_ seconds: Int) -> String {
        seconds < 60 ? tr("ride_duration_seconds", seconds) : RideText.duration(seconds)
    }

    /// Wiersz pogody (POG): „Pogoda: 9°C (odcz. 6°C), wiatr 14 km/h”; `Pending` — „czekam na połączenie”; `Failed` — „niedostępna”;
    /// `None` i `Disabled` (jazda sprzed pogody albo wyłączone pobieranie) — brak wiersza.
    static func weather(_ recording: Recording) -> String? {
        switch recording.weatherStatus {
        case WeatherStatus.none, WeatherStatus.disabled: return nil
        case .pending: return tr("ride_weather_pending")
        case .failed: return tr("ride_weather_failed")
        case .fetched:
            var parts: [String] = []
            if let temperature = recording.weatherTempC {
                let text = tr("ride_weather_temperature", rounded(temperature))
                parts.append(recording.weatherFeelsLikeC.map { tr("ride_weather_feels_like", text, rounded($0)) } ?? text)
            }
            if let wind = recording.weatherWindKmh { parts.append(tr("ride_weather_wind", rounded(wind))) }
            if let precipitation = recording.weatherPrecipMm, precipitation > 0 {
                parts.append(tr("ride_weather_precipitation", oneDecimal(precipitation)))
            }
            if let humidity = recording.weatherHumidityPct { parts.append(tr("ride_weather_humidity", humidity)) }
            return parts.isEmpty ? tr("ride_weather_empty") : tr("ride_weather", parts.joined(separator: ", "))
        }
    }

    private static func double(_ value: Decimal) -> Double { NSDecimalNumber(decimal: value).doubleValue }

    private static func rounded(_ value: Decimal) -> Int { NSDecimalNumber(decimal: HalfUp.round(value, scale: 0)).intValue }

    /// Jedna cyfra po przecinku, połówka w górę.
    private static func oneDecimal(_ value: Decimal) -> String {
        DecimalText.text(HalfUp.setScale(value, scale: 1)).replacingOccurrences(of: ".", with: ",")
    }

    /// Liczba z przecinkiem bez zbędnych zer: `142.0` → „142”, `14.5` → „14,5”.
    private static func plain(_ value: Decimal) -> String {
        var text = DecimalText.text(value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text.replacingOccurrences(of: ".", with: ",")
    }
}

// MARK: - Sekcja

/// Sekcja „Statystyki jazdy”. Trasa (`track`) jest wczytywana osobno i może być niedostępna — wtedy statystyki z nagrania nadal są,
/// a zamiast śladu i wykresu stoi „Trasa niedostępna”.
struct RideStatsSection: View {
    let view: RecordingView
    let track: RideTrackState
    /// Progi chodów konia różnią się od użytych w nagraniu (STA-05): „Przelicz z obecnymi ustawieniami konia”.
    let recalculateOffered: Bool
    var actions = RideStatsActions()
    var busy = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let recording = view.recording
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("ride_stats_title")
            VStack(alignment: .leading, spacing: 12) {
                route(recording)
                if let text = RideStatsText.trimmed(recording) { note(text) }
                if let text = RideStatsText.weather(recording) {
                    Text(text).font(.body).foregroundStyle(HorselyColor.onBackground).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ride-stats-weather")
                }
                if view.pendingUpload { note(tr("ride_stats_pending_upload")) }
                tiles(recording)
                GaitBar(
                    stoppedSeconds: recording.stoppedSeconds, walkSeconds: recording.walkSeconds, trotSeconds: recording.trotSeconds,
                    canterSeconds: recording.canterSeconds
                )
                RideGaitTable(rows: RideStatsText.gaitRows(recording))
                if let route = track.track { RideProfileChart(track: route) }
                buttons
            }
            .padding(.top, Spacing.between)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func route(_ recording: Recording) -> some View {
        switch track {
        case .loading:
            Text("ride_stats_track_loading").font(.body).foregroundStyle(HorselyColor.onBackground)
        case .unavailable:
            Text("ride_stats_track_unavailable").font(.body).foregroundStyle(HorselyColor.onSurfaceVariant)
                .accessibilityIdentifier("ride-stats-track-unavailable")
        case let .ready(route):
            RideTrackPreview(track: route, segments: recording.segments)
                .frame(height: 200)
                .frame(maxWidth: .infinity)
                .background(HorselyColor.surfaceVariant)
                .clipShape(RoundedRectangle(cornerRadius: Spacing.cardRadius))
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(HorselyColor.onSurfaceVariant).fixedSize(horizontal: false, vertical: true)
    }

    /// Kafle po dwa w wierszu; przy największych czcionkach po jednym.
    private func tiles(_ recording: Recording) -> some View {
        let all = RideStatsText.tiles(recording)
        let columns = dynamicTypeSize.isAccessibilitySize ? 1 : 2
        let rows = stride(from: 0, to: all.count, by: columns).map { Array(all[$0 ..< min($0 + columns, all.count)]) }
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(alignment: .top, spacing: 12) {
                    ForEach(rows[index]) { tile in
                        RideTile(label: LocalizedStringKey(tile.labelKey), value: tile.value)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // Pusta druga połówka, żeby pojedynczy kafel nie rozciągał się na cały wiersz.
                    if rows[index].count < columns { Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
                }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        let state = RideStatsButtons(hasTrack: track.track != nil, recalculateOffered: recalculateOffered, busy: busy, actions: actions)
        if state.showsRecalculate {
            note(tr("ride_stats_recalculate_hint"))
            button("ride_stats_recalculate", id: "ride-stats-recalculate", enabled: state.recalculateEnabled, action: actions.onRecalculate)
        }
        // „Mapa” i „Udostępnij trasę (GPX)” obok siebie jak w Androidzie; przy największych czcionkach jeden pod drugim, żeby napisy nie
        // łamały się w środku słowa.
        if state.showsMap || state.showsShareGpx {
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if let open = actions.onMap { button("ride_stats_map", id: "ride-stats-map", enabled: true, action: open) }
                if let share = actions.onShareGpx { button("ride_stats_share_gpx", id: "ride-stats-gpx", enabled: state.shareGpxEnabled, action: share) }
            }
        }
        button("ride_stats_trim", id: "ride-stats-trim", enabled: state.trimEnabled, action: actions.onTrim)
        button("ride_stats_delete", id: "ride-stats-delete", role: .destructive, enabled: state.deleteEnabled, action: actions.onDelete)
    }

    private func button(_ key: LocalizedStringKey, id: String, role: ButtonRole? = nil, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Text(key).multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: Spacing.minTouchTarget)
        }
        .buttonStyle(.bordered)
        .tint(role == .destructive ? HorselyColor.error : HorselyColor.primary)
        .disabled(!enabled)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Tabela chodów

/// Tabela chodów: czas, kilometry, procent czasu, średnia prędkość i rytm (STA-02). Gdy tabela nie mieści się w szerokości (duża
/// czcionka), każdy chód ma własny blok. Dla VoiceOver wiersz to jeden element z nazwami kolumn.
struct RideGaitTable: View {
    let rows: [RideStatsText.GaitRow]

    private static let columns = ["ride_stats_col_time", "ride_stats_col_km", "ride_stats_col_percent", "ride_stats_col_speed", "ride_stats_col_cadence"]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            table
            blocks
        }
        .accessibilityIdentifier("ride-stats-gaits")
    }

    private var table: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                header("ride_stats_col_gait").frame(maxWidth: .infinity, alignment: .leading)
                ForEach(Self.columns, id: \.self) { header($0) }
            }
            .accessibilityHidden(true)
            ForEach(rows) { row in
                GridRow {
                    name(row.gait)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(spoken(row))
                    ForEach(Array(values(row).enumerated()), id: \.offset) { _, value in
                        cell(value).accessibilityHidden(true)
                    }
                }
            }
        }
    }

    private var blocks: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    name(row.gait)
                    Text(zip(Self.columns, values(row)).map { "\(tr($0)): \($1)" }.joined(separator: " · "))
                        .font(.footnote)
                        .foregroundStyle(HorselyColor.onBackground)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken(row))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func values(_ row: RideStatsText.GaitRow) -> [String] {
        [row.time, row.kilometers, row.percent, row.speed, row.cadence]
    }

    private func spoken(_ row: RideStatsText.GaitRow) -> String {
        ([RideText.gait(row.gait)] + zip(Self.columns, values(row)).map { "\(tr($0)): \($1)" }).joined(separator: ", ")
    }

    private func header(_ key: String) -> some View {
        Text(tr(key)).font(.caption2).foregroundStyle(HorselyColor.onSurfaceVariant).lineLimit(1)
    }

    private func cell(_ value: String) -> some View {
        Text(value).font(.caption).foregroundStyle(HorselyColor.onBackground).lineLimit(1)
    }

    private func name(_ gait: Gait) -> some View {
        HStack(spacing: 4) {
            Circle().fill(GaitColors.of(gait)).frame(width: 10, height: 10)
            Text(RideText.gait(gait)).font(.caption).foregroundStyle(HorselyColor.onBackground).lineLimit(1)
        }
    }
}

// MARK: - Wykres wysokości i prędkości

/// Opisy i punkty wykresu profilu jazdy.
struct RideProfileModel: Equatable {
    struct Point: Equatable, Identifiable {
        let id: Int
        /// Numer ciągłego odcinka — przerwa w danych przerywa linię.
        let run: Int
        let second: Double
        let value: Double
    }

    struct Panel: Equatable {
        let title: String
        let points: [Point]
        let low: Double
        let high: Double
    }

    let altitude: Panel?
    let speed: Panel?
    let totalSeconds: Double
    let startLabel: String
    let endLabel: String

    var isEmpty: Bool { altitude == nil && speed == nil }

    init(track: Track) {
        let series = RideDetail.profileSeries(track)
        totalSeconds = series.totalSeconds
        startLabel = RideStartPolicy.clock(0)
        endLabel = RideStartPolicy.clock(Self.integer(series.totalSeconds))
        if series.hasAltitude {
            let values = series.altitudeM.compactMap { $0 }
            let low = values.min() ?? 0
            let high = values.max() ?? 0
            altitude = Panel(
                title: tr("ride_stats_chart_altitude", Self.integer((low + 0.5).rounded(.down)), Self.integer((high + 0.5).rounded(.down))),
                points: Self.points(series.seconds, series.altitudeM), low: low, high: max(high, low + 10)
            )
        } else {
            altitude = nil
        }
        if series.hasSpeed {
            let high = series.speedKmh.compactMap { $0 }.max() ?? 0
            let tenths = Self.integer((max(0, high) * 10).rounded(.toNearestOrAwayFromZero))
            speed = Panel(
                title: tr("ride_stats_chart_speed", "\(tenths / 10),\(tenths % 10)"),
                points: Self.points(series.seconds, series.speedKmh), low: 0, high: max(high, 5)
            )
        } else {
            speed = nil
        }
    }

    /// Liczba całkowita bez ryzyka przerwania programu na skrajnych danych z uszkodzonej trasy.
    private static func integer(_ value: Double) -> Int {
        value.isFinite ? Int(min(max(value, -1e12), 1e12)) : 0
    }

    private static func points(_ seconds: [Double], _ values: [Double?]) -> [Point] {
        var result: [Point] = []
        var run = 0
        for (index, value) in values.enumerated() {
            guard let value else {
                run += 1
                continue
            }
            result.append(Point(id: index, run: run, second: seconds[index], value: value))
        }
        return result
    }
}

/// Wykres wysokości i prędkości w czasie (STA-06) — dwa pasy jeden pod drugim. Oś pozioma to czas jazdy bez pauz (wykresy raportów mają oś
/// dat, stąd osobny wykres). Wartości skrajne stoją w tekście nad pasem, więc linia i kolor nie są jedynym nośnikiem informacji.
struct RideProfileChart: View {
    private let model: RideProfileModel

    init(track: Track) {
        model = RideProfileModel(track: track)
    }

    var body: some View {
        if !model.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("ride_stats_chart_title").font(.subheadline.weight(.semibold)).foregroundStyle(HorselyColor.onBackground)
                if let panel = model.altitude { chart(panel, color: HorselyColor.tertiary) }
                if let panel = model.speed { chart(panel, color: HorselyColor.primary) }
                HStack {
                    Text(model.startLabel)
                    Spacer()
                    Text(model.endLabel)
                }
                .font(.caption2)
                .foregroundStyle(HorselyColor.onSurfaceVariant)
            }
            .accessibilityIdentifier("ride-stats-chart")
        }
    }

    @ViewBuilder
    private func chart(_ panel: RideProfileModel.Panel, color: Color) -> some View {
        Text(panel.title).font(.footnote).foregroundStyle(HorselyColor.onBackground).fixedSize(horizontal: false, vertical: true)
        Chart {
            RuleMark(y: .value("min", panel.low)).foregroundStyle(HorselyColor.outlineVariant)
            RuleMark(y: .value("max", panel.high)).foregroundStyle(HorselyColor.outlineVariant)
            ForEach(panel.points) { point in
                LineMark(x: .value("t", point.second), y: .value("v", point.value), series: .value("run", String(point.run)))
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
        .chartXScale(domain: 0 ... max(model.totalSeconds, 1))
        .chartYScale(domain: panel.low ... panel.high)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .frame(height: 72)
        .accessibilityHidden(true)
    }
}

// MARK: - Wiersz listy treningów

/// Ikona trasy i dystans w wierszu treningu z nagraniem (STA-06), np. „12,4 km”.
struct TrainingRouteLabel: View {
    let meters: Int

    var body: some View {
        HStack(spacing: 4) {
            HIcon(name: "route", size: 18)
            Text(RideText.distance(meters)).font(.footnote)
        }
        .foregroundStyle(HorselyColor.onSurfaceVariant)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(tr("ride_list_icon_description")), \(RideText.distance(meters))")
        .accessibilityIdentifier("training-route")
    }
}

// MARK: - Sekcja w szczegółach treningu

/// Sekcja nagrania w szczegółach treningu razem z potwierdzeniem usunięcia, ekranem przycinania i komunikatami. Kontener zostaje także po
/// usunięciu nagrania, żeby komunikat z „Cofnij” doszedł do ekranu.
struct TrainingRideSection: View {
    @Environment(AppEnvironment.self) private var environment
    let model: RideDetailModel
    /// Opis treningu dla pliku GPX.
    let gpx: RideGpxInfo
    let onMessage: (BannerMessage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let view = model.recording {
                RideStatsSection(
                    view: view, track: model.track, recalculateOffered: model.recalculateOffered,
                    actions: RideStatsActions(
                        onMap: { model.openMap() }, onShareGpx: { shareGpx() }, onTrim: { model.openTrim() },
                        onDelete: { model.requestDelete() }, onRecalculate: { Task { await model.recalculate() } }
                    ),
                    busy: model.busy
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: Binding(get: { model.gpxShare }, set: { if $0 == nil { model.finishGpxShare() } })) { file in
            GpxShareSheet(file: file.url) { model.finishGpxShare() }
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
        .alert(tr("ride_stats_delete_title"), isPresented: Binding(get: { model.confirmingDelete }, set: { if !$0 { model.cancelDelete() } })) {
            Button(tr("ride_stats_delete"), role: .destructive) { Task { await model.confirmDelete() } }
            Button(tr("ride_stats_delete_cancel"), role: .cancel) {}
        } message: {
            Text("ride_stats_delete_text")
        }
        .fullScreenCover(isPresented: Binding(get: { model.trimming }, set: { if !$0 { model.closeTrim() } })) {
            RideTrimCover(model: model)
        }
        .fullScreenCover(isPresented: Binding(get: { model.showingMap }, set: { if !$0 { model.closeMap() } })) {
            RideMapCover(trainingId: model.trainingId) { model.closeMap() }
                .environment(environment)
                .tint(HorselyColor.primary)
        }
        .onChange(of: model.result?.id) { _, _ in show() }
    }

    private func shareGpx() {
        let model = self.model
        let info = gpx
        Task {
            if let problem = await model.shareGpx(info) { onMessage(BannerMessage(text: problem)) }
        }
    }

    private func show() {
        guard let result = model.result else { return }
        let model = self.model
        let undo: (() -> Void)? = result.deletion.map { deletion in { Task { await model.undoDelete(deletion) } } }
        onMessage(BannerMessage(text: result.message, undo: undo))
        model.consumeResult()
    }
}

/// „Przytnij” ze szczegółów treningu: ten sam ekran co po jeździe, z progami zapisanymi w nagraniu.
struct RideTrimCover: View {
    let model: RideDetailModel

    var body: some View {
        NavigationStack {
            if let view = model.recording, let route = model.track.track {
                TrimView(
                    track: route, endedAtMillis: InstantText.epochMillis(view.recording.endedAt), params: view.recording.usedParameters(),
                    totalSeconds: view.recording.totalSeconds, refused: model.trimRefused, failure: model.trimFailure,
                    onApply: { start, end in Task { await model.applyTrim(cutStartSeconds: start, cutEndSeconds: end) } },
                    onBack: { model.closeTrim() }
                )
                // Po zmianie jazdy (czasy, punkty) suwaki zaczynają od zera — drugie „Zastosuj” nie przytnie tego samego kawałka jeszcze raz.
                // Sama nowa wersja nagrania (pogoda) ich nie zeruje.
                .id(RideDetailModel.TrackKey(view.recording).ride)
                .disabled(model.busy)
            } else {
                Group {
                    if model.track == .loading { ProgressView() } else { Text("ride_stats_track_unavailable") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(HorselyColor.background)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { RideBackButton { model.closeTrim() } }
                }
            }
        }
    }
}
