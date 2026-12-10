import Foundation
import HorselyCore
import HorselyKit
import Observation

// Nagranie jazdy w szczegółach treningu (Task 22 = Android 3.0.2 `EntryDetailViewModel.kt`, część „nagranie jazdy”, STA-05, STA-06, NAG-24):
// wczytanie nagrania i trasy, „Przytnij”, „Przelicz z obecnymi ustawieniami konia” i „Usuń nagranie” z „Cofnij”.

/// Stan trasy nagrania (Android `RideTrackState`): wczytywana (dekodowanie poza głównym wątkiem), gotowa albo niedostępna (brak trasy
/// w telefonie i brak połączenia, uszkodzona).
enum RideTrackState: Equatable {
    case loading
    case unavailable
    case ready(Track)

    var track: Track? {
        if case let .ready(track) = self { return track }
        return nil
    }
}

/// Zmiana nagrania ze szczegółów treningu.
enum RideRecordingAction: Equatable, Sendable {
    case trim
    case recalculate
    case delete
}

/// Los zmiany (Android `SaveOutcome`).
enum RideRecordingOutcome: Equatable, Sendable {
    case saved
    case queued
    case conflict
    case failed(String)
}

/// Wynik zmiany do pokazania w komunikacie; `deletion` — usunięcie, które wolno cofnąć.
struct RideRecordingResult: Sendable {
    let id = UUID()
    let action: RideRecordingAction
    let outcome: RideRecordingOutcome
    var deletion: RecordingDeletion?

    /// Tekst komunikatu jak w Androidzie (`EntryRoutes.kt`).
    var message: String {
        switch outcome {
        case let .failed(text): return text
        case .conflict: return tr("common_saved_conflict")
        case .saved, .queued:
            switch action {
            case .delete: return tr("ride_stats_deleted")
            case .recalculate: return tr("ride_stats_recalculated")
            case .trim: return tr(outcome == .queued ? "common_saved_queued" : "common_saved")
            }
        }
    }
}

/// Stan sekcji „Statystyki jazdy” jednego treningu.
@MainActor
@Observable
final class RideDetailModel {
    /// Nowe nagranie i trasa z widoku; `nil` — nie ma z czego liczyć (np. brak bieżących parametrów).
    typealias Build = @Sendable (RecordingView, Track, EffectiveRideParameters?) throws -> (Recording, Track)?

    /// Które nagranie ma wczytaną trasę — trasa jest czytana ponownie tylko po zmianie nagrania, nie po każdej zmianie kolejki.
    struct TrackKey: Hashable {
        let recordingId: String
        let version: Int
        let pointCount: Int
        let startedAt: Date
        let endedAt: Date

        init(_ recording: Recording) {
            recordingId = recording.id
            version = recording.version
            pointCount = recording.pointCount
            startedAt = recording.startedAt
            endedAt = recording.endedAt
        }

        /// Klucz bez wersji. Sama nowa wersja (np. pogoda z Open-Meteo, odpowiedź programu po jej wysłaniu) to ta sama jazda: trasa nie
        /// znika z ekranu na czas ponownego odczytu, a suwaki otwartego przycinania zostają.
        var ride: Ride { Ride(recordingId: recordingId, pointCount: pointCount, startedAt: startedAt, endedAt: endedAt) }

        struct Ride: Hashable {
            let recordingId: String
            let pointCount: Int
            let startedAt: Date
            let endedAt: Date
        }
    }

    let trainingId: String
    let horseId: String

