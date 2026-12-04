// Pogoda z Open-Meteo (POG-01…03, konstytucja II): adres żądania zawiera tylko położenie zaokrąglone do 0,01°, dni jazdy i listę
// zmiennych; odpowiedź (`weather/forecast.json` ma strukturę prawdziwej odpowiedzi godzinowej, z `null` na końcu zakresu) sprowadzana
// jest do wartości nagrania. Port `WeatherTest.kt` z Androida 3.0.2 (wszystkie przypadki).

import Foundation
import Testing
@testable import HorselyCore

@Suite struct WeatherTests {
    private let today = LocalDate(year: 2026, month: 11, day: 15)!

    private func at(_ text: String) -> Date { InstantText.parse(text)! }

    private func url(
        lat: Double = 52.2297,
        lon: Double = 21.0122,
        start: String = "2026-11-15T10:20:00Z",
        end: String = "2026-11-15T10:50:00Z"
    ) throws -> URLComponents {
        let url = try #require(Weather.requestUrl(lat: lat, lon: lon, start: at(start), end: at(end), today: today))
        return try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    }

    private func parameter(_ components: URLComponents, _ name: String) -> String? {
        components.queryItems?.first { $0.name == name }?.value
    }

    private func coordinate(_ name: String, lat: Double = 52.2297, lon: Double = 21.0122) throws -> String? {
        let components = try url(lat: lat, lon: lon)
        return parameter(components, name)
    }

    private func parse(_ start: String, _ end: String) throws -> WeatherValues? {
        try Weather.parse(Fixtures.data("weather/forecast.json"), start: at(start), end: at(end))
    }

    private func parse(json: String, _ start: String = "2026-11-15T10:20:00Z", _ end: String = "2026-11-15T10:50:00Z") throws -> WeatherValues? {
        try Weather.parse(Data(json.utf8), start: at(start), end: at(end))
    }

    /// Liczba ze skalą zapisu (`0.0` to nie `0`).
    private func text(_ value: Decimal?) -> String? { value.map { DecimalText.text($0) } }

    // MARK: - Adres żądania

    @Test func coordinatesAreRoundedToTwoDecimals() throws {
        let components = try url(lat: 52.23456, lon: 21.0149)

        #expect(parameter(components, "latitude") == "52.23")
        #expect(parameter(components, "longitude") == "21.01")
    }

    @Test func coordinatesAreRoundedHalfUpAndKeepTwoDecimals() throws {
        #expect(try coordinate("latitude", lat: 52.235) == "52.24", "52,235 zaokrągla się w górę (HALF_UP), nie do parzystej")
        #expect(try coordinate("latitude", lat: -0.005) == "-0.01", "HALF_UP zaokrągla od zera")
        #expect(try coordinate("longitude", lon: 21.0) == "21.00", "zawsze dwa miejsca po przecinku")
        #expect(try coordinate("latitude", lat: -33.8688) == "-33.87")
        #expect(try coordinate("latitude", lat: -0.001) == "0.00", "bez ujemnego zera")
        #expect(try coordinate("latitude", lat: 1e-7) == "0.00", "zapis wykładniczy liczby")
    }

    @Test func nonNumberCoordinateGivesNoRequest() {
        let start = at("2026-11-15T10:20:00Z")
        #expect(Weather.requestUrl(lat: .nan, lon: 21, start: start, end: start, today: today) == nil)
        #expect(Weather.requestUrl(lat: 52, lon: .infinity, start: start, end: start, today: today) == nil)
    }

    @Test func requestCarriesOnlyTheDocumentedParameters() throws {
        let components = try url()

        #expect(components.queryItems?.map(\.name) == ["latitude", "longitude", "hourly", "start_date", "end_date", "timezone", "wind_speed_unit"])
        #expect(parameter(components, "hourly") == "temperature_2m,apparent_temperature,precipitation,wind_speed_10m,relative_humidity_2m,weather_code")
        #expect(parameter(components, "timezone") == "UTC")
        #expect(parameter(components, "wind_speed_unit") == "kmh")
        #expect(components.scheme == "https")
        #expect(components.user == nil && components.password == nil, "adres bez danych logowania")
        #expect(components.fragment == nil)
        #expect(components.port == nil)
    }

