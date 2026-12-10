# Statystyki jazdy i rozpoznanie chodów — algorytm v1

Umowa między Androidem (Kotlin) a iOS (Swift) o tym, jak z surowej trasy nagrania (`zk-track/1`) powstają statystyki jazdy i
odcinki chodów (`Recording.totalSeconds` … `Recording.segments`). Serwer (`zarzadzanie_konmi_java`, `api-v3-recordings.md`, rozdz. 4.4)
**nie przelicza** statystyk — sprawdza tylko spójność liczb (sumy chodów, odcinki, rozmiary). Dlatego ten dokument i pliki obok
są jedynym źródłem prawdy: **iOS ma dawać dokładnie te same wyniki dla tych samych wejść** (`expected.json` porównuje się pole po polu).

Kod odniesienia: `core/src/main/kotlin/pl/glapa/zk/core/ride/RideStatsCalculator.kt` (`algorithmVersion = 1`); testy:
`RideStatsCalculatorTest.kt` (asercje liczone ręcznie z geometrii przypadków) i `RideStatsGoldenTest.kt` (pliki z tego katalogu).
Zmiana algorytmu lub pasm `GaitBands` = nowa wersja algorytmu (`algorithmVersion` 2, zadanie 32) i nowe pliki wzorcowe.

## Pliki

```
ride-stats/<przypadek>/input.json     wejście: trasa, koniec nagrania, progi i wagi
ride-stats/<przypadek>/expected.json  wynik: RideStats (pola jak w `Recording`) + odcinki
```

`input.json`: `startedAtMillis`, `endedAtMillis` (epoka, ms), `params` (`thresholds`: `stopMaxKmh`/`walkMaxKmh`/`trotMaxKmh`; `load`:
`weightWalk`/`weightTrot`/`weightCanter`/`climbPer10m`), `points` (`tMillis`, `lat`, `lon`, `altM`, `speedMs`, `hAccM`, `cadence`, `intensity`;
wartości puste to `null`, jednostki jak w `zk-track/1`: m, m/s, 1/min, m/s²) i `pauses` (`startMillis`, `endMillis`, epoka). Pole `opis` jest tylko
komentarzem. Pliki powstają z generatora `RideFixtureGenerator` (budowa z odcinków „sekundy × km/h”, bez losowości); `expected.json` z implementacji, ale
każda wartość została sprawdzona ręcznie (tabela niżej). Pliki mają końce linii `\n` i atrybut `-text`.

`expected.json`: pola w kolejności `Recording` (`totalSeconds`, `movingSeconds`, `stoppedSeconds`, `pausedSeconds`, `distanceMeters`, `avgMovingSpeedKmh`,
`maxSpeedKmh`, `elevationGainM`, `elevationLossM`, `minAltitudeM`, `maxAltitudeM`, `walk/trot/canterSeconds`, `…Meters`, `…AvgSpeedKmh`, `…AvgCadence`,
`canterCount`, `longestCanterSeconds`, `longestCanterMeters`, `loadPoints`, `accelerometerUsed`) i `segments` (`seq`, `gait`, `startOffsetSeconds`,
`endOffsetSeconds`, `distanceMeters`, `avgSpeedKmh`, `maxSpeedKmh`, `avgCadence`, `elevationGainM`). Liczby dziesiętne porównuje się **z zapisem skali**
(`5.00` ≠ `5.0`): prędkości mają 2 miejsca, rytm i `loadPoints` — 1.

## Algorytm v1

Wszystkie obliczenia na liczbach `Double` (IEEE 754), sumy po kolei w kolejności czasu. Odległość: haversine, R = 6 371 000 m
(`haversineMeters`). Prędkości w km/h = m/s · 3,6.

### 1. Czas i pauzy
* Pauzy przycina się do `[startedAt, endedAt]`, odrzuca odwrócone (`koniec < początek`), sortuje po początku i scala nakładające się
  (`początek ≤ koniec poprzedniej`). Pauza zerowej długości zostaje.
* `totalSeconds = floor((endedAt − startedAt − suma pauz) / 1000)` (ms; nie mniej niż 0). `pausedSeconds = suma pauz` w sekundach, zaokrąglona
  HALF_UP.
