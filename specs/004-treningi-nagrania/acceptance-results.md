# Wyniki odbioru wersji iOS 3.0 — treningi, załączniki i nagrywanie jazd

Dokument zadania 31 planu iOS (`docs/superpowers/plans/2026-11-22-treningi-nagrania-ios.md`; = [PLAN-A] Task 30). Scenariusze to
**[WYM] rozdz. 10** (`../zarzadzanie_konmi_android/docs/superpowers/specs/2026-11-14-treningi-nagrania-zalaczniki-design.md`) i **[ZAK] rozdz. 10**
(`docs/superpowers/specs/2026-11-22-treningi-nagrania-ios-design.md`). Wzór dokumentu: `../zarzadzanie_konmi_android/specs/007-treningi-nagrania/acceptance-results.md`.
Stan na gałęzi `004-treningi-nagrania`; testy uruchamia wyłącznie GitHub Actions (workflow `CI`, runner macOS) — wynik przebiegu w raporcie zadania 31.

Legenda: **auto** — test automatyczny w CI (Swift Testing, `HorselyKit`/`HorselyCore`, zaślepka programu `FakeProgram`, baza w pamięci);
**NIE SPRAWDZONO** — wymaga telefonu (iPhone 15 Pro) albo lokalnego serwera 3.0; czeka na sprawdzenie przez właściciela po zakończeniu prac
(bez kompilacji częściowych w trakcie). Nic poniżej nie jest zmyślone: czego testy nie pokrywają, jest wprost wpisane jako niesprawdzone.

## Serwer 3.0 — NIE uruchomiono

Krok 3 zadania (kompilacja częściowa „Deweloper” i sprawdzenie z lokalnym serwerem 3.0) został pominięty decyzją właściciela. Żaden scenariusz nie był
sprawdzony na prawdziwym serwerze ani na telefonie. Rozmowa z programem jest sprawdzona względem kontraktu `api-v3-recordings.md` na zaślepce `FakeProgram`.
Serwer produkcyjny `192.168.18.33` nie był używany.

## [WYM] 10.1–10.8

### 10.1 — 2 zdjęcia i film z aparatu 4K → film 720p z miniaturą, 3 załączniki

- **auto:** `RideAcceptanceTests.ridePhotosAndVideoBecomeTrainingAttachments` — 2 zdjęcia JPEG i film 4K z jazdy zapisane z treningiem: kolejka
  trening → nagranie → 3 załączniki, film `held` do zmniejszenia, zdjęcia od razu, czas i miejsce wykonania w załącznikach. Uzupełniająco:
  `RideFinisherTests` (kolejność operacji w jednej transakcji, planowanie przygotowania filmu po zatwierdzeniu), `VideoPreparationTests`, `VideoThumbnailTests`, `AttachmentOperationTests`
  (zmniejszenie do 720p, miniatura, wysyłka po przygotowaniu).
- **NIE SPRAWDZONO:** prawdziwy film 4K z aparatu iPhone'a (czas i jakość przekodowania `AVAssetExportSession`, rozmiar < 50 MB dla 2 min), przeżycie
  zamknięcia aplikacji w trakcie przekodowania, wysyłka przez Wi‑Fi do serwera 3.0.

### 10.2 — 70 min jazdy z wygaszonym ekranem i pauzą 5 min → zapis → mapa w kolorach chodów

- **auto:** `RideAcceptanceTests.standaloneRideWithPauseKeepsStatsAndTrack` — 30 min stępa, pauza 5 min, 40 min kłusa z odbiornika zastępczego:
  czas 4200 s bez pauzy, pauza ≈ 300 s, 70 min w formularzu, dystans 10,0–10,5 km, stęp i kłus bez galopu; zapis w trybie samodzielnym bez kolejki,
  trasa w telefonie. Uzupełniająco: `RideRecordingControllerTests` (kontroler, pauza, wznowienie, zapis punktów), `TrainingWithRecordingTests`.