    @Test func recentRideUsesForecastApiWithTheRideDaysInUtc() throws {
        let components = try url()

        #expect(components.host == "api.open-meteo.com")
        #expect(components.path == "/v1/forecast")
        #expect(parameter(components, "start_date") == "2026-11-15")
        #expect(parameter(components, "end_date") == "2026-11-15")
    }

    @Test func rideAcrossUtcMidnightAsksForBothDays() throws {
        let components = try url(start: "2026-11-15T23:20:00Z", end: "2026-11-16T01:10:00Z")

        #expect(parameter(components, "start_date") == "2026-11-15")
        #expect(parameter(components, "end_date") == "2026-11-16")
    }

    @Test func endBeforeStartAsksForTheStartDayOnly() throws {
        let components = try url(start: "2026-11-15T10:20:00Z", end: "2026-11-14T10:20:00Z")

        #expect(parameter(components, "start_date") == "2026-11-15")
        #expect(parameter(components, "end_date") == "2026-11-15")
    }

    @Test func oldRideUsesArchiveApi() throws {
        let components = try url(start: "2026-08-20T10:00:00Z", end: "2026-08-20T11:00:00Z")

        #expect(components.host == "archive-api.open-meteo.com")
        #expect(components.path == "/v1/archive")
        #expect(parameter(components, "start_date") == "2026-08-20")
    }

    @Test func archiveStartsAfter80Days() throws {
        // 2026-11-15 minus 80 dni to 2026-08-27 — jeszcze prognoza (z historią); dzień wcześniej już archiwum.
        #expect(try url(start: "2026-08-27T10:00:00Z", end: "2026-08-27T11:00:00Z").host == "api.open-meteo.com")
        #expect(try url(start: "2026-08-26T10:00:00Z", end: "2026-08-26T11:00:00Z").host == "archive-api.open-meteo.com")
    }

    // MARK: - Odpowiedź

    @Test func startHourValuesArePicked() throws {
        let values = try #require(try parse("2026-11-15T10:20:00Z", "2026-11-15T10:50:00Z"))

        #expect(text(values.tempC) == "4.9")
        #expect(text(values.feelsLikeC) == "2.8")
        #expect(text(values.precipMm) == "0.0")
        #expect(text(values.windKmh) == "12.6")
        #expect(values.humidityPct == 77)
        #expect(values.code == 2)
    }

    @Test func rideOfUpToTwoHoursUsesOnlyTheStartHour() throws {
        let values = try #require(try parse("2026-11-15T13:30:00Z", "2026-11-15T15:30:00Z"))

        #expect(text(values.tempC) == "8.1", "godzina 13:00, mimo że jazda sięga godziny 15")
        #expect(text(values.precipMm) == "0.0")
        #expect(values.code == 3)
    }

    @Test func longRideAveragesHours() throws {
        // 12:10–15:40 (3,5 h): godziny 12, 13, 14 i 15; kod pogody z godziny startu.
        let values = try #require(try parse("2026-11-15T12:10:00Z", "2026-11-15T15:40:00Z"))

        #expect(text(values.tempC) == "8.1", "(7,4 + 8,1 + 8,6 + 8,3) / 4")
        #expect(text(values.feelsLikeC) == "5.8", "średnia 5,75 zaokrąglona HALF_UP")
        #expect(text(values.precipMm) == "1.2", "opad to suma godzin jazdy")
        #expect(text(values.windKmh) == "15.7", "średnia 15,65 zaokrąglona HALF_UP")
        #expect(values.humidityPct == 70, "średnia 70,25")
        #expect(values.code == 3, "kod z godziny startu (12:00), nie z godziny opadu")
    }

    @Test func longRideEndingExactlyOnTheHourDoesNotTakeTheNextHour() throws {
        let values = try #require(try parse("2026-11-15T11:00:00Z", "2026-11-15T14:00:00Z"))

        #expect(text(values.tempC) == "7.2", "godziny 11, 12 i 13: (6,2 + 7,4 + 8,1) / 3 = 7,23 — z godziną 14 wyszłoby 7,6")
    }

