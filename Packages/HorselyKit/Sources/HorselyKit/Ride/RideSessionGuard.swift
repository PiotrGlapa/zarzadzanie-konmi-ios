import Foundation
import HorselyCore

// Blokada operacji na danych telefonu przy niezapisanej jeździe (Task 31 = Android 3.0.2 `RideSessionGuard.kt`, `ModeSwitcher.kt`).
// Sesja jazdy (`ride_session`) nie należy do danych, które zmiana trybu, odtworzenie kopii albo „Rozłącz” przenoszą lub usuwają
// (`RecordAccess.clear()` jej nie rusza) — po zastąpieniu danych zostałaby z koniem, którego już nie ma, a nagrywanie działałoby dalej.
// Dlatego każda z tych operacji pyta strażnika PIERWSZA, przed jakąkolwiek zmianą stanu.

/// Operacja zastępująca albo usuwająca dane telefonu, której nie wolno zacząć przy niezapisanej jeździe.
public enum GuardedAction: String, Sendable, Equatable {
    case switchMode
    case restoreBackup
    case disconnect
}

/// Jazda, która blokuje operację: `recording` — nagrywanie w toku (stan `.recording`, `.paused` albo `.interrupted`), `waitingForSave` —
/// jazda zakończona, a niezapisana (jedna sesja do zapisu albo odrzucenia).
public enum RideModeBlock: String, Sendable, Equatable {
    case recording
    case waitingForSave
}

/// Operacja `action` została wstrzymana, bo jazda `block` czeka; żadne dane nie zostały ruszone. `messageKey` — klucz komunikatu ze
/// `strings.xml` Androida („Zakończ nagrywanie jazdy, zanim …” / „Zapisz lub odrzuć nagraną jazdę, zanim …”).
public struct RideBlockedError: Error, Sendable, Equatable, LocalizedError {
    public let block: RideModeBlock
    public let action: GuardedAction

    public init(block: RideModeBlock, action: GuardedAction) {
        self.block = block
        self.action = action
    }

    public var messageKey: String { RideSessionGuard.messageKey(block, action) }

    public var errorDescription: String? { "Niezapisana jazda blokuje operację \(action.rawValue) (\(block.rawValue))." }
}

/// Jedno miejsce, które mówi, czy niezapisana jazda blokuje zmianę trybu, odtworzenie kopii i „Rozłącz”. Czyta TEN SAM sklep sesji, z którego
/// korzysta aktor nagrywania i pasek NAG-01 (`AppEnvironment.rideSessions`). `sessions == nil` — bez blokady (testy bez jazd).
public struct RideSessionGuard: Sendable {
    private let sessions: RideSessionStore?

    public init(_ sessions: RideSessionStore?) {
        self.sessions = sessions
    }

    /// Jazda blokująca albo `nil`. Błąd odczytu sesji przerywa operację (nie wiadomo, czy jazda czeka).
    public func blockedBy() async throws -> RideModeBlock? {
        guard let sessions, let ride = try await sessions.unfinished() else { return nil }
        return ride.state == .finished ? .waitingForSave : .recording
    }

    /// - Throws: `RideBlockedError`, gdy jazda blokuje `action`.
    public func check(_ action: GuardedAction) async throws {
        if let block = try await blockedBy() { throw RideBlockedError(block: block, action: action) }
    }

    /// Klucz komunikatu ze `strings.xml` Androida 3.0.2 (`RideSessionGuard.messageRes`).
    public static func messageKey(_ block: RideModeBlock, _ action: GuardedAction) -> String {
        switch action {
        case .switchMode: block == .recording ? "work_mode_blocked_recording" : "work_mode_blocked_unsaved"
        case .restoreBackup: block == .recording ? "backup_blocked_recording" : "backup_blocked_unsaved"
        case .disconnect: block == .recording ? "connection_blocked_recording" : "connection_blocked_unsaved"
        }
    }

    /// Tytuł okna blokady (Android `WorkModeScreen`/`ConnectionSettingsScreen`): zmiana trybu (także parowanie zastępujące dane telefonu
    /// i wznowienie przerwanej zmiany) — „Nie można teraz zmienić trybu”, „Rozłącz” — „Nie można teraz rozłączyć”; odtworzenie kopii
    /// pokazuje sam komunikat w oknie odtwarzania (`nil`, jak komunikat bez tytułu w Androidzie).
    public static func titleKey(_ action: GuardedAction) -> String? {
        switch action {
        case .switchMode: "work_mode_blocked_title"
        case .disconnect: "connection_blocked_title"
        case .restoreBackup: nil
        }
    }
}
