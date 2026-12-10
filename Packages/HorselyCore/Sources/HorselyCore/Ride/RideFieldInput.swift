// Pola formularzy parametrów jazd (PAR-01…PAR-05) — port `RideParameterFields.kt` z aplikacji na Androida 3.0.2: dziewięć pól w kolejności
// ekranu, zamiana tekstów na wartości i z powrotem, błędy przy polach, przykład z PAR-02. Teksty (etykiety, jednostki, komunikaty zapisu
// liczby) to klucze `strings.xml` — tłumaczy je aplikacja.

import Foundation

/// Rodzaj wartości pola parametrów jazd: wyznacza jednostkę, sposób wyświetlania i klawiaturę.
public enum RideFieldKind: Sendable {
    case speed, weight, climb, percent, points

    /// Klucz tekstu „wartość z jednostką” (`7 km/h`, `+30%`, `60 pkt`); `nil` — waga bez jednostki.
    public var valueKey: String? {
        switch self {
        case .speed: "ride_value_kmh"
        case .weight: nil
        case .climb: "ride_value_climb"
        case .percent: "ride_value_warn"
        case .points: "ride_value_points"
        }
    }

    /// Klucz jednostki w etykiecie pola do wpisywania; `nil` — waga bez jednostki.
    public var unitKey: String? {
        switch self {
        case .speed: "ride_unit_kmh"
        case .weight: nil
        case .climb: "ride_unit_climb"
        case .percent: "ride_unit_percent"
        case .points: "ride_unit_points"
        }
    }
}

/// Dziewięć parametrów jazd w kolejności ekranu. `rawValue` to nazwa pola w kontrakcie serwera (`RideProfile`, ustawienia domyślne) —
/// po niej błędy walidacji wracają do pól.
public enum RideField: String, CaseIterable, Hashable, Sendable, Identifiable {
    case stopMax = "gaitStopMaxKmh"
    case walkMax = "gaitWalkMaxKmh"
    case trotMax = "gaitTrotMaxKmh"
    case weightWalk = "loadWeightWalk"
    case weightTrot = "loadWeightTrot"
    case weightCanter = "loadWeightCanter"
    case climb = "loadClimbPer10m"
    case warn = "loadWarnPercent"
    case heavy = "heavyRidePoints"

    public var id: String { rawValue }

    public static let thresholds: [RideField] = [.stopMax, .walkMax, .trotMax]
    public static let load: [RideField] = [.weightWalk, .weightTrot, .weightCanter, .climb, .warn, .heavy]

    public var kind: RideFieldKind {
        switch self {
        case .stopMax, .walkMax, .trotMax: .speed
        case .weightWalk, .weightTrot, .weightCanter: .weight
        case .climb: .climb
        case .warn: .percent
        case .heavy: .points
        }
    }

    /// Pole całkowite (próg ostrzeżenia, ciężka jazda); pozostałe są dziesiętne.
    public var isWhole: Bool { kind == .percent || kind == .points }

    public var labelKey: String {
        switch self {
        case .stopMax: "ride_param_stop"
        case .walkMax: "ride_param_walk"
        case .trotMax: "ride_param_trot"
        case .weightWalk: "ride_param_weight_walk"
        case .weightTrot: "ride_param_weight_trot"
        case .weightCanter: "ride_param_weight_canter"
        case .climb: "ride_param_climb"
        case .warn: "ride_param_warn"
        case .heavy: "ride_param_heavy"
        }
    }

    /// Opis z tabeli PAR-02 pod polem; progi chodów mają jeden wspólny opis nad polami (`ride_desc_thresholds`).
    public var descriptionKey: String? {
        switch self {
        case .stopMax, .walkMax, .trotMax: nil
        case .weightWalk: "ride_desc_weight_walk"
        case .weightTrot: "ride_desc_weight_trot"
        case .weightCanter: "ride_desc_weight_canter"
        case .climb: "ride_desc_climb"
        case .warn: "ride_desc_warn"
        case .heavy: "ride_desc_heavy"
        }
    }

