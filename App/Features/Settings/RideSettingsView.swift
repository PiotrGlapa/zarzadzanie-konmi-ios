import HorselyCore
import HorselyKit
import SwiftUI

// Ustawienia → „Jazdy: chody i obciążenie” (PAR-01…PAR-03, PAR-05, NAG-03, POG-03) — port `RideSettingsScreen.kt` i
// `RideSettingsViewModel.kt` z Androida 3.0.2. Wspólne z zakładką „Jazdy” konia: teksty pól, pole liczbowe, przykład i zapis.

/// Zapisany wybór rodzaju treningu, który nie jest już aktywny.
enum UnavailableRideType: Equatable {
    case inactive(String)
    case missing
}

/// Teksty parametrów jazd (nazwy, jednostki, błędy) z `strings.xml`.
enum RideTexts {
    static func label(_ field: RideField) -> String { tr(field.labelKey) }

    /// Etykieta pola do wpisywania: nazwa i jednostka w nawiasie (wagi nie mają jednostki).
    static func inputLabel(_ field: RideField) -> String {
        guard let unit = field.kind.unitKey else { return label(field) }
        return tr("ride_param_input_label", label(field), tr(unit))
    }

    /// Wartość z jednostką (`7 km/h`, `+30%`, `60 pkt`, waga bez jednostki).
    static func value(_ field: RideField, _ text: String) -> String {
        guard let key = field.kind.valueKey else { return text }
        return tr(key, text)
    }

    static func error(_ error: RideFieldError) -> String {
        switch error {
        case let .resource(key): tr(key)
        case let .message(text): text
        }
    }

    static func unavailable(_ type: UnavailableRideType) -> String {
        switch type {
        case let .inactive(name): tr("ride_settings_training_type_inactive", name)
        case .missing: tr("ride_settings_training_type_missing")
        }
    }
}

// MARK: - Zapis

/// Wynik zapisu ustawień albo parametrów jazd na ekran (`WriteFlow.outcome` i `toFeedback` Androida; bez „Cofnij”).
enum RideSaveOutcome: Equatable {
    /// Zapisane; `message` do banera (`nil` — zmiana już załatwiona gdzie indziej, bez komunikatu).
    case saved(message: String?)
    /// Odrzucone: tekst pod formularzem i błędy pól (klucz z kontraktu → komunikaty).
    case rejected(error: String, fields: [String: [String]])

    /// Wynik natychmiastowej wysyłki ostatniej operacji.
    static func after(_ result: SendNowResult) -> RideSaveOutcome {
        switch result {
        case .sent: .saved(message: tr("common_saved"))
        case .alreadyHandled: .saved(message: nil)
        case .conflict: .saved(message: tr("common_saved_conflict"))
        case .queued: .saved(message: tr("common_saved_queued"))
        case let .rejected(problem): .rejected(error: text("error_validation", problem.message), fields: problem.errors)
        }
    }

    /// Zapis odrzucony w telefonie (reguły, blokada rekordu) albo nieudany.
    static func failure(_ error: any Error) -> RideSaveOutcome {
        guard let error = error as? RideSettingsWriteError else { return .rejected(error: tr("error_server"), fields: [:]) }
        switch error {
        case let .rejected(.validation(errors, _)): return .rejected(error: text("error_validation", Messages.invalidData), fields: errors)
        case .rejected(.notFound): return .rejected(error: text("error_not_found", Messages.recordNotFound), fields: [:])
        case .rejected(.conflict), .inConflict, .projected, .unsupportedProgram:
            return .rejected(error: text("error_invalid_state", error.message), fields: [:])
        }
    }

    private static func text(_ key: String, _ detail: String?) -> String {
        [tr(key), detail].compactMap { $0 }.joined(separator: " ")
    }
}

extension AppEnvironment {
    /// Zapis ustawień jazd z ekranu: w trybie online wysyła ostatnią operację od razu, a resztę kolejki w tle.
    func saveRide(_ write: @MainActor () async throws -> [String]) async -> RideSaveOutcome {
        let operations: [String]
        do {
            operations = try await write()
        } catch {
            return .failure(error)
        }
        guard workMode == .online, let last = operations.last else { return .saved(message: tr("common_saved")) }
        let result = await outbox.sendNow(last)
        Task { await sendQueue() }
        return .after(result)
    }
}

// MARK: - Model ekranu

