import Foundation
import HorselyCore

/// Reguły Core czytają rekordy przez `RecordSource`; tu źródłem jest otwarta transakcja magazynu.
struct AccessRecordSource: RecordSource {
    let access: RecordAccess

    static func row(_ stored: StoredRecord) throws -> SourceRow {
        SourceRow(record: try stored.record(), dateKey: stored.dateKey, isDeleted: stored.isDeleted, deletionBatchId: stored.deletionBatchId)
    }

    func query(_ type: RecordType, horseId: String?, from: LocalDate?, to: LocalDate?, includeDeleted: Bool) throws -> [SourceRow] {
        try access.query(type, horseId: horseId, from: from, to: to, includeDeleted: includeDeleted).map(Self.row)
    }

    func get(_ type: RecordType, id: String) throws -> SourceRow? {
        try access.get(type, id: id).map(Self.row)
    }

    func byOwner(_ type: RecordType, ownerId: String, includeDeleted: Bool) throws -> [SourceRow] {
        try access.byOwner(type, ownerId: ownerId, includeDeleted: includeDeleted).map(Self.row)
    }

    func byBatch(_ batchId: String) throws -> [SourceRow] {
        try access.byBatch(batchId).map(Self.row)
    }
}

/// Jeden krok cofnięcia: wiersz sprzed zapisu (`nil` — rekord powstał w tym zapisie i przy cofnięciu znika).
public struct UndoStep: Sendable {
    let type: RecordType
    let id: String
    let previous: StoredRecord?
}

/// Cofnięcie całego zapisu (FR-SAM-06): przywraca wiersze sprzed operacji — nowy rekord znika, edytowany wraca do poprzedniej wersji,
/// przeniesiony do kosza wraca z kosza razem z zależnymi.
public struct EntryUndo: Sendable {
    let steps: [UndoStep]
    /// Tryb online: operacje kolejki tego zapisu — „Cofnij” usuwa je, dopóki wysyłka się nie zaczęła.
    var operationIds: [String] = []
    /// Czy „Cofnij” jest możliwe. Tryb online: `false`, gdy usunięcie wycofało operacje z kolejki albo skasowało niewysłaną trasę nagrania
    /// (przywrócenie wierszy by ich nie przywróciło) — ekran pokazuje wtedy komunikat bez „Cofnij”.
    public internal(set) var isAvailable = true

    /// Kilka zapisów cofanych razem (kowal „Kilka koni”, start z nowymi zawodami).
    public static func combine(_ undos: [EntryUndo]) -> EntryUndo {
        EntryUndo(steps: undos.flatMap(\.steps), operationIds: undos.flatMap(\.operationIds), isAvailable: undos.allSatisfy(\.isAvailable))
    }
}

/// Zapisany wpis: rekord główny (`nil` przy usunięciu), skutki reguł (np. zamknięty termin), ostrzeżenia i cofnięcie.
public struct EntrySaved: Sendable {
    public let record: (any LocalRecord)?
    public let effects: [RecordEffect]
    public let warnings: [String: [String]]
    public let batchId: String?
    public let undo: EntryUndo

    /// Tryb online: operacje kolejki do natychmiastowej wysyłki (`OutboxProcessor.sendNow`).
    public var operationIds: [String] { undo.operationIds }

    public init(record: (any LocalRecord)?, effects: [RecordEffect], warnings: [String: [String]], batchId: String?, undo: EntryUndo) {
        self.record = record
        self.effects = effects
        self.warnings = warnings
        self.batchId = batchId
        self.undo = undo
    }
}

public enum EntryResult: Sendable {
    case saved(EntrySaved)
    case rejected(RuleProblem)

    public var saved: EntrySaved? {
        if case let .saved(saved) = self { return saved }
        return nil
    }

    public var problem: RuleProblem? {
        if case let .rejected(problem) = self { return problem }
        return nil
    }
}

/// Wpisy w magazynie lokalnym (tryb samodzielny — telefon jest źródłem prawdy): zapis z regułami programu w jednej transakcji
/// (rekord + skutki + licznik zmian), widoki Pulpitu i osi czasu, słowniki i kontakty do list wyboru. Zapis w trybie online
/// zapisuje rekord `Pending` + operację w kolejce w tej samej transakcji (`OnlineWrites`, T085).
public final class EntryRepository: Sendable {
    let store: RecordStore
    let dates: any DateProvider
    let mode: @Sendable () -> WorkMode

    public init(store: RecordStore, dates: any DateProvider = SystemDateProvider(), mode: @escaping @Sendable () -> WorkMode = { .standalone }) {
        self.store = store
        self.dates = dates
        self.mode = mode
    }