    /// Pole dla klucza z błędu walidacji (`gaitWalkMaxKmh` albo `rideProfile.gaitWalkMaxKmh`).
    public static func of(key: String) -> RideField? {
        RideField(rawValue: key.hasPrefix("rideProfile.") ? String(key.dropFirst("rideProfile.".count)) : key)
    }
}

/// Błąd pola: klucz komunikatu z zasobów (zły zapis liczby) albo tekst z reguł (`RideParameters.validate`, odpowiedź programu).
public enum RideFieldError: Hashable, Sendable {
    case resource(String)
    case message(String)
}

/// Wiersz tabeli widoku konia: wartość obowiązująca (bez jednostki) i czy koń ustawił ją sam.
public struct RideFieldValue: Hashable, Sendable, Identifiable {
    public let field: RideField
    public let text: String
    public let isOwn: Bool

    public var id: String { field.rawValue }
}

/// Zamiana tekstów pól na wartości i z powrotem. Liczby dziesiętne przyjmują przecinek i kropkę, a pokazywane są z przecinkiem i bez
/// zbędnych zer. Puste pole w profilu konia znaczy „dziedziczy”, w ustawieniach domyślnych jest błędem — to rozstrzyga wywołujący.
public enum RideFieldInput {
    /// Najwięcej znaków w polu — nikt nie wpisuje dłuższej liczby.
    public static let maxLength = 10

    public static func limited(_ text: String) -> String { String(text.prefix(maxLength)) }

    public static func format(_ value: Decimal) -> String { RideParameters.number(value) }

    // MARK: Teksty z wartości

    /// Teksty pól z własnych wartości konia (brak profilu albo pole `nil` — puste pole).
    public static func textsOf(_ profile: RideProfile?) -> [RideField: String] {
        let p = profile ?? RideProfile()
        func text(_ field: RideField) -> String {
            switch field {
            case .stopMax: p.gaitStopMaxKmh.map { format($0) } ?? ""
            case .walkMax: p.gaitWalkMaxKmh.map { format($0) } ?? ""
            case .trotMax: p.gaitTrotMaxKmh.map { format($0) } ?? ""
            case .weightWalk: p.loadWeightWalk.map { format($0) } ?? ""
            case .weightTrot: p.loadWeightTrot.map { format($0) } ?? ""
            case .weightCanter: p.loadWeightCanter.map { format($0) } ?? ""
            case .climb: p.loadClimbPer10m.map { format($0) } ?? ""
            case .warn: p.loadWarnPercent.map { String($0) } ?? ""
            case .heavy: p.heavyRidePoints.map { String($0) } ?? ""
            }
        }
        return Dictionary(uniqueKeysWithValues: RideField.allCases.map { ($0, text($0)) })
    }

    /// Teksty pól z ustawień domyślnych.
    public static func textsOf(_ defaults: RideDefaults) -> [RideField: String] {
        Dictionary(uniqueKeysWithValues: RideField.allCases.map { ($0, defaultText(defaults, $0)) })
    }

    /// Wartość domyślna pola jako tekst (bez jednostki).
    public static func defaultText(_ defaults: RideDefaults, _ field: RideField) -> String {
        switch field {
        case .stopMax: format(defaults.gaitStopMaxKmh)
        case .walkMax: format(defaults.gaitWalkMaxKmh)
        case .trotMax: format(defaults.gaitTrotMaxKmh)
        case .weightWalk: format(defaults.loadWeightWalk)
        case .weightTrot: format(defaults.loadWeightTrot)
        case .weightCanter: format(defaults.loadWeightCanter)
        case .climb: format(defaults.loadClimbPer10m)
        case .warn: String(defaults.loadWarnPercent)
        case .heavy: String(defaults.heavyRidePoints)
        }
    }

