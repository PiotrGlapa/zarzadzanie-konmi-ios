import Foundation
import HorselyCore
import HorselyKit
import Observation
import Synchronization
import SwiftUI
import UserNotifications

/// Argumenty uruchomienia dla testów (contracts/test-fixtures.md): `-UITestFixture <nazwa>`, `-UITestToday <yyyy-MM-dd>`,
/// `-UITestMode <unset|online|standalone>`. Obsługiwane tylko w konfiguracji Debug; w Release ignorowane.
struct LaunchOptions: Equatable, Sendable {
    var fixture: String?
    var today: LocalDate?
    var mode: WorkMode?
    /// `-UITestProgram <paired|offline|conflict|photos>`: zaślepka programu w procesie (testy UI parowania i połączenia).
    var program: String?
    /// `-UITestReset`: wyczyść zapamiętane ustawienia przed startem (świeża instalacja).
    var reset = false
    /// `-UITestPush <apnsRefused|registered|pending|noPermission>`: wymusza stan push bez Firebase i bez zgody systemu (spec 003).
    var push: String?
    /// `-UITestOpenPush <reminder|summary|backup|test>`: symuluje dotknięcie wiadomości z serwera tego rodzaju (spec 003).
    var openPush: String?

    init(arguments: [String]) {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        fixture = value(after: "-UITestFixture")
        today = value(after: "-UITestToday").flatMap { LocalDate($0) }
        mode = value(after: "-UITestMode").flatMap { WorkMode(rawValue: $0) }
        program = value(after: "-UITestProgram")
        reset = arguments.contains("-UITestReset")
        push = value(after: "-UITestPush")
        openPush = value(after: "-UITestOpenPush")
    }

    var isTestRun: Bool { fixture != nil || today != nil || mode != nil || program != nil || reset || push != nil || openPush != nil }

    /// Stan push narzucony argumentem testowym; `nil` — normalna praca rejestratora.
    var forcedPushState: PushState? {
        switch push {
        case "apnsRefused": .fallback(.apnsUnavailable)
        case "registered": .registered
        case "pending": .pending
        case "noPermission": .noPermission(asked: true)
        default: nil
        }
    }
}

/// Kontener zależności aplikacji: magazyn, ustawienia, zegar, dziennik, router, tryb pracy i motyw.
@MainActor
@Observable
final class AppEnvironment {
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored let dates: any DateProvider
    @ObservationIgnored let log: DiagnosticLog
    @ObservationIgnored let store: RecordStore
    @ObservationIgnored let launchOptions: LaunchOptions
    @ObservationIgnored let files: LocalFileStore
    @ObservationIgnored let horses: HorseRepository
    @ObservationIgnored let entries: EntryRepository
    @ObservationIgnored let reminders: ReminderRepository
    @ObservationIgnored let trainings: TrainingRepository
    /// Nagrania jazd: szczegóły treningu z nagraniem (przycinanie, przeliczanie, kosz) i dystans na listach (Task 22).
    @ObservationIgnored let recordings: RecordingRepository
    /// JEDYNY sklep sesji nagrywania (kontroler nagrywania i pasek NAG-01 dzielą tę instancję — Task 15).
    @ObservationIgnored let rideSessions: RideSessionStore
    /// Blokada zmiany trybu, odtworzenia kopii i „Rozłącz” przy niezapisanej jeździe (Task 31) — czyta ten sam sklep sesji co nagrywanie.
    @ObservationIgnored let rideGuard: RideSessionGuard
    /// JEDYNY kontroler nagrywania jazdy (aktor z maszyną `RideRecorder`).
    @ObservationIgnored let ride: RideRecordingController
    /// Odzyskiwanie niezakończonej jazdy (pytanie przy starcie, ekran startu) — na tym samym sklepie i kontrolerze (Task 17).
    @ObservationIgnored let rideRecovery: RideRecovery
    /// Zdjęcia i filmy zrobione w trakcie jazdy (`ride-media/` w kontenerze aplikacji, ZAT-05).
    @ObservationIgnored let rideMedia: RideMediaFiles
    /// Przygotowanie filmów po zapisie jazdy — pośrednik, bo repozytorium treningów powstaje w `init` przed pełną inicjalizacją `self`.
    @ObservationIgnored private let rideVideoHook: LateAction
    /// Pogoda jazd z Open-Meteo (Task 25): jeden pobierający dla zapisu jazdy, startu, powrotu sieci, zadania w tle i przełącznika
    /// „Pobieraj pogodę do jazd” (`setRideWeatherEnabled`).
    @ObservationIgnored let weather: WeatherFetcher
    @ObservationIgnored private let weatherRetryHook: LateAction
    @ObservationIgnored private let weatherNetwork = NetworkReturnTrigger()
    @ObservationIgnored private var weatherStarted = false
    /// Pogoda czeka na ponowienie (ustawia `HorselyApp`: zadanie w tle, gdy nie planuje go tryb z serwerem).
    @ObservationIgnored var scheduleWeatherRetry: @MainActor () -> Void = {}
    /// Ustawienia domyślne jazd i profile jazd koni (PAR-01…PAR-04).
    @ObservationIgnored let rideSettings: RideSettingsRepository
    /// Parametry jazdy konia przy starcie nagrywania: obowiązujące z `rideSettings` (profil konia i ustawienia domyślne). Gdy magazynu nie
    /// da się odczytać, jazda startuje na wartościach wbudowanych.
    @ObservationIgnored var rideParameters: @Sendable (_ horseId: String) async -> EffectiveRideParameters
    /// „Obecne ustawienia konia” w szczegółach nagrania („Przelicz z obecnymi ustawieniami konia”, STA-05): obowiązujące z `rideSettings`
    /// (Android `RideSettingsRepository.effective`); `nil` — nie dało się ich odczytać: nie ma oferty ani przeliczenia. Wartości wbudowane
    /// nie mogą ich udawać — przeliczenie nadpisałoby w programie statystyki policzone z progami konia.
    @ObservationIgnored var currentHorseParameters: @Sendable (_ horseId: String) async -> EffectiveRideParameters?
    /// Niezakończona jazda dla paska NAG-01 i ekranu nagrywania — migawka z JEDYNEGO sklepu sesji (`observeActiveRide`), uruchamia `RootView`.
    private(set) var activeRide: ActiveRide?
    let router = DeepLinkRouter()
    /// Licznik zmian magazynu — widoki z danymi złożonymi z wielu rekordów (Pulpit, terminy, oś czasu) odświeżają się, gdy rośnie.
    private(set) var dataRevision: Int64 = 0
    /// Konie w pamięci aplikacji (lista, kafle, karta) razem z miniaturami zdjęć; uruchamia go `RootView`.
    let horseDirectory: HorseDirectory

