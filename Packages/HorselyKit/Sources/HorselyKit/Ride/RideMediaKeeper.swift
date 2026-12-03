import Foundation
import HorselyCore

// „Anuluj” na ekranie zakończenia jazdy (Task 21, NAG-22): zdjęcia i filmy zrobione w czasie jazdy nie giną razem z trasą — trafiają do
// galerii telefonu (Android: kopia w `MediaStore`, folder „Zarzadzanie konmi”). Na iOS zapis do galerii wymaga zgody „Tylko dodawanie”
// (`PHPhotoLibrary` z poziomem `.addOnly`, `NSPhotoLibraryAddUsageDescription`); bez zgody albo po błędzie plik zostaje w aplikacji
// w `ride-media/kept/`, a ekran pokazuje „Nie udało się zachować N zdjęć lub filmów w galerii — pliki zostały w aplikacji.”.

/// Galeria telefonu dla plików z jazdy. `true` — plik zapisany w galerii (wtedy aplikacja może usunąć swoją kopię).
public protocol RideGallery: Sendable {
    func save(file: URL, contentType: String) async -> Bool
}

/// Zachowanie plików odrzucanej jazdy: najpierw galeria, a gdy się nie da — katalog `kept` w katalogu plików jazd.
public struct RideMediaKeeper: Sendable {
    /// Podkatalog plików zachowanych w aplikacji (poza zasięgiem adresów sesji `ride-media/<nazwa>` i sprzątania po odrzuceniu).
    public static let keptDirectoryName = "kept"

    private let gallery: any RideGallery
    private let mediaURL: @Sendable (String) -> URL?
    private let keptDirectory: URL
    private let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - mediaURL: plik wskazany adresem z sesji (`nil` dla adresu obcego)
    ///   - keptDirectory: katalog plików zachowanych w aplikacji (`ride-media/kept/`)
    ///   - log: dziennik diagnostyczny — bez współrzędnych i nazwy konia
    public init(
        gallery: any RideGallery, mediaURL: @escaping @Sendable (String) -> URL?, keptDirectory: URL, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.gallery = gallery
        self.mediaURL = mediaURL
        self.keptDirectory = keptDirectory
        self.log = log
    }

    /// Zapisuje pliki do galerii; te, których się nie dało, przenosi do `kept`. Oryginały zapisane w galerii zostają na miejscu — usuwa je
    /// dopiero odrzucenie sesji (gdy odrzucenie się nie uda, jazda zostaje kompletna). Zwraca liczbę plików zachowanych w aplikacji.
    /// Rzuca, gdy któregoś pliku nie da się zachować ani w galerii, ani w `kept` — odrzucenie musi się wtedy przerwać (sesja zostaje).
    /// Pliki przeniesione wcześniej zostają w `kept` (przy ponowieniu ich już nie ma pod adresem sesji, więc są pomijane).
    public func keep(_ media: [RideMedia]) async throws -> Int {
        var kept = 0
        for item in media {
            guard let url = mediaURL(item.uri), FileManager.default.fileExists(atPath: url.path) else { continue }
            if await gallery.save(file: url, contentType: item.contentType) { continue }
            do {
                try keepInApp(url)
                kept += 1
            } catch {
                log("Odrzucenie jazdy: nie zachowano pliku ani w galerii, ani w aplikacji (\(String(describing: type(of: error)))) — odrzucenie przerwane")
                throw error
            }
        }
        if kept > 0 { log("Odrzucenie jazdy: \(kept) plik(i) bez zgody na galerię zostały w aplikacji") }
        return kept
    }

    /// Kopia pliku w katalogu `directory` (`kept`; bez nadpisywania: przy kolizji nazwy — nowa nazwa). Oryginał zostaje — usuwa go ten,
    /// kto zwalnia pliki jazdy (zapis jazdy zachowuje tak plik pominięty przez zasady plików).
    static func copy(_ url: URL, into directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = uniqueTarget(for: url, in: directory)
        try FileManager.default.copyItem(at: url, to: target)
        return target
    }

    private func keepInApp(_ url: URL) throws {
        try FileManager.default.createDirectory(at: keptDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: Self.uniqueTarget(for: url, in: keptDirectory))
    }

    /// Plik o tej nazwie w `kept` (np. z innej jazdy albo z przerwanego wcześniej odrzucenia) nigdy nie jest nadpisywany.
    private static func uniqueTarget(for url: URL, in directory: URL) -> URL {
        let target = directory.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        guard FileManager.default.fileExists(atPath: target.path) else { return target }
        return directory.appendingPathComponent("\(UUID().uuidString.lowercased())-\(url.lastPathComponent)", isDirectory: false)
    }
}

/// „Anuluj” → „Odrzuć nagranie” na ekranie zakończenia: pliki z jazdy do galerii (albo `kept`), potem odrzucenie sesji (`RideRecovery.discard`
/// — działa także dla uszkodzonego wiersza). Zwraca liczbę plików zachowanych w aplikacji (komunikat `ride_discard_kept_failed`). Gdy listy
/// plików nie da się odczytać albo któregoś pliku nie da się zachować, rzuca PRZED odrzuceniem — sesja i pliki zostają.
public struct RideDiscard: Sendable {
    private let store: RideSessionStore
    private let keeper: RideMediaKeeper
    private let discard: @Sendable (String) async throws -> Void

    public init(store: RideSessionStore, keeper: RideMediaKeeper, discard: @escaping @Sendable (String) async throws -> Void) {
        self.store = store
        self.keeper = keeper
        self.discard = discard
    }

    public func run(sessionId: String) async throws -> Int {
        // Bez listy plików nie da się ich zachować — odrzucenie (które usuwa pliki) się przerywa.
        let media = try await store.mediaFiles(sessionId: sessionId)
        let kept = try await keeper.keep(media)
        try await discard(sessionId)
        return kept
    }
}