- **NIE SPRAWDZONO:** prawdziwy GPS z wygaszonym ekranem (lokalizacja w tle, Live Activity), mapa MapKit na zdjęciu satelitarnym w kolorach chodów,
  formularz z jeźdźcem z ostatniego treningu na urządzeniu.

### 10.3 — system zamyka aplikację w trakcie jazdy → „Zapisz / Odrzuć”

- **auto (częściowo):** `RideSessionStoreTests`/`RideRecordingControllerTests` (odzyskanie sesji z zapisanych punktów, stan `interrupted`).
- **NIE SPRAWDZONO:** zamknięcie przez system i przesunięciem na prawdziwym telefonie, ponowne uruchomienie lokalizacji w tle.

### 10.4 — zapomniane zakończenie i 10 min jazdy samochodem → „Przytnij” koniec

- **auto:** `RideAcceptanceTests.trimmingTheCarDriveRemovesTheFalseCanter` — 30 min jazdy i 10 min 60 km/h: przed przycięciem galop, po przycięciu
  600 s z końca galop 0, prędkość maksymalna < 15 km/h, dystans 3,8–4,1 km, 30 min; zapisane nagranie ma `trimmedEndSeconds = 600`.

### 10.5 — próg stępa Groma 8 km/h → „kłus do 15 km/h (domyślne)”, „Przelicz”

- **auto:** `RideAcceptanceTests.horseProfileRecalculatesGaits` — jazda 7,9 km/h to kłus przy progu 7 km/h; profil „stęp do 8 km/h” daje progi
  efektywne z kłusem z ustawień jazd, nagranie proponuje przeliczenie, a po przeliczeniu cała jazda to stęp z nowymi progami i tym samym dystansem.
  Uzupełniająco: `RideSettingsRepositoryTests` (własne pola profilu, „(domyślne)”), `RecordingRepositoryTests` (zapis przeliczenia).
- **NIE SPRAWDZONO:** wygląd karty konia i szczegółów treningu na telefonie.

### 10.6 — raport „Analiza jazd”; ten sam wynik w trybie samodzielnym

- **auto:** `RideAcceptanceTests.rideAnalysisIsTheSameFromServerAndPhone` — wzorzec `golden/ride-analysis/podstawowy`: odpowiedź programu 3.x i wynik
  policzony w telefonie w trybie samodzielnym identyczne. Uzupełniająco: `ReportRepositoryRideTests`, testy `RideAnalysis` w `HorselyCore`.
- **NIE SPRAWDZONO:** ekran raportu i „Mapa tras” na telefonie.

### 10.7 — serwer bez `trainingRecordings`: nagrania zostają w telefonie, po aktualizacji serwera się wysyłają

- **auto:** `RecordingRepositoryTests.queueHoldsRecordingUntilServerHasTrainingRecordings` (operacja nagrania czeka, trening idzie),
  `RecordingSyncTests.syncMergerKeepsRecordingsOnV1Server` (pełne pobranie ze starego programu nie usuwa nagrań, tras, profili ani ustawień).
  Osobnego testu w `RideAcceptanceTests` nie ma — scenariusz w całości pokrywają te dwa testy.
- **NIE SPRAWDZONO:** prawdziwy serwer 2.x i jego aktualizacja do 3.0.

### 10.8 — „Udostępnij trasę (GPX)” → Google Earth / AirDrop

- **auto (częściowo):** `GpxExporterTests` (plik GPX: punkty, czasy, nazwa).
- **NIE SPRAWDZONO:** otwarcie pliku w Google Earth, przesłanie przez AirDrop i arkusz udostępniania iOS.

## [ZAK] 10.1–10.5

### [ZAK] 10.1 — kopia z Androida 3.0 z dwiema jazdami → odtworzenie na iPhonie

- **auto:** `RideAcceptanceTests.androidBackupWithRidesCountsInPhoneAnalysis` — kopia zapisana przez Androida 3.0.2 odtworzona w pustej aplikacji;
  „Analiza jazd” telefonu liczy 2 jazdy i 1933 m + 417 m. Uzupełniająco: `BackupRidesTests.androidBackupWithRidesRestoresIdentically` (nagrania, chody,
  punkty obciążenia, trasy bajt w bajt, profile i ustawienia jazd), kopia z iPhone'a w formacie 3 (`BackupRidesTests`).