    // MARK: Zapis

    /// Wykonuje operację silnika reguł i, gdy ją przyjął, zapisuje wszystkie zmiany w jednej transakcji. W trybie online rekord
    /// główny jest `Pending`, skutki reguł `Projected`, a operacja trafia do kolejki (`hint` — akcja na terminie albo „Przełóż”).
    public func perform(_ operation: @escaping @Sendable (RuleEngine) -> RuleOutcome) async throws -> EntryResult {
        try await perform(hint: .automatic, operation)
    }

    public func perform(hint: OnlineHint, _ operation: @escaping @Sendable (RuleEngine) -> RuleOutcome) async throws -> EntryResult {
        let dates = self.dates
        let online = mode() == .online
        let moment = Date()
        return try await store.write { access in
            try Self.apply(operation, access: access, dates: dates, online: online, hint: hint, now: moment)
        }
    }

    /// Operacja silnika reguł w już otwartej transakcji `access` (także zapis jazdy: trening, nagranie i załączniki w jednej transakcji, Task 21).
    static func apply(
        _ operation: (RuleEngine) -> RuleOutcome, access: RecordAccess, dates: any DateProvider, online: Bool, hint: OnlineHint = .automatic, now moment: Date
    ) throws -> EntryResult {
        let engine = RuleEngine(source: AccessRecordSource(access: access), dates: dates)
        switch operation(engine) {
        case let .rejected(problem):
            return .rejected(problem)
        case let .saved(saved) where online:
            let applied = try OnlineWrites.apply(saved, hint: hint, access: access, now: moment)
            let undo = EntryUndo(steps: applied.steps, operationIds: applied.operationIds, isAvailable: applied.undoable)
            return .saved(EntrySaved(record: saved.record, effects: saved.effects, warnings: saved.warnings, batchId: saved.batchId, undo: undo))
        case let .saved(saved):
            var steps: [UndoStep] = []
            var rows: [StoredRecord] = []
            for write in saved.writes {
                steps.append(UndoStep(type: write.record.recordType, id: write.record.id, previous: try access.get(write.record.recordType, id: write.record.id)))
                rows.append(try StoredRecord.of(
                    write.record, syncState: .local, dateKey: write.dateKey, deletedAt: write.deletedAt, deletionBatchId: write.deletionBatchId
                ))
            }
            try access.upsert(rows)
            return .saved(EntrySaved(record: saved.record, effects: saved.effects, warnings: saved.warnings, batchId: saved.batchId, undo: EntryUndo(steps: steps)))
        }
    }

    /// Cofnięcie ostatniego zapisu („Cofnij” w komunikacie „Zapisano”).
    /// `false` — w trybie online wysyłka już się zaczęła, operacji nie ma już w kolejce (wysłana i usunięta) albo zapis nie oferuje
    /// cofnięcia (`EntryUndo.isAvailable`); wtedy nic się nie zmienia (Android `WriteFlow.kt`: `outbox.get(id) ?: return false`).
    @discardableResult
    public func undo(_ undo: EntryUndo) async throws -> Bool {
        guard undo.isAvailable else { return false }
        return try await store.write { access in
            for id in undo.operationIds {
                guard let operation = try access.operation(id), operation.state == .pending else { return false }
            }
            try Self.revert(undo, access: access)
            return true
        }
    }

    /// Wycofuje operacje czekające w kolejce i przywraca wiersze sprzed zapisu — wołający sprawdził już, że wolno.
    static func revert(_ undo: EntryUndo, access: RecordAccess) throws {
        for id in undo.operationIds {
            try access.deleteOperation(id, allowed: [.pending]).files.forEach(OutboxProcessor.release)
        }
        for step in undo.steps.reversed() {
            if let previous = step.previous {
                try access.upsert([previous])
            } else {
                try access.deleteHard(step.type, id: step.id)
            }
        }
    }

    /// Domyślne słowniki przy pierwszym uruchomieniu w trybie samodzielnym (nic nie robi, gdy słowniki już są).
    public func seedDictionariesIfNeeded() async throws {
        _ = try await perform { $0.seedDictionaries() }
    }

    public func delete(_ type: RecordType, id: String) async throws -> EntryResult {
        try await perform { $0.delete(type, id: id) }
    }

