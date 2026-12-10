// Pogoda jazd z Open-Meteo (Task 25, POG-01…03, konstytucja II) — port `OpenMeteoClient.kt` i `WeatherWorker.kt` z Androida 3.0.2:
// klient bez ciasteczek, pamięci podręcznej i identyfikatorów oraz przebieg po nagraniach czekających na pogodę. Adres żądania i odczyt
// odpowiedzi są w rdzeniu (`Weather`). Do dziennika nie trafiają współrzędne, adresy żądań ani opisy błędów sieci (zawierają adres).

import Foundation
import HorselyCore

/// Wynik jednego żądania do Open-Meteo.
public enum WeatherResponse: Sendable, Equatable {
    /// Odpowiedź `2xx` z treścią do odczytania (`Weather.parse`).
    case body(Data)
    /// Odpowiedź `4xx` (poza `408` i `429`): usługa nie przyjmie tego żądania, ponawianie nic nie da — status `Failed`.
    case rejected(code: Int)
    /// Brak sieci, przerwane połączenie, `408`, `429`, `5xx` albo nieoczekiwana odpowiedź — pogoda ma być pobrana później.
    case unavailable
}

/// Źródło odpowiedzi pogodowych; testy podstawiają atrapę.
public protocol WeatherSource: Sendable {
    func fetch(_ url: URL) async -> WeatherResponse
}

/// Źródło bez sieci (testy, uruchomienia testowe): każda pogoda zostaje „do pobrania później”.
public struct NoWeatherSource: WeatherSource {
    public init() {}

    public func fetch(_ url: URL) async -> WeatherResponse { .unavailable }
}

/// Klient Open-Meteo: osobna sesja efemeryczna bez ciasteczek, pamięci podręcznej i zapamiętanych poświadczeń, bez niczego z sesji
/// programu (certyfikat, klucz, nagłówki). Żądanie to `GET` adresu z `Weather.requestUrl` z `User-Agent: zarzadzanie-konmi` — bez
/// wersji aplikacji, modelu urządzenia, języka telefonu i identyfikatorów. Przekierowań nie wykonuje (żądania wyłącznie do Open-Meteo).
public final class OpenMeteoClient: WeatherSource {
    static let timeout: TimeInterval = 30

    private let session: URLSession

    /// Ustawienia sesji (testy prywatności: bez ciasteczek, pamięci podręcznej i poświadczeń).
    var configuration: URLSessionConfiguration { session.configuration }

    public convenience init() { self.init(configure: { _ in }) }

    /// - Parameter configure: dodatkowe ustawienia sesji w testach (zaślepka `URLProtocol`).
    init(configure: (URLSessionConfiguration) -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.timeout
        configure(configuration)
        session = URLSession(configuration: configuration)
    }