    /// Nagranie treningu; `nil` — trening bez nagrania (sekcji nie ma).
    private(set) var recording: RecordingView?
    private(set) var track = RideTrackState.loading
    /// Progi chodów konia są znane i różnią się od użytych w nagraniu (STA-05).
    private(set) var recalculateOffered = false
    /// Trwa zmiana nagrania — przyciski sekcji są nieaktywne.
    private(set) var busy = false
    private(set) var trimming = false
    /// Przycięcie zostawiłoby za mało trasy — ekran przycinania zostaje z komunikatem.
    private(set) var trimRefused = false
    /// Inny błąd zapisu przycięcia, pokazany na ekranie przycinania.
    private(set) var trimFailure: String?
    private(set) var confirmingDelete = false
    /// Otwarta mapa jazdy na pełnym ekranie („Mapa”).
    private(set) var showingMap = false
    /// Ostatni wynik do pokazania w komunikacie (`consumeResult`).
    private(set) var result: RideRecordingResult?
    /// Plik GPX w otwartym arkuszu „Udostępnij”; `nil` — arkusz zamknięty.
    private(set) var gpxShare: ExportedFile?

    @ObservationIgnored private let recordings: RecordingRepository
    @ObservationIgnored private let parameters: @Sendable (_ horseId: String) async -> EffectiveRideParameters?
    @ObservationIgnored private var currentParameters: EffectiveRideParameters?
    @ObservationIgnored private(set) var trackKey: TrackKey?
    /// Nagranie (z wersją), którego trasa jest naprawdę wczytana. Na czas odczytu nowej wersji tej samej jazdy ekran pokazuje poprzednią
    /// trasę, ale przycięcie i przeliczenie czekają na trasę bieżącej wersji (Task 30).
    @ObservationIgnored private var loadedKey: TrackKey?
    @ObservationIgnored private var hadTrack = false
    @ObservationIgnored private var trackTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let exporter: GpxExporter
    @ObservationIgnored private var preparingGpx = false

    init(
        trainingId: String, horseId: String, recordings: RecordingRepository,
        parameters: @escaping @Sendable (_ horseId: String) async -> EffectiveRideParameters?, exporter: GpxExporter = GpxExporter()
    ) {
        self.trainingId = trainingId
        self.horseId = horseId
        self.recordings = recordings
        self.parameters = parameters
        self.exporter = exporter
    }

    // MARK: Odczyt

    /// Czyta nagranie z magazynu (po każdej zmianie danych). Błąd odczytu zostawia to, co widać.
    func reload() async {
        generation += 1
        let mine = generation
        let current = await parameters(horseId)
        let fresh: RecordingView?
        do {
            fresh = try await recordings.byTraining(trainingId)
        } catch {
            return
        }
        // Nowsze odczytanie już trwa albo się skończyło.
        guard mine == generation else { return }
        currentParameters = current
        recording = fresh
        if let current, let fresh {
            recalculateOffered = fresh.recording.thresholdsDiffer(current: current.thresholds)
        } else {
            recalculateOffered = false
        }
        if fresh == nil {
            closeTrim()
            confirmingDelete = false
        }
        let key = fresh.map { TrackKey($0.recording) }
        let hasTrack = fresh?.hasTrack ?? false
        // Trasa, której brakowało, pojawiła się w telefonie (np. pobrana z programu) — czytamy ją, choć nagranie się nie zmieniło.
        let arrived = track == .unavailable && hasTrack && !hadTrack
        hadTrack = hasTrack
        guard key != trackKey || arrived else { return }
        loadTrack(key)
    }

    /// Dekodowanie trasy (do 5 MB) i ewentualne pobranie z programu — poza głównym wątkiem, w zadaniu należącym do modelu: zapis pobranej
    /// trasy zmienia licznik danych, więc zadanie widoku zostałoby w tym momencie przerwane.
    private func loadTrack(_ key: TrackKey?) {
        let sameRide = key != nil && trackKey?.ride == key?.ride && track.track != nil
        trackKey = key
        trackTask?.cancel()
        trackTask = nil
        if !sameRide { track = .loading }
        guard let key else { return }
        let recordings = self.recordings
        trackTask = Task { [weak self] in
            let loaded = await recordings.track(key.recordingId)
            guard !Task.isCancelled, let self, self.trackKey == key else { return }
            self.track = loaded.map { .ready($0) } ?? .unavailable
            if loaded != nil {
                self.hadTrack = true
                self.loadedKey = key
            }
        }
    }

