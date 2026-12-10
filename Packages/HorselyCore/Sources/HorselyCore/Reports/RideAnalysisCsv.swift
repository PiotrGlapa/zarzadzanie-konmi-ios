import Foundation

/// CSV raportu „Analiza jazd” ([K] 8.3) — port `report/RideAnalysisCsv.kt` z Androida 3.0.2: tylko sekcja „Miesiące” (decyzja D13),
/// bajt w bajt jak odpowiedź serwera — UTF‑8 z BOM, `;`, `\r\n`, przecinek dziesiętny (zapis przez `CsvReportWriter`). Dystans w km
/// z jednym miejscem, czasy w całych minutach (pół minuty w górę).
public enum RideAnalysisCsv {
    /// Tabela sekcji „Miesiące”; te same wiersze trafiają do pliku CSV (i do PDF).
    public static func table(_ report: RideAnalysisReport) -> TabularReport {
        TabularReport(
            title: ReportTexts.rideAnalysisTitle,
            columns: [
                ReportColumn("Miesiąc"),
                ReportColumn("Jazdy", .integer),
                ReportColumn("Dystans (km)", .decimal1),
                ReportColumn("Czas (min)", .minutes),
                ReportColumn("Przewyższenie (m)", .integer),
                ReportColumn("Stęp (min)", .minutes),
                ReportColumn("Kłus (min)", .minutes),
                ReportColumn("Galop (min)", .minutes),
            ],
            rows: report.months.map { month -> [ReportValue?] in
                [
                    .text(month.month),
                    .integer(month.rideCount),
                    // Dokładne kilometry — zaokrągla dopiero zapis kolumny (nie do groszy po drodze).
                    .number(Money(Decimal(month.distanceMeters) / 1000)),
                    .integer(minutes(month.totalSeconds)),
                    .integer(month.elevationGainM),
                    .integer(minutes(month.walkSeconds)),
                    .integer(minutes(month.trotSeconds)),
                    .integer(minutes(month.canterSeconds)),
                ]
            }
        )
    }

    /// Plik CSV raportu.
    public static func write(_ report: RideAnalysisReport) -> Data {
        CsvReportWriter.write(table(report))
    }

    /// Całe minuty, pół minuty w górę (HALF_UP) — jak serwer.
    private static func minutes(_ seconds: Int) -> Int {
        NSDecimalNumber(decimal: HalfUp.round(Decimal(seconds) / 60, scale: 0)).intValue
    }
}