    /// Tryb pracy (FR-TRB-01); zapisywany w ustawieniach przy każdej zmianie.
    var workMode: WorkMode {
        didSet {
            settings.workMode = workMode
            if workMode == .standalone, oldValue != .standalone { Task { await prepareStore() } }
        }
    }

    var theme: ThemeSetting {
        didSet { settings.theme = theme }
    }

    /// Liczba niewysłanych operacji kolejki (plakietka na karcie „Więcej”) i konfliktów do rozstrzygnięcia.
    var queueCount = 0
    var conflictCount = 0
    /// Kolejka i konflikty (oznaczenia „czeka na wysłanie” / „wymaga poprawy” / „konflikt” na listach).
    private(set) var queue = QueueSnapshot()

    // MARK: Tryb online (faza 5)

    @ObservationIgnored let secrets: SecretStore
    @ObservationIgnored let network: NetworkMonitor
    @ObservationIgnored let client: ApiClient
    @ObservationIgnored let sync: SyncService
    @ObservationIgnored let outbox: OutboxProcessor
    @ObservationIgnored let resolver: ConflictResolver
    @ObservationIgnored let pairing: PairingService
    @ObservationIgnored let connectionLog: ConnectionLog
    @ObservationIgnored let reports: ReportRepository
    @ObservationIgnored let attachments: AttachmentStore
    @ObservationIgnored let notifications: NotificationScheduler
    /// Rejestracja telefonu na serwerze i stan push (spec 003). Źródło tokenu: Firebase w aplikacji, zaślepka w testach.
    @ObservationIgnored let pushRegistrar: PushRegistrar
    @ObservationIgnored private let pushStates: AsyncStream<PushState>
    /// Stan push: ekran „Powiadomienia”, karta Pulpitu i planista powiadomień lokalnych (lokalne wyłącza wyłącznie `registered`).
    private(set) var pushState: PushState = .standalone
    @ObservationIgnored let trash: TrashRepository
    @ObservationIgnored let backup: BackupService
    @ObservationIgnored private var notificationTask: Task<Void, Never>?
    /// Postęp wysyłki plików do programu (Kolejka wysyłki).
    let uploadProgress: UploadProgress
    /// Postęp przygotowania filmów z kolejki (kafel „Przygotowuję film… 45%”, decyzja A10).
    let videoProgress: VideoProgress
    /// Planuje zadanie w tle `pl.glapa.horsely.video` (ustawia `HorselyApp` po rejestracji zadań).
    @ObservationIgnored var scheduleVideoPreparation: @MainActor () -> Void = {}
    /// Dopobieranie tras nagrań jazd z programu (Task 30, `TrackFetchJob` Androida).
    @ObservationIgnored let trackFetcher: TrackFetcher
    /// Planuje zadanie w tle `pl.glapa.horsely.tracks` (ustawia `HorselyApp` po rejestracji zadań).
    @ObservationIgnored var scheduleTrackFetch: @MainActor () -> Void = {}
    @ObservationIgnored private var trackFetchRunning = false
    /// Blokada aplikacji (zablokowana od startu, gdy włączona).
    let appLock: AppLockState
    /// Jeden stan połączenia dla całej aplikacji (pasek, ikonka, podtytuł „Dane z …”).
    let connection: ConnectionStatus
    /// Rozwinięcie i zwinięcie komunikatu o połączeniu — wspólne dla wszystkich ekranów.
    let indicator = ConnectionIndicator()
    /// Możliwości programu (np. status „Kontuzjowany” w trybie online).
    private(set) var capabilities: ProgramCapabilities = .none
    private(set) var programVersion: String?
    /// Pierwsze pobranie danych po parowaniu — baner na Pulpicie.
    private(set) var initialSync: SyncProgress?
    private(set) var initialSyncRunning = false
    @ObservationIgnored private var onlineStarted = false
    @ObservationIgnored var inboxRunning = false
    /// Filtry działów Treningi, Zakupy i Zawody — zapamiętane do zamknięcia aplikacji (US11/5).
    let sectionFilters: SectionFilters

