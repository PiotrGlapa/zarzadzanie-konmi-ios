# Kontrakt zgodności: nagrania jazdy i załączniki treningów — Android 3.0.2 ↔ iOS 3.0.0

Wzorzec: aplikacja na Androida 3.0.2 (repozytorium `zarzadzanie_konmi_android`, gałąź `007-treningi-nagrania`). Szczegóły odstępstw:
`SPECYFIKACJA_MOBILE_IOS.md`, rozdział 12 „Różnice iOS względem Androida 3.0.2”.

### 1. Elementy identyczne (kontrakt danych) [I]

Te elementy MUSZĄ być takie same w obu aplikacjach — dane z jednej czyta druga i program „Horsely” 3.0 bez przeliczania.

- **Model i API**: nagranie treningu (`trainingRecordings`), trasa, profile jazdy koni (`horseRideProfiles`), ustawienia jazd
  (`rideDefaults`) i załączniki treningów — te same pola, wersje i operacje kolejki co Android; `/api/v3` przy `apiVersions` z `"3"`,
  inaczej `/api/v1` z ukryciem funkcji serwerowych; schemat eksportu 1.6, `dataSchemaVersion "3.0"`.
- **Format trasy**: ten sam dokument JSON trasy (gzip — porównywany po rozpakowaniu, bo bajty kompresji się różnią), te same pola
  punktów, pauz i odcinków.
- **Obliczenia**: wygładzanie trasy, rytm z akcelerometru, chody, statystyki, obciążenie, przycinanie i raport „Analiza jazd” to porty
  kodu Androida sprawdzane tymi samymi plikami wzorcowymi (`Packages/HorselyCore/Tests/HorselyCoreTests/Resources/golden`, `parity`).
- **Progi i bezpieczniki**: progi chodów, wagi, podjazd, próg ostrzeżenia i ciężkiej jazdy, bateria, 8 h, słaby GPS, limity plików —
  wartości z rozdziału 12.8 specyfikacji, takie jak w Androidzie.
- **Teksty**: wszystkie teksty z `strings.xml` / `plurals.xml` Androida 3.0.2 co do znaku (`scripts/sync-strings.ps1 -Check`,
  `StringsParityTests`).
- **Kopia zapasowa**: format 3 wymienny między Androidem a iOS (kopia z nagraniami z Androida odtwarza się w iOS bez zmian).
- **Pogoda**: Open‑Meteo z położeniem zaokrąglonym do 0,01° i dniem jazdy; te same kody pogody i teksty.

### 2. Elementy Różniące się (Specyficzne dla Platformy) [W]

Poniższe elementy są implementowane zgodnie ze specyfiką platformy i nie wymagają identycznego zachowania, o ile nie narusza to kontraktu danych (punkt 1).

#### 2.1 Mechanizmy Systemowe
- **Lokalizacja**:
  - Android: Foreground Service (`location`).
  - iOS: `CLLocationUpdate.liveUpdates` + `CLBackgroundActivitySession` (wymagana zgoda "podczas używania").
- **Praca w tle**:
  - Android: Usługa `START_STICKY`.
  - iOS: Live Activity (Dynamic Island) jako główny wskaźnik; odzyskiwanie sesji przy starcie po zamknięciu aplikacji przez system.
- **Zarządzanie Procesem**:
  - Android: Odporność na zabicie procesu (restart usługi).
  - iOS: Zamknięcie przez użytkownika (swipe away) = koniec nagrywania; odzyskiwanie danych (Zapisz/Odrzuć) przy starcie aplikacji.
    Zamknięcie przez system = wznowienie w tle (luka w trasie liczy się jako pauza); jazda wstrzymana albo przerwana, otwarta ręcznie,
    jest „Zapisz / Odrzuć”, a nie wznowieniem (Android wznawia także przerwaną). Szczegóły: `SPECYFIKACJA_MOBILE_IOS.md` 12.3 i 12.18.
- **Mapa**:
  - Android: Google Maps SDK.
  - iOS: Apple MapKit.

#### 2.2 Multimedia i Sensory
- **Wideo**:
  - Android: Media3 Transformer.
  - iOS: `AVAssetExportSession` (preset 720p).
- **Sensory**:
  - Android: `SensorManager` (akcelerometr).
  - iOS: `Core Motion` (`CMMotionManager`); próbka to `userAcceleration + gravity` (przyspieszenie z grawitacją jak w Androidzie,
    inaczej rytm byłby podwojony).
- **Zdjęcia/Filmy**:
  - Android: Systemowy wybór plików.
  - iOS: `PhotosPicker` z zachowaniem metadanych (jeśli dostępne) lub manualnym odczytem; zdjęcie z aparatu aplikacji nie ma EXIF.

#### 2.3 Inne
- **Bateria**: `BatteryManager` (Android) vs `UIDevice.isBatteryMonitoringEnabled` (iOS).
- **Powiadomienia**: Stałe powiadomienie (Android) vs Live Activity (iOS) + powiadomienia lokalne dla ostrzeżeń.

#### 2.4 Pozostałe odstępstwa wersji 3.0 (szczegóły w `SPECYFIKACJA_MOBILE_IOS.md`, rozdział 12 „Różnice iOS względem Androida 3.0.2”)
- **Załączniki treningu**: tylko w szczegółach wpisu, nie w formularzu nowego treningu (12.17).
- **Zapis jazdy**: jedna transakcja bez `resumeRideSave`, dwa suwaki przycinania zamiast `RangeSlider`, galeria przez `PHPhotoLibrary`
  (tylko dodawanie) z kopią w `ride-media/kept/` (12.19).
- **Praca w tle**: `BGProcessingTask` / `BGAppRefreshTask` zamiast `WorkManager` (pogoda, dopobieranie tras, przygotowanie filmów; 12.11, 12.15, 12.17).
- **Trasa starsza niż nagranie** nie jest używana, dopóki nie zostanie pobrana bieżąca (12.15).
- **„Cofnij”** po usunięciu online bywa nieoferowane (12.21); Android nie ma „Cofnij” dla usunięcia online.
- **Prywatność**: `PrivacyInfo.xcprivacy` (dokładna lokalizacja — funkcjonalność aplikacji, bez śledzenia), brak „Zawsze” (12.22).