    /// Licznik zmian magazynu jako strumień — widoki z danymi złożonymi z wielu rekordów odświeżają się, gdy rośnie.
    public func observeChanges() -> AsyncThrowingStream<Int64, Error> {
        let store = self.store
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await counter in store.observeChanges() { continuation.yield(counter) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Odczyt

    func read<T: Sendable>(_ block: @escaping @Sendable (AccessRecordSource, LocalDate) throws -> T) async throws -> T {
        let today = dates.today()
        return try await store.read { access in try block(AccessRecordSource(access: access), today) }
    }

    public func dashboard() async throws -> Dashboard {
        try await read { source, today in try LocalViews(source: source).dashboard(today: today) }
    }

    public func timeline(_ filter: TimelineFilter) async throws -> Page<TimelineItem> {
        try await read { source, _ in try LocalViews(source: source).timeline(filter) }
    }

    /// Rekord poza koszem.
    public func record(_ type: RecordType, id: String) async throws -> (any LocalRecord)? {
        try await read { source, _ in try source.get(type, id: id).flatMap { $0.isDeleted ? nil : $0.record } }
    }

    /// Wartości słownika; domyślnie tylko aktywne (nowe wpisy), w kolejności `sortOrder`. Zapisany wpis może wskazywać pozycję
    /// nieaktywną — wtedy formularz dokłada ją osobno.
    public func dictionary(_ type: DictionaryType, includeInactive: Bool = false) async throws -> [LocalDictionaryItem] {
        try await read { source, _ in
            try source.records(.dictionary, as: LocalDictionaryItem.self)
                .filter { $0.dictionaryType == type && (includeInactive || $0.isActive) }
                .sorted { ($0.sortOrder, $0.value) < ($1.sortOrder, $1.value) }
        }
    }

    /// Kontakty niezarchiwizowane (opcjonalnie danego typu), po nazwie.
    public func contacts(type: ContactType? = nil) async throws -> [LocalContact] {
        try await read { source, _ in
            try source.records(.contact, as: LocalContact.self)
                .filter { !$0.isArchived && (type == nil || $0.types.contains(type!)) }
                .sorted { PolishNames.compare($0.name, $1.name) == .orderedAscending }
        }
    }

    /// Wszystkie pozycje słowników (także nieaktywne — istniejące wpisy mogą na nie wskazywać).
    public func allDictionaryItems() async throws -> [LocalDictionaryItem] {
        try await read { source, _ in
            try source.records(.dictionary, as: LocalDictionaryItem.self).sorted { ($0.sortOrder, $0.value) < ($1.sortOrder, $1.value) }
        }
    }

    /// Wszystkie kontakty poza koszem (także zarchiwizowane — istniejące wpisy mogą na nie wskazywać), po nazwie.
    public func allContacts() async throws -> [LocalContact] {
        try await read { source, _ in
            try source.records(.contact, as: LocalContact.self).sorted { PolishNames.compare($0.name, $1.name) == .orderedAscending }
        }
    }

    /// Zawody poza koszem, najnowsze na początku.
    public func competitions() async throws -> [LocalCompetition] {
        try await read { source, _ in
            try source.records(.competition, as: LocalCompetition.self).sorted { ($0.dateFrom, $0.id) > ($1.dateFrom, $1.id) }
        }
    }

    /// „Dodaj kontakt” z formularza wpisu: nowy kontakt o jednym typie. Nazwa wymagana, do 200 znaków (reguły kontaktów
    /// z fazy US8 zastąpią ten skrót pełnym formularzem).
    public func addContact(name: String, type: ContactType) async throws -> LocalContact? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 200 else { return nil }
        let now = dates.now()
        let contact = LocalContact(id: UUID().uuidString.lowercased(), createdAt: now, updatedAt: now, version: 1, name: trimmed, types: [type])
        try await store.upsert([try StoredRecord.of(contact, syncState: .local)])
        return contact
    }

    /// Konie ostatnio używane we wpisach (najnowsze na początku) — wybór konia w „+”.
    public func recentHorseIds(limit: Int = 8) async throws -> [String] {
        try await read { source, _ in
            let page = try LocalViews(source: source).timeline(TimelineFilter(page: 1, pageSize: 60))
            var seen: [String] = []
            for item in page.items {
                if let id = item.horseId, !seen.contains(id) { seen.append(id) }
                if seen.count == limit { break }
            }
            return seen
        }
    }

    /// Rekordy rodzaju (poza koszem), opcjonalnie dla konia — zakładki karty konia i listy.
    public func records<R: LocalRecord>(_ type: RecordType, as _: R.Type = R.self, horseId: String? = nil) async throws -> [R] {
        try await read { source, _ in try source.records(type, as: R.self, horseId: horseId) }
    }
}
