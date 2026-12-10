// Pogoda jazdy z Open-Meteo (POG-01…03, konstytucja II) — port `Weather.kt` z Androida 3.0.2. Wychodzi wyłącznie położenie zaokrąglone
// do 0,01° i dni jazdy; żadnych identyfikatorów. Ten plik to czysta logika (adres żądania i odczyt odpowiedzi) — samo połączenie,
// przełącznik i zapis są w HorselyKit (`WeatherFetcher`).

import Foundation

/// Pogoda jazdy w polach nagrania (`Recording.weatherTempC` itd.): `tempC` zawsze jest, reszta to `nil`, gdy Open-Meteo nie podało
/// wartości. Liczby dziesiętne mają skalę 1 (jak w odpowiedzi usługi i w kontrakcie: `17.4`).
public struct WeatherValues: Sendable, Hashable {
    public var tempC: Decimal
    public var feelsLikeC: Decimal?
    public var precipMm: Decimal?
    public var windKmh: Decimal?
    public var humidityPct: Int?
    public var code: Int?

    public init(tempC: Decimal, feelsLikeC: Decimal?, precipMm: Decimal?, windKmh: Decimal?, humidityPct: Int?, code: Int?) {
        self.tempC = tempC
        self.feelsLikeC = feelsLikeC
        self.precipMm = precipMm
        self.windKmh = windKmh
        self.humidityPct = humidityPct
        self.code = code
    }
}

/// Odpowiedź, która nie jest dokumentem JSON (np. strona logowania sieci zamiast odpowiedzi) — to błąd, nie brak danych.
public enum WeatherParseError: Error, Sendable, Equatable {
    case notJson
}

public enum Weather {
    public static let forecastURL = "https://api.open-meteo.com/v1/forecast"
    public static let archiveURL = "https://archive-api.open-meteo.com/v1/archive"

    /// Nagłówek `User-Agent` żądań: nazwa programu, bez wersji, urządzenia ani żadnych danych użytkownika.
    public static let userAgent = "zarzadzanie-konmi"

    /// Dni wstecz, do których działa interfejs prognoz (z historią); starsze jazdy idą do archiwum.
    public static let forecastHistoryDays = 80

    /// Jazda dłuższa niż tyle uśrednia godziny jazdy (POG-01 [W]); krótsza bierze godzinę startu.
    private static let averageFromSeconds: Int64 = 2 * 3600

    private static let hourly = "temperature_2m,apparent_temperature,precipitation,wind_speed_10m,relative_humidity_2m,weather_code"
    private static let coordinateScale = 2
    private static let valueScale = 1

    // MARK: Adres żądania

    /// Adres żądania godzinowej pogody dla jazdy od `start` do `end` w punkcie (`lat`, `lon`). Położenie jest zaokrąglone HALF_UP do
    /// 0,01° (~1 km); w adresie nie ma nic poza nim, dniami jazdy (UTC), listą zmiennych, strefą `UTC` i jednostką wiatru. Jazda z dnia
    /// nie starszego niż `forecastHistoryDays` dni przed `today` idzie do interfejsu prognoz, starsza do archiwum.
    /// `nil` — współrzędna nie jest liczbą (nic wtedy nie wychodzi).
    public static func requestUrl(lat: Double, lon: Double, start: Date, end: Date, today: LocalDate) -> URL? {
        guard let latitude = coordinate(lat), let longitude = coordinate(lon) else { return nil }
        let startDay = day(epochSecond(start))
        let endDay = day(epochSecond(max(end, start)))
        let base = startDay >= today.adding(days: -forecastHistoryDays) ? forecastURL : archiveURL
        guard var components = URLComponents(string: base) else { return nil }
        components.queryItems = [
            URLQueryItem(name: "latitude", value: latitude),
            URLQueryItem(name: "longitude", value: longitude),
            URLQueryItem(name: "hourly", value: hourly),
            URLQueryItem(name: "start_date", value: startDay.description),
            URLQueryItem(name: "end_date", value: endDay.description),
            URLQueryItem(name: "timezone", value: "UTC"),
            URLQueryItem(name: "wind_speed_unit", value: "kmh"),
        ]
        return components.url
    }

    // MARK: Odpowiedź