    @Test func missingHourGivesNil() throws {
        #expect(try parse("2026-11-15T22:30:00Z", "2026-11-15T23:10:00Z") == nil, "godzina 22:00 ma same null w odpowiedzi")
        #expect(try parse("2026-11-16T09:00:00Z", "2026-11-16T10:00:00Z") == nil, "godziny nie ma w odpowiedzi")
        #expect(try parse(json: #"{"latitude":52.24,"longitude":21.0}"#) == nil, "odpowiedź bez bloku hourly")
        #expect(try parse(json: #"{"hourly":{"temperature_2m":[4.9]}}"#) == nil, "blok bez czasów")
        #expect(try parse(json: "[1,2]") == nil, "poprawny JSON, który nie jest obiektem")
    }

    @Test func nullValuesInsideTheRangeAreSkippedInTheAverage() throws {
        // Jazda 20:00–23:30: godziny 22 i 23 to null, więc średnia dotyczy tylko godzin 20 i 21; opad bez null to suma dwóch godzin.
        let values = try #require(try parse("2026-11-15T20:00:00Z", "2026-11-15T23:30:00Z"))

        #expect(text(values.tempC) == "3.4", "(3,6 + 3,2) / 2")
        #expect(text(values.precipMm) == "0.0")
        #expect(text(values.windKmh) == "10.9", "(11,2 + 10,5) / 2 = 10,85 → 10,9")
    }

    @Test func aFieldMissingAtTheStartHourStaysNilWhileTheOthersAreKept() throws {
        let partial = """
        {"hourly":{"time":["2026-11-15T10:00"],"temperature_2m":[4.9],"apparent_temperature":[null],"precipitation":[null],
        "wind_speed_10m":[12.6],"relative_humidity_2m":[77],"weather_code":[null]}}
        """

        let values = try #require(try parse(json: partial))

        #expect(text(values.tempC) == "4.9")
        #expect(values.feelsLikeC == nil)
        #expect(values.precipMm == nil)
        #expect(values.code == nil)
        #expect(text(values.windKmh) == "12.6")
        #expect(values.humidityPct == 77)
    }

    @Test func wholeNumbersGetOneDecimalPlace() throws {
        let values = try #require(try parse(json: #"{"hourly":{"time":["2026-11-15T10:00"],"temperature_2m":[4],"precipitation":[0]}}"#))

        #expect(text(values.tempC) == "4.0")
        #expect(text(values.precipMm) == "0.0")
        #expect(values.windKmh == nil, "brak całej tablicy")
        #expect(values.humidityPct == nil)
    }

    @Test func brokenJsonIsAnErrorNotAMissingHour() {
        #expect(throws: WeatherParseError.notJson) { try parse(json: "<html>captive portal</html>") }
        #expect(throws: WeatherParseError.notJson) { try parse(json: "") }
    }

    // MARK: - Pola nagrania

    @Test func weatherFieldsOfTheRecordingAreSetAndCleared() throws {
        let base = try Recording(json: JSONValue.parseKeepingScale(Fixtures.data("v3/recording.json")))
        let values = try #require(try parse("2026-11-15T10:20:00Z", "2026-11-15T10:50:00Z"))

        let fetched = base.withWeather(.fetched, values)
        #expect(fetched.weatherStatus == .fetched)
        #expect(text(fetched.weatherTempC) == "4.9")
        #expect(text(fetched.weatherFeelsLikeC) == "2.8")
        #expect(fetched.weatherCode == 2)
        #expect(fetched.weatherHumidityPct == 77)
        #expect(fetched.distanceMeters == base.distanceMeters, "pozostałe pola bez zmian")

        let failed = fetched.withWeather(.failed, nil)
        #expect(failed.weatherStatus == .failed)
        #expect(failed.weatherTempC == nil && failed.weatherFeelsLikeC == nil && failed.weatherPrecipMm == nil)
        #expect(failed.weatherWindKmh == nil && failed.weatherHumidityPct == nil && failed.weatherCode == nil)
    }
}
