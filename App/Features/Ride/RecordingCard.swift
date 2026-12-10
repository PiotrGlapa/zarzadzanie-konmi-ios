import HorselyCore
import HorselyKit
import SwiftUI

// Karta „Nagranie” nad formularzem treningu z jazdy (Task 21 = Android 3.0.2 `RecordingCard.kt`, NAG-20): mała mapa ze śladem w kolorach
// chodów (`RideMapView`), dystans, czas, pasek chodów, informacja o przycięciu, „Przytnij” i „Załączniki z jazdy (N)”.

/// Karta „Nagranie”. „Przytnij” jest nieaktywne dla jazdy, której nie da się zapisać (mniej niż 2 punkty); lista plików — gdy są pliki.
struct RecordingCard: View {
    let ride: FinishedRide
    var onTrim: () -> Void = {}
    var onMedia: () -> Void = {}

    var body: some View {
        let stats = ride.stats
        VStack(alignment: .leading, spacing: 12) {
            Text("ride_card_title").font(.headline).foregroundStyle(HorselyColor.onBackground).accessibilityAddTraits(.isHeader)
            RideMapView(track: ride.track, segments: stats.segments)
                .frame(height: 160)
                .frame(maxWidth: .infinity)
                .background(HorselyColor.surfaceVariant)
                .clipShape(RoundedRectangle(cornerRadius: Spacing.cardRadius))
            HStack(alignment: .top, spacing: 24) {
                RideTile(label: "ride_distance", value: RideText.distance(stats.distanceMeters))
                RideTile(label: "ride_time", value: RideText.duration(stats.totalSeconds))
            }
            GaitBar(stoppedSeconds: stats.stoppedSeconds, walkSeconds: stats.walkSeconds, trotSeconds: stats.trotSeconds, canterSeconds: stats.canterSeconds)
            if ride.trimmedStartSeconds > 0 || ride.trimmedEndSeconds > 0 {
                Text(tr("ride_card_trimmed", RideStartPolicy.clock(ride.trimmedStartSeconds), RideStartPolicy.clock(ride.trimmedEndSeconds)))
                    .font(.footnote)
                    .foregroundStyle(HorselyColor.onSurfaceVariant)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { trimButton; mediaButton }
                VStack(alignment: .leading, spacing: 12) { trimButton; mediaButton }
            }
        }
        .padding(Spacing.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HorselyColor.background, in: RoundedRectangle(cornerRadius: Spacing.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Spacing.cardRadius).stroke(HorselyColor.outlineVariant))
        .accessibilityIdentifier("recording-card")
    }

    private var trimButton: some View {
        Button(action: onTrim) {
            Text("ride_card_trim").frame(minHeight: Spacing.minTouchTarget)
        }
        .buttonStyle(.bordered)
        .disabled(!ride.canSave)
        .accessibilityIdentifier("recording-trim")
    }

    private var mediaButton: some View {
        Button(action: onMedia) {
            Text(tr("ride_card_media", ride.media.count)).frame(minHeight: Spacing.minTouchTarget)
        }
        .buttonStyle(.bordered)
        .disabled(ride.media.isEmpty)
        .accessibilityIdentifier("recording-media")
    }
}

/// Kafel: opis i wartość.
struct RideTile: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(HorselyColor.onSurfaceVariant)
            Text(value).font(.title2.weight(.semibold)).foregroundStyle(HorselyColor.onBackground)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Pasek chodów: odcinki proporcjonalne do czasu postoju, stępa, kłusa i galopu w kolorach `GaitColors`; pod nim nazwy z czasem — kolor nigdy
/// nie jest jedynym nośnikiem informacji. Chody bez czasu nie pojawiają się.
struct GaitBar: View {
    let stoppedSeconds: Int
    let walkSeconds: Int
    let trotSeconds: Int
    let canterSeconds: Int

    private var parts: [GaitPart] {
        [GaitPart(gait: .stop, seconds: stoppedSeconds), GaitPart(gait: .walk, seconds: walkSeconds), GaitPart(gait: .trot, seconds: trotSeconds),
         GaitPart(gait: .canter, seconds: canterSeconds)].filter { $0.seconds > 0 }
    }

    var body: some View {
        let parts = self.parts
        if !parts.isEmpty {
            let total = CGFloat(parts.reduce(0) { $0 + $1.seconds })
            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        ForEach(parts, id: \.gait) { part in
                            GaitColors.of(part.gait).frame(width: geometry.size.width * CGFloat(part.seconds) / total)
                        }
                    }
                }
                .frame(height: 10)
                .clipShape(Capsule())
                .accessibilityHidden(true)
                FlowLegend(parts: parts)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("gait-bar")
        }
    }
}

/// Czas jednego chodu na pasku.
struct GaitPart: Hashable {
    let gait: Gait
    let seconds: Int
}

/// Legenda paska chodów: kropka koloru i „Stęp 12 min”; gdy nie mieści się w wierszu — w kolumnie.
private struct FlowLegend: View {
    let parts: [GaitPart]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { items }
            VStack(alignment: .leading, spacing: 4) { items }
        }
    }

    @ViewBuilder private var items: some View {
        ForEach(parts, id: \.gait) { part in
            HStack(spacing: 4) {
                Circle().fill(GaitColors.of(part.gait)).frame(width: 10, height: 10)
                Text(tr("ride_gait_share", RideText.gait(part.gait), RideText.duration(part.seconds)))
                    .font(.footnote)
                    .foregroundStyle(HorselyColor.onBackground)
            }
        }
    }
}

/// Lista plików zrobionych w czasie jazdy („Załączniki z jazdy”): rodzaj, godzina i informacja o miejscu na trasie — bez współrzędnych.
struct RideMediaList: View {
    let media: [RideMedia]
    let zone: TimeZone
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(media.sorted { $0.capturedAt < $1.capturedAt }, id: \.uri) { item in
                        Text(label(item))
                    }
                } header: {
                    Text("ride_card_media_hint").textCase(nil)
                }
            }
            .navigationTitle("ride_card_media_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(tr("ride_card_media_close"), action: onClose) }
            }
        }
    }

    private func label(_ item: RideMedia) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "pl_PL")
        formatter.timeZone = zone
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: item.capturedAt)
        let kind = tr(item.contentType.hasPrefix("video/") ? "ride_card_media_video" : "ride_card_media_photo", time)
        return item.latitude != nil && item.longitude != nil ? tr("ride_card_media_located", kind) : kind
    }
}