    init(
        settings: SettingsStore, dates: any DateProvider, log: DiagnosticLog, store: RecordStore, files: LocalFileStore,
        launchOptions: LaunchOptions = LaunchOptions(arguments: []), secrets: SecretStore? = nil, transport: ProgramTransport? = nil,
        probe: ConnectProbe? = nil, uploader: BackgroundUploader? = nil, pushTokens: (any PushTokenSource)? = nil, rideMediaDirectory: URL? = nil,
        weatherSource: (any WeatherSource)? = nil
    ) {
        self.settings = settings
        self.dates = dates
        self.log = log
        self.store = store
        self.launchOptions = launchOptions
        self.files = files
        let currentMode: @Sendable () -> WorkMode = { settings.workMode }
        self.horses = HorseRepository(store: store, files: files, dates: dates, mode: currentMode)
        self.horseDirectory = HorseDirectory(repository: horses)
        self.entries = EntryRepository(store: store, dates: dates, mode: currentMode)
        self.reminders = ReminderRepository(entries: entries)
        let rideSettings = RideSettingsRepository(store: store, mode: currentMode)
        self.rideSettings = rideSettings
        self.rideParameters = { horseId in (try? await rideSettings.effective(horseId: horseId)) ?? RideParameters.resolve(RideDefaults.builtIn, nil) }
        self.currentHorseParameters = { horseId in try? await rideSettings.effective(horseId: horseId) }
        let rideSessions = store.makeRideSessionStore()
        self.rideSessions = rideSessions
        let rideGuard = RideSessionGuard(rideSessions)
        self.rideGuard = rideGuard
        let rideNotifier = LocalRideNotifier(texts: .app)
        let ride = RideRecordingController(
            store: rideSessions, locations: SystemLocationSource(), motion: CoreMotionSource(), battery: DeviceBatteryMonitor(),
            notifier: rideNotifier, activity: LiveRideActivityPresenter(log: { log.log(RideRecordingController.logCategory, $0) }),
            log: { log.log(RideRecordingController.logCategory, $0) }
        )
        self.ride = ride
        let rideMedia = RideMediaFiles(
            root: rideMediaDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("horsely-ride-media-\(UUID().uuidString)", isDirectory: true)
        )
        self.rideMedia = rideMedia
        self.rideRecovery = RideRecovery(
            store: rideSessions, controller: ride, notifier: rideNotifier, deleteMedia: { rideMedia.delete($0) },
            log: { log.log(RideRecordingController.logCategory, $0) }
        )
        self.workMode = settings.workMode
        self.theme = settings.theme
        self.sectionFilters = SectionFilters(today: dates.today())
        self.appLock = AppLockState(enabled: settings.appLockEnabled, suppressed: launchOptions.isTestRun)

        // Bez jawnej grupy: domyślna grupa to pierwsza z `keychain-access-groups` (wspólna z rozszerzeniem).
        let secretStore = secrets ?? KeychainStore()
        let monitor = NetworkMonitor()
        let status = ConnectionStatus()
        let connectionLog = ConnectionLog(log: log, enabled: { ConnectionLog.isEnabled(until: settings.connectionLogUntil) })
        let capabilitiesOf: @Sendable () async -> ProgramCapabilities = { ProgramCapabilities(serialized: try? await store.meta(SyncMetaKey.capabilities)) }
        let client = ApiClient(
            addresses: StoreAddressBook(store: store), secrets: secretStore, transport: transport ?? uploader ?? URLSessionTransport(), probe: probe ?? TCPConnectProbe(),
            network: { monitor.conditions }, wifiOnly: { settings.wifiOnly }, capabilities: capabilitiesOf,
            events: { [weak status] event in Task { @MainActor in status?.handle(event) } }, connectionLog: connectionLog
        )
        self.secrets = secretStore
        self.network = monitor
        self.connection = status
        self.connectionLog = connectionLog
        self.client = client
        let pushStream = AsyncStream<PushState>.makeStream()
        let registrar = PushRegistrar(
            api: PushApi(client: client), tokens: pushTokens ?? DisabledPushTokenSource(), settings: settings, capabilities: capabilitiesOf,
            authorization: { await systemPushAuthorization() }, log: { log.log(PushDiagnostics.category, $0) },
            onState: { pushStream.continuation.yield($0) }
        )
        self.pushRegistrar = registrar
        self.pushStates = pushStream.stream
        self.sync = SyncService(client: client, store: store, log: { log.log("sync", $0) }, onRemoved: { refs in
            for ref in refs where ref.type == .attachment { files.delete(attachmentId: ref.id) }
        }, onCapabilitiesChange: { change in
            // `push` pojawiło się albo zniknęło na serwerze: rejestracja albo powrót powiadomień lokalnych (FR-002, FR-011).
            Task { await registrar.reconcile(.capabilities(change)) }
        })
        let progress = UploadProgress()
        self.uploadProgress = progress
        self.outbox = OutboxProcessor(store: store, client: client, capabilities: capabilitiesOf, log: { log.log("queue", $0) }, uploadProgress: { id, sent, total in
            Task { @MainActor in progress.update(operationId: id, sent: sent, total: total) }
        })
        self.recordings = RecordingRepository(
            store: store, mode: currentMode, client: client, capabilities: capabilitiesOf, processor: outbox, dates: dates,
            log: { log.log(RideRecordingController.logCategory, $0) }
        )
        self.trackFetcher = TrackFetcher(
            store: store, client: client, capabilities: capabilitiesOf, standalone: { settings.workMode != .online },
            log: { log.log(RideRecordingController.logCategory, $0) }
        )
        self.resolver = ConflictResolver(store: store, client: client, capabilities: capabilitiesOf)
        self.pairing = PairingService(store: store, client: client, secrets: secretStore, files: files, rideGuard: rideGuard)
        self.reports = ReportRepository(store: store, client: client, mode: currentMode, dates: dates, capabilities: capabilitiesOf)
        self.notifications = NotificationScheduler(store: store)
        self.trash = TrashRepository(store: store, entries: entries, files: files, dates: dates)
        self.backup = BackupService(
            store: store, files: files, workDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("horsely-backup", isDirectory: true),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.0.0", dates: dates,
            rideGuard: rideGuard
        )
        let videoProgress = VideoProgress()
        self.videoProgress = videoProgress
        self.attachments = AttachmentStore(
            store: store, files: files, client: client, mode: currentMode, settings: { AttachmentSettings(settings) }, dates: dates, videos: VideoPreparation(),
            videoProgress: { id, percent in Task { @MainActor in videoProgress.set(attachmentId: id, percent: percent) } },
            // Film z kolejki, którego nie da się przygotować, nie ginie (film z jazdy jest w `Outbox/` jedyną kopią).
            keptDirectory: rideMedia.root.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true)
        )
        horseDirectory.useThumbnailSource(attachments)
        // Zapis jazdy jako treningu (Task 21): kopie plików z jazdy trafiają do załączników, a przygotowanie filmów rusza dopiero po
        // zatwierdzeniu transakcji (`scheduleVideoPreparation` jest ustawiane przez `HorselyApp` po rejestracji zadań w tle).
        let videoHook = LateAction()
        self.rideVideoHook = videoHook
        // Pogoda jazd (Task 25). Bez jawnego źródła nic nie wychodzi do sieci (testy i uruchomienia testowe); aplikacja podaje
        // `OpenMeteoClient`.
        let retryHook = LateAction()
        self.weatherRetryHook = retryHook
        let weather = WeatherFetcher(
            recordings: recordings, source: weatherSource ?? NoWeatherSource(), enabled: { settings.rideWeatherEnabled },
            log: { log.log(WeatherFetcher.logCategory, $0) }, retryPending: { await retryHook.run() }
        )
        self.weather = weather
        let queue = self.outbox
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "3.0.0"
        self.trainings = TrainingRepository(entries: entries, ride: RideSaveDeps(
            attachments: attachments, mediaURL: { rideMedia.url(for: $0) }, releaseMedia: { rideMedia.delete($0) },
            keptDirectory: rideMedia.root.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true),
            scheduleVideoPreparation: { await videoHook.run() }, appVersion: appVersion,
            weatherEnabled: { settings.rideWeatherEnabled },
            scheduleWeather: { recordingOperation in
                Task {
                    // Najpierw próba wysłania nagrania, potem pogoda (Android `saveWithRecording`); zapis jazdy na to nie czeka.
                    if let recordingOperation { _ = await queue.sendNow(recordingOperation, timeout: 30) }
                    await weather.request()
                }
            },
            log: { log.log(RideRecordingController.logCategory, $0) }
        ))
        // Zarejestrowany telefon nie planuje powiadomień lokalnych już od pierwszego przeliczenia po starcie (bez chwilowego dubla);
        // pierwsza publikacja rejestratora poprawi stan, gdyby coś się zmieniło (zgoda, możliwości serwera).
        if settings.workMode == .online, settings.pushRegistration.registered { pushState = .registered }
        rideVideoHook.set { [weak self] in await self?.videosAfterRideSave() }
        weatherRetryHook.set { [weak self] in await self?.weatherNeedsRetry() }
    }

    /// Przygotowuje magazyn do pracy: w trybie samodzielnym wstawia domyślne słowniki (gdy ich jeszcze nie ma).
    func prepareStore() async {
        guard workMode == .standalone else { return }
        do {
            try await entries.seedDictionariesIfNeeded()
            try await entries.addMissingTrainingTypesOnce()
        } catch {
            log.log("storage", "Nie można dodać domyślnych słowników: \(error.localizedDescription)")
        }
    }

    // MARK: Tryb online

    /// Start pracy z programem: przerwane wysyłki → wynik nieznany, stan połączenia, wysyłka kolejki i odświeżenie danych.
    /// `trigger` mówi rejestratorowi push, czy to start aplikacji, czy świeże parowanie.
    func startOnline(trigger: PushTrigger = .launch) async {
        guard workMode == .online, !onlineStarted else { return }
        onlineStarted = true
        network.start()
        network.onChange { [weak self] conditions in
            Task { @MainActor in
                self?.connection.networkChanged(available: conditions.isAvailable)
                if conditions.isAvailable { await self?.sendQueue() }
            }
        }
        #if DEBUG
        if let scenario = launchOptions.program.flatMap(DemoProgramTransport.Scenario.init(rawValue:)), launchOptions.mode == .online {
            await DemoProgramTransport.seed(scenario, environment: self)
        }
        #endif
        let sync = self.sync
        connection.setChecker { await sync.checkConnection() }
        await loadPairingInfo()
        await outbox.recover()
        connection.enterForeground()
        // Rejestracja push idzie osobno: nie opóźnia odświeżenia danych, a jej błędy nie wpływają na stan połączenia.
        await pushRegistrar.startObservingTokenChanges()
        let registrar = pushRegistrar
        if launchOptions.forcedPushState == nil { Task { await registrar.reconcile(trigger) } }
        await refresh(force: false)
        // Przy starcie także wtedy, gdy odświeżenie nie było jeszcze należne (`TrackFetchWorker` Androida przy starcie aplikacji).
        Task { await fetchTracks() }
    }

    /// Dopobieranie brakujących albo nieaktualnych tras nagrań (po odświeżeniu i przy starcie): na pierwszym planie od razu, a dopóki
    /// coś zostaje (limit przebiegu, brak sieci, „tylko przez Wi‑Fi”) — zadanie w tle. Jeden przebieg naraz.
    func fetchTracks() async {
        guard workMode == .online, !trackFetchRunning, await trackFetcher.hasWork() else { return }
        trackFetchRunning = true
        defer { trackFetchRunning = false }
        let fetcher = trackFetcher
        let outcome = await withBackgroundTime(BackgroundWork.tracksIdentifier) { await fetcher.run() }
        if outcome != .done { scheduleTrackFetch() }
    }

    // MARK: Pogoda jazd (Task 25)

    /// Po starcie trybu (i przerwanych wysyłek kolejki): pogoda czekających jazd i nasłuch powrotu sieci. Bez czekania na wynik.
    func startWeather() async {
        guard workMode != .unset else { return }
        weatherStarted = true
        let weather = self.weather
        weatherNetwork.start { Task { await weather.request() } }
        await weather.request()
    }

    /// Powrót na pierwszy plan: ponowne zlecenie pogody (przed `startWeather` nic nie robi — start zleci je sam).
    func requestWeather() {
        guard weatherStarted else { return }
        let weather = self.weather
        Task { await weather.request() }
    }

    /// „Pobieraj pogodę do jazd” (POG-03): zapis od razu, potem przebieg po jazdach czekających — z włączonym pobiera, z wyłączonym
    /// oznacza je `Disabled` bez połączenia (`onRideWeatherSettingChanged` Androida). Nie zależy od życia ekranu.
    func setRideWeatherEnabled(_ enabled: Bool) {
        settings.rideWeatherEnabled = enabled
        let weather = self.weather
        Task { await weather.request() }
    }

    /// Przebieg pogody zostawił jazdy do ponowienia.
    private func weatherNeedsRetry() {
        scheduleWeatherRetry()
    }

    // MARK: Push z serwera

    /// Zmiany stanu push z rejestratora: ekran, karta Pulpitu i przeliczenie powiadomień lokalnych; uruchamia je `RootView`.
    func observePushState() async {
        if let forced = launchOptions.forcedPushState {
            pushState = forced
            rescheduleNotifications()
            return
        }
        await pushRegistrar.state()
        for await state in pushStates {
            pushState = state
            rescheduleNotifications()
        }
    }

    /// Po przerwanej zmianie trybu (albo w trybie samodzielnym / bez wyboru trybu) nie może zostać ślad rejestracji push:
    /// znacznik `push.active`, token w bibliotece, zarejestrowany telefon na serwerze (research R9).
    func cleanUpStalePush() async {
        guard workMode != .online, settings.pushActive || settings.pushRegistration.registered else { return }
        await pushRegistrar.unregister()
    }

    /// Wejście na pierwszy plan: zgoda systemu mogła się zmienić, a rejestracja nadrobić zaległość (R7).
    func pushEnteredForeground() async {
        guard workMode == .online else { return }
        await pushRegistrar.reconcile(.foreground)
    }

    /// Przejście w tło: oczekujące ponowienia rejestracji są anulowane.
    func pushEnteredBackground() async {
        await pushRegistrar.suspend()
    }

    /// Dotknięcie wiadomości z serwera: ekran wg rodzaju (`PushDeepLink`), a dla wiadomości o terminach — synchronizacja (FR-017, FR-019).
    func open(serverMessage message: PushMessage) {
        log.log(PushDiagnostics.category, PushDiagnostics.message(kind: message.kind))
        if let url = URL(string: PushDeepLink.url(for: message)) { router.handle(url: url, mode: workMode) }
        if message.triggersSync, workMode == .online { Task { await refresh(force: true) } }
    }

    /// Wiadomość z serwera przy otwartej aplikacji (FR-016, FR-017): pokazana tylko przy zarejestrowanym telefonie (inaczej
    /// powiadomienia planuje telefon, więc byłby dubel), także przy „ukryj szczegóły” (Clarifications Q2); wiadomość o terminach
    /// odświeża dane. Dziennik: tylko rodzaj wiadomości.
    func presentation(forServerMessage message: PushMessage) -> UNNotificationPresentationOptions {
        log.log(PushDiagnostics.category, PushDiagnostics.message(kind: message.kind))
        guard pushState == .registered else { return [] }
        if message.triggersSync { Task { await refresh(force: true) } }
        return [.banner, .list, .sound]
    }

    func loadPairingInfo() async {
        guard let info = try? await store.read({ try $0.pairingInfo() }) else { return }
        capabilities = info.capabilities
        programVersion = info.programVersion
        connection.dataFrom = info.lastSyncAt
    }

    /// Przygotowanie filmów czekających w kolejce (po dodaniu, przy starcie — wznowienie przerwanego), potem wysyłka; dopóki coś czeka,
    /// zaplanowane jest też zadanie w tle, które dokończy przygotowanie po zamknięciu aplikacji (decyzja A10).
    func prepareVideos() async {
        guard workMode == .online, await attachments.hasPreparingVideos() else { return }
        scheduleVideoPreparation()
        let attachments = self.attachments
        let released = await withBackgroundTime(BackgroundWork.videoIdentifier) { await attachments.resumePreparation() }
        if released > 0 { await sendQueue() }
    }

    /// Po zatwierdzonym zapisie jazdy z filmem (Task 21): zadanie w tle i przygotowanie filmów z kolejki (operacje `held` już istnieją).
    func videosAfterRideSave() async {
        guard workMode == .online else { return }
        scheduleVideoPreparation()
        Task { await prepareVideos() }
    }

    /// Praca, która może trwać minuty (przygotowanie filmu), dostaje od systemu czas na dokończenie po zejściu aplikacji w tło
    /// (`beginBackgroundTask`). Gdy czas się kończy, praca jest anulowana — przygotowanie kończy się jako „przerwane” (operacja zostaje
    /// `held` ze źródłem i wznowi ją zadanie w tle albo następny start), a nie „odrzucone”.
    func withBackgroundTime<T: Sendable>(_ name: String, _ work: @escaping @Sendable () async -> T) async -> T {
        let job = Task { await work() }
        let assertion = BackgroundAssertion()
        assertion.begin(name) { job.cancel() }
        let result = await job.value
        assertion.end()
        return result
    }

    /// Wysyłka kolejki (po zapisie, odzyskaniu sieci, „Wyślij teraz”).
    @discardableResult
    func sendQueue() async -> ProcessSummary {
        guard workMode == .online else { return ProcessSummary() }
        return await outbox.processAll()
    }

    /// Odświeżenie: najpierw kolejka, potem dane programu. `force == false` — tylko gdy od ostatniego minęło ≥ 15 min.
    func refresh(force: Bool) async {
        guard workMode == .online else { return }
        let info = try? await store.read { try $0.pairingInfo() }
        if !force && !BackgroundWork.isRefreshDue(lastSyncAt: info?.lastSyncAt, now: Date()) { return }
        await sendQueue()
        let first = info?.lastSyncAt == nil
        if first {
            initialSyncRunning = true
            initialSync = SyncProgress(records: 0, bytes: 0, totalBytes: nil)
        }
        let outcome = await sync.refresh { progress in
            Task { @MainActor [weak self] in if self?.initialSyncRunning == true { self?.initialSync = progress } }
        }
        initialSyncRunning = false
        initialSync = nil
        if case let .done(_, _, _, at, _) = outcome {
            connection.dataFrom = at
            rescheduleNotifications()
            // Nowe albo zmienione nagrania przyszły bez tras — dopobranie w tle tego ekranu.
            Task { await fetchTracks() }
        }
        await loadPairingInfo()
        // Kolejne odświeżenie ponawia miniatury zdjęć koni, których pobranie się nie udało (FR-008).
        await horseDirectory.retryMissingThumbnails()
    }

    /// Po zapisie z formularza: w trybie online wysyła operacje i czeka ≤ 1 s. Zwraca tekst komunikatu
    /// („Zapisano” / „Zapisano — wyślę po połączeniu z komputerem” / konflikt).
    func messageAfterSave(_ saved: EntrySaved, edited: Bool) async -> String {
        let savedText = tr(edited ? "entry_updated" : "common_saved")
        guard workMode == .online, let last = saved.operationIds.last else { return savedText }
        let result = await outbox.sendNow(last)
        Task { await sendQueue() }
        switch result {
        case .sent, .alreadyHandled: return savedText
        case .conflict: return tr("common_saved_conflict")
        case .rejected, .queued: return tr("common_saved_queued")
        }
    }

    /// Zapis parowania (pierwsze, ponowne albo zmiana trybu samodzielny → online).
    func completePairing(_ request: PairingRequest, result: PairingResult) async throws -> StableIdentity {
        let replacing = workMode == .standalone
        // Niezapisana jazda: dane telefonu zostają, tryb samodzielny też (`RideBlockedError` — komunikat pokazuje kreator parowania).
        if replacing { try await rideGuard.check(.switchMode) }
        // Ponowne parowanie (inny klucz albo serwer): stary telefon-adresat jest wyrejestrowany, zanim stary klucz zniknie (R9).
        if workMode == .online { await pushRegistrar.unregister() }
        let identity = try await pairing.commit(request, result: result, replacingStandaloneData: replacing)
        settings.modeChangePending = nil
        connection.reset()
        onlineStarted = false
        workMode = .online
        // Poprawka 2.1.0 (jak Android): parowanie włącza powiadomienia o terminach, gdy telefon ma już zgodę.
        settings.notificationsEnabled = Self.notificationsEnabledAfterPairing(authorization: await systemPushAuthorization(), current: settings.notificationsEnabled)
        rescheduleNotifications()
        await startOnline(trigger: .paired)
        return identity
    }

    /// Po sparowaniu powiadomienia o terminach są włączone, jeśli były albo telefon ma już zgodę na powiadomienia.
    nonisolated static func notificationsEnabledAfterPairing(authorization: PushAuthorization, current: Bool) -> Bool {
        current || authorization == .allowed
    }

    /// „Rozłącz”: klucz, pamięć, kolejka i adresy usunięte; aplikacja wraca do wyboru trybu.
    func disconnect() async throws {
        // Przed jakąkolwiek zmianą: sesja jazdy nie należy do danych, które „Rozłącz” czyści (zostałaby z koniem, którego już nie ma).
        try await rideGuard.check(.disconnect)
        // Push: `DELETE push/device` musi wyjść, zanim klucz API zniknie z pęku kluczy (research R9); wynik nie blokuje odparowania.
        await pushRegistrar.unregister()
        try await pairing.disconnect()
        // Po skasowaniu danych (sesja jazdy nie czeka — sprawdzone na początku): pliki z jazd bez odwołania nie zostają w telefonie.
        await sweepRideFiles()
        connection.reset()
        connection.enterBackground()
        onlineStarted = false
        capabilities = .none
        programVersion = nil
        workMode = .unset
    }

    /// Przejście online → samodzielny, krok 1 (T129): aktualne dane z programu i brakujące oryginały załączników. Zwraca, czego
    /// nie udało się pobrać (dane, liczba plików).
    func prepareStandaloneSwitch(progress: @escaping @Sendable @MainActor (Int) -> Void) async -> (syncFailed: Bool, missingFiles: Int) {
        let outcome = await sync.refresh { value in Task { @MainActor in progress(value.records) } }
        let attachments = (try? await store.read { access in
            try access.query(.attachment, includeDeleted: true).compactMap { row -> LocalAttachment? in
                guard try access.file(attachmentId: row.id, kind: .original) == nil else { return nil }
                return try row.record(as: LocalAttachment.self)
            }
        }) ?? []
        var missing = 0
        for attachment in attachments {
            if (try? await self.attachments.content(attachment)) == nil { missing += 1 }
        }
        // Miniatury zdjęć koni z pobranych oryginałów — awatary działają w trybie samodzielnym bez programu (FR-011).
        await horseDirectory.retryMissingThumbnails()
        return (!outcome.succeeded, missing)
    }

    /// Krok 2: dane zostają jako punkt startowy, połączenie i klucz znikają, tryb samodzielny.
    func completeStandaloneSwitch() async throws {
        // Nagrywanie mogło ruszyć w trakcie pobierania danych — sprawdzenie przed wyrejestrowaniem push i jakąkolwiek zmianą.
        try await rideGuard.check(.switchMode)
        await pushRegistrar.unregister()
        try await pairing.switchToStandalone()
        connection.reset()
        onlineStarted = false
        capabilities = .none
        programVersion = nil
        settings.backupReminderSnoozedUntil = nil
        workMode = .standalone
    }

    /// Kolejka i konflikty jako strumień (licznik „Więcej”, oznaczenia na listach).
    func observeQueue() async {
        do {
            for try await snapshot in store.queueUpdates() {
                queue = snapshot
                queueCount = snapshot.unsentCount
                conflictCount = snapshot.openConflicts.count
            }
        } catch {
            log.log("queue", "Obserwacja kolejki zatrzymana: \(error.localizedDescription)")
        }
    }

    /// Oznaczenie rekordu na listach (tryb online).
    func marker(_ type: RecordType, id: String) -> RecordMarker? {
        workMode == .online ? queue.marker(type, id: id) : nil
    }

    /// Jazda blokująca zmianę trybu, odtworzenie kopii i „Rozłącz” (okna przed operacją); błąd odczytu — `nil` (operacja sprawdzi jeszcze raz
    /// i wtedy się nie wykona).
    func rideBlock() async -> RideModeBlock? {
        try? await rideGuard.blockedBy()
    }

    /// Sprzątanie plików jazd i osieroconych katalogów kolejki (Task 31, `RideMediaJanitor`): przy starcie aplikacji i po „Rozłącz”.
    func sweepRideFiles() async {
        let log = self.log
        let janitor = RideMediaJanitor(
            sessions: rideSessions, mediaDirectory: rideMedia.root, store: store, outboxDirectory: attachments.outboxDirectory,
            log: { log.log(RideRecordingController.logCategory, $0) }
        )
        await janitor.sweep()
    }

    /// Zachowanie plików odrzucanej jazdy: galeria („Tylko dodawanie”), a bez zgody — `ride-media/kept/`. Wspólne dla „Anuluj” na ekranie
    /// zakończenia i „Odrzuć” z pytania o niezakończoną jazdę (Android `RideRecoveryDialog.discardSession`).
    func rideMediaKeeper() -> RideMediaKeeper {
        let log = self.log
        let media = rideMedia
        return RideMediaKeeper(
            gallery: PhotoLibraryRideGallery(), mediaURL: { media.url(for: $0) },
            keptDirectory: media.root.appendingPathComponent(RideMediaKeeper.keptDirectoryName, isDirectory: true),
            log: { log.log(RideRecordingController.logCategory, $0) }
        )
    }

    /// Niezakończona jazda z sklepu sesji (pasek NAG-01); uruchamia ją `RootView`.
    func observeActiveRide() async {
        for await ride in rideSessions.observeActiveRide() { activeRide = ride }
    }

    /// Pętla odświeżania widoków po zmianach w magazynie; uruchamia ją `RootView`.
    func observeChanges() async {
        do {
            for try await counter in entries.observeChanges() {
                dataRevision = counter
                rescheduleNotifications()
            }
        } catch {
            log.log("storage", "Obserwacja zmian zatrzymana: \(error.localizedDescription)")
        }
    }

    /// Środowisko produkcyjne: baza w kontenerze App Group (a bez niego — w Application Support), dziennik obok.
    static func live(arguments: [String] = ProcessInfo.processInfo.arguments) -> AppEnvironment {
        #if DEBUG
        let options = LaunchOptions(arguments: arguments)
        #else
        let options = LaunchOptions(arguments: [])
        #endif

        let directory = AppDatabase.appGroupDirectory(identifier: AppIdentity.appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let log = DiagnosticLog(directory: directory.appendingPathComponent("Logs", isDirectory: true))

        let settings: SettingsStore
        if options.isTestRun {
            // Przebieg testowy: ustawienia z osobnego zestawu (czyszczonego przy `-UITestReset`), żeby testy nie dziedziczyły stanu.
            let suite = "horsely.uitest"
            let defaults = UserDefaults(suiteName: suite)
            if options.reset { defaults?.removePersistentDomain(forName: suite) }
            settings = SettingsStore(defaults: defaults)
            if let mode = options.mode { settings.workMode = mode }
        } else {
            settings = SettingsStore()
        }

        let database = openDatabase(options: options, directory: directory, log: log)

        let dates: any DateProvider = options.today.map { FixedDateProvider(today: $0) } ?? SystemDateProvider()
        let files = makeFileStore(directory: directory, log: log)
        #if DEBUG
        if let scenario = options.program.flatMap(DemoProgramTransport.Scenario.init(rawValue:)) {
            return AppEnvironment(
                settings: settings, dates: dates, log: log, store: RecordStore(database: database), files: files, launchOptions: options,
                secrets: InMemorySecretStore(), transport: DemoProgramTransport(scenario: scenario), probe: AlwaysReachable()
            )
        }
        #endif
        // Pliki do programu idą sesją w tle (FR-M-ZAL-04); przebiegi testowe zostają przy zwykłym transporcie i bez Firebase.
        return AppEnvironment(
            settings: settings, dates: dates, log: log, store: RecordStore(database: database), files: files, launchOptions: options,
            uploader: options.isTestRun ? nil : BackgroundUploader.shared,
            pushTokens: options.isTestRun ? nil : FirebasePushTokenSource.shared,
            rideMediaDirectory: options.isTestRun ? nil : directory.appendingPathComponent(RideMediaFiles.directoryName, isDirectory: true),
            weatherSource: options.isTestRun ? nil : OpenMeteoClient()
        )
    }
}

