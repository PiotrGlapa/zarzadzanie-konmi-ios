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
    jest „Zapisz / Odrzuć”, a nie wznowieniem (Android wznawia także przerwaną). Szczegóły: `SPECYFIKACJA_MOBILE_IOS.md` 9.3 i 9.18.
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

#### 2.4 Pozostałe odstępstwa wersji 3.0 (szczegóły w `SPECYFIKACJA_MOBILE_IOS.md`, „Różnice iOS względem Androida 3.0.2”)
- **Załączniki treningu**: tylko w szczegółach wpisu, nie w formularzu nowego treningu (9.17).
- **Zapis jazdy**: jedna transakcja bez `resumeRideSave`, dwa suwaki przycinania zamiast `RangeSlider`, galeria przez `PHPhotoLibrary`
  (tylko dodawanie) z kopią w `ride-media/kept/` (9.19).
- **Praca w tle**: `BGProcessingTask` / `BGAppRefreshTask` zamiast `WorkManager` (pogoda, dopobieranie tras, przygotowanie filmów; 9.11, 9.15, 9.17).
- **Trasa starsza niż nagranie** nie jest używana, dopóki nie zostanie pobrana bieżąca (9.15).
- **„Cofnij”** po usunięciu online bywa nieoferowane (9.21); Android nie ma „Cofnij” dla usunięcia online.
- **Prywatność**: `PrivacyInfo.xcprivacy` (dokładna lokalizacja — funkcjonalność aplikacji, bez śledzenia), brak „Zawsze” (9.22).
