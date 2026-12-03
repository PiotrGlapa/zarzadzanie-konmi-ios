import Foundation
import HorselyCore
import Testing
@testable import HorselyKit

/// Plik GPX do udostępnienia (Task 24 = Android 3.0.2 `GpxShareTest.kt`, część plików): nazwa i treść, katalog eksportu, brak resztek
/// po nieudanym zapisie i sprzątanie przy starcie. Sam dokument GPX: `GpxWriterTests` w HorselyCore.
struct GpxExporterTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("horsely-gpx-\(UUID().uuidString)", isDirectory: true)
    private let info = RideGpxInfo(horse: "Grom", trainingType: "Teren", date: LocalDate(year: 2026, month: 11, day: 12)!)
    private let start: Int64 = 1_794_477_600_000

    private func track(points: Int = 2) -> Track {
        Track(
            startedAtMillis: start,
            points: (0 ..< points).map {
                TrackPoint(tMillis: start + Int64($0) * 1000, lat: 52, lon: 21, altM: nil, speedMs: nil, hAccM: nil, cadence: nil, intensity: nil)
            },
            pauses: []
        )
    }

    private var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] }

    @Test func writesTheGpxUnderTheAndroidName() async throws {
        defer { ExportDirectory.clear(root) }
        let exporter = GpxExporter(directory: root)

        let file = try await exporter.prepare(info, track: track(), segments: [])

        #expect(file.lastPathComponent == "Grom_2026-11-12_Teren.gpx")
        #expect(files == ["Grom_2026-11-12_Teren.gpx"])
        #expect(try Data(contentsOf: file) == GpxWriter.write(track: track(), segments: [], name: "Grom · Teren · 2026-11-12"))

        exporter.discard(file)
        #expect(files.isEmpty, "po udostępnieniu plik tymczasowy znika")
    }

    @Test func trackNameSkipsBlankParts() {
        #expect(info.trackName == "Grom · Teren · 2026-11-12")
        #expect(RideGpxInfo(horse: "  ", trainingType: "", date: info.date).trackName == "2026-11-12")
    }

    @Test func aRefusedRouteLeavesNoFile() async throws {
        defer { ExportDirectory.clear(root) }
        let exporter = GpxExporter(directory: root)
        // Starszy plik o tej samej nazwie też nie zostaje — nie zostałby udostępniony jako nowy.
        _ = try await exporter.prepare(info, track: track(), segments: [])

        await #expect(throws: GpxError.self) { try await exporter.prepare(info, track: track(points: 0), segments: []) }

        #expect(files.isEmpty)
    }

    @Test func aFailedWriteIsReportedAndLeavesNothing() async throws {
        defer { ExportDirectory.clear(root) }
        // Zamiast katalogu leży zwykły plik — zapis nie ma gdzie powstać.
        try Data("x".utf8).write(to: root)
        let exporter = GpxExporter(directory: root)

        await #expect(throws: (any Error).self) { try await exporter.prepare(info, track: track(), segments: []) }

        #expect(try Data(contentsOf: root) == Data("x".utf8))
    }

    @Test func startupCleanupRemovesLeftovers() async throws {
        _ = try await GpxExporter(directory: root).prepare(info, track: track(), segments: [])

        ExportDirectory.clear(root)
        ExportDirectory.clear(root)

        #expect(!FileManager.default.fileExists(atPath: root.path))
        #expect(GpxExporter().directory == ExportDirectory.url)
    }
}