    public func fetch(_ url: URL) async -> WeatherResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(Weather.userAgent, forHTTPHeaderField: "User-Agent")
        // Bez tego system dołożyłby listę języków telefonu.
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, response) = try await session.data(for: request, delegate: NoRedirects())
            guard let status = (response as? HTTPURLResponse)?.statusCode else { return .unavailable }
            return Self.classify(status, data)
        } catch {
            // Opis błędu niesie adres ze współrzędnymi — nigdzie go nie przekazujemy.
            return .unavailable
        }
    }

    private static func classify(_ status: Int, _ data: Data) -> WeatherResponse {
        switch status {
        case 200...299: .body(data)
        case 408, 429: .unavailable
        case 400...499: .rejected(code: status)
        default: .unavailable
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}

/// Uzupełnia pogodę nagrań ze statusem `Pending` zwykłym zapisem nagrania (decyzja A9 — przy konflikcie wersji, w którym różni się tylko
/// pogoda, kolejka rozstrzyga sama). Wynik: `Fetched` z wartościami, `Failed` (usługa odmówiła albo nie ma danych dla godziny startu)
/// albo `Disabled` (przełącznik „Pobieraj pogodę do jazd” wyłączony — wtedy NIE ma żadnego połączenia z Open-Meteo). Brak sieci, `429`,
/// `5xx` i nieczytelna odpowiedź zostawiają `Pending`.
///
/// `run()` to jeden przebieg (Android `WeatherJob`), `request()` — przebieg z ponowieniami w coraz większych odstępach, dopóki żyje
/// proces (Android `WeatherWorker`). Przebiegi nie nakładają się.
public actor WeatherFetcher {
    public static let logCategory = "pogoda"
    /// Po tylu ponowieniach `request()` przestaje; status zostaje `Pending` do następnego zlecenia.
    static let maxRetries = 8
    private static let firstDelaySeconds: Int64 = 30
    private static let maxDelaySeconds: Int64 = 5 * 3600

    private let recordings: RecordingRepository
    private let source: any WeatherSource
    private let enabled: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private let retryPending: @Sendable () async -> Void

    private var tail: Task<Bool, Never>?
    private var requested = false
    private var driver: Task<Void, Never>?
    private var backoff: Task<Void, Never>?

    /// - Parameters:
    ///   - enabled: ustawienie „Pobieraj pogodę do jazd”; czytane tuż przed każdym żądaniem do Open-Meteo.
    ///   - log: zdarzenia techniczne bez współrzędnych (konstytucja II).
    ///   - sleep: czekanie przed ponowieniem (testy podstawiają natychmiastowe).
    ///   - retryPending: po przebiegu, który zostawił coś do ponowienia — np. zlecenie zadania w tle.
    public init(
        recordings: RecordingRepository, source: any WeatherSource, enabled: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        retryPending: @escaping @Sendable () async -> Void = {}
    ) {
        self.recordings = recordings
        self.source = source
        self.enabled = enabled
        self.now = now
        self.log = log
        self.sleep = sleep
        self.retryPending = retryPending
    }

    // MARK: Zlecenia

    /// Jeden przebieg po czekających nagraniach (po trwającym, jeśli jest). Anulowanie zadania przerywa przebieg.
    /// - Returns: `true`, gdy któreś nagranie czeka na ponowienie (brak sieci, błąd usługi, przerwanie); `false`, gdy wszystko
    ///   rozstrzygnięte albo nie ma czego robić.
    @discardableResult
    public func run() async -> Bool {
        let previous = tail
        let task = Task { () -> Bool in
            _ = await previous?.value
            let retry = await pass()
            if retry { await retryPending() }
            return retry
        }
        tail = task
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Zlecenie pobrania w tle procesu (zapis jazdy, start, powrót na pierwszy plan, powrót sieci): wraca od razu. Nowe zlecenie przerywa
    /// czekanie na ponowienie i liczy próby od zera (Android: praca unikatowa z `REPLACE`).
    public func request() {
        requested = true
        backoff?.cancel()
        if driver == nil { driver = Task { await drive() } }
    }

    /// Czeka, aż zlecenia z `request()` się skończą (testy).
    func idle() async {
        while let task = driver { await task.value }
    }

    private func drive() async {
        var retries = 0
        while true {
            if requested {
                requested = false
                retries = 0
            }
            let retry = await run()
            if requested { continue }
            guard retry, retries < Self.maxRetries else { break }
            let delay = Self.delay(beforeRetry: retries)
            retries += 1
            let sleep = self.sleep
            let wait = Task { _ = try? await sleep(delay) }
            backoff = wait
            await wait.value
            backoff = nil
        }
        driver = nil
    }

    /// 30 s, potem dwa razy dłużej, najwyżej 5 godzin (domyślne wykładnicze odstępy WorkManagera).
    static func delay(beforeRetry index: Int) -> Duration {
        .seconds(min(firstDelaySeconds << min(index, 20), maxDelaySeconds))
    }

    // MARK: Przebieg

    private enum Step { case done, retry }

    private func pass() async -> Bool {
        if Task.isCancelled { return true }
        let pending: [Recording]
        do {
            pending = try await recordings.pendingWeather()
        } catch {
            log("pogoda: odczyt nagrań nie powiódł się (\(type(of: error)))")
            return true
        }
        for recording in pending {
            if Task.isCancelled { return true }
            // Sieć lub usługa nie odpowiadają — kolejne nagrania miałyby to samo.
            if await settle(recording) == .retry { return true }
        }
        return false
    }

    private func settle(_ recording: Recording) async -> Step {
        guard let track = await recordings.track(recording.id) else {
            log("pogoda: brak trasy nagrania — pominięto")
            return .done
        }
        // Przełącznik czytany tuż przed KAŻDYM żądaniem (konstytucja II): wyłączony w trakcie przebiegu — to nagranie i pozostałe
        // dostają `Disabled` bez połączenia.
        guard enabled() else {
            await save(recording, .disabled, nil)
            return .done
        }
        let today = InstantText.localDateTime(now()).date
        guard let start = track.points.first,
              let url = Weather.requestUrl(lat: start.lat, lon: start.lon, start: recording.startedAt, end: recording.endedAt, today: today)
        else {
            await save(recording, .failed, nil)
            return .done
        }
        switch await source.fetch(url) {
        case .unavailable:
            log("pogoda: brak odpowiedzi Open-Meteo — ponowienie później")
            return .retry
        case let .rejected(code):
            log("pogoda: Open-Meteo odrzuciło żądanie (HTTP \(code))")
            await save(recording, .failed, nil)
        case let .body(data):
            let values: WeatherValues?
            do {
                values = try Weather.parse(data, start: recording.startedAt, end: recording.endedAt)
            } catch {
                // Strona logowania sieci czy ucięta odpowiedź to nie „brak danych” — pogoda ma szansę przy następnym połączeniu.
                log("pogoda: nieczytelna odpowiedź — ponowienie później")
                return .retry
            }
            if values == nil { log("pogoda: brak danych dla godziny startu") }
            await save(recording, values == nil ? .failed : .fetched, values)
        }
        return .done
    }

    private func save(_ original: Recording, _ status: WeatherStatus, _ values: WeatherValues?) async {
        do {
            switch try await recordings.saveWeather(for: original, status: status, values: values) {
            case .saved: break
            case .changed: log("pogoda: nagranie zmieniło się w czasie pobierania — wynik pominięty")
            // Np. rekord w konflikcie czeka na rozstrzygnięcie: pogoda zostaje `Pending` do następnego zlecenia, bez pętli ponowień.
            case .blocked: log("pogoda: zapis nagrania odrzucony — zostaje do następnego przebiegu")
            }
        } catch {
            log("pogoda: zapis nagrania nie powiódł się (\(type(of: error)))")
        }
    }
}
