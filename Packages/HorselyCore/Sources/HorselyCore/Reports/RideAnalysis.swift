import Foundation

// Raport „Analiza jazd” liczony w telefonie (RAJ-04, RAJ-05; kontrakt serwera [K] 8) — port `report/RideAnalysis.kt` z Androida 3.0.2.
// Modele odpowiedzi mają pola w kolejności z kontraktu 8.2: kolejność ma znaczenie dla porównania z plikami wzorcowymi serwera
// (`golden/ride-analysis`), a nazwy pól to ten sam JSON co odpowiedź programu. Zasady liczenia: `RideAnalysisCalculator`.

/// Filtry raportu ([K] 8): każdy `nil` = bez filtra. `from` i `to` dotyczą `trainingDate`; `riderId` to kontakt jeźdźca z treningu
/// (jazdy bez jeźdźca przechodzą tylko bez tego filtra).
public struct RideAnalysisQuery: Hashable, Sendable {
    public var horseId: String?
    public var riderId: String?
    public var from: LocalDate?
    public var to: LocalDate?
    public var trainingTypeId: String?

    public init(horseId: String? = nil, riderId: String? = nil, from: LocalDate? = nil, to: LocalDate? = nil, trainingTypeId: String? = nil) {
        self.horseId = horseId
        self.riderId = riderId
        self.from = from
        self.to = to
        self.trainingTypeId = trainingTypeId
    }
}

/// Jazda (trening z nagraniem) jako wejście obliczeń: koń i jeździec z nazwami, rodzaj i data treningu oraz samo nagranie. Obliczenia
/// nie czytają punktów trasy — tylko podsumowanie z `recording`; punkty jazdy liczą się od nowa z bieżących parametrów konia ([K] 8.1 p. 2).
public struct RideInput: Hashable, Sendable {
    public var trainingId: String
    public var recordingId: String
    public var horseId: String
    public var horseName: String
    public var riderContactId: String?
    public var riderName: String?
    public var trainingTypeId: String
    public var trainingDate: LocalDate
    public var recording: Recording

    public init(
        trainingId: String, recordingId: String, horseId: String, horseName: String, riderContactId: String?, riderName: String?,
        trainingTypeId: String, trainingDate: LocalDate, recording: Recording
    ) {
        self.trainingId = trainingId
        self.recordingId = recordingId
        self.horseId = horseId
        self.horseName = horseName
        self.riderContactId = riderContactId
        self.riderName = riderName
        self.trainingTypeId = trainingTypeId
        self.trainingDate = trainingDate
        self.recording = recording
    }
}

/// Odpowiedź raportu „Analiza jazd” ([K] 8.2): jazdy filtra, miesiące, obciążenie koni, kondycja, odpoczynek, jeźdźcy, rekordy, trasy
/// i pogoda.
public struct RideAnalysisReport: Codable, Hashable, Sendable {
    public let rideCount: Int
    public let distanceMeters: Int
    public let totalSeconds: Int
    public let months: [RideMonthTotals]
    public let load: [RideHorseLoad]
    public let condition: [RideCondition]
    public let rest: [RideRest]
    public let riders: [RideRiderTotals]
    public let records: RideRecords
    public let routes: [RideRoute]
    public let weather: [RideWeather]
}

/// Sumy jazd jednego miesiąca `trainingDate` (`yyyy-MM`); brak przewyższenia liczy się jako 0.
public struct RideMonthTotals: Codable, Hashable, Sendable {
    public let month: String
    public let rideCount: Int
    public let distanceMeters: Int
    public let totalSeconds: Int
    public let elevationGainM: Int
    public let walkSeconds: Int
    public let trotSeconds: Int
    public let canterSeconds: Int
    public let stoppedSeconds: Int
    public let walkMeters: Int
    public let trotMeters: Int
    public let canterMeters: Int
}