* **Czas aktywny punktu** `a = t − startedAt − suma pauz zakończonych najpóźniej w t` (ms).
* Pomijane są punkty: z `t < startedAt` lub `t > endedAt`; niemonotoniczne (`t` nie większe od czasu poprzedniego *przyjętego* punktu);
  leżące w pauzie (`początek pauzy ≤ t < koniec pauzy`).

### 2. Filtry i dystans (spójne z liczeniem na żywo — wspólna reguła `JumpAnchorFilter`, używana przez `RideRecorder` i `RideStatsCalculator`)
* Do dystansu i prędkości liczą się tylko punkty z `hAccM ≤ 25`. **Brak dokładności (`null`) = punkt zły**, jak w nagrywaniu na żywo.
* **Kotwica** = ostatni zachowany punkt. Dla dobrego punktu `p`:
  1. brak kotwicy (start, albo kasowana — niżej) → `p` zostaje kotwicą, dystans 0;
  2. od kotwicy do `p` zakończyła się pauza → kotwica, ostatnio odrzucony punkt i licznik skoków są kasowane, `p` zostaje kotwicą (dystans 0, odcinek
     przez pauzę się nie liczy);
  3. `s = (t_p − t_kotwicy)/1000`, `m = haversine(kotwica, p)`; gdy `s > 0` i `m/s · 3,6 ≤ 70` → punkt zachowany, dystans `m` (od kotwicy, także
     przez luki po punktach złych), licznik skoków = 0, ostatnio odrzucony = brak, `p` zostaje kotwicą;
  4. inaczej **skok**: licznik skoków +1. Gdy licznik ≥ 3 **albo** istnieje ostatnio odrzucony punkt `r` spójny z `p` (`haversine(r,p)/(t_p−t_r) · 3,6 ≤ 70`)
     → `p` zostaje kotwicą **bez doliczania dystansu przez lukę**, licznik i ostatnio odrzucony zerowane (trwałe przesunięcie współrzędnych kosztuje
     jeden–dwa punkty, nie minuty dystansu). W przeciwnym razie `p` zostaje „ostatnio odrzuconym”, a pojedynczy skok odrzuca tylko ten jeden punkt.
* `distanceMeters` = suma dystansów zachowanych punktów, zaokrąglona. Punkty złe nie wpływają na dystans, ale przerwa po nich jest mostkowana (dystans
  od kotwicy do pierwszego dobrego punktu po luce) — tak samo jak na żywo.

### 3. Okna 5 s

> **Amendment algorytmu v1 (decyzja kontrolera R19, świadoma i obowiązująca iOS 1:1): okna są domknięte z PRAWEJ strony `(5k, 5k+5]`, a nie `[5k, 5k+5)`.**
> Brief podawał `[5k, 5k+5)` razem z regułą „dystans odcinka należy do okna punktu końcowego” i „ostatnie okno krótsze” — to wewnętrznie sprzeczne.
> Przykład z `chody` (1 Hz, 5 km/h w pierwszym oknie): punkty `t = 0…4` leżą w oknie `[0,5)`, ale odcinki kończące się w nich to tylko 4 (odcinka kończącego się w `t = 0` nie ma),
> więc okno 0 miałoby dystans 4 s przy długości 5 s → **4/5 prędkości** (4 km/h zamiast 5). Na końcu jazdy (`totalSeconds = 720`) punkt `t = 720` leży w oknie `[720, 725)`,
> którego nie ma: albo odcinek ginie (dystans < 1933 m), albo punkt wpada do okna `[715, 720)`, które ma wtedy 6 odcinków na 5 s → **6/5 prędkości** (21,6 zamiast 18 km/h w `maxSpeedKmh`).
> Z prawym domknięciem każde okno ma dokładnie 5 odcinków po 1 s (także pierwsze i ostatnie, również krótkie), a wyniki planu (720 s, 300/300/120, 1933 ±3 m, 3 odcinki)
> wychodzą dokładnie. Okno „zamykane punktem” to też spójna reguła dla rytmu (krok 4).

* `windowCount = ceil(totalSeconds / 5)`. Okno `k` obejmuje czas aktywny `(5k, 5k+5]` s (**zamknięte z prawej strony**, bo okno zamyka punkt na jego
  końcu; punkt w czasie 0 należy do okna 0). Ostatnie okno jest krótsze: kończy się na `totalSeconds` (długość `totalSeconds − 5·(windowCount−1)`).
