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

    /// Zapisuje pliki do galerii; tych, których się nie dało, KOPIE kładzie w `kept`. Oryginały zostają pod adresami sesji — usuwa je
    /// dopiero udane odrzucenie sesji, więc przerwane „Anuluj” (błąd, zabicie procesu) nie zostawia sesji wskazującej na brakujące pliki
    /// (późniejszy „Zapisz” dostaje komplet). Zwraca kopie w `kept`. Rzuca, gdy któregoś pliku nie da się zachować ani w galerii, ani
    /// w `kept` — wtedy usuwa już zrobione kopie, a odrzucenie musi się przerwać (sesja i pliki zostają).
    public func keep(_ media: [RideMedia]) async throws -> [URL] {
        var copies: [URL] = []
        for item in media {
            guard let url = mediaURL(item.uri), FileManager.default.fileExists(atPath: url.path) else { continue }
            if await gallery.save(file: url, contentType: item.contentType) { continue }
            do {
                copies.append(try Self.copy(url, into: keptDirectory))
            } catch {
                Self.remove(copies)
                log("Odrzucenie jazdy: nie zachowano pliku ani w galerii, ani w aplikacji (\(String(describing: type(of: error)))) — odrzucenie przerwane")
                throw error
            }
        }
        if !copies.isEmpty { log("Odrzucenie jazdy: \(copies.count) plik(i) bez zgody na galerię zostały w aplikacji") }
        return copies
    }

    /// Usuwa kopie w `kept` po przerwanym odrzuceniu (oryginały są nadal w sesji).
    static func remove(_ copies: [URL]) {
        for copy in copies { try? FileManager.default.removeItem(at: copy) }
    }

    /// Kopia pliku w katalogu `directory` (`kept`; bez nadpisywania: przy kolizji nazwy — nowa nazwa). Oryginał zostaje — usuwa go ten,
    /// kto zwalnia pliki jazdy (zapis jazdy zachowuje tak plik pominięty przez zasady plików).
    static func copy(_ url: URL, into directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = uniqueTarget(for: url, in: directory)
        try FileManager.default.copyItem(at: url, to: target)
        return target
    }

    /// Przeniesienie pliku do `directory` (`kept`; bez nadpisywania) — film z kolejki, którego nie da się przygotować do wysłania, a który
    /// bywa jedyną kopią (`AttachmentStore.prepareHeldVideo`).
    static func move(_ url: URL, into directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = uniqueTarget(for: url, in: directory)
        try FileManager.default.moveItem(at: url, to: target)
        return target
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
/// plików nie da się odczytać albo któregoś pliku nie da się zachować, rzuca PRZED odrzuceniem — sesja i pliki zostają; gdy samo odrzucenie
/// sesji się nie uda, kopie w `kept` znikają (oryginały są w sesji), więc licznik odpowiada stanowi po udanym odrzuceniu.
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
        let copies = try await keeper.keep(media)
        do {
            try await discard(sessionId)
        } catch {
            // Sesja i oryginały zostają — kopie byłyby dublami po późniejszym zapisie albo ponownym „Anuluj”.
            RideMediaKeeper.remove(copies)
            throw error
        }
        return copies.count
    }
}