/// Obciążenie jednego konia: parametry, które obowiązują teraz, punkty tygodni i ostrzeżenia.
public struct RideHorseLoad: Codable, Hashable, Sendable {
    public let horseId: String
    public let horseName: String
    public let parameters: RideLoadParameters
    public let weeks: [RideWeek]
    public let warnings: [RideWarning]
}

/// Parametry obciążenia konia tak, jak obowiązują teraz; `ownFields` — pola profilu ustawione przez konia, w kolejności profilu.
public struct RideLoadParameters: Codable, Hashable, Sendable {
    public let weightWalk: Decimal
    public let weightTrot: Decimal
    public let weightCanter: Decimal
    public let climbPer10m: Decimal
    public let warnPercent: Int
    public let heavyRidePoints: Int
    public let ownFields: [String]
}

/// Punkty jazd tygodnia od poniedziałku (`weekStart`).
public struct RideWeek: Codable, Hashable, Sendable {
    public let weekStart: LocalDate
    public let points: Decimal
}

/// Obciążenie 7 dni do `date` przekracza średnią tygodniową z 28 poprzednich dni o więcej niż dozwolone; wartości z jednym miejscem
/// (HALF_UP).
public struct RideWarning: Codable, Hashable, Sendable {
    public let date: LocalDate
    public let last7DaysPoints: Decimal
    public let weeklyAverage28Days: Decimal
    public let limit: Decimal
}

/// Średnie prędkości i rytm miesiąca, ważone sekundami chodu; `nil` bez danych.
public struct RideCondition: Codable, Hashable, Sendable {
    public let month: String
    public let trotAvgSpeedKmh: Decimal?
    public let trotAvgCadence: Decimal?
    public let canterAvgSpeedKmh: Decimal?
    public let canterAvgCadence: Decimal?
}

/// Odpoczynek konia do `min(to, dziś)`.
public struct RideRest: Codable, Hashable, Sendable {
    public let horseId: String
    public let horseName: String
    public let lastHeavyRideDate: LocalDate?
    public let daysSinceLastHeavyRide: Int?
    public let daysWithoutRide: Int
}

/// Jazdy jednego jeźdźca; `riderContactId` `nil` = jazdy bez jeźdźca (`noRiderName`).
public struct RideRiderTotals: Codable, Hashable, Sendable {
    /// Pozycja „jeździec bez przypisanego jeźdźca” w raporcie ([K] 8.1 p. 10; klucz `report.ride.noRider` serwera).
    public static let noRiderName = "Bez jeźdźca"

    public let riderContactId: String?
    public let riderName: String
    public let rideCount: Int
    public let distanceMeters: Int
    public let totalSeconds: Int
    public let walkSeconds: Int
    public let trotSeconds: Int
    public let canterSeconds: Int
}

/// Najlepsze jazdy; każda `nil`, gdy żadna jazda nie ma wartości powyżej 0.
public struct RideRecords: Codable, Hashable, Sendable {
    public let longestDistance: RideRecord?
    public let longestDuration: RideRecord?
    public let longestCanter: RideRecord?
    public let maxSpeed: RideRecord?
}

/// Jeden rekord: jazda i jej wartość (metry, sekundy albo km/h — dwa miejsca).
public struct RideRecord: Codable, Hashable, Sendable {
    public let trainingId: String
    public let recordingId: String
    public let trainingDate: LocalDate
    public let horseId: String
    public let value: Decimal
}

/// Nagranie, którego trasę telefon może pokazać na mapie.
public struct RideRoute: Codable, Hashable, Sendable {
    public let recordingId: String
    public let trainingId: String
    public let version: Int
}

/// Jazdy przedziału temperatury (`<5`, `5-15`, `15-25`, `>25`).
public struct RideWeather: Codable, Hashable, Sendable {
    public let band: String
    public let rideCount: Int
    public let avgLoadPoints: Decimal
    public let avgMovingSpeedKmh: Decimal?
}
