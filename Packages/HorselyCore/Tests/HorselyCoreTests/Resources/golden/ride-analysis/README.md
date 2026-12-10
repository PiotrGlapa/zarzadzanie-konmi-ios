# Pliki wzorcowe raportu „Analiza jazd” (`GET /api/v3/reports/ride-analysis`)

Wspólne dla serwera, Androida i iOS (plan D14, kontrakt `specs/012-treningi-nagrania/contracts/api-v3-recordings.md` 8).
Każdy katalog to jeden przypadek: `input.json` (dane wejściowe) i `expected.json` (odpowiedź raportu); `podstawowy` ma też
`expected.csv` (porównywany bajt w bajt: UTF-8 z BOM, `;`, `\r\n`, przecinek dziesiętny). Wartości `expected.json` zostały
**policzone ręcznie** z reguł kontraktu 8.1 (wyliczenia niżej), nie skopiowane z odpowiedzi serwera.

## Format `input.json`

```text
{ "today": "yyyy-MM-dd",                 // „dziś” w strefie stajni
  "rideDefaults": null | RideDefaultsInput bez recordedRideTrainingTypeId,   // null = wartości wbudowane (1/2/3, 1, 30 %, 60)
  "trainingTypes": [{key, name}], "horses": [{key, name, rideProfile}], "riders": [{key, name}],
  "rides": [{key, horse, rider|null, type, trainingDate, recording: RecordingInput bez trackData}],
  "query": {horse?, rider?, type?, from?, to?} }
```

- Klucze zastępują identyfikatory: w `expected.json` `horseId` = klucz konia, `riderContactId` = klucz jeźdźca, a
  `trainingId` **i** `recordingId` = klucz jazdy (`rides[].key`).
- Test serwera (`RideAnalysisGoldenIT`) dla każdego katalogu startuje pustą bazę, ustawia zegar na `today`, zapisuje
  `rideDefaults` (`PUT /settings/ride-defaults`), tworzy typy (istniejący „Teren” bazy jest używany), jeźdźców (kontakty typu
  `Rider`), konie (`POST /api/v3/horses` z `rideProfile`), treningi (`POST /trainings`) i nagrania
  (`PUT /api/v3/trainings/{id}/recording`, ten sam sztuczny `trackData` dla wszystkich), woła raport i zamienia identyfikatory na klucze.
- Porównanie: pola obiektów w tej samej kolejności, listy w tej samej kolejności, liczby jako liczby (`12.0` = `12`).
- `loadPoints` w nagraniach jest celowo różny od wyniku (np. `0.0`, `999.0`): raport liczy punkty od nowa (8.1 p. 2).

## Rozstrzygnięcia, których kontrakt nie mówi wprost (przyjęte tu i wiążące dla aplikacji)

1. Filtry `horseId`, `riderId`, `trainingTypeId` dotyczą także jazd okna obciążenia sprzed `from` (8.1 p. 1: „tylko treningi spełniające
   filtry”); okno rozszerza tylko `from` o 34 dni.
2. `weeks[].points` sumuje tylko jazdy z zakresu (tydzień częściowo przed `from` nie liczy jazd sprzed `from`) — przypadek `jezdzcy`.
3. `load` i `rest` zawierają konie, które mają co najmniej jedną jazdę w zakresie; `lastHeavyRideDate` — tylko jazdy z zakresu do `min(to, dziś)`.
4. `daysWithoutRide`: przy braku `from` początek = data pierwszej jazdy **tego konia** w zakresie.
5. `months[].elevationGainM` = suma `elevationGainM ?? 0` (liczba, nie `null`).
6. `weather[].avgMovingSpeedKmh`: średnia z jazd przedziału, które mają `avgMovingSpeedKmh`; `null`, gdy żadna nie ma.
7. Remis rekordów po dacie i remis kolejności `routes`: „mniejszy `id`” = porównanie tekstowe identyfikatora małymi literami
   (żaden przypadek tu nie dochodzi do tego kroku, bo identyfikatory są losowe).
8. `riders` przy równym dystansie: po nazwie (`PolishNameOrder`), potem po identyfikatorze.
9. Wartość rekordu: liczba całkowita dla metrów i sekund, dziesiętna dla `maxSpeed`.
10. CSV: dystans w km z 1 miejscem po przecinku, minuty zaokrąglone do całych HALF_UP.

## Wyliczenia

Punkty jazdy = `walk/60·wW + trot/60·wT + canter/60·wC + (climb ?? 0)/10·c`, zaokrąglenie do 0,1 HALF_UP na jazdę.
Tydzień od poniedziałku (2026-08-31, 09-07, 09-14, 09-28, 10-05 to poniedziałki).

### `podstawowy` — przykład kontraktu 8.2 (wagi wbudowane 1/2/3, 1 pkt/10 m, próg 30 %, ciężka ≥ 60; dziś 2026-09-06; 09-01…09-30)

