import Foundation

/// Raport „Analiza jazd” z jazd w telefonie (RAJ-04, RAJ-05, decyzja A12) — port `rules/RideAnalysisCalculator.kt` z Androida 3.0.2:
/// czysta funkcja, która odwzorowuje serwer (`RideAnalysisService`, `RideLoad`) i reguły [K] 8.1 p. 1–12 wraz z rozstrzygnięciami
/// z `golden/ride-analysis/README.md` — te same pliki wzorcowe sprawdzają serwer, Androida i iOS.
///
/// Punkty jazdy liczą się od nowa z **bieżących** parametrów konia (`RideParameters.resolve`), nie z zapisanych w nagraniu `loadPoints`
/// i `loadParamsUsed`. Okno obciążenia sięga 34 dni przed `from`; filtry konia, jeźdźca i rodzaju treningu dotyczą także jazd okna.
/// Liczby tylko w `Decimal`, zaokrąglenia HALF_UP „od zera” (`HalfUp`) ze skalą jak w odpowiedzi serwera.
public enum RideAnalysisCalculator {
    /// Dni okna ostatniego tygodnia przed dniem oceny: `[D−6, D]`.
    private static let lastDays = 6

    /// Pierwszy dzień okna średniej tygodniowej liczony wstecz od dnia oceny: `[D−34, D−7]` ([K] 8.1 p. 4).
    static let baselineFirst = 34

    /// Ostatni dzień okna średniej tygodniowej liczony wstecz od dnia oceny.
    private static let baselineLast = 7

    /// Jazda z punktami policzonymi z bieżących parametrów jej konia.
    private struct Ride {
        let input: RideInput
        let points: Decimal
        var date: LocalDate { input.trainingDate }
        var recording: Recording { input.recording }
    }

    /// - Parameters:
    ///   - rides: wszystkie jazdy do rozważenia (filtr `query` stosuje się tu).
    ///   - profiles: własne parametry koni po `horseId`; koń bez wpisu dziedziczy wszystko z `defaults`.
    ///   - today: „dziś” w strefie stajni — koniec okresu odpoczynku to `min(to, today)`.
    public static func compute(
        rides: [RideInput], defaults: RideDefaults, profiles: [String: RideProfile], query: RideAnalysisQuery, today: LocalDate
    ) -> RideAnalysisReport {
        let from = query.from
        let to = query.to
        let loadFrom = from?.adding(days: -baselineFirst)
        let candidates = rides.filter { ride in
            if let horseId = query.horseId, ride.horseId != horseId { return false }
            if let riderId = query.riderId, ride.riderContactId != riderId { return false }
            if let typeId = query.trainingTypeId, ride.trainingTypeId != typeId { return false }
            if let loadFrom, ride.trainingDate < loadFrom { return false }
            if let to, ride.trainingDate > to { return false }
            return true
        }

        var parameters: [String: EffectiveRideParameters] = [:]
        func parametersOf(_ horseId: String) -> EffectiveRideParameters {
            if let known = parameters[horseId] { return known }
            let resolved = RideParameters.resolve(defaults, profiles[horseId])
            parameters[horseId] = resolved
            return resolved
        }
        let loaded = candidates
            .map { input in
                Ride(input: input, points: RideParameters.loadPoints(
                    walkSeconds: input.recording.walkSeconds, trotSeconds: input.recording.trotSeconds,
                    canterSeconds: input.recording.canterSeconds, elevationGainM: input.recording.elevationGainM,
                    load: parametersOf(input.horseId).load
                ))
            }
            // Kolejność jazd: `trainingDate`, potem `id` treningu jako tekst małymi literami (ta sama na każdej platformie).
            .stableSorted { a, b in
                a.date != b.date ? a.date < b.date : precedes(a.input.trainingId.lowercased(), b.input.trainingId.lowercased())
            }
        let inPeriod = loaded.filter { ride in from.map { ride.date >= $0 } ?? true }

        var horseNames: [String: String] = [:]
        for ride in inPeriod where horseNames[ride.input.horseId] == nil { horseNames[ride.input.horseId] = ride.input.horseName }
        let horseOrder = horseNames.sorted { a, b in
            switch PolishNames.compare(a.value, b.value) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return precedes(a.key, b.key)
            }
        }
        let restEnd = to.map { min($0, today) } ?? today