    /// Wartości z odpowiedzi `data` dla jazdy od `start` do `end`: dla godziny startu (obciętej do pełnej godziny UTC); dla jazdy dłuższej
    /// niż 2 h temperatury, wiatr i wilgotność to średnie godzin jazdy (od godziny startu do godziny, w której jazda się kończy), opad to
    /// ich suma, a kod pogody pochodzi z godziny startu. Wartości `null` w tablicach usługi są pomijane w średnich.
    /// - Returns: `nil`, gdy nie ma danych dla godziny startu (brak godziny w odpowiedzi albo `null` w temperaturze) albo odpowiedź nie ma
    ///   bloku godzinowego.
    /// - Throws: `WeatherParseError.notJson`, gdy `data` nie jest poprawnym dokumentem JSON.
    public static func parse(_ data: Data, start: Date, end: Date) throws -> WeatherValues? {
        let root: JSONValue
        do {
            // Liczby jako `Decimal` z zapisu odpowiedzi — nigdy przez `Double`.
            root = try JSONValue.parseKeepingScale(data)
        } catch {
            throw WeatherParseError.notJson
        }
        guard let hourly = root["hourly"], let times = hourly["time"]?.arrayValue?.map(hourMillis) else { return nil }
        let startSecond = epochSecond(start)
        let startHour = floorDivide(startSecond, 3600) * 3600 * 1000
        guard let first = times.firstIndex(of: startHour) else { return nil }
        let averaged = epochSecond(end) - startSecond > averageFromSeconds
        // Jazda kończąca się równo o pełnej godzinie nie bierze następnej; godziny brakujące w odpowiedzi są pomijane.
        let endMillis = InstantText.epochMillis(end)
        let indices = averaged ? times.indices.filter { index in times[index].map { $0 >= startHour && $0 < endMillis } ?? false } : [first]

        func number(_ name: String, at index: Int) -> Decimal? {
            guard let array = hourly[name]?.arrayValue, array.indices.contains(index), case let .number(value) = array[index] else { return nil }
            return value
        }
        func values(_ name: String) -> [Decimal] { indices.compactMap { number(name, at: $0) } }

        guard let startTemp = number("temperature_2m", at: first) else { return nil }
        let precipitation = values("precipitation")
        let humidity = values("relative_humidity_2m")
        return WeatherValues(
            tempC: average(values("temperature_2m"), scale: valueScale) ?? HalfUp.setScale(startTemp, scale: valueScale),
            feelsLikeC: average(values("apparent_temperature"), scale: valueScale),
            precipMm: precipitation.isEmpty ? nil : HalfUp.setScale(precipitation.reduce(Decimal.zero, +), scale: valueScale),
            windKmh: average(values("wind_speed_10m"), scale: valueScale),
            humidityPct: average(humidity, scale: 0).map(integer),
            code: number("weather_code", at: first).map { integer(HalfUp.round($0, scale: 0)) }
        )
    }

    // MARK: Pomocnicze

    /// Współrzędna z dwoma miejscami po przecinku, HALF_UP „od zera” na `Decimal` z najkrótszego zapisu liczby (jak
    /// `BigDecimal.valueOf`): `52.235` → `52.24`, `-0.005` → `-0.01`, `21` → `21.00`.
    private static func coordinate(_ degrees: Double) -> String? {
        guard degrees.isFinite, let exact = DecimalText.parse(String(degrees)) else { return nil }
        return DecimalText.text(HalfUp.setScale(exact, scale: coordinateScale))
    }

    private static func average(_ values: [Decimal], scale: Int) -> Decimal? {
        guard !values.isEmpty else { return nil }
        return HalfUp.setScale(values.reduce(Decimal.zero, +) / Decimal(values.count), scale: scale)
    }

    private static func integer(_ value: Decimal) -> Int { NSDecimalNumber(decimal: value).intValue }

    /// Godzina z `time` (`2026-11-15T10:00` w strefie UTC) w milisekundach od epoki; `nil`, gdy zapis jest nieczytelny.
    private static func hourMillis(_ element: JSONValue) -> Int64? {
        guard case let .string(text) = element, let local = LocalDateTime(text) else { return nil }
        return InstantText.epochMillis(InstantText.date(local))
    }

    /// Pełne sekundy od epoki, w dół (`Instant.getEpochSecond()`).
    private static func epochSecond(_ date: Date) -> Int64 { floorDivide(InstantText.epochMillis(date), 1000) }

    private static func day(_ epochSecond: Int64) -> LocalDate { LocalDate(dayNumber: Int(floorDivide(epochSecond, 86_400))) }

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return value % divisor < 0 ? quotient - 1 : quotient
    }
}

public extension Recording {
    /// Nagranie z wynikiem pobierania pogody: status i wartości; bez wartości (`Failed`, `Disabled`) pola pogody są puste.
    func withWeather(_ status: WeatherStatus, _ values: WeatherValues?) -> Recording {
        var copy = self
        copy.weatherStatus = status
        copy.weatherTempC = values?.tempC
        copy.weatherFeelsLikeC = values?.feelsLikeC
        copy.weatherPrecipMm = values?.precipMm
        copy.weatherWindKmh = values?.windKmh
        copy.weatherHumidityPct = values?.humidityPct
        copy.weatherCode = values?.code
        return copy
    }
}
