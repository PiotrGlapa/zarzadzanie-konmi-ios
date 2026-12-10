import Foundation

// Nagranie jazdy w kolejce (3.0, decyzje A4–A6, A9) — pomocnicze z `RecordingRows.kt` Androida 3.0.2: treść bez trasy do porównań,
// pola pogody i porównanie „różnią się tylko w …”.

public extension Recording {
    /// Pola pogody nagrania: ich zmiana to zwykłe `PutRecording` (decyzja A9).
    static let weatherFields: [String] = [
        "weatherStatus", "weatherTempC", "weatherFeelsLikeC", "weatherPrecipMm", "weatherWindKmh", "weatherHumidityPct", "weatherCode",
    ]

    /// Nagranie z moją pogodą (`weather`), reszta bez zmian — wynik ponowienia po konflikcie samej pogody (A9).
    func withWeather(of weather: Recording) -> Recording {
        var copy = self
        copy.weatherStatus = weather.weatherStatus
        copy.weatherTempC = weather.weatherTempC
        copy.weatherFeelsLikeC = weather.weatherFeelsLikeC
        copy.weatherPrecipMm = weather.weatherPrecipMm
        copy.weatherWindKmh = weather.weatherWindKmh
        copy.weatherHumidityPct = weather.weatherHumidityPct
        copy.weatherCode = weather.weatherCode
        return copy
    }
}

public extension JSONValue {
    /// Odpowiedź bez trasy: `GET …/recording` niesie `trackData`, a porównania i zapis rekordu jej nie potrzebują.
    func withoutTrack() -> JSONValue { removing("trackData") }
}

public extension LocalTrainingRecording {
    /// Treść nagrania z wiersza magazynu w kształcie `RecordingInput` bez trasy — do porównania z tym, co ma program.
    func inputWithoutTrack() -> JSONValue { recording.toInput(trackData: "").withoutTrack() }
}

public enum RecordingCompare {
    /// Pola pomijane w porównaniu treści: tylko-odpowiedzi (`id`, `trainingId`, `version`, `createdAt`, `updatedAt`) i trasa.
    static let technical: [String] = Recording.responseOnlyFields + ["trackData"]

    /// Czy moja treść nagrania (`mine`, `RecordingInput`) i rekord z programu (`theirs`) są takie same poza polami `ignored`
    /// (i polami technicznymi) — w obie strony, więc dodatkowe pole po którejkolwiek stronie też jest różnicą.
    public static func differsOnlyIn(mine: JSONValue, theirs: JSONValue, ignored: [String]) -> Bool {
        guard case var .object(a) = mine, case var .object(b) = theirs else { return false }
        for key in ignored + technical {
            a.removeValue(forKey: key)
            b.removeValue(forKey: key)
        }
        return JSONValue.object(a).isSubset(of: .object(b)) && JSONValue.object(b).isSubset(of: .object(a))
    }

    /// Czy program ma już moją treść nagrania (trasa nie jest porównywana).
    public static func matches(mine: LocalTrainingRecording, theirs: JSONValue) -> Bool {
        mine.inputWithoutTrack().isSubset(of: theirs.withoutTrack())
    }
}