- **NIE SPRAWDZONO:** otwarcie kopii z iPhone'a na prawdziwym Androidzie i porównanie CSV „Analizy jazd” na obu telefonach.

### [ZAK] 10.2 — 30 min jazdy z zablokowanym ekranem → Live Activity, „Pauza” z ekranu blokady

- **NIE SPRAWDZONO** (wymaga telefonu). Logika pauzy z Live Activity — `RideRecordingControllerTests`.

### [ZAK] 10.3 — zamknięcie aplikacji przesunięciem → „Masz niezakończone nagranie … — Zapisz / Odrzuć”

- **auto (częściowo):** odzyskanie sesji z dystansem z zapisanych punktów — `RideSessionStoreTests`.
- **NIE SPRAWDZONO** na telefonie.

### [ZAK] 10.4 — odmowa lokalizacji albo „przybliżona” → nagrywanie się nie zaczyna, wyjaśnienie i Ustawienia

- **auto (częściowo):** `RideStartPolicyTests` (decyzja o starcie przy braku zgody i przybliżonej lokalizacji).
- **NIE SPRAWDZONO:** systemowe okna zgód i przejście do Ustawień na telefonie.

### [ZAK] 10.5 — lokalny serwer 3.0: jazda z iPhone'a widoczna z trasą na Androidzie

- **NIE SPRAWDZONO** (wymaga lokalnego serwera 3.0 i obu telefonów). Rozmowa z programem — testy kontraktu na `FakeProgram`.

## Przejścia trybów i sprzątanie (zadanie 31, poza [WYM] 10)

- **auto:** `ModeSwitchRideTests`:
  - `onlineToStandaloneKeepsRecordingsTracksProfilesAndDefaultsAsLocal` — nagrania (także czekające i w konflikcie), trasy, profile i ustawienia jazd
    zostają jako `Local`, kolejka, adresy i klucz znikają;
  - `goingOnlineReplacesThePhoneRidesTogetherWithTheirTracks` — zastąpienie danych telefonu usuwa nagrania razem z trasami;
  - `standaloneBackupRestoredToFreshAppHasRecordings` — kopia z hasłem odtworzona w pustej aplikacji ma nagrania, trasy, profil i ustawienia;
  - `modeSwitchBlockedWhileRecording`, `goingOnlineIsBlockedWhileRecordingAndKeepsThePhoneData`, `unsavedRideBlocksModeSwitchRestoreAndDisconnect` —
    nagrywanie, pauza, przerwanie i jazda niezapisana blokują zmianę trybu, odtworzenie kopii i „Rozłącz” komunikatami ze `strings.xml`, bez zmiany
    danych, kolejki, adresów, klucza i sesji; po odrzuceniu jazdy operacje działają;
  - `janitorRemovesUnreferencedRideFilesOlderThanHour` — zamiatacz `ride-media/` i osieroconych katalogów `Outbox/`, `kept/` nietknięty.
- **NIE SPRAWDZONO:** okna ostrzeżeń i blokad na telefonie (tekst „Zniknie też N jazd z trasą…”, „Nie można teraz zmienić trybu”, „Nie można teraz
  rozłączyć”), sprzątanie przy prawdziwym starcie aplikacji.

## Do sprawdzenia przez właściciela na telefonie (zbiorczo)

[WYM] 10.1 (film 4K z aparatu, Wi‑Fi), 10.2 (prawdziwy GPS, satelita, Live Activity), 10.3, 10.8 (GPX w Google Earth, AirDrop); [ZAK] 10.1 (kopia
z iPhone'a na Androidzie), 10.2–10.5 z lokalnym serwerem 3.0 (nie `192.168.18.33`); okna przejść trybów i blokad niezapisanej jazdy.