/// Pliki załączników w kontenerze App Group; gdy katalog jest niedostępny — w katalogu tymczasowym (dane nie przetrwają).
private func makeFileStore(directory: URL, log: DiagnosticLog) -> LocalFileStore {
    do {
        return try LocalFileStore(root: directory.appendingPathComponent("Files", isDirectory: true))
    } catch {
        log.log("storage", "Nie można otworzyć katalogu plików: \(error.localizedDescription)")
    }
    do {
        return try LocalFileStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("horsely-files-\(UUID().uuidString)"))
    } catch {
        fatalError("Katalog tymczasowy musi być dostępny: \(error)")
    }
}

private func openDatabase(options: LaunchOptions, directory: URL, log: DiagnosticLog) -> AppDatabase {
    do {
        return options.isTestRun ? try AppDatabase.inMemory() : try AppDatabase.open(in: directory)
    } catch {
        log.log("storage", "Nie można otworzyć bazy: \(error.localizedDescription)")
    }
    // Aplikacja nie powinna się zawieszać na starcie; bez trwałej bazy dane nie przetrwają zamknięcia.
    do {
        return try AppDatabase.inMemory()
    } catch {
        fatalError("Baza w pamięci musi się otworzyć: \(error)")
    }
}

extension ThemeSetting {
    /// `nil` = zgodnie z systemem.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

extension AppEnvironment {
    /// Środowisko do testów i migawek: baza w pamięci, dziennik w katalogu tymczasowym, stały dzień (domyślnie 2026-10-05).
    static func testing(
        settings: SettingsStore,
        today: LocalDate = LocalDate(year: 2026, month: 10, day: 5)!,
        queueCount: Int = 0,
        conflictCount: Int = 0
    ) -> AppEnvironment {
        let log = DiagnosticLog(directory: FileManager.default.temporaryDirectory.appendingPathComponent("horsely-test-log-\(UUID().uuidString)"))
        let database = try! AppDatabase.inMemory()
        let files = try! LocalFileStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("horsely-test-files-\(UUID().uuidString)"))
        let environment = AppEnvironment(settings: settings, dates: FixedDateProvider(today: today), log: log, store: RecordStore(database: database), files: files)
        environment.queueCount = queueCount
        environment.conflictCount = conflictCount
        return environment
    }
}