/// Ustawienia domyślne jazd: dziewięć pól z jednym „Zapisz” (przy błędach nic nie jest zapisywane), rodzaj treningu dla nagranych
/// jazd i dwa przełączniki działające od razu.
@MainActor
@Observable
final class RideSettingsModel {
    /// Ustawienia już odczytane — dopiero wtedy pola mają wartości.
    private(set) var loaded = false
    private(set) var texts: [RideField: String] = [:]
    private(set) var trainingTypeId: String?
    /// Wszystkie rodzaje treningu ze słownika (także nieaktywne).
    private(set) var allTypes: [LocalDictionaryItem] = []
    private(set) var typesLoaded = false
    private(set) var errors: [RideField: RideFieldError] = [:]
    private(set) var error: String?
    private(set) var busy = false
    private(set) var dirty = false
    private(set) var weatherEnabled = true
    private(set) var wearHintShown = true
    /// Ostatnie zapisane ustawienia — baza zapisu (zachowuje wersję).
    @ObservationIgnored private var base = RideDefaults.builtIn

    var trainingTypes: [LocalDictionaryItem] { allTypes.filter(\.isActive) }

    /// Przykład PAR-02 z wag wpisanych w polach; `nil`, gdy któraś jest pusta albo źle zapisana.
    var example: String? { RideFieldInput.exampleText(texts, fallback: nil) }

    /// Wybrany rodzaj, którego nie ma wśród aktywnych — ekran pokazuje go jako zaznaczony z dopiskiem.
    var unavailableType: UnavailableRideType? {
        guard let id = trainingTypeId, typesLoaded, !trainingTypes.contains(where: { $0.id == id }) else { return nil }
        return allTypes.first { $0.id == id }.map { .inactive($0.value) } ?? .missing
    }

    func load(using environment: AppEnvironment) async {
        loadSwitches(using: environment)
        await loadTypes(using: environment)
        if let defaults = try? await environment.rideSettings.currentDefaults() { apply(defaults) }
    }

    /// Śledzi zapisane ustawienia (także zmiany z synchronizacji).
    func observe(using environment: AppEnvironment) async {
        do {
            for try await defaults in environment.rideSettings.defaults() { apply(defaults) }
        } catch {
            // Nieudany odczyt: pola zostają, jak były.
        }
    }

    /// Zmiana z zewnątrz nie nadpisuje tego, co użytkownik właśnie wpisuje.
    func apply(_ defaults: RideDefaults) {
        base = defaults
        guard !dirty else { return }
        loaded = true
        texts = RideFieldInput.textsOf(defaults)
        trainingTypeId = defaults.recordedRideTrainingTypeId
        errors = [:]
    }

    func loadSwitches(using environment: AppEnvironment) {
        weatherEnabled = environment.settings.rideWeatherEnabled
        wearHintShown = !environment.settings.rideWearHintHidden
    }

    func loadTypes(using environment: AppEnvironment) async {
        guard let items = try? await environment.entries.allDictionaryItems() else { return }
        allTypes = items.filter { $0.dictionaryType == .trainingType }
        typesLoaded = true
    }

    func setText(_ field: RideField, _ value: String) {
        texts[field] = RideFieldInput.limited(value)
        errors[field] = nil
        error = nil
        dirty = true
    }

    /// Wybór przed odczytem ustawień byłby zmianą bez bazy: `dirty` zablokowałoby `apply`, więc `loaded` nigdy by nie przyszło, a pola
    /// i „Zapisz” zostałyby zablokowane (fala poprawek, Task 27 nr 2).
    func selectTrainingType(_ id: String) {
        guard loaded else { return }
        trainingTypeId = id
        dirty = true
    }

    /// - Returns: komunikat do banera; `nil`, gdy nic nie zapisano (błędy są przy polach i pod formularzem).
    func save(using environment: AppEnvironment) async -> String? {
        guard !busy, loaded else { return nil }
        var edited = base
        edited.recordedRideTrainingTypeId = trainingTypeId
        let read = RideFieldInput.defaultsFrom(texts, base: edited)
        guard let candidate = read.defaults else {
            errors = read.errors
            error = nil
            return nil
        }
        busy = true
        errors = [:]
        error = nil
        let outcome = await environment.saveRide { try await environment.rideSettings.saveDefaults(candidate) }
        busy = false
        switch outcome {
        case let .rejected(text, fields):
            errors = RideFieldInput.fieldErrors(fields)
            error = text
            return nil
        case let .saved(message):
            dirty = false
            texts = RideFieldInput.textsOf(candidate)
            trainingTypeId = candidate.recordedRideTrainingTypeId
            return message
        }
    }

    /// „Pobieraj pogodę do jazd”: działa od razu, bez „Zapisz”.
    func setWeatherEnabled(_ enabled: Bool, using environment: AppEnvironment) {
        weatherEnabled = enabled
        environment.setRideWeatherEnabled(enabled)
    }