    /// Czeka na trwające wczytywanie trasy (testy).
    func waitForTrack() async {
        await trackTask?.value
    }

    // MARK: Mapa

    /// „Mapa”: działa także bez trasy w telefonie — ekran mapy sam ją wczytuje albo mówi, że jest niedostępna.
    func openMap() {
        if recording != nil { showingMap = true }
    }

    func closeMap() {
        showingMap = false
    }

    // MARK: Udostępnianie GPX

    /// „Udostępnij trasę (GPX)” (MAP-06): trasa z wczytanego stanu albo z repozytorium, plik w katalogu eksportów i arkusz „Udostępnij”
    /// (`gpxShare`). Zwraca komunikat, gdy trasa jest niedostępna albo pliku nie udało się zapisać; inaczej `nil`.
    func shareGpx(_ info: RideGpxInfo) async -> String? {
        guard let view = recording, !preparingGpx, gpxShare == nil else { return nil }
        preparingGpx = true
        defer { preparingGpx = false }
        // Trasa z ekranu tylko wtedy, gdy należy do bieżącej wersji nagrania; inaczej repozytorium (pobierze aktualną albo nic).
        var route = loadedKey == TrackKey(view.recording) ? track.track : nil
        if route == nil { route = await recordings.track(view.recording.id) }
        guard let route else { return tr("ride_stats_track_unavailable") }
        do {
            let file = try await exporter.prepare(info, track: route, segments: view.recording.segments)
            gpxShare = ExportedFile(url: file)
            return nil
        } catch {
            // Bez wpisu w dzienniku: opis błędu pliku niesie nazwę z nazwą konia.
            return tr("ride_stats_share_gpx_failed")
        }
    }

    /// Arkusz „Udostępnij” zamknięty: plik tymczasowy z trasą znika.
    func finishGpxShare() {
        guard let file = gpxShare else { return }
        gpxShare = nil
        exporter.discard(file.url)
    }

    // MARK: Przycinanie i przeliczanie

    func openTrim() {
        guard recording != nil, track.track != nil else { return }
        trimming = true
        trimRefused = false
        trimFailure = nil
    }

    func closeTrim() {
        trimming = false
        trimRefused = false
        trimFailure = nil
    }

    /// Przycina z progami zapisanymi w nagraniu (samo przycięcie ich nie zmienia) i zastępuje nagranie razem z trasą.
    func applyTrim(cutStartSeconds: Int, cutEndSeconds: Int) async {
        await change(.trim) { view, track, _ in
            let trimmed = try view.recording.trimmed(
                track: track, cutStartSeconds: cutStartSeconds, cutEndSeconds: cutEndSeconds, params: view.recording.usedParameters()
            )
            return (trimmed.recording, trimmed.track)
        }
    }

    /// „Przelicz z obecnymi ustawieniami konia” (STA-05): chody i statystyki liczone na nowo z bieżącymi progami i wagami, trasa bez zmian.
    /// Nieznane ustawienia konia (`nil`, Android `currentParams == null`) — nic nie robi.
    func recalculate() async {
        guard currentParameters != nil else { return }
        await change(.recalculate) { view, track, current in
            guard let current else { return nil }
            return (try view.recording.recalculated(track: track, params: current), track)
        }
    }

