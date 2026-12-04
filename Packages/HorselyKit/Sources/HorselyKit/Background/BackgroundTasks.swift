import Foundation
import HorselyCore
import Synchronization
#if os(iOS)
import BackgroundTasks
#endif

/// Powrót sieci (Task 25: pogoda jazd „także po odzyskaniu zasięgu”): własny `NWPathMonitor`, bo monitor programu działa tylko w
/// trybie z serwerem. Działa, dopóki żyje proces; gdy aplikacja śpi, nadrabia odświeżenie w tle i następne otwarcie.
public final class NetworkReturnTrigger: Sendable {
    private let monitor = NetworkMonitor()
    private let started = Mutex(false)

    public init() {}

    /// `action` po każdej zmianie sieci, po której telefon ma połączenie (powrót zasięgu, zmiana rodzaju sieci). Drugie wywołanie
    /// niczego nie robi.
    public func start(_ action: @escaping @Sendable () -> Void) {
        let first = started.withLock { value -> Bool in
            if value { return false }
            value = true
            return true
        }
        guard first else { return }
        monitor.onChange { conditions in
            if conditions.isAvailable { action() }
        }
        monitor.start()
    }
}

/// Praca w tle (research R12, T093): `pl.glapa.horsely.refresh` — odświeżenie danych co 60 min (15 min, gdy program ma stempel
/// danych) i pogoda czekających jazd (Task 25), `pl.glapa.horsely.sync` — wysyłka kolejki. iOS uruchamia je „w miarę możliwości”,
/// więc przy każdej aktywacji aplikacja nadrabia zaległości (`catchUpIfNeeded`). Reguła „tylko przez Wi‑Fi”: w sieci z limitem w tle
/// nie są używane adresy nielokalne do odświeżania (wpisy bez załączników wysyłane zawsze).
public enum BackgroundWork {
    public static let refreshIdentifier = "pl.glapa.horsely.refresh"
    public static let syncIdentifier = "pl.glapa.horsely.sync"
    public static let backupIdentifier = "pl.glapa.horsely.backup"
    /// Przygotowanie filmów (zmniejszenie do 720p, decyzja A10) — wznawia przerwane, gdy aplikacja nie jest na pierwszym planie.
    public static let videoIdentifier = "pl.glapa.horsely.video"
    /// Dopobieranie tras nagrań jazd z programu (Task 30, `TrackFetchWorker` Androida) — po odświeżeniu i przy starcie aplikacji.
    public static let tracksIdentifier = "pl.glapa.horsely.tracks"
    public static let refreshInterval: TimeInterval = 60 * 60
    public static let stampRefreshInterval: TimeInterval = 15 * 60

    public static func refreshInterval(for capabilities: ProgramCapabilities) -> TimeInterval {
        capabilities.dataStamp ? stampRefreshInterval : refreshInterval
    }

    /// Czy odświeżenie w tle może teraz użyć sieci: bez ograniczenia albo w sieci bez limitu, albo gdy jest adres lokalny.
    public static func mayRefresh(network: NetworkConditions, wifiOnly: Bool, hasLocalAddress: Bool) -> Bool {
        guard network.isAvailable else { return false }
        return !wifiOnly || !network.isExpensive || hasLocalAddress
    }

    /// Nadrabianie przy aktywacji: odświeżenie, gdy od ostatniego minął odstęp pracy w tle (albo 15 min na pierwszym planie).
    public static func isRefreshDue(lastSyncAt: Date?, now: Date, interval: TimeInterval = stampRefreshInterval) -> Bool {
        guard let lastSyncAt else { return true }
        return now.timeIntervalSince(lastSyncAt) >= interval
    }
}

#if os(iOS)
/// Rejestracja zadań w `BGTaskScheduler` — wołana raz przy starcie aplikacji, przed końcem `didFinishLaunching`.
public final class BackgroundTasks: @unchecked Sendable {
    public typealias Work = @Sendable (_ background: Bool) async -> Bool

    private let refresh: Work
    private let sync: Work
    private let backup: Work?
    private let video: Work?
    private let tracks: Work?
    private let interval: @Sendable () async -> TimeInterval

