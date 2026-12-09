import HorselyCore
import HorselyKit
import Photos
import SwiftUI

// Ekran zakończenia jazdy (Task 21 = Android 3.0.2 `RideFinishFlow.kt`, NAG-10, NAG-20…23): wypełniony formularz treningu z kartą „Nagranie”,
// pytanie o za krótkie nagranie, „Anuluj” z potwierdzeniem (zdjęcia i filmy do galerii) i przycinanie. Zapis robi
// `TrainingRepository.saveWithRecording` (jedna transakcja: trening → nagranie → załączniki z jazdy). Android dokańcza przy otwarciu zapis
// przerwany w połowie (`resumeRideSave`); na iOS zapis jest jedną transakcją, więc nie ma czego dokańczać.

/// Źródła ekranu zakończenia jazdy — jedyny szew z aplikacją (testy podstawiają zaślepki, bez bazy jazd).
@MainActor
protocol RideFinishPorts: Sendable {
    /// Jazda gotowa do formularza; rzuca przy uszkodzonym wierszu sesji.
    func finish(sessionId: String) async throws -> FinishedRide
    /// Pozycje słownika „Rodzaj treningu” (rodzaj dla nagranych jazd jest wybierany z aktywnych).
    func trainingTypes() async -> [LocalDictionaryItem]
    /// Obowiązujące ustawienia domyślne jazd (rodzaj treningu dla nagranej jazdy).
    func rideDefaults(types: [LocalDictionaryItem]) async -> RideDefaults
    /// Zapis treningu z jazdą.
    func save(_ input: TrainingInput, ride: FinishedRide) async throws -> EntrySaved
    /// Pliki z jazdy do galerii (albo `ride-media/kept/`), potem odrzucenie sesji — działa także dla uszkodzonego wiersza. Zwraca liczbę
    /// plików, których nie udało się zachować w galerii.
    func discard(sessionId: String) async throws -> Int
    /// Strefa telefonu: data treningu to dzień startu jazdy w tej strefie.
    var zone: TimeZone { get }
    var now: LocalDateTime { get }
}

/// Etap ekranu zakończenia: wczytywanie jazdy, błąd wczytania (zostaje „Odrzuć”), formularz.
enum RideFinishPhase: Equatable {
    case loading, failed, ready
}

/// Jak ekran zakończenia się kończy.
enum RideFinishExit: Equatable {
    /// Jazda odrzucona; `kept` — pliki, które zostały w aplikacji (bez zgody na galerię).
    case discarded(kept: Int)
    /// Trening z jazdą zapisany.
    case saved(EntrySaved)

    static func == (lhs: RideFinishExit, rhs: RideFinishExit) -> Bool {
        switch (lhs, rhs) {
        case let (.discarded(a), .discarded(b)): a == b
        case (.saved, .saved): true
        default: false
        }
    }
}

/// Model ekranu zakończenia jazdy (Android `RideFinishViewModel`): wczytuje jazdę, proponuje odrzucenie za krótkiego nagrania, pyta przed
/// odrzuceniem i przycina. Sam zapis robi formularz (`EntryFormModel.forRide`).
@MainActor
@Observable
final class RideFinishModel {
    private(set) var phase = RideFinishPhase.loading
    private(set) var ride: FinishedRide?
    private(set) var form: EntryFormModel?
    /// Pytanie „Odrzuć — za krótkie nagranie” / „Zapisz mimo to” (NAG-10).
    private(set) var shortDialog = false
    /// Pytanie „Odrzucić nagranie? Trasy nie da się odzyskać.” (NAG-22).
    var cancelDialog = false
    var trimming = false
    var mediaDialog = false
    /// Przycięcie zostawiłoby za mało punktów — komunikat przy ekranie przycinania.
    private(set) var trimRefused = false
    private(set) var exit: RideFinishExit?
    /// Nieudane odrzucenie — komunikat na ekranie (jazda zostaje).
    var message: String?

    let sessionId: String
    @ObservationIgnored private let ports: any RideFinishPorts
    /// Formularz zapisuje jazdę: odrzucenie jest wtedy zablokowane (sygnał z widoku albo stan formularza — ten jest od razu, sygnał z
    /// `onChange` przychodzi z opóźnieniem).
    @ObservationIgnored private var savingSignal = false
    var saving: Bool { savingSignal || form?.isSaving == true }
    /// Trwa odrzucanie jazdy (galeria, `kept/`, usunięcie sesji): zapis jest wtedy zablokowany — zapis i odrzucenie wykluczają się w obie
    /// strony, bo oba czytają i usuwają te same pliki jazdy.
    private(set) var discarding = false

    init(sessionId: String, ports: any RideFinishPorts) {
        self.sessionId = sessionId
        self.ports = ports
    }

    /// Zapasowe ustawienia jazd: wbudowane z rodzajem „Teren” wybranym po nazwie spośród aktywnych pozycji słownika.
    static func effectiveRideDefaults(_ types: [LocalDictionaryItem]) -> RideDefaults {
        var defaults = RideDefaults.builtIn
        defaults.recordedRideTrainingTypeId = TrainingSuggestions.builtInRideTypeId(types)
        return defaults
    }

