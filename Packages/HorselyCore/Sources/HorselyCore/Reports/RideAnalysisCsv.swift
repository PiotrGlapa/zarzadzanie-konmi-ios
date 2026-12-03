import Foundation

/// CSV raportu „Analiza jazd” ([K] 8.3). Szkielet — zapis w następnym kroku (faza czerwona testów wzorcowych).
public enum RideAnalysisCsv {
    public static func table(_ report: RideAnalysisReport) -> TabularReport {
        TabularReport(title: "", columns: [], rows: [])
    }

    public static func write(_ report: RideAnalysisReport) -> Data {
        Data()
    }
}
