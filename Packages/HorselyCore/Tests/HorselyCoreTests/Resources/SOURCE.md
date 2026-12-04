# Pliki wzorcowe programu (parity, golden)

Skopiowane bez zmian z repozytorium `zarzadzanie_konmi_android`, ścieżka `core/src/test/resources/`:

| Katalog | Źródło | Zawartość |
|---|---|---|
| `parity/` | `core/src/test/resources/parity/` | eksporty programu (`maly`, `brzegowy`, `duzy`) z oczekiwanymi wynikami reguł: Pulpit, oś czasu, raporty |
| `golden/` | `core/src/test/resources/golden/` | oczekiwane wyniki raportów i pliki CSV (bajt w bajt) |

- Commit Androida: `c4a869d` (wersja aplikacji 2.0.1)
- Wersja programu, z którego pochodzą pliki: 2.0.0 (plik `parity/VERSION`)

Nie edytuj tych plików ręcznie. Po zmianie w Androidzie skopiuj je ponownie i zaktualizuj commit powyżej.

## `golden/zk-track/` (format trasy nagrania, aplikacja 3.0.2)

Skopiowane bez zmian (bajt w bajt, `cmp`) z `core/src/test/resources/golden/zk-track/` Androida 3.0.2 (gałąź `007-treningi-nagrania`, commit
`d001659`): `krotka.json`, `krotka.b64`, `README.md` (umowa formatu `zk-track/1`). Czyta je `ZkTrackTests`.

## `golden/ride-stats/` (statystyki jazdy i chody, algorytm v1)

Skopiowane bez zmian (bajt w bajt, sha256 i id obiektu Git) z `core/src/test/resources/golden/ride-stats/` Androida 3.0.2 (gałąź
`007-treningi-nagrania`, commit `d001659`): `README.md` (umowa algorytmu) oraz `input.json` i `expected.json` ośmiu przypadków. Czyta je
`RideStatsGoldenTests`.

## `golden/ride-analysis/` (raport „Analiza jazd”, aplikacja 3.0.2)

Skopiowane bez zmian (bajt w bajt, `cmp`) z `core/src/test/resources/golden/ride-analysis/` Androida 3.0.2 (gałąź
`007-treningi-nagrania`, commit `d001659`): `README.md` (format i rozstrzygnięcia 1–10) oraz pięć przypadków
(`input.json`, `expected.json`; `podstawowy` także `expected.csv` z BOM i CRLF). Te same pliki co
`src/test/resources/golden/ride-analysis/` serwera (porównane `cmp`). Czyta je `RideAnalysisGoldenTests`.

## `weather/` (odpowiedź Open-Meteo, aplikacja 3.0.2)

`forecast.json` — skopiowany bez zmian (bajt w bajt, `cmp`) z `core/src/test/resources/weather/forecast.json` Androida 3.0.2 (gałąź
`007-treningi-nagrania`, commit `13279f2`). Czyta go `WeatherTests`; ta sama kopia w `HorselyKitTests/Resources/weather/` służy
`WeatherFetcherTests`.