    /// Wiersze tabeli konia: pole po polu wartość własna albo odziedziczona z ustawień domyślnych.
    public static func values(_ profile: RideProfile?, _ defaults: RideDefaults) -> [RideFieldValue] {
        let own = textsOf(profile)
        return RideField.allCases.map { field in
            let text = own[field] ?? ""
            return RideFieldValue(field: field, text: text.isEmpty ? defaultText(defaults, field) : text, isOwn: !text.isEmpty)
        }
    }

    // MARK: Wartości z tekstów

    /// Własne wartości konia z tekstów pól (puste pole = dziedziczy) po walidacji z ustawieniami domyślnymi: profil (pusty, gdy koń
    /// dziedziczy wszystko) albo `nil` z błędami przy polach. Zły zapis liczby i błąd zakresu w różnych polach pokazują się razem.
    public static func profileFrom(_ texts: [RideField: String], _ defaults: RideDefaults) -> (profile: RideProfile?, errors: [RideField: RideFieldError]) {
        let parsed = parse(texts)
        let errors = fieldErrors(RideParameters.validate(parsed.profile, defaults)).merging(parsed.errors) { _, new in new }
        return errors.isEmpty ? (parsed.profile, [:]) : (nil, errors)
    }

    /// Ustawienia domyślne z tekstów pól po walidacji: wszystkie wartości są wymagane (puste pole = błąd). Zwraca ustawienia (z `base`:
    /// rodzaj treningu i wersja) albo `nil` z błędami przy polach. Pole z błędem zapisu nie wchodzi do sprawdzania zakresów i kolejności
    /// progów (liczy się wtedy wartość z `base`), więc błędy różnych pól pokazują się razem.
    public static func defaultsFrom(_ texts: [RideField: String], base: RideDefaults) -> (defaults: RideDefaults?, errors: [RideField: RideFieldError]) {
        let parsed = parse(texts)
        let missing = RideField.allCases.filter { parsed.errors[$0] == nil && isBlank(texts[$0]) }
        var candidate = base
        let profile = parsed.profile
        candidate.gaitStopMaxKmh = profile.gaitStopMaxKmh ?? base.gaitStopMaxKmh
        candidate.gaitWalkMaxKmh = profile.gaitWalkMaxKmh ?? base.gaitWalkMaxKmh
        candidate.gaitTrotMaxKmh = profile.gaitTrotMaxKmh ?? base.gaitTrotMaxKmh
        candidate.loadWeightWalk = profile.loadWeightWalk ?? base.loadWeightWalk
        candidate.loadWeightTrot = profile.loadWeightTrot ?? base.loadWeightTrot
        candidate.loadWeightCanter = profile.loadWeightCanter ?? base.loadWeightCanter
        candidate.loadClimbPer10m = profile.loadClimbPer10m ?? base.loadClimbPer10m
        candidate.loadWarnPercent = profile.loadWarnPercent ?? base.loadWarnPercent
        candidate.heavyRidePoints = profile.heavyRidePoints ?? base.heavyRidePoints
        var errors = fieldErrors(RideParameters.validate(candidate)).merging(parsed.errors) { _, new in new }
        for field in missing { errors[field] = .resource("ride_error_required") }
        return errors.isEmpty ? (candidate, [:]) : (nil, errors)
    }

    /// Błędy reguł jako błędy przy polach; klucze spoza dziewięciu pól są pomijane (dojdą do użytkownika w ogólnym komunikacie).
    public static func fieldErrors(_ problems: RideFieldErrors) -> [RideField: RideFieldError] {
        fieldErrors(problems.dictionary.mapValues { [$0] })
    }

    /// Błędy z odpowiedzi reguł albo programu (`klucz pola` → komunikaty).
    public static func fieldErrors(_ problems: [String: [String]]) -> [RideField: RideFieldError] {
        var result: [RideField: RideFieldError] = [:]
        for (key, messages) in problems {
            if let field = RideField.of(key: key) { result[field] = .message(messages.joined(separator: " ")) }
        }
        return result
    }

