# Lista do sprawdzenia na telefonie — iOS 3.0.0 (treningi, załączniki, nagrywanie jazd)

Zbiorcza lista rzeczy, których nie da się sprawdzić w CI (brak Maca, brak GPS, brak Live Activity, brak prawdziwego aparatu). Zebrana z raportów
zadań 8–31 planu `docs/superpowers/plans/2026-11-22-treningi-nagrania-ios.md` i z decyzji właściciela z 2026-12-03: **telefon testujemy dopiero
po zakończeniu prac programistycznych**, bez kompilacji częściowych w trakcie. Wyniki automatyczne i to, co jest niesprawdzone, opisuje
[acceptance-results.md](acceptance-results.md) — tu są kroki dla właściciela.

## Zanim zaczniesz

- Kompilacja z tagu (albo częściowa „Deweloper” z zielonego commitu) na iPhone 15 Pro; uprawnienia: lokalizacja „Podczas używania”,
  dokładna lokalizacja WŁĄCZONA, mikrofon, dodawanie do galerii, powiadomienia.
- Do prób z programem uruchom **lokalny serwer 3.0 na komputerze** — nigdy `192.168.18.33` (serwer produkcyjny). Próby w trybie samodzielnym
  nie potrzebują serwera.
- Wpisy diagnostyczne: Ustawienia → dziennik diagnostyczny (w nim nie może być współrzędnych — sprawdź też to).
- Zgłaszając błąd, podaj: wersję i numer kompilacji, tryb pracy, kroki i wpis z dziennika.

## 1. Zgody i start jazdy (zadania 15, 17)

- [ ] Pierwszy start: instrukcja noszenia telefonu, „Nie pokazuj więcej” działa przy następnym starcie; systemowe pytanie o lokalizację
  (tekst: „Aplikacja zapisuje trasę z GPS tylko wtedy, gdy nagrywasz jazdę…”); pytanie o powiadomienia pojawia się raz przed pierwszą jazdą,
  po odmowie nagrywanie działa.
- [ ] Odmowa lokalizacji albo „Dokładna lokalizacja” wyłączona → start zablokowany z wyjaśnieniem i „Otwórz ustawienia”; powrót z włączoną
  zgodą startuje. Czy systemowe okno zgody dochodzi do aplikacji (delegat `CLLocationManager`) — niezweryfikowane.
- [ ] „Nagraj jazdę” z karty konia (koń wybrany z „Zmień”); drugi start w trakcie jazdy otwiera ekran nagrywania.
- [ ] Zdjęcie / film podczas jazdy: zgoda aparatu, zgoda mikrofonu przy pierwszym filmie, komunikat „Dodano do jazdy”; odmowa aparatu → komunikat.

## 2. Nagrywanie w tle i czujniki (zadanie 15; [WYM] 10.2)

- [ ] 10–30 min jazdy z zablokowanym ekranem: punkty co ok. 1 s, w dzienniku brak „Słaby GPS” na otwartej przestrzeni; niebieski wskaźnik
  lokalizacji jest, po „Zakończ” znika, w pauzie zostaje.
- [ ] Rytm z akcelerometru w kłusie (telefon w kieszeni): wartości rzędu 140–170 na minutę (sprawdza `userAcceleration + gravity` na prawdziwym czujniku).
- [ ] Postój 1–3 min (bez ruchu): brak fałszywego „Słaby sygnał GPS”, punkty co sekundę, dystans bez zmian.
- [ ] Pauza przy wygaszonym ekranie, wznowienie po kilku minutach: GPS rusza ponownie w tle.
- [ ] Bateria ≤ 15 % → jedno ostrzeżenie z poprawnym procentem; tryb niskiego zużycia (30 min jazdy); przełączenie „Dokładna lokalizacja” w pauzie.
- [ ] Cofnięcie zgody w Ustawieniach w trakcie jazdy albo przełączenie na „przybliżoną” → powiadomienie „Nagrywanie przerwane — …”,
  sesja przerwana, punkty zachowane.