    /// Wspólny przebieg zmiany nagrania: liczenie poza głównym wątkiem, zapis przez `RecordingRepository.save`. Błąd liczenia przy
    /// przycinaniu (`TrackTrimError`) to „za mało trasy”; każdy inny błąd — komunikat i zdjęcie blokady.
    func change(_ action: RideRecordingAction, _ build: @escaping Build) async {
        guard recording != nil, track.track != nil, !busy else { return }
        busy = true
        defer { busy = false }
        trimRefused = false
        trimFailure = nil
        // Na ekranie może jeszcze być trasa poprzedniej wersji nagrania (np. zmienionego w programie) — liczymy wyłącznie z trasy bieżącej
        // wersji. Gdy jej nie udało się wczytać ani pobrać, zmiana nie startuje ze starych punktów (SPEC 12.15).
        if loadedKey != trackKey { await trackTask?.value }
        guard let view = recording, let route = track.track, let key = trackKey, loadedKey == key, key == TrackKey(view.recording) else {
            finish(action, .failed(tr("ride_stats_track_unavailable")))
            return
        }
        let built: (Recording, Track)
        do {
            guard let value = try await Self.compute(build, view, route, currentParameters) else {
                finish(action, .failed(tr("ride_stats_failed")))
                return
            }
            built = value
        } catch is TrackTrimError where action == .trim {
            trimRefused = true
            return
        } catch {
            finish(action, .failed(tr("ride_stats_failed")))
            return
        }
        do {
            let status = try await recordings.save(recordingId: view.recording.id, recording: built.0, track: built.1)
            finish(action, Self.outcome(status))
        } catch {
            // Zapis, który rzuci błąd, kończy się komunikatem, nie awarią ekranu.
            finish(action, .failed(Self.message(error)))
        }
        await reload()
    }

    private nonisolated static func compute(
        _ build: Build, _ view: RecordingView, _ track: Track, _ parameters: EffectiveRideParameters?
    ) async throws -> (Recording, Track)? {
        try build(view, track, parameters)
    }

    // MARK: Usuwanie

    func requestDelete() {
        if recording != nil { confirmingDelete = true }
    }

    func cancelDelete() {
        confirmingDelete = false
    }

    /// „Usuń nagranie” po potwierdzeniu (NAG-24): nagranie z trasą trafia do kosza (online — usuwa je program), trening zostaje.
    func confirmDelete() async {
        confirmingDelete = false
        guard let view = recording, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let deletion = try await recordings.remove(recordingId: view.recording.id)
            if let problem = deletion.result.problem {
                finish(.delete, .failed(problem.message))
            } else {
                let outcome = Self.outcome(deletion.status)
                let offered = deletion.canUndo && (outcome == .saved || outcome == .queued)
                finish(.delete, outcome, deletion: offered ? deletion : nil)
            }
        } catch {
            finish(.delete, .failed(Self.message(error)))
        }
        await reload()
    }

    /// „Cofnij” po usunięciu; gdy usunięcie zdążyło wyjść do programu, repozytorium odmawia, nic się nie zmienia, a użytkownik dostaje
    /// komunikat.
    func undoDelete(_ deletion: RecordingDeletion) async {
        do {
            let undone = try await recordings.undoDelete(deletion)
            if !undone { finish(.delete, .failed(tr("error_invalid_state"))) }
        } catch {
            finish(.delete, .failed(Self.message(error)))
        }
        await reload()
    }

    func consumeResult() {
        result = nil
    }

    // MARK: Pomocnicze

    private func finish(_ action: RideRecordingAction, _ outcome: RideRecordingOutcome, deletion: RecordingDeletion? = nil) {
        if action == .trim {
            // Odrzucone przycięcie zostawia ekran przycinania otwarty z komunikatem (jak Android).
            if case let .failed(text) = outcome, trimming {
                trimFailure = text
            } else {
                trimming = false
            }
        }
        result = RideRecordingResult(action: action, outcome: outcome, deletion: deletion)
    }

    private static func outcome(_ status: RecordingSendStatus) -> RideRecordingOutcome {
        switch status {
        case .saved: .saved
        case .queued: .queued
        case .conflict: .conflict
        case let .rejected(problem): .failed(problem.firstMessage ?? tr("ride_stats_failed"))
        }
    }

    private static func message(_ error: any Error) -> String {
        switch error as? RecordingWriteError {
        case let .rejected(problem)?: problem.message
        case .inConflict?, .projected?: tr("error_invalid_state")
        case nil: tr("ride_stats_failed")
        }
    }
}
