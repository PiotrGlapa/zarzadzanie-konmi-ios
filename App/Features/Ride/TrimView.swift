import HorselyCore
import HorselyKit
import SwiftUI

/// Przycinanie nagrania (Task 21 = Android 3.0.2 `TrimScreen.kt`, NAG-23) na osi czasu aktywnego (`totalSeconds` s jazdy bez pauz): podgląd
/// śladu, przeliczone kafle (dystans, czas, chody) i „Zastosuj” z sekundami odciętymi z początku i z końca. Android ma jeden suwak z dwoma
/// uchwytami (`RangeSlider`); SwiftUI go nie ma, więc są dwa suwaki — „Usuń z początku” i „Usuń z końca” — każdy z własnym opisem dla
/// VoiceOver. Podgląd liczy się po puszczeniu suwaka (`TrimPreview`, ten sam kod co zapis) i jest trzymany w stanie widoku — przeliczenie
/// statystyk całej jazdy nie powtarza się przy każdym kroku przeciągania. Ślad ma kolory chodów jak w Androidzie (`TrackCanvas` z odcinkami
/// w `TrimScreen.kt`). Wynik wolno zastosować tylko, gdy zostają co
/// najmniej 2 punkty (`refused` — wołający odmówił). Ekran nie zna zapisu — używa go ekran zakończenia jazdy i szczegóły treningu
/// (`failure` — błąd zapisu przycięcia).
struct TrimView: View {
    let track: Track
    let endedAtMillis: Int64
    let params: EffectiveRideParameters
    let totalSeconds: Int
    var refused = false
    var failure: String?
    let onApply: (_ cutStartSeconds: Int, _ cutEndSeconds: Int) -> Void
    let onBack: () -> Void

    @State private var cutStart: Double = 0
    @State private var cutEnd: Double = 0
    @State private var committed = TrimCut(start: 0, end: 0)
    /// Podgląd zatwierdzonego zakresu (`committed`) — liczony w `onChange`, nie w `body`.
    @State private var stored: TrimPreview?

    private var total: Double { Double(max(totalSeconds, 1)) }

    private func makePreview(_ cut: TrimCut) -> TrimPreview {
        TrimPreview(track: track, endedAtMillis: endedAtMillis, params: params, cutStartSeconds: cut.start, cutEndSeconds: cut.end)
    }

    var body: some View {
        // Tylko pierwsze wyświetlenie (przed `onChange`) liczy podgląd w miejscu; potem `body` czyta stan.
        let preview = stored ?? makePreview(committed)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("ride_trim_hint").font(.body).foregroundStyle(HorselyColor.onBackground).fixedSize(horizontal: false, vertical: true)
                RideTrackPreview(track: preview.track ?? track, segments: preview.stats?.segments)
                    .frame(height: 220)
                    .frame(maxWidth: .infinity)
                    .background(HorselyColor.surfaceVariant)
                    .clipShape(RoundedRectangle(cornerRadius: Spacing.cardRadius))
                slider(text: tr("ride_trim_start", RideStartPolicy.clock(Int(cutStart.rounded()))), value: $cutStart, id: "trim-start")
                slider(text: tr("ride_trim_end", RideStartPolicy.clock(Int(cutEnd.rounded()))), value: $cutEnd, id: "trim-end")
                if let stats = preview.stats {
                    HStack(alignment: .top, spacing: 24) {
                        RideTile(label: "ride_distance", value: RideText.distance(stats.distanceMeters))
                        RideTile(label: "ride_trim_kept", value: RideText.duration(stats.totalSeconds))
                    }
                    GaitBar(stoppedSeconds: stats.stoppedSeconds, walkSeconds: stats.walkSeconds, trotSeconds: stats.trotSeconds, canterSeconds: stats.canterSeconds)
                }
                if preview.tooLittle || refused {
                    Text("ride_trim_too_much").font(.body).foregroundStyle(HorselyColor.error).accessibilityIdentifier("trim-error")
                }
                if let failure {
                    Text(failure).font(.body).foregroundStyle(HorselyColor.error).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("trim-failure")
                }
                Button {
                    onApply(preview.cutStartSeconds, preview.cutEndSeconds)
                } label: {
                    Text("ride_trim_apply").font(.headline).frame(maxWidth: .infinity, minHeight: Spacing.minTouchTarget)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!preview.canApply)
                .accessibilityIdentifier("trim-apply")
            }
            .padding(Spacing.screenEdge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(HorselyColor.background)
        .navigationTitle("ride_trim_title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { RideBackButton(action: onBack) }
        }
        .onChange(of: committed, initial: true) { _, cut in stored = makePreview(cut) }
    }

    /// Suwak jednego końca: razem z drugim nie może przekroczyć całego czasu jazdy.
    private func slider(text: String, value: Binding<Double>, id: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.body).foregroundStyle(HorselyColor.onBackground)
            Slider(value: value, in: 0 ... total, step: 1) { editing in
                guard !editing else { return }
                if cutStart + cutEnd > total {
                    if id == "trim-start" { cutStart = total - cutEnd } else { cutEnd = total - cutStart }
                }
                committed = TrimCut(start: Int(cutStart.rounded()), end: Int(cutEnd.rounded()))
            }
            .accessibilityLabel(Text("ride_trim_slider"))
            .accessibilityValue(text)
            .accessibilityIdentifier(id)
        }
    }
}

/// Odcięte sekundy z początku i z końca (wartości po puszczeniu suwaka).
struct TrimCut: Hashable {
    let start: Int
    let end: Int
}