- [ ] Powiadomienia lokalne nagrywania (słaby GPS, bateria) przy otwartej aplikacji pokazują się jako baner; przy wyłączonych powiadomieniach jazda działa.
- [ ] 70 min jazdy z pauzą 5 min → zapis → mapa w kolorach chodów (to samo, co [WYM] 10.2); przy długiej jeździe płynność mapy i wykresu.

## 3. Live Activity (zadanie 16; [ZAK] 10.2)

- [ ] Ekran blokady: „Nagrywanie jazdy”, „Grom · 0 min · 0,0 km”, przyciski „Pauza” i „Zakończ”; wyspa (zwinięta i rozwinięta): koń, czas, dystans z chodem.
- [ ] Aktualizacja co minutę / 100 m i zmiana chodu; „Słaby sygnał GPS” (pomarańczowy) w budynku; kolory na ciemnym i jasnym ekranie blokady.
- [ ] „Pauza” z ekranu blokady bez odblokowania → „… · pauza” i „Wznów”; „Wznów” → GPS wraca w tle.
- [ ] „Zakończ” z ekranu blokady (aplikacja w tle i na pierwszym planie) → aplikacja otwiera ekran zakończenia (raz, bez pytania o odzyskanie nad nim).
- [ ] Jazda koniem A → zakończ → jazda koniem B: ekran blokady pokazuje B; po przesunięciu aplikacji aktywność znika; po zabiciu przez system
  i wznowieniu w tle — ta sama aktywność, bez duplikatu.
- [ ] Przycisk aktywności, gdy jazda już nie trwa: brak skutku i wpis „Live Activity: przycisk … bez trwającej jazdy — pominięto” w dzienniku.
- [ ] Live Activity wyłączone w Ustawieniach systemu → jazda nagrywa się normalnie (wpis w dzienniku).

## 4. Zamknięcie aplikacji i odzyskiwanie ([WYM] 10.3, [ZAK] 10.3)

- [ ] Przesunięcie aplikacji w trakcie nagrywania (ekran zablokowany, aplikacja w tle) i w pauzie → przy otwarciu alert „Niezakończone nagranie
  (koń, godzina, km)”: „Zapisz” (ekran zakończenia) i „Odrzuć” (drugie pytanie, sesja znika, pasek znika), bez niebieskiego wskaźnika;
  w dzienniku „Przerwanie nagrywania…” albo „Uruchomienie na pierwszym planie z niezakończoną jazdą…”.
- [ ] Zamknięcie przez system (bez Maca: obciążenie pamięci, wiele ciężkich aplikacji): w dzienniku „Ponowne uruchomienie: wznowiono jazdę…”,
  luka w trasie liczy się jako pauza; czy iOS faktycznie uruchamia aplikację w tle po `liveUpdates`. Jeśli się nie uda — wpisać jako niezweryfikowane.
- [ ] Restart telefonu w trakcie jazdy → po otwarciu „Zapisz / Odrzuć”.
- [ ] Jazda zakończona i niezapisana (zabicie aplikacji na ekranie zakończenia) → pytanie „Zapisz / Odrzuć” po powrocie.

## 5. Zakończenie, przycinanie i zapis (zadania 21, 22; [WYM] 10.4)

- [ ] Ekran zakończenia: formularz z danymi jazdy (dystans, czas, chody), jeździec z ostatniego treningu, zablokowane pole konia i daty.
- [ ] Przycinanie suwakami (VoiceOver czyta wartość, podgląd po puszczeniu suwaka); zapomniane zakończenie i 10 min jazdy samochodem →
  „Przytnij” koniec usuwa fałszywy galop.
- [ ] „Anuluj”: zgoda „Tylko dodawanie” do galerii (zgoda i odmowa; przy odmowie pliki zostają w `ride-media/kept/` z komunikatem).
- [ ] Zapis jazdy z filmem 4K online → film czeka „Przygotowuję film…”, przygotowanie po zapisie.
- [ ] Szczegóły treningu: przycięcie, przeliczenie („Przelicz z obecnymi ustawieniami konia” — próg stępa Groma 8 km/h, [WYM] 10.5) i usunięcie
  nagrania (potwierdzenie, baner, „Cofnij” w trybie samodzielnym i offline); formularz treningu z nagraniem — zablokowane pola.
