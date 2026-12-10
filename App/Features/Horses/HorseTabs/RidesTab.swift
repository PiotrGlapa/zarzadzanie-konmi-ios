import HorselyCore
import HorselyKit
import SwiftUI

// Zakładka „Jazdy” karty konia — „Jazdy: chody i obciążenie” (PAR-04, PAR-05): port `HorseRideProfileSection.kt` i
// `HorseRideProfileViewModel.kt` z Androida 3.0.2.

/// Własne parametry jazd konia: tabela wartości (własna albo odziedziczona z „domyślne”), „Ustaw własne” otwiera edycję (puste pole
/// dziedziczy), „Przywróć domyślne” czyści pole (w edycji) albo wszystkie własne wartości naraz (w widoku). Trzyma go karta konia, więc
/// wpisane wartości przeżywają zmianę zakładki.
@MainActor
@Observable
final class HorseRidesModel {
    let horseId: String
    private(set) var defaults = RideDefaults.builtIn
    /// Własne wartości konia; `nil` — koń dziedziczy wszystko.
    private(set) var profile: RideProfile?
    private(set) var editing = false
    private(set) var texts: [RideField: String] = [:]
    private(set) var errors: [RideField: RideFieldError] = [:]
    private(set) var error: String?
    private(set) var busy = false
    /// Program bez wersji rekordów (tryb zgodności 1.x).
    private(set) var compatibility = false
    private var defaultsLoaded = false
    private var profileLoaded = false

    init(horseId: String) {
        self.horseId = horseId
    }

    var loaded: Bool { defaultsLoaded && profileLoaded }

    var rows: [RideFieldValue] { RideFieldInput.values(profile, defaults) }

    /// Przykład PAR-02 z wartościami konia: w edycji z wpisanych wag (puste pole = wartość domyślna), inaczej z obowiązujących.
    var example: String? {
        editing ? RideFieldInput.exampleText(texts, fallback: defaults.load) : RideParameters.exampleText(RideParameters.resolve(defaults, profile).load)
    }

    /// Jak `LocalCanChange` Androida: zmiany niedostępne tylko przy programie bez wersji rekordów, gdy jest problem z połączeniem.
    func canChange(connectionProblem: Bool) -> Bool { !compatibility || !connectionProblem }

    // MARK: Odczyt

    func load(using environment: AppEnvironment) async {
        if let defaults = try? await environment.rideSettings.currentDefaults() { apply(defaults: defaults) }
        do {
            apply(profile: try await environment.rideSettings.currentProfile(horseId: horseId))
        } catch {
            // Nieudany odczyt: zakładka czeka na dane.
        }
        await loadCompatibility(using: environment)
    }

    func observeDefaults(using environment: AppEnvironment) async {
        do {
            for try await value in environment.rideSettings.defaults() { apply(defaults: value) }
        } catch {
            // Nieudany odczyt: zostają ostatnie wartości.
        }
    }

    func observeProfile(using environment: AppEnvironment) async {
        do {
            for try await value in environment.rideSettings.profile(horseId: horseId) { apply(profile: value) }
        } catch {
            // Nieudany odczyt: zostają ostatnie wartości.
        }
    }

    func loadCompatibility(using environment: AppEnvironment) async {
        guard environment.workMode == .online else {
            compatibility = false
            return
        }
        compatibility = (try? await environment.store.read { try $0.pairingInfo() })?.unversioned ?? false
    }

    private func apply(defaults: RideDefaults) {
        self.defaults = defaults
        defaultsLoaded = true
    }

    private func apply(profile: RideProfile?) {
        self.profile = profile
        profileLoaded = true
    }

    // MARK: Edycja

    /// „Ustaw własne”: edycja zaczyna od własnych wartości konia (pola bez własnej wartości są puste).
    func startEditing() {
        editing = true
        texts = RideFieldInput.textsOf(profile)
        errors = [:]
        error = nil
    }

    func cancelEditing() {
        editing = false
        errors = [:]
        error = nil
    }

    func setText(_ field: RideField, _ value: String) {
        texts[field] = RideFieldInput.limited(value)
        errors[field] = nil
        error = nil
    }

    /// „Przywróć domyślne” przy polu: pole puste = koń dziedziczy (zapisze się dopiero z „Zapisz”).
    func restoreField(_ field: RideField) { setText(field, "") }

    /// - Returns: komunikat do banera; `nil`, gdy nic nie zapisano.
    func save(using environment: AppEnvironment) async -> String? {
        guard !busy, editing else { return nil }
        let read = RideFieldInput.profileFrom(texts, defaults)
        guard let edited = read.profile else {
            errors = read.errors
            error = nil
            return nil
        }
        return await persist(edited.isEmpty ? nil : edited, using: environment)
    }

    /// „Przywróć domyślne” w widoku: koń dziedziczy wszystko — zapis od razu.
    func restoreAll(using environment: AppEnvironment) async -> String? {
        guard !busy else { return nil }
        return await persist(nil, using: environment)
    }

    private func persist(_ value: RideProfile?, using environment: AppEnvironment) async -> String? {
        busy = true
        errors = [:]
        error = nil
        let horseId = self.horseId
        let outcome = await environment.saveRide { try await environment.rideSettings.saveProfile(horseId: horseId, profile: value) }
        busy = false
        switch outcome {
        case let .rejected(text, fields):
            errors = RideFieldInput.fieldErrors(fields)
            error = text
            return nil
        case let .saved(message):
            editing = false
            profile = value
            return message
        }
    }
}