    /// „Pokazuj instrukcję noszenia telefonu”: włączenie przywraca instrukcję ukrytą przez „Nie pokazuj więcej”.
    func setWearHintShown(_ shown: Bool, using environment: AppEnvironment) {
        wearHintShown = shown
        environment.settings.rideWearHintHidden = !shown
    }
}

// MARK: - Ekran

struct RideSettingsView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @State private var model: RideSettingsModel
    @State private var confirmingDiscard = false
    @State private var banner: String?

    init(model: RideSettingsModel? = nil) {
        self._model = State(initialValue: model ?? RideSettingsModel())
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.cardPadding) {
                RideSecondaryText(environment.workMode == .standalone ? "ride_settings_scope_standalone" : "ride_settings_scope_online")

                SectionHeader("ride_settings_thresholds_header")
                RideSecondaryText("ride_desc_thresholds")
                ForEach(RideField.thresholds) { fieldView($0) }

                SectionHeader("ride_settings_load_header")
                ForEach(RideField.load) { fieldView($0) }

                if let example = model.example { RideExampleCard(example: example) }
                if let error = model.error { RideErrorText(text: error) }

                SectionHeader("ride_settings_training_type")
                RideSecondaryText("ride_settings_training_type_hint")
                trainingTypes

                SectionHeader("ride_settings_other_header")
                toggle(
                    "ride_settings_weather", "ride_settings_weather_hint", id: "ride-settings-weather",
                    isOn: Binding(get: { model.weatherEnabled }, set: { model.setWeatherEnabled($0, using: environment) })
                )
                toggle(
                    "ride_settings_wear_hint", "ride_settings_wear_hint_hint", id: "ride-settings-wear-hint",
                    isOn: Binding(get: { model.wearHintShown }, set: { model.setWearHintShown($0, using: environment) })
                )
            }
            .padding(Spacing.screenEdge)
        }
        .scrollDismissesKeyboard(.interactively)
        .overlay(alignment: .bottom) {
            if let banner {
                SaveBanner(message: banner, undo: nil) { self.banner = nil }.padding(.bottom, Spacing.between)
            }
        }
        .animation(.default, value: banner)
        .safeAreaInset(edge: .bottom) {
            FormSaveBar(isSaving: model.busy || !model.loaded) { save() }
                .accessibilityIdentifier("ride-settings-save")
        }
        .background(HorselyColor.background)
        .navigationTitle(tr("ride_settings_title"))
        .navigationBarTitleDisplayMode(.inline)
        // Z niezapisanymi zmianami przycisk i gest „wstecz” systemu znikają — wyjście pyta o porzucenie (FR-M-WPI-07).
        .navigationBarBackButtonHidden(model.dirty)
        .toolbar {
            if model.dirty {
                ToolbarItem(placement: .topBarLeading) {
                    Button { confirmingDiscard = true } label: { Image(systemName: "chevron.backward") }
                        .accessibilityLabel(tr("common_back"))
                        .accessibilityIdentifier("ride-settings-back")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(tr("common_save")) { save() }.disabled(!model.loaded || model.busy).accessibilityIdentifier("ride-settings-save-nav")
            }
        }
        .confirmationDialog(tr("common_discard_title"), isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button(tr("common_discard_confirm"), role: .destructive) { dismiss() }
            Button(tr("common_discard_keep"), role: .cancel) {}
        } message: {
            Text("common_discard_message")
        }
        .task {
            model.loadSwitches(using: environment)
            await model.observe(using: environment)
        }
        .task(id: environment.dataRevision) { await model.loadTypes(using: environment) }
    }

    private func save() {
        Task {
            if let message = await model.save(using: environment) { banner = message }
        }
    }

    /// Pole parametru z opisem z PAR-02 pod spodem (progi mają jeden wspólny opis nad polami).
    private func fieldView(_ field: RideField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            RideNumberField(
                field: field,
                text: Binding(get: { model.texts[field] ?? "" }, set: { model.setText(field, $0) }),
                error: model.errors[field].map { RideTexts.error($0) },
                enabled: model.loaded && !model.busy
            )
            if let key = field.descriptionKey { RideSecondaryText(key) }
        }
    }

    @ViewBuilder
    private var trainingTypes: some View {
        let unavailable = model.unavailableType
        if model.trainingTypes.isEmpty && unavailable == nil {
            if model.typesLoaded { Text("ride_settings_training_type_empty").font(.subheadline) }
        } else {
            FlowLayout {
                ForEach(model.trainingTypes, id: \.id) { type in
                    FilterChip(text: type.value, selected: model.trainingTypeId == type.id, identifier: "ride-type-\(type.id)") {
                        model.selectTrainingType(type.id)
                    }
                }
                if let unavailable {
                    FilterChip(text: RideTexts.unavailable(unavailable), selected: true, identifier: "ride-type-unavailable") {}
                }
            }
            .accessibilityElement(children: .contain)
        }
        if unavailable != nil { RideErrorText(text: tr("ride_settings_training_type_unavailable_hint")) }
    }

    private func toggle(_ title: LocalizedStringKey, _ hint: LocalizedStringKey, id: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(hint).font(.subheadline).foregroundStyle(HorselyColor.onSurfaceVariant)
            }
        }
        .tint(HorselyColor.primary)
        .frame(minHeight: Spacing.minTouchTarget)
        .accessibilityIdentifier(id)
    }
}