- [ ] Wygląd karty konia i szczegółów treningu na telefonie; wiersz treningu z ikoną trasy i dystansem.

## 6. Załączniki i filmy (zadania 9, 10; [WYM] 10.1)

- [ ] 2 zdjęcia i film z aparatu 4K → film 720p z miniaturą, 3 załączniki; czas i jakość przekodowania, rozmiar < 50 MB dla 2 min, film pionowy i poziomy.
- [ ] Przekodowanie przerwane (przejście do tła, zamknięcie aplikacji): film zostaje „Przygotowuję film…” i kończy się po następnym uruchomieniu;
  `BGProcessingTask` `pl.glapa.horsely.video` — czy system go w ogóle uruchamia.
- [ ] Zdjęcie z galerii z GPS i bez (selektor może pominąć położenie przy wyłączonej lokalizacji w selektorze); film z galerii z czasem i miejscem;
  „Wyślij oryginał” (film < 100 MB) w arkuszu po wskazaniu filmu.
- [ ] Wysyłka przez Wi‑Fi do lokalnego serwera 3.0; kafel filmu z miniaturą (z kolejki, z programu).

## 7. Mapa i GPX (zadania 23, 24; [WYM] 10.2, 10.8)

- [ ] Ślad na mapie satelitarnej po prawdziwej jeździe: zgodność z terenem, kolory chodów, przerwy na pauzach; przełącznik „Satelita / Teren / Mapa”.
- [ ] Dopasowanie kamery pod przełącznikiem i legendą (obrót, mały ekran); dotknięcie śladu (czas, prędkość, chód) i dotknięcie obok;
  dotknięcie pinezki otwiera zdjęcie/film.
- [ ] Przewijanie formularza zapisu jazdy palcem po małej mapie; mała mapa w nagrywaniu (odświeżanie co ok. 10 s — migotanie, bateria, dane).
- [ ] Tryb samolotowy: ślad widoczny na pustych kaflach; mapa nie pyta o lokalizację; płynność przy długiej jeździe z wieloma zmianami chodu.
- [ ] „Udostępnij trasę (GPX)”: arkusz po jednym dotknięciu, nagłówek, nazwa pliku z polskimi literami; Pliki, poczta (załącznik i temat), AirDrop —
  plik dociera w całości; rezygnacja z czynności zostawia arkusz; otwarcie w Google Earth.

## 8. Pogoda (zadanie 25)

- [ ] Prawdziwe pobranie po zapisie jazdy; pogoda w statystykach jazdy; zapis bez zasięgu, potem powrót sieci przy aplikacji otwartej i w pamięci.
- [ ] Odświeżenie w tle (`BGAppRefreshTask`) w trybie samodzielnym — system decyduje, kiedy.
- [ ] Otwarty ekran przycinania w chwili nadejścia pogody: trasa i suwaki zostają.
- [ ] Przełącznik „Pobieraj pogodę do jazd”: po wyłączeniu brak żądań, po włączeniu pobranie zaległej pogody.

## 9. Ustawienia jazd i profil konia (zadania 26, 27)

- [ ] Zapis ustawień domyślnych i profilu konia online i offline, wysyłka po odzyskaniu połączenia; zmiana profilu w programie widoczna w telefonie
  po odświeżeniu; start jazdy z progami konia.
- [ ] Konflikt ustawień i profilu: czytelność porównania, „Weź z programu”.
- [ ] Klawiatura dziesiętna (przecinek), chowanie klawiatury; duży tekst i VoiceOver na obu ekranach.

## 10. Raport „Analiza jazd” (zadanie 29; [WYM] 10.6)