    /// Przykład z PAR-02 liczony z wag wpisanych w polach (puste pole bierze wartość z `fallback` — wartość domyślną konia; bez `fallback`
    /// puste pole albo zły zapis liczby wyłączają przykład, czyli `nil`).
    public static func exampleText(_ texts: [RideField: String], fallback: LoadParams?) -> String? {
        func value(_ field: RideField, _ inherited: Decimal?) -> Decimal? {
            switch entry(field, texts[field] ?? "") {
            case let .decimal(value): value
            case .empty: inherited
            default: nil
            }
        }
        guard let walk = value(.weightWalk, fallback?.weightWalk), let trot = value(.weightTrot, fallback?.weightTrot),
              let canter = value(.weightCanter, fallback?.weightCanter), let climb = value(.climb, fallback?.climbPer10m) else { return nil }
        return RideParameters.exampleText(LoadParams(weightWalk: walk, weightTrot: trot, weightCanter: canter, climbPer10m: climb))
    }

    // MARK: Odczyt tekstu pola

    private enum Entry {
        case empty, invalid
        case decimal(Decimal)
        case whole(Int)
    }

    private static func isBlank(_ text: String?) -> Bool {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func isDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }

    private static func entry(_ field: RideField, _ raw: String) -> Entry {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return .empty }
        let negative = text.hasPrefix("-")
        let unsigned = negative ? text.dropFirst() : Substring(text)
        if field.isWhole {
            guard isDigits(unsigned) else { return .invalid }
            // Liczba spoza zakresu 32 bitów zostaje na jego krańcu (jak w Androidzie) — i tak jest poza zakresem pola.
            let limit = negative ? Int(Int32.min) : Int(Int32.max)
            guard let number = Int(text) else { return .whole(limit) }
            return .whole(min(max(number, Int(Int32.min)), Int(Int32.max)))
        }
        // Dziesiętne: `7`, `7,`, `7,5`, `,5` (przecinek albo kropka), z opcjonalnym minusem.
        let parts = unsigned.split(omittingEmptySubsequences: false) { $0 == "," || $0 == "." }
        guard parts.count <= 2 else { return .invalid }
        let integer = parts[0]
        let fraction = parts.count == 2 ? parts[1] : ""
        guard (integer.isEmpty || isDigits(integer)), (fraction.isEmpty || isDigits(fraction)), !(integer.isEmpty && fraction.isEmpty) else {
            return .invalid
        }
        var normalized = (negative ? "-" : "") + (integer.isEmpty ? "0" : String(integer))
        if !fraction.isEmpty { normalized += "." + String(fraction) }
        guard let value = DecimalText.parse(normalized) else { return .invalid }
        return .decimal(value)
    }

    /// Własne wartości z tekstów pól (puste lub źle zapisane → `nil`) i błędy zapisu liczb.
    private static func parse(_ texts: [RideField: String]) -> (profile: RideProfile, errors: [RideField: RideFieldError]) {
        var errors: [RideField: RideFieldError] = [:]
        func decimal(_ field: RideField) -> Decimal? {
            switch entry(field, texts[field] ?? "") {
            case let .decimal(value): return value
            case .invalid: errors[field] = .resource("ride_error_number")
            default: break
            }
            return nil
        }
        func whole(_ field: RideField) -> Int? {
            switch entry(field, texts[field] ?? "") {
            case let .whole(value): return value
            case .invalid: errors[field] = .resource("ride_error_integer")
            default: break
            }
            return nil
        }
        let profile = RideProfile(
            gaitStopMaxKmh: decimal(.stopMax), gaitWalkMaxKmh: decimal(.walkMax), gaitTrotMaxKmh: decimal(.trotMax),
            loadWeightWalk: decimal(.weightWalk), loadWeightTrot: decimal(.weightTrot), loadWeightCanter: decimal(.weightCanter),
            loadClimbPer10m: decimal(.climb), loadWarnPercent: whole(.warn), heavyRidePoints: whole(.heavy)
        )
        return (profile, errors)
    }
}