    /// - Parameters:
    ///   - refresh: wysyłka kolejki + odświeżenie danych; `true` — udane
    ///   - sync: sama wysyłka kolejki
    ///   - interval: odstęp następnego odświeżenia (zależny od możliwości programu)
    ///   - backup: kopia automatyczna co tydzień (`pl.glapa.horsely.backup`)
    ///   - video: przygotowanie filmów czekających w kolejce (`pl.glapa.horsely.video`); `true` — nic nie zostało do przygotowania
    ///   - tracks: dopobieranie tras nagrań (`pl.glapa.horsely.tracks`); `true` — nic nie zostało do pobrania
    public init(
        refresh: @escaping Work, sync: @escaping Work, backup: Work? = nil, video: Work? = nil, tracks: Work? = nil,
        interval: @escaping @Sendable () async -> TimeInterval
    ) {
        self.refresh = refresh
        self.sync = sync
        self.backup = backup
        self.video = video
        self.tracks = tracks
        self.interval = interval
    }

    public func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundWork.refreshIdentifier, using: nil) { [self] task in
            handle(task, work: refresh, reschedule: true)
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundWork.syncIdentifier, using: nil) { [self] task in
            handle(task, work: sync, reschedule: false)
        }
        if let backup {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundWork.backupIdentifier, using: nil) { [self] task in
                handle(task, work: backup, reschedule: false)
                scheduleBackup()
            }
        }
        if let video {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundWork.videoIdentifier, using: nil) { [self] task in
                handle(task, work: video, reschedule: false)
            }
        }
        if let tracks {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: BackgroundWork.tracksIdentifier, using: nil) { [self] task in
                handle(task, work: tracks, reschedule: false)
            }
        }
    }

    private func handle(_ task: BGTask, work: @escaping Work, reschedule: Bool) {
        let holder = TaskHolder(task)
        let job = Task {
            let ok = await work(true)
            if reschedule { await self.scheduleRefresh() }
            holder.complete(ok)
        }
        holder.onExpiration { job.cancel() }
    }

    /// `BGTask` nie jest `Sendable`; dostęp tylko przez ten pojemnik.
    private final class TaskHolder: @unchecked Sendable {
        private let task: BGTask

        init(_ task: BGTask) {
            self.task = task
        }

        func complete(_ success: Bool) {
            task.setTaskCompleted(success: success)
        }

        func onExpiration(_ handler: @escaping @Sendable () -> Void) {
            task.expirationHandler = handler
        }
    }

    public func scheduleRefresh() async {
        let request = BGAppRefreshTaskRequest(identifier: BackgroundWork.refreshIdentifier)
        request.earliestBeginDate = Date().addingTimeInterval(await interval())
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Kopia automatyczna: system uruchamia zadanie przy ładowaniu i bez użytkownika; aplikacja i tak nadrabia przy otwarciu.
    public func scheduleBackup(after delay: TimeInterval = 24 * 60 * 60) {
        let request = BGProcessingTaskRequest(identifier: BackgroundWork.backupIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date().addingTimeInterval(delay)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Przygotowanie filmów w tle (bez sieci): system uruchamia je, gdy telefon nie jest używany; przerwane — wznowi start aplikacji.
    public func scheduleVideoPreparation() {
        let request = BGProcessingTaskRequest(identifier: BackgroundWork.videoIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Dopobieranie tras nagrań w tle (sieć wymagana; „tylko przez Wi‑Fi” pilnuje `ApiClient`). Zamiast ponowień `WorkManager` Androida
    /// (8 prób z wydłużanym odstępem) — kolejne zgłoszenie po każdym odświeżeniu i przy starcie aplikacji, dopóki są brakujące trasy.
    public func scheduleTrackFetch(after delay: TimeInterval = 0) {
        let request = BGProcessingTaskRequest(identifier: BackgroundWork.tracksIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        if delay > 0 { request.earliestBeginDate = Date().addingTimeInterval(delay) }
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Wysyłka kolejki w tle, gdy zostały niewysłane operacje (sieć wymagana).
    public func scheduleSync(after delay: TimeInterval = 60) {
        let request = BGProcessingTaskRequest(identifier: BackgroundWork.syncIdentifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date().addingTimeInterval(delay)
        try? BGTaskScheduler.shared.submit(request)
    }
}
#endif
