# Horsely – Zarządzanie Koniem, Trening i Budżet (iOS)

Aplikacja mobilna na iPhone'a — pomocnik w stajni dla programu „Zarządzanie końmi” (Horsely) na Windows.
Pozwala przy koniu sprawdzić terminy, zapisać wpis (trening, wizyta, kowal, zakup, zawody) ze zdjęciami,
przejrzeć historię, kontakty, koszty i raporty. Działa w trybie online (z programem na komputerze)
albo samodzielnie.

Odpowiednik na Androida ma osobny projekt i ten sam zakres funkcji. Od wersji 3.0.0 aplikacja ma też załączniki treningów
i nagrywanie jazdy (GPS, akcelerometr, mapa, statystyki chodów, pogoda, raport „Analiza jazd”).

## Dokumentacja

- [SPECYFIKACJA_MOBILE_IOS.md](SPECYFIKACJA_MOBILE_IOS.md) — specyfikacja funkcji i wymagań platformy iOS
  (wejście do `/speckit-specify`; rozdział 12 „Różnice iOS względem Androida 3.0.2” opisuje odstępstwa wersji 3.0).
- [CHANGELOG.md](CHANGELOG.md) — historia zmian.
- [specs/004-treningi-nagrania/acceptance-results.md](specs/004-treningi-nagrania/acceptance-results.md) — wyniki odbioru wersji 3.0
  i [device-checklist.md](specs/004-treningi-nagrania/device-checklist.md) — lista do sprawdzenia na telefonie.
- [parity/](parity/android-3-0-nagrania-jazdy-kontrakt.md) — kontrakt nagrywania jazdy względem Androida (elementy różniące się).

## Status

- **2.0.1** — wydana (TestFlight, kompilacja 23): pełny zakres aplikacji na Androida 2.0.1.
- **2.0.2** — wydana (TestFlight, kompilacja 24), trzy poprawki ([specs/002-poprawki-2-0-2](specs/002-poprawki-2-0-2/spec.md)):
  blokada aplikacji nie blokuje ponownie po odblokowaniu, miniatury zdjęć koni z programu pojawiają się na listach,
  raport „Treningi jeźdźca” ma sumy na górze, wykres grup i zwijaną listę treningów.
- **2.1.0** — wydanie do TestFlight: powiadomienia push z serwera w trybie z serwerem, jak w Androidzie 2.1.0
  ([specs/003-push-z-serwera](specs/003-push-z-serwera/spec.md), [CHANGELOG.md](CHANGELOG.md)).
- **3.0.0** — w przygotowaniu (zakres Androida 3.0.2): załączniki treningów, nagrywanie jazdy z GPS i akcelerometrem (także przy
  zablokowanym ekranie, z Live Activity), mapa MapKit, statystyki chodów, GPX, pogoda Open‑Meteo, progi i obciążenie, raport
  „Analiza jazd”, synchronizacja `/api/v3` i kopia formatu 3 ([specs/004-treningi-nagrania](specs/004-treningi-nagrania/acceptance-results.md),
  [CHANGELOG.md](CHANGELOG.md)). Funkcje wymagające telefonu (GPS, Live Activity, film 4K) czekają na sprawdzenie przez właściciela
  po zakończeniu prac — [lista](specs/004-treningi-nagrania/device-checklist.md); wydanie do TestFlight dopiero po tym i po zgodzie.

Budowanie, testy i wysyłka do TestFlight odbywają się wyłącznie w GitHub Actions (brak Maca).

## Prywatność (od 3.0.0)

Lokalizacja jest używana tylko w trakcie nagrywania jazdy uruchomionego przez użytkownika („Podczas używania”, nigdy „Zawsze”)
i nigdy nie trafia do dziennika diagnostycznego. Do Open‑Meteo wychodzi wyłącznie położenie zaokrąglone do 0,01° i dzień jazdy
(wyłącznik w Ustawieniach). Manifest prywatności: `App/PrivacyInfo.xcprivacy`; szczegóły w SPECYFIKACJA_MOBILE_IOS.md 12.22.

## Plik konfiguracyjny Firebase

`App/Resources/GoogleService-Info.plist` (projekt Firebase `horsely-41baf`, aplikacja `pl.glapa.horsely`) jest
w repozytorium celowo — **nie jest sekretem**: pozwala tylko odbierać powiadomienia push, nie wysyłać ich. Klucz API
w nim jest ograniczony w konsoli Google Cloud do aplikacji iOS `pl.glapa.horsely`. Dzięki temu budowanie z samego
repozytorium daje działający push. Sekretami są i **nigdy** nie trafiają do repozytorium: klucz APNs `.p8` (wgrany do
Firebase) oraz klucz konta usługi Firebase (używa go tylko serwer) — konstytucja, zasada II.
