import Foundation

/// Raport „Analiza jazd” z jazd w telefonie (RAJ-04, RAJ-05). Szkielet — obliczenia w następnym kroku (faza czerwona testów wzorcowych).
public enum RideAnalysisCalculator {
    public static func compute(
        rides: [RideInput], defaults: RideDefaults, profiles: [String: RideProfile], query: RideAnalysisQuery, today: LocalDate
    ) -> RideAnalysisReport {
        RideAnalysisReport(
            rideCount: 0, distanceMeters: 0, totalSeconds: 0, months: [], load: [], condition: [], rest: [], riders: [],
            records: RideRecords(longestDistance: nil, longestDuration: nil, longestCanter: nil, maxSpeed: nil), routes: [], weather: []
        )
    }
}
