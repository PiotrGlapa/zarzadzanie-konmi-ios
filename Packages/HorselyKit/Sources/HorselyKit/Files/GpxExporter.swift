// Pliki eksportu do udostępnienia i plik GPX trasy (MAP-06; Android 3.0.2 `ExportFiles.kt` i `GpxExporter.kt`). Kopie robocze leżą
// w jednym katalogu w `tmp`; plik GPX (zawiera współrzędne) powstaje tylko na żądanie użytkownika, znika po zamknięciu arkusza
// „Udostępnij”, a resztki sprząta start aplikacji. Nic stąd nie trafia do dziennika.

import Foundation
import HorselyCore

/// Katalog kopii roboczych eksportu (raporty CSV/PDF i trasy GPX) — odpowiednik Androidowego `cacheDir/exports/`.
public enum ExportDirectory {
    public static var url: URL { FileManager.default.temporaryDirectory.appendingPathComponent("horsely-export", isDirectory: true) }

    /// Usuwa kopie robocze (przy starcie aplikacji); brak katalogu nie jest błędem.
    public static func clear(_ directory: URL = url) {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Opis treningu potrzebny do pliku GPX: nazwa konia i rodzaju treningu (gdy telefon ich nie zna — identyfikator, jak Android) i data
/// treningu.
public struct RideGpxInfo: Sendable, Hashable {
    public var horse: String
    public var trainingType: String
    public var date: LocalDate

    public init(horse: String, trainingType: String, date: LocalDate) {
        self.horse = horse
        self.trainingType = trainingType
        self.date = date
    }

    /// `Grom_2026-11-12_Teren.gpx`.
    public var fileName: String { GpxWriter.fileName(horseName: horse, date: date, trainingType: trainingType) }

    /// Nazwa ścieżki w pliku (`<trk><name>`): „Grom · Teren · 2026-11-12”; puste części pomijane.
    public var trackName: String {
        [horse, trainingType, date.description].filter { part in part.contains { !$0.isWhitespace } }.joined(separator: " · ")
    }
}

/// Zapis pliku GPX w katalogu eksportu, poza głównym wątkiem.
public struct GpxExporter: Sendable {
    public let directory: URL

    public init(directory: URL = ExportDirectory.url) {
        self.directory = directory
    }

    /// Zapisuje trasę jako `info.fileName` i zwraca plik. Gdy zapis się nie uda, w katalogu nie zostaje niedokończony ani stary plik
    /// o tej nazwie, a błąd idzie dalej.
    public func prepare(_ info: RideGpxInfo, track: Track, segments: [GaitSegment]) async throws -> URL {
        let file = directory.appendingPathComponent(info.fileName, isDirectory: false)
        do {
            let data = try GpxWriter.write(track: track, segments: segments, name: info.trackName)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            discard(file)
            throw error
        }
        return file
    }

    /// Usuwa plik po zamknięciu arkusza „Udostępnij”.
    public func discard(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
    }
}