    /// Wczytuje jazdę (także ponownie po błędzie). Gdy formularz już jest, nic nie robi: widok może ponowić `.task` (np. po zamknięciu
    /// przycinania na pełnym ekranie), a nowy formularz zgubiłby przycięcie i wpisane pola.
    func load() async {
        guard form == nil else { return }
        phase = .loading
        do {
            let ride = try await ports.finish(sessionId: sessionId)
            let types = await ports.trainingTypes()
            let defaults = await ports.rideDefaults(types: types)
            let ports = self.ports
            form = EntryFormModel.forRide(ride, zone: ports.zone, defaults: defaults, types: types, now: ports.now) { input, ride in
                try await ports.save(input, ride: ride)
            }
            self.ride = ride
            shortDialog = ride.tooShort
            phase = .ready
        } catch {
            phase = .failed
        }
    }

    /// „Zapisz mimo to” (NAG-10): za krótkie nagranie można zapisać, byle miało dość punktów.
    func keepShortRide() {
        if ride?.canSave == true { shortDialog = false }
    }

    /// „Odrzuć — za krótkie nagranie”: odrzucenie od razu — to właśnie zaproponowała aplikacja.
    func discardShortRide() async {
        guard !saving else { return }
        await discard()
    }

    func setSaving(_ saving: Bool) {
        savingSignal = saving
    }

    /// „Anuluj” (NAG-22): najpierw pytanie, bo trasy nie da się odzyskać; podczas zapisu — nic.
    func requestCancel() {
        if !saving { cancelDialog = true }
    }

    func dismissCancel() {
        cancelDialog = false
    }

    /// Potwierdzone odrzucenie jazdy.
    func confirmCancel() async {
        guard !saving else { return }
        cancelDialog = false
        await discard()
    }

    private func discard() async {
        guard !discarding else { return }
        discarding = true
        form?.isLocked = true
        do {
            let kept = try await ports.discard(sessionId: sessionId)
            shortDialog = false
            exit = .discarded(kept: kept)
        } catch {
            // Nie udało się zachować plików albo usunąć jazdy — ekran zostaje, użytkownik może spróbować jeszcze raz.
            message = tr(RideRecovery.discardFailedKey)
            form?.isLocked = false
        }
        discarding = false
    }

    func openTrim() {
        trimming = true
        trimRefused = false
    }

    func closeTrim() {
        trimming = false
        trimRefused = false
    }

    /// „Zastosuj” w przycinaniu (NAG-23): zmienia jazdę przed zapisem; gdy zostałoby za mało punktów, jazda zostaje bez zmian.
    func applyTrim(cutStartSeconds: Int, cutEndSeconds: Int) {
        guard let ride else { return }
        guard let trimmed = try? ride.trimmed(cutStartSeconds: cutStartSeconds, cutEndSeconds: cutEndSeconds) else {
            trimRefused = true
            return
        }
        self.ride = trimmed
        form?.onRideChanged(trimmed)
        trimming = false
        trimRefused = false
    }

    /// Formularz zapisał trening z jazdą.
    func saved(_ saved: EntrySaved) {
        exit = .saved(saved)
    }
}

/// Prawdziwe źródła ekranu: repozytoria środowiska.
@MainActor
struct AppRideFinishPorts: RideFinishPorts {
    let environment: AppEnvironment

    func finish(sessionId: String) async throws -> FinishedRide {
        try await RideFinisher(sessions: environment.rideSessions).finish(sessionId: sessionId)
    }

    func trainingTypes() async -> [LocalDictionaryItem] {
        ((try? await environment.entries.allDictionaryItems()) ?? []).filter { $0.dictionaryType == .trainingType }
    }

    func rideDefaults(types: [LocalDictionaryItem]) async -> RideDefaults {
        (try? await environment.rideSettings.currentDefaults()) ?? RideFinishModel.effectiveRideDefaults(types)
    }

    func save(_ input: TrainingInput, ride: FinishedRide) async throws -> EntrySaved {
        try await environment.trainings.saveWithRecording(input, ride: ride).saved
    }

    func discard(sessionId: String) async throws -> Int {
        let keeper = environment.rideMediaKeeper()
        let recovery = environment.rideRecovery
        return try await RideDiscard(store: environment.rideSessions, keeper: keeper) { try await recovery.discard(sessionId: $0) }.run(sessionId: sessionId)
    }

    var zone: TimeZone { TimeZone.current }
    var now: LocalDateTime { environment.dates.now() }
}

/// Galeria telefonu z poziomem dostępu „Tylko dodawanie” (`.addOnly`) — aplikacja nie czyta galerii.
struct PhotoLibraryRideGallery: RideGallery {
    func save(file: URL, contentType: String) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        let video = contentType.hasPrefix("video/")
        do {
            try await PHPhotoLibrary.shared().performChanges {
                if video {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
                } else {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: file)
                }
            }
            return true
        } catch {
            return false
        }
    }
}

