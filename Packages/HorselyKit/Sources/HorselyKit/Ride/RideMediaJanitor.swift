import Foundation
import HorselyCore

/// Sprzątanie plików jazd (Task 31 = Android 3.0.2 `MaintenanceTasks.sweepRideMedia`, FR-M-SYN-13): przy starcie aplikacji i po „Rozłącz”.
///
/// 1. `ride-media/` (prywatność i miejsce): usuwa PLIKI leżące bezpośrednio w katalogu, do których nie odwołuje się żaden wiersz
///    `ride_media` i które są starsze niż `orphanMinAge` (po dacie modyfikacji). Takie sieroty zostają po anulowanym aparacie, zabitym
///    procesie przed zapisem adresu w sesji albo po przerwanym odrzuceniu — a zdjęcie może nieść współrzędne w EXIF. Gdy czeka jakakolwiek
///    sesja (nagrywana, przerwana albo zakończona, a niezapisana) albo jej odczyt się nie udał, nie robi nic: lista plików sesji mogłaby
///    być niepełna. Podkatalogów nie przegląda — `ride-media/kept/` (pliki odrzuconej jazdy bez zgody na galerię, `RideMediaKeeper`) to
///    jedyna kopia zdjęć użytkownika i nigdy nie jest sprzątany.
/// 2. Różnica iOS (SPECYFIKACJA_MOBILE_IOS.md 12.16): katalogi operacji w `Outbox/` (nazwa = `id` operacji), których operacji nie ma już
///    w kolejce i które są starsze niż `orphanMinAge` — zostają po zabiciu procesu między przygotowaniem pliku a zatwierdzeniem zapisu
///    i po wysłanych operacjach (wysyłka usuwa plik, a nie katalog). Gdy kolejki nie da się odczytać, nic nie jest usuwane.
///
/// Dziennik: tylko liczby i nazwy typów błędów — bez ścieżek, współrzędnych i nazw koni.
public struct RideMediaJanitor: Sendable {
    /// Najmłodszy wiek niereferowanego pliku, który zamiatacz może usunąć (plik świeżo zrobiony aparatem nie ma jeszcze wiersza w sesji).
    public static let orphanMinAge: TimeInterval = 3600

    private let sessions: RideSessionStore
    private let mediaDirectory: URL
    private let store: RecordStore?
    private let outboxDirectory: URL?
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - mediaDirectory: `ride-media/` (pliki z jazdy)
    ///   - store, outboxDirectory: kolejka i jej katalog plików; `nil` — bez sprzątania `Outbox/`
    public init(
        sessions: RideSessionStore, mediaDirectory: URL, store: RecordStore? = nil, outboxDirectory: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.sessions = sessions
        self.mediaDirectory = mediaDirectory
        self.store = store
        self.outboxDirectory = outboxDirectory
        self.now = now
        self.log = log
    }

    /// Oba przebiegi; zwraca liczbę usuniętych plików i katalogów.
    @discardableResult
    public func sweep() async -> Int {
        let media = await sweepRideMedia()
        let outbox = await sweepOutbox()
        return media + outbox
    }

    /// Przebieg 1: niereferowane pliki z jazd starsze niż godzina.
    @discardableResult
    public func sweepRideMedia() async -> Int {
        let referenced: Set<String>
        do {
            if try await sessions.unfinished() != nil { return 0 }
            referenced = Set(try await sessions.allMediaUris().map { Self.lastComponent($0) })
        } catch {
            log("Zamiatanie plików z jazd nie powiodło się (\(String(describing: type(of: error))))")
            return 0
        }
        let removed = remove(in: mediaDirectory, directories: false) { referenced.contains($0) }
        if removed > 0 { log("Usunięto \(removed) niereferowanych plików z jazd") }
        return removed
    }

    /// Przebieg 2: katalogi `Outbox/<id operacji>` bez operacji w kolejce, starsze niż godzina.
    @discardableResult
    public func sweepOutbox() async -> Int {
        guard let store, let outboxDirectory else { return 0 }
        let operations: Set<String>
        do {
            operations = Set(try await store.read { try $0.operations().map(\.id) })
        } catch {
            log("Zamiatanie kolejki plików nie powiodło się (\(String(describing: type(of: error))))")
            return 0
        }
        let removed = remove(in: outboxDirectory, directories: true) { operations.contains($0) }
        if removed > 0 { log("Usunięto \(removed) osieroconych katalogów kolejki plików") }
        return removed
    }

    /// Usuwa z `directory` elementy (pliki albo — przy `directories` — katalogi) starsze niż `orphanMinAge`, których nazwa nie jest
    /// `kept(name)`. Rusza tylko elementy leżące bezpośrednio w katalogu (bez dowiązań symbolicznych).
    private func remove(in directory: URL, directories: Bool, kept: (String) -> Bool) -> Int {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: []) else { return 0 }
        let cutoff = now().addingTimeInterval(-Self.orphanMinAge)
        var removed = 0
        for item in items {
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
            let matches = directories ? values.isDirectory == true : values.isRegularFile == true
            guard matches, !kept(item.lastPathComponent) else { continue }
            guard let modified = values.contentModificationDate, modified < cutoff else { continue }
            if (try? FileManager.default.removeItem(at: item)) != nil { removed += 1 }
        }
        return removed
    }

    /// Nazwa pliku z adresu sesji (`ride-media/<nazwa>` albo pełny adres pliku).
    static func lastComponent(_ uri: String) -> String {
        uri.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? uri
    }
}