struct RidesTab: View {
    @Environment(AppEnvironment.self) private var environment
    let model: HorseRidesModel
    /// Komunikat po zapisie — baner pokazuje karta konia.
    let onMessage: (String) -> Void

    private var canChange: Bool {
        model.canChange(connectionProblem: environment.workMode == .online && environment.connection.problem != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            Text("ride_settings_title")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            RideSecondaryText("horse_ride_profile_intro")
            if model.loaded {
                if model.editing {
                    editor
                } else {
                    // Tabela wartości na całą szerokość, jak listy innych zakładek.
                    DividedList(model.rows) { RideValueRow(value: $0) }
                        .padding(.horizontal, -Spacing.screenEdge)
                }
                if let example = model.example { RideExampleCard(example: example) }
                if let error = model.error { RideErrorText(text: error) }
                if !canChange {
                    Text("horse_ride_profile_blocked").font(.footnote).foregroundStyle(HorselyColor.onSurfaceVariant)
                }
                buttons
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, Spacing.between)
        .task { await model.observeDefaults(using: environment) }
        .task { await model.observeProfile(using: environment) }
        .task(id: environment.dataRevision) { await model.loadCompatibility(using: environment) }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: Spacing.between) {
            Text("horse_ride_profile_edit_hint").font(.subheadline)
            RideSecondaryText("ride_desc_thresholds")
            ForEach(RideField.allCases) { editField($0) }
        }
    }

    /// Puste pole podpowiada wartość domyślną („7 km/h (domyślne)”), wpisane — ma „Przywróć domyślne” przy polu.
    private func editField(_ field: RideField) -> some View {
        let text = model.texts[field] ?? ""
        let blank = text.trimmingCharacters(in: .whitespaces).isEmpty
        let standard = RideTexts.value(field, RideFieldInput.defaultText(model.defaults, field))
        return VStack(alignment: .leading, spacing: 4) {
            RideNumberField(
                field: field,
                text: Binding(get: { model.texts[field] ?? "" }, set: { model.setText(field, $0) }),
                error: model.errors[field].map { RideTexts.error($0) },
                supporting: tr(blank ? "ride_value_default" : "ride_value_default_is", standard),
                enabled: !model.busy,
                restore: blank ? nil : { model.restoreField(field) }
            )
            if let key = field.descriptionKey { RideSecondaryText(key) }
        }
    }

    private var buttons: some View {
        FlowLayout {
            if model.editing {
                primaryButton("common_save", disabled: model.busy, id: "ride-profile-save") { run { await model.save(using: environment) } }
                Button { model.cancelEditing() } label: { Text("common_cancel").frame(minHeight: Spacing.minTouchTarget - 14) }
                    .buttonStyle(.bordered)
                    .tint(HorselyColor.primary)
                    .disabled(model.busy)
                    .frame(minHeight: Spacing.minTouchTarget)
                    .accessibilityIdentifier("ride-profile-cancel")
            } else {
                primaryButton("horse_ride_profile_set_own", disabled: !canChange || model.busy, id: "ride-profile-set-own") { model.startEditing() }
                Button { run { await model.restoreAll(using: environment) } } label: {
                    Text("horse_ride_profile_restore").padding(.horizontal, Spacing.between).frame(minHeight: Spacing.minTouchTarget)
                }
                .foregroundStyle(HorselyColor.primary)
                .disabled(!canChange || model.busy || model.profile == nil)
                .opacity(!canChange || model.busy || model.profile == nil ? 0.4 : 1)
                .accessibilityIdentifier("ride-profile-restore")
            }
        }
    }

    private func primaryButton(_ title: LocalizedStringKey, disabled: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, Spacing.screenEdge)
                .frame(minHeight: Spacing.minTouchTarget)
        }
        .buttonStyle(.primaryFilled)
        .disabled(disabled)
        .accessibilityIdentifier(id)
    }

    private func run(_ work: @escaping @MainActor () async -> String?) {
        Task {
            if let message = await work() { onMessage(message) }
        }
    }
}

/// Wiersz tabeli: nazwa parametru po lewej, wartość po prawej (przy dużym tekście dostępności — wartość pod nazwą). Wartość
/// własna jest pogrubiona, odziedziczona — przygaszona z dopiskiem „domyślne”. Czytnik ekranu czyta wiersz jako całość.
struct RideValueRow: View {
    let value: RideFieldValue
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Przy największych rozmiarach tekstu dwie kolumny łamałyby słowa w środku.
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: Spacing.beforeSection))
        layout {
            Text(RideTexts.label(value.field))
                .font(.body)
                .foregroundStyle(HorselyColor.onBackground)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: stacked ? .leading : .trailing, spacing: 2) {
                Text(RideTexts.value(value.field, value.text))
                    .font(.body.weight(value.isOwn ? .semibold : .regular))
                    .foregroundStyle(value.isOwn ? HorselyColor.onBackground : HorselyColor.onSurfaceVariant)
                if !value.isOwn {
                    Text("ride_default_marker").font(.caption.weight(.medium)).foregroundStyle(HorselyColor.onSurfaceVariant)
                }
            }
            .multilineTextAlignment(stacked ? .leading : .trailing)
            .frame(maxWidth: stacked ? .infinity : nil, alignment: .leading)
        }
        .padding(.horizontal, Spacing.screenEdge)
        .padding(.vertical, Spacing.between)
        .frame(minHeight: Spacing.minTouchTarget)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ride-value-\(value.field.rawValue)")
    }
}