        var load: [RideHorseLoad] = []
        var rest: [RideRest] = []
        for (horseId, name) in horseOrder {
            let horseParameters = parametersOf(horseId)
            let ofHorseInPeriod = inPeriod.filter { $0.input.horseId == horseId }
            load.append(horseLoad(horseId, name, horseParameters, loaded.filter { $0.input.horseId == horseId }, ofHorseInPeriod))
            rest.append(horseRest(horseId, name, horseParameters, ofHorseInPeriod, from, restEnd))
        }

        return RideAnalysisReport(
            rideCount: inPeriod.count,
            distanceMeters: total(inPeriod) { $0.distanceMeters },
            totalSeconds: total(inPeriod) { $0.totalSeconds },
            months: months(inPeriod),
            load: load,
            condition: condition(inPeriod),
            rest: rest,
            riders: riders(inPeriod),
            records: records(inPeriod),
            routes: inPeriod.map { RideRoute(recordingId: $0.input.recordingId, trainingId: $0.input.trainingId, version: $0.recording.version) },
            weather: weather(inPeriod)
        )
    }

    /// Porównanie tekstów po jednostkach UTF-16 (`String.compareTo` w Androidzie i serwerze) — dla identyfikatorów.
    private static func precedes(_ a: String, _ b: String) -> Bool {
        a.utf16.lexicographicallyPrecedes(b.utf16)
    }

    private static func total(_ rides: [Ride], _ value: (Recording) -> Int) -> Int {
        rides.reduce(0) { $0 + value($1.recording) }
    }

    // MARK: Miesiące i kondycja

    /// Jazdy pogrupowane po miesiącu `trainingDate` (`yyyy-MM`), miesiące rosnąco; jazdy w miesiącu zachowują kolejność.
    private static func byMonth(_ rides: [Ride]) -> [(month: String, rides: [Ride])] {
        let grouped = Dictionary(grouping: rides) { String(format: "%04d-%02d", $0.date.year, $0.date.month) }
        return grouped.keys.sorted().map { (month: $0, rides: grouped[$0] ?? []) }
    }

    private static func months(_ rides: [Ride]) -> [RideMonthTotals] {
        byMonth(rides).map { month, ofMonth in
            RideMonthTotals(
                month: month,
                rideCount: ofMonth.count,
                distanceMeters: total(ofMonth) { $0.distanceMeters },
                totalSeconds: total(ofMonth) { $0.totalSeconds },
                elevationGainM: total(ofMonth) { $0.elevationGainM ?? 0 },
                walkSeconds: total(ofMonth) { $0.walkSeconds },
                trotSeconds: total(ofMonth) { $0.trotSeconds },
                canterSeconds: total(ofMonth) { $0.canterSeconds },
                stoppedSeconds: total(ofMonth) { $0.stoppedSeconds },
                walkMeters: total(ofMonth) { $0.walkMeters },
                trotMeters: total(ofMonth) { $0.trotMeters },
                canterMeters: total(ofMonth) { $0.canterMeters }
            )
        }
    }

    private static func condition(_ rides: [Ride]) -> [RideCondition] {
        byMonth(rides).map { month, ofMonth in
            RideCondition(
                month: month,
                trotAvgSpeedKmh: weighted(ofMonth, { $0.trotAvgSpeedKmh }, { $0.trotSeconds }),
                trotAvgCadence: weighted(ofMonth, { $0.trotAvgCadence }, { $0.trotSeconds }),
                canterAvgSpeedKmh: weighted(ofMonth, { $0.canterAvgSpeedKmh }, { $0.canterSeconds }),
                canterAvgCadence: weighted(ofMonth, { $0.canterAvgCadence }, { $0.canterSeconds })
            )
        }
    }

    /// Średnia z jazd, które mają wartość, ważona sekundami chodu; dwa miejsca HALF_UP; `nil` bez danych (suma wag 0).
    private static func weighted(_ rides: [Ride], _ value: (Recording) -> Decimal?, _ weight: (Recording) -> Int) -> Decimal? {
        var sum = Decimal.zero
        var weights = 0
        for ride in rides {
            guard let own = value(ride.recording) else { continue }
            sum += own * Decimal(weight(ride.recording))
            weights += weight(ride.recording)
        }
        return weights == 0 ? nil : HalfUp.setScale(sum / Decimal(weights), scale: 2)
    }

    // MARK: Obciążenie i odpoczynek

    private static func horseLoad(
        _ horseId: String, _ name: String, _ parameters: EffectiveRideParameters, _ window: [Ride], _ inPeriod: [Ride]
    ) -> RideHorseLoad {
        var weeks: [LocalDate: Decimal] = [:]
        for ride in inPeriod { weeks[ride.date.weekStart, default: .zero] += ride.points }
        return RideHorseLoad(
            horseId: horseId,
            horseName: name,
            parameters: RideLoadParameters(
                weightWalk: parameters.load.weightWalk,
                weightTrot: parameters.load.weightTrot,
                weightCanter: parameters.load.weightCanter,
                climbPer10m: parameters.load.climbPer10m,
                warnPercent: parameters.warnPercent,
                heavyRidePoints: parameters.heavyRidePoints,
                ownFields: parameters.ownFields
            ),
            weeks: weeks.keys.sorted().map { RideWeek(weekStart: $0, points: tenth(weeks[$0] ?? .zero)) },
            warnings: warnings(window, Set(inPeriod.map(\.date)).sorted(), parameters.warnPercent)
        )
    }

    private static func sumPoints(_ rides: [Ride], _ first: LocalDate, _ last: LocalDate) -> Decimal {
        rides.reduce(Decimal.zero) { sum, ride in ride.date >= first && ride.date <= last ? sum + ride.points : sum }
    }

    /// Ostrzeżenia konia, najwyżej jedno na dzień: w dniu `D` punkty z `[D−6, D]` ponad średnią tygodniową z `[D−34, D−7]` (suma / 4)
    /// razy `1 + próg/100`, gdy ta średnia jest dodatnia. Porównanie na dokładnych wartościach (`last7·400 > suma·(100 + próg)`, bez
    /// zaokrągleń); w odpowiedzi trzy wartości zaokrąglone do 0,1 HALF_UP.
    private static func warnings(_ window: [Ride], _ days: [LocalDate], _ warnPercent: Int) -> [RideWarning] {
        let factor = Decimal(100 + warnPercent)
        return days.compactMap { day -> RideWarning? in
            let last7 = sumPoints(window, day.adding(days: -lastDays), day)
            let baselineSum = sumPoints(window, day.adding(days: -baselineFirst), day.adding(days: -baselineLast))
            guard baselineSum > 0, last7 * 400 > baselineSum * factor else { return nil }
            let baseline = baselineSum / 4
            let limit = baseline * factor / 100
            return RideWarning(date: day, last7DaysPoints: tenth(last7), weeklyAverage28Days: tenth(baseline), limit: tenth(limit))
        }
    }

    private static func tenth(_ value: Decimal) -> Decimal { HalfUp.setScale(value, scale: 1) }

    /// Odpoczynek konia do `end` (`min(to, dziś)`): ostatnia ciężka jazda (`punkty ≥ próg konia`) i dni bez jazdy
    /// w `[from ?? pierwsza jazda konia w zakresie, end]`; jazdy późniejsze niż `end` się nie liczą.
    private static func horseRest(
        _ horseId: String, _ name: String, _ parameters: EffectiveRideParameters, _ inPeriod: [Ride], _ from: LocalDate?, _ end: LocalDate
    ) -> RideRest {
        let heavy = Decimal(parameters.heavyRidePoints)
        let counted = inPeriod.filter { $0.date <= end }
        let lastHeavy = counted.filter { $0.points >= heavy }.map(\.date).max()
        var withoutRide = 0
        if let start = from ?? inPeriod.first?.date, start <= end {
            let withRide = Set(counted.map(\.date).filter { $0 >= start }).count
            withoutRide = end.days(since: start) + 1 - withRide
        }
        return RideRest(
            horseId: horseId,
            horseName: name,
            lastHeavyRideDate: lastHeavy,
            daysSinceLastHeavyRide: lastHeavy.map { end.days(since: $0) },
            daysWithoutRide: withoutRide
        )
    }

    // MARK: Jeźdźcy, rekordy, pogoda

    private static func riders(_ rides: [Ride]) -> [RideRiderTotals] {
        var order: [String] = []
        var byRider: [String: [Ride]] = [:]
        var withoutRider: [Ride] = []
        for ride in rides {
            guard let rider = ride.input.riderContactId else {
                withoutRider.append(ride)
                continue
            }
            if byRider[rider] == nil { order.append(rider) }
            byRider[rider, default: []].append(ride)
        }
        var totals = order.map { rider in riderTotals(rider, byRider[rider]?.first?.input.riderName ?? "", byRider[rider] ?? []) }
        if !withoutRider.isEmpty { totals.append(riderTotals(nil, RideRiderTotals.noRiderName, withoutRider)) }
        // Dystans malejąco, potem nazwa w polskiej kolejności, potem identyfikator.
        return totals.stableSorted { a, b in
            if a.distanceMeters != b.distanceMeters { return a.distanceMeters > b.distanceMeters }
            switch PolishNames.compare(a.riderName, b.riderName) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return precedes(a.riderContactId ?? "", b.riderContactId ?? "")
            }
        }
    }

    private static func riderTotals(_ rider: String?, _ name: String, _ rides: [Ride]) -> RideRiderTotals {
        RideRiderTotals(
            riderContactId: rider,
            riderName: name,
            rideCount: rides.count,
            distanceMeters: total(rides) { $0.distanceMeters },
            totalSeconds: total(rides) { $0.totalSeconds },
            walkSeconds: total(rides) { $0.walkSeconds },
            trotSeconds: total(rides) { $0.trotSeconds },
            canterSeconds: total(rides) { $0.canterSeconds }
        )
    }

    private static func records(_ rides: [Ride]) -> RideRecords {
        RideRecords(
            longestDistance: best(rides) { Decimal($0.distanceMeters) },
            longestDuration: best(rides) { Decimal($0.totalSeconds) },
            longestCanter: best(rides) { Decimal($0.longestCanterSeconds) },
            // Serwer trzyma prędkość z dwoma miejscami (kolumna liczbowa) — odpowiedź też.
            maxSpeed: best(rides) { recording in recording.maxSpeedKmh.map { HalfUp.setScale($0, scale: 2) } }
        )
    }

    /// Jazda z największą wartością powyżej 0; remis zostaje przy wcześniejszej (jazdy są w kolejności: data, `id` treningu).
    private static func best(_ rides: [Ride], _ value: (Recording) -> Decimal?) -> RideRecord? {
        var winner: (ride: Ride, value: Decimal)?
        for ride in rides {
            guard let own = value(ride.recording), own > 0 else { continue }
            if let current = winner, own <= current.value { continue }
            winner = (ride, own)
        }
        return winner.map { found in
            RideRecord(
                trainingId: found.ride.input.trainingId, recordingId: found.ride.input.recordingId, trainingDate: found.ride.date,
                horseId: found.ride.input.horseId, value: found.value
            )
        }
    }

    private static let bands = ["<5", "5-15", "15-25", ">25"]

    private static func band(_ temperatureC: Decimal) -> String {
        if temperatureC < 5 { return bands[0] }
        if temperatureC < 15 { return bands[1] }
        if temperatureC < 25 { return bands[2] }
        return bands[3]
    }

    /// Tylko jazdy z pobraną pogodą i temperaturą; puste przedziały pominięte; średnie: punkty 1 miejsce, prędkość 2 miejsca
    /// (HALF_UP), `nil` bez prędkości.
    private static func weather(_ rides: [Ride]) -> [RideWeather] {
        var byBand: [String: [Ride]] = [:]
        for ride in rides where ride.recording.weatherStatus == .fetched {
            if let temperature = ride.recording.weatherTempC { byBand[band(temperature), default: []].append(ride) }
        }
        return bands.compactMap { band -> RideWeather? in
            guard let ofBand = byBand[band] else { return nil }
            let points = ofBand.reduce(Decimal.zero) { $0 + $1.points }
            let speeds = ofBand.compactMap(\.recording.avgMovingSpeedKmh)
            return RideWeather(
                band: band,
                rideCount: ofBand.count,
                avgLoadPoints: tenth(points / Decimal(ofBand.count)),
                avgMovingSpeedKmh: speeds.isEmpty ? nil : HalfUp.setScale(speeds.reduce(Decimal.zero, +) / Decimal(speeds.count), scale: 2)
            )
        }
    }
}