/// Ekran zakończenia jazdy: wczytywanie, błąd z „Odrzuć” albo formularz treningu z kartą „Nagranie”; przycinanie i lista plików nad nim.
struct RideFinishView: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var model: RideFinishModel
    let onClose: () -> Void

    init(model: RideFinishModel, onClose: @escaping () -> Void) {
        self._model = State(initialValue: model)
        self.onClose = onClose
    }

    var body: some View {
        RideFinishContent(model: model, onClose: onClose)
            .task { await model.load() }
            .onChange(of: model.exit) { _, exit in
                guard let exit else { return }
                switch exit {
                case let .discarded(kept):
                    if kept > 0 { environment.router.banner = BannerMessage(text: trPlural("ride_discard_kept_failed", kept)) }
                case let .saved(saved):
                    Task {
                        let text = await environment.messageAfterSave(saved, edited: false)
                        environment.router.banner = BannerMessage(text: text)
                    }
                }
                onClose()
            }
    }
}

/// Treść ekranu zakończenia bez środowiska aplikacji poza formularzem (migawki podają gotowy model).
struct RideFinishContent: View {
    @Bindable var model: RideFinishModel
    /// Wyjście bez zapisu i bez odrzucenia (`router.ride = nil`, jak strzałka „Wstecz” Androida w `RideFinishFailed`): jazda zostaje
    /// w bazie i przy następnym starcie wraca pytanie „Zapisz / Odrzuć” — ekran nie więzi użytkownika, gdy odrzucenie się nie udaje.
    var onClose: () -> Void = {}

    var body: some View {
        Group {
            switch model.phase {
            case .loading:
                NavigationStack {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("ride_finish_loading").font(.body)
                    }
                    .padding(Spacing.screenEdge)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(HorselyColor.background)
                    .navigationTitle("ride_finish_form_title")
                    .navigationBarTitleDisplayMode(.inline)
                }
            case .failed:
                NavigationStack {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("ride_finish_load_failed").font(.body).foregroundStyle(HorselyColor.onBackground)
                        Button {
                            model.requestCancel()
                        } label: {
                            Text("ride_recovery_discard").frame(maxWidth: .infinity, minHeight: Spacing.minTouchTarget)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("ride-finish-discard")
                    }
                    .padding(Spacing.screenEdge)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(HorselyColor.background)
                    .navigationTitle("ride_finish_form_title")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { RideBackButton(action: onClose) }
                    }
                }
            case .ready:
                if let form = model.form, let ride = model.ride {
                    EntryFormView(
                        model: form,
                        ride: RideFormSlot(
                            header: AnyView(RecordingCard(ride: ride, onTrim: { model.openTrim() }, onMedia: { model.mediaDialog = true })),
                            onCancel: { model.requestCancel() },
                            onSavingChanged: { model.setSaving($0) }
                        )
                    ) { saved, _ in model.saved(saved) }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let message = model.message {
                SaveBanner(message: message, undo: nil) { model.message = nil }
                    .id(message)
                    .padding(.bottom, 96)
            }
        }
        .alert(tr("ride_short_title"), isPresented: .constant(model.shortDialog && model.ride != nil)) {
            Button(tr("ride_short_discard"), role: .destructive) { Task { await model.discardShortRide() } }
            if model.ride?.canSave == true {
                Button(tr("ride_short_keep")) { model.keepShortRide() }
            } else {
                // Jazdy z jednym punktem nie da się zapisać; gdy jej odrzucenie się nie uda, „Wróć” zamyka ekran (jazda zostaje do pytania).
                Button(tr("ride_recovery_discard_back"), role: .cancel) { onClose() }
            }
        } message: {
            Text(LocalizedStringKey(model.ride?.canSave == true ? "ride_short_text" : "ride_short_text_one_point"))
        }
        .alert(tr("ride_cancel_title"), isPresented: $model.cancelDialog) {
            Button(tr("ride_recovery_discard_confirm"), role: .destructive) { Task { await model.confirmCancel() } }
            Button(tr("ride_recovery_discard_back"), role: .cancel) { model.dismissCancel() }
        } message: {
            Text("ride_cancel_text_gallery")
        }
        .fullScreenCover(isPresented: $model.trimming) {
            if let ride = model.ride {
                NavigationStack {
                    TrimView(
                        track: ride.track, endedAtMillis: Int64((ride.endedAt.timeIntervalSince1970 * 1000).rounded()), params: ride.params,
                        totalSeconds: ride.stats.totalSeconds, refused: model.trimRefused,
                        onApply: { model.applyTrim(cutStartSeconds: $0, cutEndSeconds: $1) }, onBack: { model.closeTrim() }
                    )
                }
                .tint(HorselyColor.primary)
            }
        }
        .sheet(isPresented: $model.mediaDialog) {
            if let ride = model.ride {
                RideMediaList(media: ride.media, zone: TimeZone.current) { model.mediaDialog = false }
            }
        }
    }
}
