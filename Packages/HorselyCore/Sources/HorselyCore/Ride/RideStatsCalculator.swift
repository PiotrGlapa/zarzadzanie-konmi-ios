// Statystyki jazdy i rozpoznanie chodów, algorytm wersja 1 — faza czerwona: same typy i zaślepka obliczeń.

import Foundation

/// Pasma rytmu (kroków na minutę) korygujące chód w pobliżu progu kłusa (decyzja A8).
public enum GaitBands {
    public static let trot: ClosedRange<Double> = 130.0 ... 170.0
    public static let canter: ClosedRange<Double> = 85.0 ... 125.0
    public static let nearTrotKmh = 3.0
}

/// Wynik `RideStatsCalculator.compute`.
public struct RideStats: Hashable, Sendable {
    public var totalSeconds: Int
    public var movingSeconds: Int
    public var stoppedSeconds: Int
    public var pausedSeconds: Int
    public var distanceMeters: Int
    public var avgMovingSpeedKmh: Decimal?
    public var maxSpeedKmh: Decimal?
    public var elevationGainM: Int?
    public var elevationLossM: Int?
    public var minAltitudeM: Int?
    public var maxAltitudeM: Int?
    public var walkSeconds: Int
    public var walkMeters: Int
    public var trotSeconds: Int
    public var trotMeters: Int
    public var canterSeconds: Int
    public var canterMeters: Int
    public var walkAvgSpeedKmh: Decimal?
    public var trotAvgSpeedKmh: Decimal?
    public var canterAvgSpeedKmh: Decimal?
    public var walkAvgCadence: Decimal?
    public var trotAvgCadence: Decimal?
    public var canterAvgCadence: Decimal?
    public var canterCount: Int
    public var longestCanterSeconds: Int
    public var longestCanterMeters: Int
    public var loadPoints: Decimal
    public var accelerometerUsed: Bool
    public var segments: [GaitSegment]
}

public enum RideStatsCalculator {
    public static let algorithmVersion = 1

    public static func compute(track: Track, endedAtMillis: Int64, params: EffectiveRideParameters) -> RideStats {
        RideStats(
            totalSeconds: 0, movingSeconds: 0, stoppedSeconds: 0, pausedSeconds: 0, distanceMeters: 0, avgMovingSpeedKmh: nil,
            maxSpeedKmh: nil, elevationGainM: nil, elevationLossM: nil, minAltitudeM: nil, maxAltitudeM: nil, walkSeconds: 0,
            walkMeters: 0, trotSeconds: 0, trotMeters: 0, canterSeconds: 0, canterMeters: 0, walkAvgSpeedKmh: nil,
            trotAvgSpeedKmh: nil, canterAvgSpeedKmh: nil, walkAvgCadence: nil, trotAvgCadence: nil, canterAvgCadence: nil,
            canterCount: 0, longestCanterSeconds: 0, longestCanterMeters: 0, loadPoints: Decimal(0), accelerometerUsed: false,
            segments: []
        )
    }

    static func limitSegments(_ gaits: [Gait], maxSegments: Int) -> [Gait] {
        gaits
    }
}
