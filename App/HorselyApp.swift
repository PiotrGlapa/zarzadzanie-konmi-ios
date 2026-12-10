import HorselyCore
import HorselyKit
import SwiftUI
import UserNotifications

/// Punkt wejścia aplikacji. Środowisko (magazyn, ustawienia, zegar, router) tworzone raz przy starcie; zadania w tle rejestrowane
/// przed końcem uruchamiania (wymóg `BGTaskScheduler`).
@main
struct HorselyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var environment: AppEnvironment
    private let background: BackgroundTasks
    private let notificationDelegate: NotificationDelegate

    init() {
        // Kopie robocze eksportu (raporty, trasy GPX ze współrzędnymi) z poprzedniego uruchomienia (Android `clearExports`).
        ExportDirectory.clear()
        let environment = AppEnvironment.live()
        #if DEBUG
        // Testy UI: szybka akcja ikony podana jako argument (`-UITestShortcut <typ>`).
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-UITestShortcut"), arguments.indices.contains(index + 1) {
            QuickActions.shared.pending = arguments[index + 1]
        }
        #endif
        _environment = State(initialValue: environment)
        let settings = environment.settings
        let store = environment.store
        let sync = environment.sync
        let outbox = environment.outbox
        let network = environment.network
        let attachments = environment.attachments
        let weather = environment.weather
        let trackFetcher = environment.trackFetcher
        background = BackgroundTasks(
            refresh: { _ in
                await environment.processSharedInbox()
                // Okno planu powiadomień (14 dni) przesuwa się z każdym przebiegiem w tle.
                await environment.rescheduleNotificationsNow()
                guard settings.workMode == .online else {
                    // Pogoda czekających jazd (Task 25) — w trybie samodzielnym to jedyna praca z siecią w tle.
                    await weather.run()
                    return true
                }
                // Push z serwera: jedna próba nadrobienia rejestracji, bez ponowień (spec 003, research R7).
                await environment.pushRegistrar.reconcile(.background)
                _ = await outbox.processAll()
                // Pogoda po wysyłce kolejki, obok odświeżenia — czas zadania w tle jest krótki.
                async let forecast = weather.run()
                let hasLocal = ((try? await store.read { try $0.addresses() }) ?? []).contains(where: \.isLocal)
                var refreshed = true
                if BackgroundWork.mayRefresh(network: network.conditions, wifiOnly: settings.wifiOnly, hasLocalAddress: hasLocal) {
                    refreshed = await sync.refresh(background: true).succeeded
                }
                _ = await forecast
                // Nagrania pobrane bez tras: osobne zadanie (czas odświeżenia w tle jest krótki).
                if refreshed, await trackFetcher.hasWork() { await MainActor.run { environment.scheduleTrackFetch() } }
                return refreshed
            },
            sync: { _ in
                await environment.processSharedInbox()
                guard settings.workMode == .online else { return true }
                return await outbox.processAll().stopped == nil
            },
            backup: { _ in
                await AutoBackupRunner.runIfDue(environment)
                return true
            },
            video: { _ in
                // Przygotowanie filmów z kolejki (A10); przerwane przez koniec czasu zadania wznowi start aplikacji.
                guard settings.workMode == .online else { return true }
                if await attachments.resumePreparation() > 0 { _ = await outbox.processAll() }
                let waiting = await attachments.hasPreparingVideos()
                return !waiting
            },
            tracks: { _ in
                // Dopobieranie tras nagrań (Task 30); limit przebiegu albo brak sieci — następne zgłoszenie za 15 min.
                guard settings.workMode == .online else { return true }
                let outcome = await trackFetcher.run()
                if outcome != .done { await MainActor.run { environment.scheduleTrackFetch() } }
                return outcome == .done
            },
            interval: { BackgroundWork.refreshInterval(for: await sync.capabilities()) }
        )
        background.register()
        let tasks = background
        environment.scheduleVideoPreparation = { tasks.scheduleVideoPreparation() }
        environment.scheduleTrackFetch = { tasks.scheduleTrackFetch(after: 15 * 60) }
        // Pogoda czeka na ponowienie: w trybie z serwerem odświeżenie w tle jest już zaplanowane, w samodzielnym — dopiero teraz.
        environment.scheduleWeatherRetry = {
            if environment.workMode != .online { Task { await tasks.scheduleRefresh() } }
        }
        PushBridge.shared.registrar = environment.pushRegistrar
        // Nagrywanie jazdy (Task 15, A13): decyzję o wznowieniu niezakończonej jazdy podejmuje `AppDelegate.didFinishLaunching` (zna
        // przyczynę uruchomienia i stan aplikacji); `App.init` wykonuje się wcześniej, więc kontroler jest już wtedy dostępny.
        RideBridge.shared.controller = environment.ride
        // Przyciski Live Activity (Task 16): `LiveActivityIntent` wykonuje się w tym procesie i trafia do tego samego kontrolera.
        RideActivityActions.shared.setLog { [log = environment.log] in log.log(RideRecordingController.logCategory, $0) }
        RideActivityActions.shared.register(environment.ride)
        // „Zakończ” z Live Activity (Task 17, hak ekranu zakończenia — Task 21): po zakończeniu jazdy ekran zakończenia tej sesji, także
        // gdy aplikacja jest już na pierwszym planie. Id odbiera się raz (`RootView` próbuje też przy wejściu na pierwszy plan).
        RideActivityActions.shared.setFinishObserver {
            Task { @MainActor in
                guard environment.workMode != .unset, let id = RideActivityActions.shared.takeFinishedSessionId() else { return }
                // Jak „Zakończ” na ekranie nagrywania: jazda po nieudanym zapisie końcowym (`.interrupted`) jest zamykana do zapisu.
                await environment.rideRecovery.closeAfterFinish(sessionId: id)
                environment.router.openRideFinish(sessionId: id)
            }
        }
        notificationDelegate = NotificationDelegate(
            open: { url in environment.router.handle(url: url, mode: environment.workMode) },
            presentServerMessage: { message in environment.presentation(forServerMessage: message) },
            openServerMessage: { message in environment.open(serverMessage: message) }
        )
        UNUserNotificationCenter.current().delegate = notificationDelegate
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(environment)
                .task {
                    // Kopia automatyczna: nadrabianie przy otwarciu i następne zadanie w tle (tryb samodzielny).
                    if environment.workMode == .standalone {
                        await AutoBackupRunner.runIfDue(environment)
                        background.scheduleBackup()
                    }
                }
                .task {
                    guard environment.workMode == .online else { return }
                    await background.scheduleRefresh()
                }
                .task {
                    // Pliki z jazd bez odwołania i osierocone katalogi kolejki (Task 31, Android `MaintenanceTasks.runAtStartup`).
                    await environment.sweepRideFiles()
                }
        }
        // Sesja wysyłki plików w tle: system budzi aplikację, gdy wysyłka skończy się poza nią — zdarzenia odbiera `BackgroundUploader`.
        .backgroundTask(.urlSession(BackgroundUploader.identifier)) {}
    }
}