- [ ] Mapa tras: kafle satelitarne, kadr na wszystkie trasy, czytelność koloru, przewijanie przez mapę.
- [ ] Raport z programu, po wyłączeniu programu raport z telefonu („z pamięci”), dopobieranie brakujących tras i przycisk przy > 30 brakujących.
- [ ] Eksport PDF (5 wykresów i uwagi) i CSV: udostępnienie, „Zapisz w plikach”, otwarcie w arkuszu; porównanie CSV z tym samym raportem na Androidzie.
- [ ] Rekord → trening → powrót (stan raportu zostaje); wzmianka „Z nagraniem” w obu raportach otwiera analizę z tym samym zakresem; arkusz filtrów.
- [ ] VoiceOver: ostrzeżenie, rekordy, wykresy, mapa; bardzo duży tekst (etykiety osi).

## 11. Synchronizacja, tryby i kopie (zadania 7, 30, 31; [WYM] 10.7, [ZAK] 10.1, 10.5)

- [ ] Lokalny serwer 3.0: jazda z iPhone'a widoczna z trasą na Androidzie ([ZAK] 10.5); jazda z Androida widoczna na iPhonie; dopobieranie tras po
  odświeżeniu i w tle; mapa / przycięcie nagrania zmienionego w programie bez sieci (trasa „niedostępna”).
- [ ] Serwer 2.x (stara wersja programu lokalnie): nagrania zostają w telefonie z „Czeka na aktualizację programu”, po aktualizacji do 3.0 się wysyłają.
- [ ] Przejście online → samodzielny i z powrotem: okno z dopiskiem „Zniknie też N jazd z trasą — to jedyna kopia trasy.”.
- [ ] Niezapisana jazda: okna „Nie można teraz zmienić trybu” i „Nie można teraz rozłączyć”, blokada odtworzenia kopii, komunikat w kreatorze parowania
  i przy wznowieniu przerwanej zmiany trybu; kolejność okien.
- [ ] Sprzątanie plików jazd przy starcie aplikacji (`ride-media/`, osierocone `Outbox/<id>`); `kept/` nietknięty.
- [ ] Kopia z iPhone'a (format 3) otwarta na prawdziwym Androidzie; porównanie CSV „Analizy jazd” na obu telefonach.

- [ ] Fala poprawek po końcowej recenzji: pasek jazdy NAG-01 zostaje u góry przy przewijaniu Pulpitu i Treningów (duży tytuł zwija się poprawnie); „Odrzuć” w pytaniu o niezakończoną jazdę (start aplikacji i ekran startu) z zgodą i bez zgody na galerię; „Wstecz” z ekranu zakończenia po błędzie; przycinanie — kolory chodów i płynność suwaka na długiej jeździe; zanik GPS (tunel) — ponowienie po ok. 1 s; edycja jeszcze niewysłanego treningu offline — brak „Cofnij” na pasku; „O aplikacji” — „Co nowego w wersji 3.0.0” z trzema punktami; push po nieudanym „Rozłącz” (czy sam się rejestruje po powrocie na pierwszy plan; tylko z lokalnym serwerem, nie 192.168.18.33); start aplikacji po przesunięciu w trakcie wstrzymanej jazdy — czy pojawia się „Zapisz / Odrzuć” (rozpoznanie startu przez użytkownika w `QuickActions`).

## 12. Powiadomienia i dostępność (przekrojowo)

- [ ] Ustawienia → Powiadomienia, gdy serwer wysyła powiadomienia, a telefon nie ma jeszcze zgody: „telefon nie ma jeszcze na nie zgody”
  i przycisk „Zezwól na powiadomienia” (zmiana z `a355b44`; migawki są nagrane w CI, ekran na telefonie nie).
- [ ] Tekst 200 % i VoiceOver na nowych ekranach: pasek jazdy, ekran nagrywania, zakończenie, szczegóły treningu (tabela chodów), mapa.

## 13. Przed wysyłką do TestFlight (właściciel)

- [ ] Etykiety „App Privacy” w App Store Connect zgodne z manifestem: dokładna lokalizacja i identyfikator urządzenia, funkcjonalność aplikacji,
  niepowiązane z tożsamością, bez śledzenia (SPECYFIKACJA_MOBILE_IOS.md 12.22).
- [ ] Przypomnienie: kompilacja TestFlight wygasa po 90 dniach — nowa najpóźniej po 80 dniach od wgrania.