* Okno punktu: `k = ceil(a/5000) − 1` (dla `a ≤ 0` → 0), nie więcej niż `windowCount − 1` (punkt tuż po `totalSeconds` — ułamek sekundy — trafia do ostatniego okna).
* **Dystans okna** = suma dystansów zachowanych punktów, których czas aktywny leży w oknie (dystans odcinka należy do okna punktu końcowego).
  Dla trasy 1 Hz każde okno dostaje dokładnie 5 odcinków po 1 s (także pierwsze i ostatnie), więc nie ma przekłamań na brzegach.
* **Prędkość okna** `v[k] = dystans[k] / długość okna · 3,6`. **Wygładzona** `s[k] = mediana(v[k−1], v[k], v[k+1])`; poza zakresem bierze się okno brzegowe
  (`v[−1] := v[0]`, `v[W] := v[W−1]`). Okno bez żadnego zachowanego punktu ma `v = 0`.

### 4. Chód okna
* Z prędkości wygładzonej: `s < stopMax` → Stop, `s < walkMax` → Walk, `s < trotMax` → Trot, inaczej Canter.
* **Rytm okna**: dane ruchu (`cadence`, `intensity`) leżą w punkcie zamykającym okno 5 s akcelerometru (nagrywanie: pierwsze okno dla punktu wygrywa, okna przez
  pauzę są odrzucane). Rytmem okna jest `cadence` **ostatniego punktu okna, który ma dane ruchu** (`cadence ≠ null` lub `intensity ≠ null`); gdy jego `cadence` to
  `null`, okno nie ma rytmu. Do rytmu liczą się **wszystkie przyjęte punkty** (także złej dokładności lub odrzucone jako skok) — akcelerometr nie zależy od GPS.
* Okno z rytmem i `|s − trotMax| ≤ 3 km/h` (`GaitBands.NEAR_TROT_KMH`): rytm w `GaitBands.CANTER = 85..125` → Canter; w `GaitBands.TROT = 130..170` → Trot;
  inaczej chód bez zmian. Pasma są stałymi wersji 1 (strojenie — zadanie 32, `algorithmVersion` 2).
* `accelerometerUsed` = co najmniej 10 % okien ma rytm (`okna z rytmem · 100 ≥ windowCount · 10`, i co najmniej jedno).

### 5. Odcinki
* **Pojedyncze okno**: dla `i = 1 … W−2`, po kolei od lewej, jeśli `chód[i−1] = oryginalny chód[i+1]` i różni się od `chód[i]` → `chód[i] := chód[i−1]`
  (lewy sąsiad jest już poprawiony, prawy jeszcze oryginalny).
* Kolejne okna tego samego chodu tworzą odcinek: `seq` od 1, `startOffsetSeconds = 5·pierwsze okno`, `endOffsetSeconds = 5·(ostatnie okno + 1)`, a dla ostatniego
  odcinka `= totalSeconds`. Odcinki przylegają, `start < end`, pierwszy zaczyna się w 0, sąsiednie mają różne chody.
* Limit serwera 20 000 odcinków: dopóki ich więcej, najkrótszy (przy remisie pierwszy) przejmuje chód dłuższego sąsiada (przy remisie poprzedniego; skrajny — jedynego)
  i zlewa się z nim; zmieniane są chody okien, więc sumy czasów się zgadzają. Przy ≤ 8 h jazdy (limit nagrywania) limit nigdy nie działa.
* Odcinek: `distanceMeters` = suma dystansów okien (zaokrąglona); `avgSpeedKmh = dystans / sekundy · 3,6`; `maxSpeedKmh` = maksimum prędkości wygładzonej okien odcinka;
  `avgCadence` = średnia ważona długością okien z rytmem (`null` bez rytmu); `elevationGainM` — krok 6 (`null` bez wysokości).