// MARK: - Wspólne elementy

/// Opis pod nagłówkiem albo polem (tekst drugorzędny).
struct RideSecondaryText: View {
    let key: String

    init(_ key: String) { self.key = key }

    var body: some View {
        Text(LocalizedStringKey(key))
            .font(.subheadline)
            .foregroundStyle(HorselyColor.onSurfaceVariant)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Błąd zapisu pod formularzem.
struct RideErrorText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(HorselyColor.error)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("ride-error")
    }
}

/// Przykład liczony na żywo z wag (PAR-02).
struct RideExampleCard: View {
    let example: String

    var body: some View {
        InfoCard(tone: .neutral) {
            VStack(alignment: .leading, spacing: 4) {
                Text("ride_settings_example_header").font(.subheadline.weight(.semibold))
                Text(example).font(.subheadline).accessibilityIdentifier("ride-example")
                Text("ride_example_rest").font(.footnote)
            }
        }
    }
}

/// Pole liczbowe parametru jazdy (jak obramowane pole Androida): etykieta z jednostką, klawiatura liczbowa, błąd albo podpowiedź
/// pod polem, opcjonalnie przycisk „Przywróć domyślne” przy wpisanej wartości.
struct RideNumberField: View {
    let field: RideField
    @Binding var text: String
    var error: String?
    var supporting: String?
    var enabled: Bool
    var restore: (() -> Void)?
    /// Tekst w polu — osobno od `text`, żeby przycięty wpis (najwięcej 10 znaków) od razu był widoczny w polu.
    @State private var draft: String

    init(field: RideField, text: Binding<String>, error: String? = nil, supporting: String? = nil, enabled: Bool = true, restore: (() -> Void)? = nil) {
        self.field = field
        self._text = text
        self.error = error
        self.supporting = supporting
        self.enabled = enabled
        self.restore = restore
        self._draft = State(initialValue: text.wrappedValue)
    }

    private var label: String { RideTexts.inputLabel(field) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.footnote)
                .foregroundStyle(error == nil ? HorselyColor.onSurfaceVariant : HorselyColor.error)
                .accessibilityHidden(true)
            HStack(spacing: 4) {
                TextField("", text: $draft)
                    .keyboardType(field.isWhole ? .numberPad : .decimalPad)
                    .disabled(!enabled)
                    .frame(minHeight: Spacing.minTouchTarget)
                    .accessibilityLabel(label)
                    .accessibilityHint(error ?? supporting ?? "")
                    .accessibilityIdentifier("ride-field-\(field.rawValue)")
                if let restore {
                    Button(action: restore) {
                        HIcon(name: "close", size: 20).frame(width: Spacing.minTouchTarget, height: Spacing.minTouchTarget)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(HorselyColor.onSurfaceVariant)
                    .disabled(!enabled)
                    .accessibilityLabel(tr("horse_ride_profile_restore_field", RideTexts.label(field)))
                    .accessibilityIdentifier("ride-restore-\(field.rawValue)")
                }
            }
            .padding(.leading, Spacing.cardPadding)
            .padding(.trailing, restore == nil ? Spacing.cardPadding : 0)
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(error == nil ? HorselyColor.outline : HorselyColor.error, lineWidth: error == nil ? 1 : 2)
            }
            if let error {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    HIcon(name: "warning", size: 16)
                    Text(error)
                }
                .font(.footnote)
                .foregroundStyle(HorselyColor.error)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("ride-field-error-\(field.rawValue)")
            } else if let supporting {
                Text(supporting).font(.footnote).foregroundStyle(HorselyColor.onSurfaceVariant)
            }
        }
        .onChange(of: draft) { _, value in
            let limited = RideFieldInput.limited(value)
            if limited != value { draft = limited }
            if limited != text { text = limited }
        }
        .onChange(of: text) { _, value in
            if value != draft { draft = value }
        }
        .onAppear { draft = text }
    }
}
