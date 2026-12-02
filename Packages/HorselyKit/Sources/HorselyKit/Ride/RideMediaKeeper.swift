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
    public func keep(_ media: [RideMedia]) async -> Int {
        var kept = 0
        for item in media {
            guard let url = mediaURL(item.uri), FileManager.default.fileExists(atPath: url.path) else { continue }
            if await gallery.save(file: url, contentType: item.contentType) { continue }
            do {
                try FileManager.default.createDirectory(at: keptDirectory, withIntermediateDirectories: true)
                let target = keptDirectory.appendingPathComponent(url.lastPathComponent, isDirectory: false)
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: url, to: target)
                kept += 1
            } catch {
                log("Odrzucenie jazdy: nie zachowano pliku w aplikacji (\(String(describing: type(of: error))))")
            }
        }
        if kept > 0 { log("Odrzucenie jazdy: \(kept) plik(i) bez zgody na galerię zostały w aplikacji") }
        return kept
    }
}

/// „Anuluj” → „Odrzuć nagranie” na ekranie zakończenia: pliki z jazdy do galerii (albo `kept`), potem odrzucenie sesji (`RideRecovery.discard`
/// — działa także dla uszkodzonego wiersza). Zwraca liczbę plików zachowanych w aplikacji (komunikat `ride_discard_kept_failed`).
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
        let media = (try? await store.mediaFiles(sessionId: sessionId)) ?? []
        let kept = await keeper.keep(media)
        try await discard(sessionId)
        return kept
    }
}