### 6. Wysokość
* Seria: zachowane punkty z wysokością (`altM ≠ null`, skończoną), w kolejności czasu. Wygładzenie: `h[i] = średnia(alt[i−2 … i+2])` (na brzegach z dostępnych).
* **Zygzak z histerezą 3 m** na wygładzonej serii: start od punktu 0, kierunek nieokreślony; gdy wysokość oddali się od ostatniego ekstremum o ≥ 3 m, wybierany jest kierunek;
  w kierunku w górę/w dół śledzony jest kandydat na ekstremum (maksimum/minimum); odwrót od kandydata o ≥ 3 m potwierdza ekstremum, a nowym ostatnim ekstremum
  i początkiem przeciwnego przebiegu staje się kandydat. Po ostatnim punkcie niepotwierdzony kandydat też jest ekstremum (przebieg liczy się do niego). Odwroty < 3 m
  (szum) nie liczą się wcale. Przewyższenie = suma przebiegów w górę, spadek = suma przebiegów w dół (wartości dodatnie).
* Do odcinków przewyższenie przebiegu w górę rozdziela się na punkty, w których wysokość osiąga nowe maksimum przebiegu (przyrost = nowe maksimum − poprzednie); przyrost należy
  do okna tego punktu. Suma po odcinkach = suma po oknach (przed zaokrągleniem do całości).
* `minAltitudeM`/`maxAltitudeM` = minimum/maksimum **wygładzonej** serii (zaokrąglone). Bez wysokości wszystkie pola wysokości i `elevationGainM` odcinków to `null`.

### 7. Sumy i zaokrąglenia
* Dla każdego chodu: sekundy = suma długości jego okien, metry = suma dystansów jego okien (zaokrąglone), `…AvgSpeedKmh = metry/sekundy · 3,6` (`null` bez czasu chodu),
  `…AvgCadence` = średnia ważona długością okien z rytmem (`null` bez rytmu). `stoppedSeconds` = sekundy Stop, `movingSeconds = totalSeconds − stoppedSeconds`.
  Czyli `walk + trot + canter + stopped = totalSeconds` **dokładnie** (serwer dopuszcza ±1 s).
* `avgMovingSpeedKmh = dystans okien nie-Stop / movingSeconds · 3,6` (`null` bez ruchu). `maxSpeedKmh` = maksimum prędkości wygładzonej okien, `null`, gdy zachowano mniej
  niż 2 punkty (nie ma z czego liczyć prędkości).
* `canterCount` = liczba odcinków Canter; `longestCanterSeconds`/`longestCanterMeters` = czas i dystans najdłuższego odcinka Canter (najdłuższego w sekundach, przy remisie
  pierwszego); bez galopu 0.
* `loadPoints = (walkSeconds·wagaStępa + trotSeconds·wagaKłusa + canterSeconds·wagaGalopu + przewyższenieCałkowite·6·podjazd) / 60`, zaokrąglone do 0,1 HALF_UP
  (`przewyższenieCałkowite` = zaokrąglone `elevationGainM`, 0 gdy `null`) — [K] 8.1 p. 2.
* **Zaokrąglenia** ([K] 0.2, HALF_UP = połówka od zera, na dziesiętnym zapisie liczby jak `Double.toString`): metry i sekundy całkowite (sekundy `totalSeconds`/`pausedSeconds` z kroku 1),
  prędkości 2 miejsca, rytm 1 miejsce. Suma zaokrąglonych metrów odcinków lub chodów może różnić się o 1–2 m od `distanceMeters` (serwer tego nie sprawdza).

### Niezmienniki serwera, które wynik spełnia zawsze
`walk+trot+canter+stopped = totalSeconds` (dokładnie), `movingSeconds = totalSeconds − stoppedSeconds`, wszystkie liczby ≥ 0, odcinki: `seq` 1..n, `start < end`,
`start[i] = end[i−1]`, `end[n] = totalSeconds`, najwyżej 20 000. Nagranie wysyłane na serwer musi mieć `pointCount ≥ 2` — `pointCount` to liczba punktów trasy **z oryginału**
(nie po filtrach); jeśli po filtrach zostaje mniej niż 2 punkty, dystans to 0 i nagranie jest „za krótkie” (zadanie 17, `RideFinisher`).

## Przypadki wzorcowe (wartości sprawdzone ręcznie z geometrii, niezależnie od implementacji)

Punkty 1 Hz na linii południka (`lon` stałe), dokładność 5 m. Odległość `m` na północ = `m / 6 371 000` rad szerokości.