- g1 (09-01): 40 + 20·2 + 5·3 + 50/10 = **100,0**; g2 (09-03): 30 + 10·2 + 20/10 = **52,0**. Tydzień 08-31: 152,0.
- Ostrzeżenia: okna `[D−34, D−7]` bez jazd → baseline 0 → brak.
- `months`: 8500 + 4400 = 12900 m, 3900 + 2400 = 6300 s, podjazd 70, stęp 2400 + 1800 = 4200, kłus 1200 + 600 = 1800, galop 300;
  metry 3000 + 2400, 4000 + 2000, 1500.
- `condition`: kłus 12,00 w obu → 12,00; rytm kłusa (142·1200 + 140·600)/1800 = 141,333 → **141,33**; galop tylko g1 → 18,00 / 168,00.
- `rest`: koniec = min(09-30, 09-06) = 09-06; ciężka tylko g1 (100 ≥ 60) → 5 dni; dni 09-01…09-06 = 6, z jazdą 2 → 4.
- Rekordy: g1 (8500 m, 3900 s, galop 300 s, 24,60 km/h). Pogoda: tylko g1 (Fetched, 17,4 °C) → „15-25”, 100,0 pkt, 7,85 km/h.
- CSV: `2026-09;2;12,9;105;70;70;30;5` (12900 m = 12,9 km; 6300 s = 105 min; 4200/1800/300 s = 70/30/5 min).

### `ostrzezenie-obciazenia` — D13 z oknem przed `from` (wagi wbudowane; dziś 2026-09-20; zakres 09-14…09-20; bez jeźdźca)

- Okno (poza zakresem): b1…b4 (08-17, 08-24, 08-31, 09-07) po 40 + 40 + 15 + 5 = 100,0; b5 (09-10): 41 + 15·2 = 71,0
  (bez `elevationGainM` → 0).
- b6 (09-14): 20 + 20·2 = **60,0** (= próg 60 → ciężka); b7 (09-18): 1983 s stępa = 33,05 + 30·2 = 93,05 → **93,1**.
- D = 09-14: last7 `[09-08, 09-14]` = 71 + 60 = 131,0; baseline `[08-11, 09-07]` = 400/4 = 100,0; limit 130,0; 131 > 130 → ostrzeżenie
  (przykład kontraktu).
- D = 09-18: last7 `[09-12, 09-18]` = 60 + 93,1 = 153,1; baseline `[08-15, 09-11]` = (400 + 71)/4 = 117,75 → 117,8;
  limit 117,75·1,3 = 153,075 → 153,1. **153,1 > 153,075** → ostrzeżenie, choć zaokrąglone wartości są równe (porównanie na
  dokładnych wartościach). Jazdy b1…b5 nie dają ostrzeżeń (poza zakresem), choć np. 09-10 by ostrzegała.
- `weeks`: tylko 09-14: 60 + 93,1 = 153,1.
- `months`: 5500 + 8800 = 14300 m; 2460 + 3783 = 6243 s; stęp 1200 + 1983 = 3183; kłus 1200 + 1800 = 3000; postój 60;
  metry stępa 1500 + 2500 = 4000, kłusa 4000 + 6300 = 10300.
- `condition`: kłus (12,00·1200 + 12,60·1800)/3000 = **12,36**; rytm tylko b7 (b6 bez akcelerometru) → 145,00; galop brak → `null`.
- `rest`: koniec 09-20; ostatnia ciężka b7 (09-18) → 2 dni; 7 dni − 2 z jazdą = 5.
- `riders`: jedna pozycja „Bez jeźdźca” (`riderContactId: null`). Rekordy: b7 (8800 m, 3783 s, 16,20 km/h); `longestCanter: null`
  (żadna jazda nie ma galopu > 0). Pogoda: brak `Fetched` → `[]`.

### `pogoda` — przedziały temperatury, bez filtrów (dziś 2026-10-31; jeźdźczyni Anna; tylko stęp, bez podjazdu)

- Punkty = minuty stępa: w1 20,0; w2 10,0; w3 606 s = **10,1**; w4 15,0; w5, w6, w7 po 10,0.
- Pogoda: w1 4,9 °C → „<5”; w2 5,0 i w3 14,9 → „5-15”; w4 25,0 → „>25”; w5 `Failed`, w6 `Pending` (mimo 20 °C), w7 `Fetched`
  bez temperatury — pominięte; „15-25” puste → pominięte.
  - „<5”: 20,0 pkt, 5,50 km/h. „5-15”: (10,0 + 10,1)/2 = 10,05 → **10,1**; (6,00 + 7,25)/2 = 6,625 → **6,63**.
    „>25”: 15,0 pkt, `avgMovingSpeedKmh: null` (w4 nie ma prędkości).