/// Zgoda systemu na pracę po zejściu w tło (`UIApplication.beginBackgroundTask`); `end()` kończy ją dokładnie raz — po pracy albo
/// po upływie czasu (wtedy najpierw `onExpiration`).
@MainActor
final class BackgroundAssertion {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    func begin(_ name: String, onExpiration: @escaping @MainActor @Sendable () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                onExpiration()
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// Akcja ustawiana po inicjalizacji środowiska (przygotowanie filmów po zapisie jazdy, ponowienie pogody).
final class LateAction: Sendable {
    private let action = Mutex<(@Sendable () async -> Void)?>(nil)

    func set(_ value: @escaping @Sendable () async -> Void) {
        action.withLock { $0 = value }
    }

    func run() async {
        let current = action.withLock { $0 }
        await current?()
    }
}

/// Postęp przygotowania filmów (0–100 %) według `id` załącznika — „Przygotowuję film… 45%” na kaflu (decyzja A10).
@MainActor
@Observable
final class VideoProgress {
    private(set) var percent: [String: Int] = [:]

    func set(attachmentId: String, percent value: Int?) {
        percent[attachmentId] = value.map { min(max($0, 0), 100) }
    }
}

/// Postęp wysyłki pliku do programu: operacja, wysłane i wszystkie bajty (Kolejka wysyłki — „Wysyłanie plików do programu”).
@MainActor
@Observable
final class UploadProgress {
    private(set) var operationId: String?
    private(set) var sent: Int64 = 0
    private(set) var total: Int64?

    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(Double(sent) / Double(total), 1)
    }

    func update(operationId: String, sent: Int64, total: Int64?) {
        self.operationId = operationId
        self.sent = sent
        self.total = total
        if let total, sent >= total { self.operationId = nil }
    }
}

extension AppEnvironment {
    /// Przelicza powiadomienia o terminach (FR-M-POW-03) — po zmianach w magazynie, odświeżeniu i zmianie ustawień. Seria zmian
    /// (np. pełne pobranie) daje jedno przeliczenie.
    func rescheduleNotifications() {
        notificationTask?.cancel()
        notificationTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await rescheduleNotificationsNow()
        }
    }

    /// Przeliczenie od razu (zadanie w tle, ekran ustawień).
    func rescheduleNotificationsNow() async {
        let settings = settings
        // Gdy powiadomienia o terminach wysyła serwer (stan `registered`), telefon nie planuje własnych — bez dubli (FR-006, FR-007).
        let enabled = settings.notificationsEnabled && workMode != .unset && pushState.localRemindersActive && !launchOptions.isTestRun
        await notifications.reschedule(
            enabled: enabled, settings: NotificationPlanSettings(time: settings.notificationsDailyTime, onDueDate: settings.notificationsOnDueDate),
            hideDetails: settings.notificationsHideDetails, now: Date(), fetchedAt: workMode == .online ? connection.dataFrom : nil
        )
    }
}

/// Zgoda telefonu na powiadomienia w kształcie rejestratora push: `provisional` i `ephemeral` liczą się jako zgoda.
func systemPushAuthorization() async -> PushAuthorization {
    switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
    case .authorized, .provisional, .ephemeral: .allowed
    case .notDetermined: .notDetermined
    default: .denied
    }
}
