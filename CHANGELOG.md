# Zmiany

Format: [Keep a Changelog](https://keepachangelog.com/pl/1.1.0/). Wersje zgodne z aplikacją na Androida o tym samym zakresie.

## [3.0.0] — w przygotowaniu

Wersja 3.0.0 ([specs/004-treningi-nagrania](specs/004-treningi-nagrania/acceptance-results.md), plan
`docs/superpowers/plans/2026-11-22-treningi-nagrania-ios.md`): załączniki treningów oraz nagrywanie jazdy (GPS, akcelerometr, pogoda)
z mapą, statystykami chodów i raportem „Analiza jazd” — zakres Androida 3.0.2, w obu trybach pracy. Zmiana MAJOR także dlatego, że
aplikacja po raz pierwszy używa lokalizacji (wąski wyjątek od zasady II konstytucji, [SPECYFIKACJA_MOBILE_IOS.md 12.9](SPECYFIKACJA_MOBILE_IOS.md#129-wyjątki-z-zasady-ii-konstytucji)).

### Dodano

- **Załączniki treningów**: zdjęcia, filmy i pliki do treningu (sekcja „Załączniki” w szczegółach wpisu, praca offline, wysyłka po
  treningu). Filmy są przed wysyłką przekodowywane do 720p z miniaturą (`AVAssetExportSession`; „Wyślij oryginał”, gdy oryginał
  < 100 MB); przerwane przez system przekodowanie jest wznawiane. Zdjęcia i filmy z galerii niosą czas i miejsce wykonania.
- **Nagrywanie jazdy**: „Nagraj jazdę” w dziale Treningi i na karcie konia, instrukcja noszenia telefonu, GPS (`CLLocationUpdate`)
  i rytm z akcelerometru (Core Motion; surowe dane nie są zapisywane), nagrywanie przy zablokowanym ekranie, **Live Activity**
  (ekran blokady i Dynamic Island) z przyciskami „Pauza / Wznów” i „Zakończ”, pasek nagrywania na Pulpicie i w dziale Treningi,
  odzyskiwanie niezakończonej jazdy („Zapisz / Odrzuć”; „Odrzuć” zachowuje zdjęcia i filmy w galerii), bezpieczniki (bateria, 8 h, za krótkie nagranie, słaby sygnał GPS),
  formularz treningu wypełniony po jeździe, przycinanie początku i końca (trwałe), zdjęcia i filmy z jazdy dołączane do treningu.
- **Statystyki i chody**: dystans, czasy, prędkości, przewyższenia, podział na postój / stęp / kłus / galop i punkty obciążenia;
  liczone w telefonie tymi samymi plikami wzorcowymi co w Androidzie; „Przelicz z obecnymi ustawieniami konia”.
- **Mapa i GPX**: ślad pokolorowany chodami na mapie Apple MapKit (satelita / teren / mapa), start, meta, pinezki zdjęć i filmów,
  „Udostępnij trasę (GPX)”. Bez klucza i bez nowego sekretu w budowie.
- **Pogoda** (Open‑Meteo, położenie zaokrąglone do 0,01°): uzupełniana po zapisie jazdy i po odzyskaniu zasięgu, przełącznik
  „Pobieraj pogodę do jazd” w Ustawieniach.
- **Progi chodów i obciążenie**: wartości domyślne w Ustawieniach („Jazdy: chody i obciążenie”) i własne wartości konia w zakładce
  „Jazdy” karty konia z przykładem na żywo.
- **Raport „Analiza jazd”** w Raportach (miesiące, obciążenie z ostrzeżeniem, postęp kondycji, odpoczynek, jeźdźcy, rekordy, mapa
  tras, pogoda; eksport CSV i PDF) oraz wzmianka „Z nagraniem: N z M treningów” w raportach treningów.
- **Synchronizacja i tryby**: API `/api/v3` wybierane po `apiVersions` programu (starszy program — `/api/v1` z ukryciem funkcji
  serwerowych); nagrania, trasy, ustawienia jazd i parametry koni w kolejce, konfliktach, koszu, kopii zapasowej i przejściach między
  trybami; trasy dopobierane z programu (także w tle, `BGProcessingTask`); niezapisana jazda blokuje zmianę trybu, odtworzenie
  kopii i „Rozłącz”.
- Uprawnienia: lokalizacja „Podczas używania” (tylko w trakcie nagrywania jazdy; **nigdy** „Zawsze”), mikrofon (dźwięk w filmach),
  dodawanie do galerii (zdjęcia i filmy z jazdy), tryb tła `location`, Live Activity (rozszerzenie `HorselyRideActivity`).

### Zmieniono

- Kopia zapasowa `.zkkopia`: format 3, schemat eksportu 1.6, `dataSchemaVersion` „3.0”. Aplikacja 2.x odrzuca taką kopię; kopia
  z Androida 3.0 otwiera się na iPhonie (sprawdzone w testach na pliku z Androida), a kopia z iPhone'a na Androidzie nie była jeszcze
  sprawdzona na prawdziwym telefonie.
- Zmiana konia lub daty treningu z nagraniem jest zablokowana (najpierw usuń nagranie).
- Po usunięciu wpisu w trybie z serwerem „Cofnij” nie jest oferowane, gdy usunięcie wycofało z kolejki czekające operacje albo
  skasowało niewysłane pliki lub trasę nagrania (nie dałoby się ich przywrócić).

### Poprawiono

- Ustawienia → Powiadomienia (zmiana z commitu `a355b44`): gdy serwer wysyła powiadomienia, a telefon nie ma jeszcze zgody, ekran
  mówi „telefon nie ma jeszcze na nie zgody” z przyciskiem „Zezwól na powiadomienia” zamiast mylącego „Rejestruję telefon na
  serwerze…” (rejestracja w tym stanie czeka i nic nie wysyła). Dwa nowe teksty (`push_state_waiting_permission`, `push_allow`) są
  tylko na iOS (`App/Resources/ios/strings.xml`).
- Dziennik diagnostyczny (kategoria `push`) zapisuje każdą zmianę stanu push, np. „stan: czekam na zgodę na powiadomienia”.

### Prywatność

- Lokalizacja tylko na czas nagrywania jazdy uruchomionego przez użytkownika; nigdy „Zawsze”, nigdy w tle poza nagrywaniem i nigdy
  w dzienniku diagnostycznym (testy sprawdzają brak współrzędnych w pliku dziennika). Trasa trafia wyłącznie do programu
  użytkownika (tryb z serwerem) albo zostaje w telefonie.
- Do Open‑Meteo trafia wyłącznie położenie zaokrąglone do 0,01° i dzień jazdy (wyłącznik w Ustawieniach) oraz, jak przy każdym
  połączeniu, adres IP urządzenia. Żadna domena śledząca nie jest dodana; kafle Apple Maps pobiera system.
- Manifest prywatności (`PrivacyInfo.xcprivacy`): dokładna lokalizacja (funkcjonalność aplikacji, niepowiązana z tożsamością, bez
  śledzenia) obok dotychczasowego identyfikatora urządzenia; wymagane powody użycia API — `UserDefaults` (`CA92.1`, `1C8F.1`),
  znaczniki czasu plików (`C617.1`), wolne miejsce na dysku (`E174.1`). Bez nowych zależności.
- Teksty zgód w `Info.plist`: lokalizacja, mikrofon, dodawanie do galerii (po polsku); brak `NSLocationAlwaysAndWhenInUseUsageDescription`.

### Wymaga

- Program „Horsely” 3.0.0 (API `/api/v3`) dla funkcji nagrań i załączników treningów w trybie z serwerem. Starszy program działa
  jak dotąd, a nagrania i operacje z nimi czekają w kolejce telefonu („Czeka na aktualizację programu”) do jego aktualizacji.
- iOS 18, iPhone; dokładna lokalizacja (przybliżona blokuje start jazdy).
- Przy wydaniu do TestFlight: etykiety „App Privacy” w App Store Connect zgodne z manifestem prywatności (SPECYFIKACJA_MOBILE_IOS.md 12.22).

### Znane ograniczenia

- **Niezweryfikowane na telefonie ani na prawdziwym serwerze 3.0** (testy działają wyłącznie w CI, serwer produkcyjny nie jest używany):
  jazda z wygaszonym ekranem i prawdziwym GPS, Live Activity, zamknięcie aplikacji przez system i przesunięciem, przekodowanie
  filmu 4K, mapa satelitarna, GPX w Google Earth / AirDrop, arkusze zgód. Lista scenariuszy:
  [specs/004-treningi-nagrania/device-checklist.md](specs/004-treningi-nagrania/device-checklist.md) i
  [acceptance-results.md](specs/004-treningi-nagrania/acceptance-results.md).
- iOS nie gwarantuje pracy w tle: pogoda po powrocie zasięgu i dopobieranie tras ruszają w tle „w miarę możliwości” systemu;
  przerwane przekodowanie filmu czeka do następnego uruchomienia aplikacji lub zadania w tle.
- Jazda wstrzymana, zamknięta przez system i otwarta ręcznie, staje się przerwana („Zapisz / Odrzuć”) zamiast wrócić jako wstrzymana (SPECYFIKACJA_MOBILE_IOS.md 12.3).
- Zdjęcie z aparatu aplikacji nie ma EXIF, więc nie dostaje czasu ani miejsca wykonania.
- Załączniki dodaje się w szczegółach wpisu, nie w formularzu nowego treningu (różnica względem Androida, 12.17).
- Tekst „Anuluj” jazdy z galerii wspomina folder „Zarzadzanie konmi”, którego na iOS nie ma; po nieudanym końcowym zapisie punktów
  aplikacja nie mówi, że ostatnie punkty przepadły (12.19).
- Przypięte pliki załączników po zabiciu procesu między przeniesieniem pliku a zapisem oraz duble w `ride-media/kept/` nie są sprzątane
  (jak w Androidzie; pliki mogą nieść położenie w EXIF; 12.16).
- Zachowania przeniesione z Androida 3.0.2 bez zmian, m.in.: zbędny konflikt, gdy pogoda dołączona do czekającego nagrania zmieni
  klucz idempotencji po utracie odpowiedzi; zmiana ustawień jazd z synchronizacji w trakcie edycji bywa nadpisana po cichu (12.21).
- Pełne pobranie z programu 3.0 niesie wszystkie trasy (raz na dobę) — przy wielu nagraniach to dużo danych.
- Zdjęcia z jazdy w niewysłanej kolejce przy „Odrzuć zmianę”, „Rozłącz” albo przejściu na tryb samodzielny nie trafiają do galerii;
  przejście na tryb samodzielny kasuje niewysłane filmy z jazdy (12.21).
- Aparat jazdy nie ma limitu długości filmu: film 720p ≥ 100 MB nie zostanie wysłany, a jego źródło trafia do `ride-media/kept/`
  (12.17).
- „Cofnij” nie jest oferowane po zmianie scalonej z czekającą w kolejce operacją (np. edycja treningu, który jeszcze nie został
  wysłany), a nieudane „Rozłącz” zostawia klucz i dane, ale z wyrejestrowanymi powiadomieniami push (12.21).

## [2.1.0] — 2026-11-05

Powiadomienia push z serwera w trybie z serwerem ([specs/003-push-z-serwera](specs/003-push-z-serwera/spec.md)).

### Dodano

- Powiadomienia push z serwera (Firebase Cloud Messaging → APNs) w trybie z serwerem: telefon rejestruje swój token na serwerze
  po wyrażeniu zgody, pokazuje powiadomienia wysłane przez serwer i nie planuje wtedy własnych powiadomień o terminach —
  bez dubli i bez utraconych przypomnień (lokalne działają do udanej rejestracji).
- Ekran **Ustawienia → Powiadomienia**: sekcja „Powiadomienia z serwera” ze stanem, datami rejestracji i ostatniego powiadomienia
  oraz listą reguł przypisanych telefonowi przez właściciela; komunikat, gdy właściciel usunął telefon z listy urządzeń.
- Tryb awaryjny z podaniem powodu (serwer bez push, telefon nie może odbierać powiadomień zdalnych, odrzucona rejestracja):
  powiadomienia planuje telefon, jak dotąd.
- Karta Pulpitu „Powiadomienia o terminach są wyłączone” (oba tryby) i pytanie o zgodę na powiadomienia z Pulpitu.
- Ekran „Kopia zapasowa na serwerze” po dotknięciu powiadomienia o nieudanej kopii (`horsely://server-backup`).
- Wyrejestrowanie telefonu na serwerze przy „Rozłącz”, przejściu w tryb samodzielny, ponownym parowaniu i cofnięciu zgody.
- Manifest prywatności (`PrivacyInfo.xcprivacy`), uprawnienie `aps-environment`, tryb tła `remote-notification`, kontrola uprawnień
  `.ipa` przed wysyłką do TestFlight.

### Zmieniono

- W trybie z serwerem, który wysyła powiadomienia, powiadomienia lokalne o terminach i dzienne podsumowanie są wyłączone
  (ustawienia lokalne są wtedy ukryte); tryb samodzielny bez zmian i bez żadnego połączenia z Google.
- Treść dziennego podsumowania: „Przeterminowane: 2, na dziś i jutro: 3” (jak w Androidzie 2.1.0).
- Sparowanie telefonu włącza powiadomienia o terminach, gdy telefon ma już zgodę na powiadomienia.
- Żądania `PUT`/`DELETE` rejestracji push są ponawiane po zerwanym połączeniu (do dwóch razy) i wychodzą także przez dane
  komórkowe przy włączonym „tylko przez Wi‑Fi”.

### Prywatność

- Jedyna nowa zależność: Firebase iOS SDK 12.17.0, tylko moduł Messaging, tylko w aplikacji (nie w rozszerzeniu udostępniania).
  Do serwera trafia wyłącznie platforma i token; dziennik zawiera 8 znaków tokenu, nigdy tytuły ani treści.

## [2.0.2]

- Blokada aplikacji nie blokuje ponownie po odblokowaniu; miniatury zdjęć koni z programu na listach; raport „Treningi jeźdźca”
  z sumami na górze, wykresem grup i zwijaną listą treningów ([specs/002-poprawki-2-0-2](specs/002-poprawki-2-0-2/spec.md)).

## [2.0.1]

- Pełny zakres aplikacji na Androida 2.0.1.