- `weeks`: 09-28 (w1…w4, czw.–nd.) 20 + 10 + 10,1 + 15 = 55,1; 10-05 (w5…w7) 30,0. Ostrzeżeń brak (brak jazd w oknach baseline).
- `rest`: brak `from` i `to` → od pierwszej jazdy 10-01 do dziś 10-31 = 31 dni − 7 = 24; ciężkiej (≥ 60) brak → `null`, `null`.
- `condition`: brak kłusa i galopu → wszystkie `null` (pozycja miesiąca jest, bo jest w `months`).
- Rekordy: w1 (1830 m, 1200 s); `maxSpeed` remis 9,10 w3 (10-03) i w6 (10-06) → wcześniejsza data → w3; `longestCanter: null`.
- Sumy: 1830 + 1000 + 1220 + 1250 + 1000·3 = 8300 m; 1200 + 600 + 606 + 900 + 600·3 = 5106 s.

### `jezdzcy` — jeźdźcy, dwa konie, filtr typu, kolejność polska (dziś 2026-10-10; zakres 09-01…09-30; typ Teren)

- j5 (Ujeżdżenie) odpada przez filtr typu — wszędzie, także w oknie; j6 (08-31, Ćma, 20,0 pkt) jest tylko w oknie.
- Punkty: j1 (Ćma) 30 + 10·2 = 50,0; j2 (Dukat) 20 + 20·2 + 2·3 + 15/10 = **67,5**; j3 (Dukat) 40,0; j4 (Ćma) 10 + 5·2 = 20,0.
- `load`/`rest` w kolejności „Ćma”, „Dukat” (Ć po C, przed D; zwykłe porównanie znaków dałoby odwrotnie).
- Ćma: tydzień 08-31 = tylko j1 = **50,0** (j6 z tego tygodnia jest sprzed `from`), 09-07 = j4 20,0. D = 09-12: baseline
  `[08-09, 09-05]` = (20 + 50)/4 = 17,5, limit 22,75, last7 = 20 → brak ostrzeżenia (bez j6 w oknie byłoby: 12,5 → 16,25 < 20).
- Dukat: 08-31 = 67,5; 09-07 = 40,0; ostrzeżeń brak (puste okna baseline).
- `rest`: koniec = min(09-30, 10-10) = 09-30. Ćma: brak ciężkiej, 30 − 2 = 28. Dukat: j2 (67,5 ≥ 60) 09-05 → 25 dni; 30 − 2 = 28.
- `riders` po dystansie malejąco: Anna (j2 + j4) 7800 m, 2520 + 900 = 3420 s, stęp 1800, kłus 1500, galop 120; Jan (j1) 4000 m;
  „Bez jeźdźca” (j3) 3000 m. (Z j5 Jan miałby 13000 m.)
- `condition`: kłus 12,00 we wszystkich; rytm (140·600 + 150·1200)/1800 = 146,667 → **146,67** (j4 bez rytmu); galop j2 18,00 / 170,00.
- `months`: 4 jazdy, 14800 m, 8220 s, podjazd 15, stęp 6000, kłus 2100, galop 120, metry 7200 / 7000 / 600.
- Rekordy: wszystkie j2 (6100 m, 2520 s, galop 120 s, 22,00 km/h).

### `profil-konia` — własne parametry konia nad zapisanymi ustawieniami (dziś 2026-09-30; koń Grom; zakres 09-01…09-30)

- Ustawienia zapisane: wagi 1/2/3, **2 pkt/10 m**, 30 %, **ciężka ≥ 50**. Profil Groma: `loadWeightTrot` 2,5, `loadWarnPercent` 20 →
  parametry 1 / 2,5 / 3 / 2 / 20 % / 50, `ownFields` = `["loadWeightTrot", "loadWarnPercent"]` (kolejność pól profilu).
- Punkty: p1, p2 (okno: 08-20, 08-27) 30 + 20·2,5 + 10/10·2 = 82,0; p3 (09-02) 20 + 10·2,5 + 1·3 + 25/10·2 = **53,0**;
  p4 (09-03) 40 + 24·2,5 = **100,0**. Hebe (h1) odpada przez filtr konia (inaczej doszłaby pogoda „<5”).
- D = 09-02: last7 `[08-27, 09-02]` = 82 + 53 = 135,0; baseline `[07-30, 08-26]` = 82/4 = 20,5; limit 20,5·1,2 = 24,6 → ostrzeżenie.
- D = 09-03: last7 `[08-28, 09-03]` = 53 + 100 = 153,0; baseline `[07-31, 08-27]` = 164/4 = 41,0; limit 49,2 → ostrzeżenie.
- `weeks`: 08-31 = 153,0. `rest`: ostatnia ciężka p4 (100 ≥ 50) 09-03 → 27 dni; 30 − 2 = 28.
- `months`: 3800 + 7800 = 11600 m; 1860 + 3840 = 5700 s; podjazd 25; stęp 3600, kłus 2040, galop 60; metry 4500 / 6800 / 300.
- `condition`: kłus 12,00; rytm (138·600 + 144·1440)/2040 = 142,235 → **142,24**; galop p3 18,00 / 165,00.
- Pogoda: p3 15,0 °C i p4 24,9 °C → „15-25”: (53 + 100)/2 = 76,5; (7,35 + 7,31)/2 = 7,33.
- Rekordy: p4 (7800 m, 3840 s), p3 (galop 60 s, 20,10 km/h).