| Przypadek | Opis | Wartości z geometrii | Wynik w `expected.json` |
|---|---|---|---|
| `chody` | 300 s × 5 km/h, 300 s × 11 km/h, 120 s × 18 km/h | 300·5/3,6 = 416,67; 300·11/3,6 = 916,67; 120·18/3,6 = 600; razem 1933,33 m; 1933,33/720·3,6 = 9,67 km/h; punkty 300/60·1 + 300/60·2 + 120/60·3 = 21,0 | 720 s: stęp 300, kłus 300, galop 120; 1933 m (417 + 917 + 600); 3 odcinki 0–300, 300–600, 600–720; max 18,00; 21,0 |
| `postoj` | 60 s × 0, 120 s × 5 | 120·5/3,6 = 166,67 m; 166,67/120·3,6 = 5,00; punkty 120/60·1 = 2,0 | postój 60 s, stęp 120 s, 167 m, odcinki Stop 0–60 i Walk 60–180 |
| `pauza` | jak `chody`, pauza 300 s od 452,5 s do 752,5 s (środek kłusa, środek okna) | pomijany odcinek 1 s kłusa przez pauzę: 1933,33 − 3,06 = 1930,28 m; kłus 916,67 − 3,06 = 913,61 m (10,96 km/h) | total 720, paused 300, chody jak w `chody`, 1930 m, kłus 914 m |
| `skok-gps` | 300 s × 5 km/h, punkt 150 przesunięty o 200 m | pełny dystans 416,67 m (następny punkt liczony od poprzedniego zachowanego, 2 s); okno po skoku 6,0 km/h, przed 4,0, po medianie 5,0 | 417 m, max 5,00 (< 7), brak kłusa i galopu |
| `slaby-sygnal` | 150 s × 5 km/h, punkty 121–150 z dokładnością 40 m i błędnymi współrzędnymi (±35 m) | dystans z pierwszych 120 s: 120·5/3,6 = 166,67 m | 167 m; 6 ostatnich okien bez dobrych punktów = Stop 30 s, stęp 120 s |
| `rytm-koryguje` | 120 s × 14 km/h, rytm 100/min i intensywność w każdym punkcie `t % 5 = 0` | 120·14/3,6 = 466,67 m; odległość od progu 15 to 1 ≤ 3, rytm 100 w paśmie galopu; punkty 120/60·3 = 6,0 | galop 120 s, `canterAvgCadence` 100.0, 467 m, `accelerometerUsed` = true |
| `wysokosc` | 300 s × 5 km/h pod górę: 100 → 140 m, szum ±1 m (deterministyczny) | przewyższenie 40 m, spadek 0, min ≈ 100, max ≈ 140; punkty 300/60 + 40/10 = 9,0 | gain 40, loss 0, min 100, max 140, 9,0 |
| `przesuniecie` | 300 s × 5 km/h, od sekundy 150 współrzędne przesunięte trwale o 200 m | tracimy tylko 2 s ruchu wokół przesunięcia: 416,67 − 2·1,39 = 413,89 m; 413,89/300·3,6 = 4,97 km/h | 414 m, max 5,00, stęp 300 s |

## Znane ograniczenia v1 (do strojenia w zadaniu 32)
* Luka w GPS dłuższa niż ok. 10 s (brak dobrych punktów w całych oknach): dystans po luce (odcinek od ostatniej kotwicy do pierwszego dobrego punktu po luce) wchodzi **w całości**
  do okna punktu końcowego, a odrzucana jest tylko jego prędkość (mediana z trzech okien). Okna luki nie mają dystansu (`v = 0`), więc są klasyfikowane **Stop**. Skutek: chód punktu
  końcowego ma metry bez odpowiadających sekund (przykład: kłus 11 km/h, luka 30 s → `stoppedSeconds` 30, `trotSeconds` 120, `trotMeters` 458, `trotAvgSpeedKmh` 13,75 zamiast 11).
  To zachowanie v1 — iOS ma je odtworzyć; zmiana dopiero w zadaniu 32 (test `gps gap keeps all meters in the end window while gap windows become stop`).
* Pierwsze zachowane punkty po starcie (zimny start GPS) są liczone jako Stop, bo okna bez punktów nie mają prędkości.
* Rytm korygujący chód działa tylko w pasie ±3 km/h wokół progu kłusa; powolny dryf akcelerometru w spoczynku nie wpływa na chód.
