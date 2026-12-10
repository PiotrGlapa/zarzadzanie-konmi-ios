import HorselyCore
import HorselyKit
import SwiftUI
import XCTest
@testable import Horsely

/// Dane testów ustawień jazd: tryb samodzielny z domyślnymi słownikami, konie jak na innych zrzutach, „Grom” z własnym progiem
/// stępa 8 km/h i wagą kłusa 2,5.
@MainActor
private enum RideSettingsFixtures {
    static let ownProfile = RideProfile(gaitWalkMaxKmh: 8, loadWeightTrot: Decimal(string: "2.5")!)

    static func seed(_ environment: AppEnvironment, profile: RideProfile? = ownProfile) async throws -> LocalHorse {
        await environment.prepareStore()
        let horses = try await SnapshotHorses.seed(environment)
        let grom = try XCTUnwrap(horses.first { $0.name == "Grom" })
        if let profile { _ = try await environment.rideSettings.saveProfile(horseId: grom.id, profile: profile) }
        return grom
    }

    static func ridesModel(_ environment: AppEnvironment, horseId: String) async -> HorseRidesModel {
        let model = HorseRidesModel(horseId: horseId)
        await model.load(using: environment)
        return model
    }

    static func settingsModel(_ environment: AppEnvironment) async -> RideSettingsModel {
        let model = RideSettingsModel()
        await model.load(using: environment)
        return model
    }
}

/// Zakładka „Jazdy” konia i ekran „Jazdy: chody i obciążenie” (Task 27 = [PLAN-A] Task 26 Step 1; testy `RideSettingsScreenTest`,
/// `HorseRideProfileSectionTest` i modeli Androida 3.0.2) — teksty, zachowanie przycisków i zapis.
@MainActor
final class RideSettingsLogicTests: XCTestCase {
    func testValuesAndLabelsCarryTheirUnits() {
        XCTAssertEqual(RideTexts.value(.trotMax, "15"), "15 km/h")
        XCTAssertEqual(RideTexts.value(.weightTrot, "2,5"), "2,5")
        XCTAssertEqual(RideTexts.value(.climb, "1"), "1 pkt / 10 m w górę")
        XCTAssertEqual(RideTexts.value(.warn, "30"), "+30%")
        XCTAssertEqual(RideTexts.value(.heavy, "60"), "60 pkt")
        XCTAssertEqual(RideTexts.inputLabel(.walkMax), "Stęp do (km/h)")
        XCTAssertEqual(RideTexts.inputLabel(.weightWalk), "Waga stępa")
        XCTAssertEqual(RideTexts.inputLabel(.warn), "Próg ostrzeżenia (%)")
        XCTAssertEqual(RideTexts.error(.resource("ride_error_number")), "Wpisz liczbę, np. 7 albo 7,5.")
        XCTAssertEqual(RideTexts.unavailable(.inactive("Teren")), "Teren (nieaktywny)")
        XCTAssertEqual(RideTexts.unavailable(.missing), "Rodzaj niedostępny")
    }

    /// Android: `inherited field shows default suffix` ([WYM] 10.5: „kłus do 15 km/h (domyślne)” przy własnym stępie 8).
    func testInheritedFieldShowsDefaultSuffix() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        let grom = try await RideSettingsFixtures.seed(environment, profile: RideProfile(gaitWalkMaxKmh: 8))
        let model = await RideSettingsFixtures.ridesModel(environment, horseId: grom.id)

        XCTAssertTrue(model.loaded)
        let walk = try XCTUnwrap(model.rows.first { $0.field == .walkMax })
        let trot = try XCTUnwrap(model.rows.first { $0.field == .trotMax })
        XCTAssertEqual(RideTexts.value(.walkMax, walk.text), "8 km/h")
        XCTAssertTrue(walk.isOwn)
        XCTAssertFalse(trot.isOwn)
        XCTAssertEqual("\(RideTexts.label(.trotMax)) \(tr("ride_value_default", RideTexts.value(.trotMax, trot.text)))", "Kłus do 15 km/h (domyślne)")
    }

    /// Android: `restore defaults clears field` — przy polu czyści wpis, w widoku usuwa wszystkie własne wartości od razu.
    func testRestoreDefaultsClearsField() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        let grom = try await RideSettingsFixtures.seed(environment)
        let model = await RideSettingsFixtures.ridesModel(environment, horseId: grom.id)

        model.startEditing()
        XCTAssertEqual(model.texts[.walkMax], "8")
        XCTAssertEqual(model.texts[.trotMax], "")
        model.restoreField(.walkMax)
        XCTAssertEqual(model.texts[.walkMax], "")
        var message = await model.save(using: environment)
        XCTAssertEqual(message, "Zapisano")
        XCTAssertFalse(model.editing)
        var saved = try await environment.rideSettings.currentProfile(horseId: grom.id)
        XCTAssertEqual(saved, RideProfile(loadWeightTrot: Decimal(string: "2.5")!))

        message = await model.restoreAll(using: environment)
        XCTAssertEqual(message, "Zapisano")
        XCTAssertNil(model.profile)
        saved = try await environment.rideSettings.currentProfile(horseId: grom.id)
        XCTAssertNil(saved)
        XCTAssertTrue(model.rows.allSatisfy { !$0.isOwn })
    }

    /// Android: `validation messages under fields` — przy błędach nic nie jest zapisywane.
    func testValidationMessagesUnderFields() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        let grom = try await RideSettingsFixtures.seed(environment, profile: nil)
        let settings = await RideSettingsFixtures.settingsModel(environment)

        settings.setText(.walkMax, "1")
        settings.setText(.warn, "30,5")
        settings.setText(.heavy, "")
        let message = await settings.save(using: environment)

        XCTAssertNil(message)
        XCTAssertEqual(settings.errors[.walkMax].map { RideTexts.error($0) }, "Próg stępa musi być większy niż próg postoju.")
        XCTAssertEqual(settings.errors[.warn].map { RideTexts.error($0) }, "Wpisz liczbę całkowitą.")
        XCTAssertEqual(settings.errors[.heavy].map { RideTexts.error($0) }, "Wpisz wartość.")
        XCTAssertTrue(settings.dirty)
        let unchanged = try await environment.rideSettings.currentDefaults()
        XCTAssertEqual(unchanged.gaitWalkMaxKmh, 7)

        settings.setText(.walkMax, "7")
        XCTAssertNil(settings.errors[.walkMax], "pisanie zdejmuje błąd pola")

        let horse = await RideSettingsFixtures.ridesModel(environment, horseId: grom.id)
        horse.startEditing()
        horse.setText(.weightWalk, "11")
        let profileMessage = await horse.save(using: environment)
        XCTAssertNil(profileMessage)
        XCTAssertEqual(horse.errors[.weightWalk].map { RideTexts.error($0) }, "Wpisz wartość od 0,1 do 10.")
        XCTAssertTrue(horse.editing)
        let profile = try await environment.rideSettings.currentProfile(horseId: grom.id)
        XCTAssertNil(profile)
    }

    /// Android: `example recomputes on input`.
    func testExampleRecomputesOnInput() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        let grom = try await RideSettingsFixtures.seed(environment, profile: RideProfile(loadWeightCanter: 4))
        let settings = await RideSettingsFixtures.settingsModel(environment)
        XCTAssertEqual(settings.example, "Jazda 40 min stępa, 20 min kłusa, 5 min galopu, 50 m podjazdu = 40 + 40 + 15 + 5 = 100 pkt")
        settings.setText(.weightTrot, "2,5")
        XCTAssertEqual(settings.example, "Jazda 40 min stępa, 20 min kłusa, 5 min galopu, 50 m podjazdu = 40 + 50 + 15 + 5 = 110 pkt")
        settings.setText(.weightTrot, "")
        XCTAssertNil(settings.example)

        let horse = await RideSettingsFixtures.ridesModel(environment, horseId: grom.id)
        XCTAssertEqual(horse.example, "Jazda 40 min stępa, 20 min kłusa, 5 min galopu, 50 m podjazdu = 40 + 40 + 20 + 5 = 105 pkt")
        horse.startEditing()
        horse.setText(.weightTrot, "2,5")
        XCTAssertEqual(horse.example, "Jazda 40 min stępa, 20 min kłusa, 5 min galopu, 50 m podjazdu = 40 + 50 + 20 + 5 = 115 pkt")
        horse.cancelEditing()
        XCTAssertEqual(horse.example, "Jazda 40 min stępa, 20 min kłusa, 5 min galopu, 50 m podjazdu = 40 + 40 + 20 + 5 = 105 pkt")
    }

    /// Android: `recorded ride type picker lists active training types`; wybrany i potem zdezaktywowany rodzaj zostaje widoczny.
    func testRecordedRideTypePickerListsActiveTrainingTypes() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        await environment.prepareStore()
        let all = try await environment.entries.allDictionaryItems().filter { $0.dictionaryType == .trainingType }
        let spacer = try XCTUnwrap(all.first { $0.value == "Spacer" })
        _ = try await environment.entries.setDictionaryValueActive(id: spacer.id, value: spacer.value, active: false)
        let model = await RideSettingsFixtures.settingsModel(environment)

        XCTAssertEqual(model.trainingTypes.map(\.value), all.filter { $0.id != spacer.id && $0.isActive }.map(\.value))
        let teren = try XCTUnwrap(all.first { $0.value == "Teren" })
        XCTAssertEqual(model.trainingTypeId, teren.id, "domyślnie „Teren” po nazwie")
        XCTAssertNil(model.unavailableType)

        let lonza = try XCTUnwrap(all.first { $0.value == "Lonża" })
        model.selectTrainingType(lonza.id)
        let message = await model.save(using: environment)
        XCTAssertEqual(message, "Zapisano")
        XCTAssertFalse(model.dirty)
        let saved = try await environment.rideSettings.currentDefaults()
        XCTAssertEqual(saved.recordedRideTrainingTypeId, lonza.id)

        _ = try await environment.entries.setDictionaryValueActive(id: lonza.id, value: lonza.value, active: false)
        await model.loadTypes(using: environment)
        XCTAssertEqual(model.unavailableType, .inactive("Lonża"))
    }

    /// Fala poprawek (Task 27 nr 2): wybór rodzaju przed odczytem ustawień nic nie zmienia — nie blokuje odczytu (`dirty`) i nie zostawia
    /// ekranu bez wartości.
    func testTrainingTypeChoiceBeforeLoadingIsIgnored() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        await environment.prepareStore()
        let all = try await environment.entries.allDictionaryItems().filter { $0.dictionaryType == .trainingType }
        let lonza = try XCTUnwrap(all.first { $0.value == "Lonża" })
        let model = RideSettingsModel()

        model.selectTrainingType(lonza.id)
        XCTAssertFalse(model.dirty)
        XCTAssertNil(model.trainingTypeId)

        await model.load(using: environment)
        XCTAssertTrue(model.loaded, "odczyt dochodzi do skutku")
        XCTAssertNotEqual(model.trainingTypeId, lonza.id)
        model.selectTrainingType(lonza.id)
        XCTAssertTrue(model.dirty)
        XCTAssertEqual(model.trainingTypeId, lonza.id)
    }

    func testSwitchesActAtOnce() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        let model = await RideSettingsFixtures.settingsModel(environment)
        XCTAssertTrue(model.weatherEnabled)
        XCTAssertTrue(model.wearHintShown)

        model.setWeatherEnabled(false, using: environment)
        model.setWearHintShown(false, using: environment)

        XCTAssertFalse(environment.settings.rideWeatherEnabled)
        XCTAssertTrue(environment.settings.rideWearHintHidden)
        XCTAssertFalse(model.dirty, "przełączniki nie wymagają „Zapisz”")
    }

    /// Przeniesienia z Taska 26: zwrócone operacje są wysyłane od razu, a wynik i blokady mają komunikaty jak w Androidzie.
    func testOnlineSaveQueuesTheOperationAndSaysItWillBeSent() async throws {
        let environment = makeEnvironment(mode: .online, variant: .light)
        let model = await RideSettingsFixtures.settingsModel(environment)

        model.setText(.weightTrot, "2,5")
        let message = await model.save(using: environment)

        XCTAssertEqual(message, "Zapisano — wyślę po połączeniu z komputerem")
        XCTAssertFalse(model.dirty)
        let operations = try await environment.store.read { try $0.operations() }
        XCTAssertEqual(operations.map(\.kind), [.putRideDefaults])
    }

    func testSaveResultsAndBlocksHaveTheAndroidMessages() {
        XCTAssertEqual(RideSaveOutcome.after(.sent(resultId: nil)), .saved(message: "Zapisano"))
        XCTAssertEqual(RideSaveOutcome.after(.alreadyHandled), .saved(message: nil))
        XCTAssertEqual(RideSaveOutcome.after(.queued), .saved(message: "Zapisano — wyślę po połączeniu z komputerem"))
        XCTAssertEqual(RideSaveOutcome.after(.conflict), .saved(message: tr("common_saved_conflict")))
        let blocked = "Ta czynność nie jest już możliwa — stan wpisu w programie się zmienił. "
        XCTAssertEqual(
            RideSaveOutcome.failure(RideSettingsWriteError.inConflict),
            .rejected(error: blocked + "Najpierw rozstrzygnij konflikt tego rekordu (Więcej → Konflikty).", fields: [:])
        )
        XCTAssertEqual(RideSaveOutcome.failure(RideSettingsWriteError.projected), .rejected(error: blocked + Messages.recordNotSentYet, fields: [:]))
        XCTAssertEqual(
            RideSaveOutcome.failure(RideSettingsWriteError.unsupportedProgram), .rejected(error: blocked + Messages.programWithoutVersions, fields: [:])
        )
        XCTAssertEqual(
            RideSaveOutcome.failure(RideSettingsWriteError.rejected(.notFound(what: "Horse", id: "x"))),
            .rejected(error: "Nie znaleziono wpisu — mógł zostać usunięty w programie. Nie znaleziono rekordu", fields: [:])
        )
        XCTAssertEqual(
            RideSaveOutcome.failure(RideSettingsWriteError.rejected(.validation(errors: ["heavyRidePoints": ["A."]]))),
            .rejected(error: "Program odrzucił dane. Popraw zaznaczone pola. Dane są niepoprawne", fields: ["heavyRidePoints": ["A."]])
        )
    }

    /// Ekran „Konflikty”: rekordy jazd mają nazwę z opisu operacji i czytelne pola.
    func testRideConflictsHaveNamesAndReadableFields() {
        let mine = #"{"horseId":"h1","profile":{"gaitWalkMaxKmh":8},"createdAt":"2026-09-01T10:00:00","updatedAt":"2026-09-01T10:00:00","version":1}"#
        let conflict = Conflict(
            id: "c1", operationId: "o1", recordType: .horseRideProfile, recordId: "h1", kind: .editEdit, mine: mine, theirs: nil,
            theirsVersion: nil, detectedAt: Date(timeIntervalSince1970: 0)
        )

        XCTAssertEqual(ConflictTexts.title(conflict, summary: "Parametry jazd konia · Grom"), "Parametry jazd konia · Grom")
        XCTAssertEqual(ConflictTexts.title(conflict), "Parametry jazd konia")
        let rows = ConflictTexts.rows(conflict, names: ["h1": "Grom"])
        XCTAssertEqual(rows.map { ConflictTexts.fieldLabel($0.field, of: conflict.recordType) }, ["Koń", "profile"], "pola techniczne pominięte")
        XCTAssertEqual(rows.map(\.mine), ["Grom", "gaitWalkMaxKmh: 8"])
    }
}

/// Migawki Taska 27. Nazwa klasy zaczyna się od `Trainings…`, żeby XCTest uruchamiał ją po klasach z wzorcami dużego tytułu
/// (opis stanu UIKit w `TrainingsRideFlowSnapshotTests`); ekrany tej klasy mają tytuł mały albo nie mają go wcale.
@MainActor
final class TrainingsRideSettingsSnapshotTests: XCTestCase {
    private func tab(_ model: HorseRidesModel, _ environment: AppEnvironment, anchor: UnitPoint = .top) -> some View {
        ScrollView {
            RidesTab(model: model) { _ in }
                .padding(.horizontal, Spacing.screenEdge)
        }
        .defaultScrollAnchor(anchor)
        .background(HorselyColor.background)
        .environment(environment)
    }

    /// Android: tabela zakładki „Jazdy” — wartość własna pogrubiona, odziedziczona przygaszona z dopiskiem „domyślne”.
    func testRidesTabTableOwnBoldInheritedDimmed() async throws {
        for variant in SnapshotVariant.allCases {
            let environment = makeEnvironment(mode: .standalone, variant: variant)
            let grom = try await RideSettingsFixtures.seed(environment)
            let model = await RideSettingsFixtures.ridesModel(environment, horseId: grom.id)
            await assertSettledScreen(tab(model, environment), name: "rides-tab-table", variant: variant)
        }
        // Duży tekst: same wiersze (wartość pod nazwą) i dół zakładki z przykładem i przyciskami.
        let environment = makeEnvironment(mode: .standalone, variant: .xxxl)
        let grom = try await RideSettingsFixtures.seed(environment)
        let model = await RideSettingsFixtures.ridesModel(environment, horseId: grom.id)
        let rows = ScrollView { DividedList(model.rows) { RideValueRow(value: $0) } }.background(HorselyColor.background)
        await assertSettledScreen(rows, name: "rides-value-rows", variant: .xxxl)
        await assertSettledScreen(tab(model, environment, anchor: .bottom), name: "rides-tab-table-bottom", variant: .xxxl)
    }

    /// Edycja: pole własne z „Przywróć domyślne”, puste z podpowiedzią „(domyślne)”, błąd pod polem.
    func testRidesTabEditing() async throws {
        for variant in SnapshotVariant.allCases {
            let environment = makeEnvironment(mode: .standalone, variant: variant)
            let grom = try await RideSettingsFixtures.seed(environment)
            let model = await RideSettingsFixtures.ridesModel(environment, horseId: grom.id)
            model.startEditing()
            model.setText(.walkMax, "1")
            _ = await model.save(using: environment)
            // Przy dużym tekście góra zakładki to same opisy — migawka pokazuje dół z polami i przyciskami „Zapisz” / „Anuluj”.
            await assertSettledScreen(tab(model, environment, anchor: variant == .xxxl ? .bottom : .top), name: "rides-tab-edit", variant: variant)
        }
    }

    /// Karta konia z wybraną zakładką „Jazdy” (zaraz po „Treningach”).
    func testHorseCardRidesTab() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        let grom = try await RideSettingsFixtures.seed(environment)
        await assertSettledScreen(
            NavigationStack { HorseCardView(horseId: grom.id, initialTab: .rides) }.defaultScrollAnchor(.bottom).environment(environment),
            name: "horse-card-rides", variant: .light
        )
    }

    /// Paszport konia z własnymi parametrami jazdy nadal pokazuje tylko dane paszportowe i szczepienia.
    func testPassportHasNoRideParameters() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        let grom = try await RideSettingsFixtures.seed(environment)
        let stored = try XCTUnwrap(environment.horseDirectory.horse(id: grom.id))
        await assertSettledScreen(
            NavigationStack {
                ScrollView { PassportTab(horse: stored).padding(.horizontal, Spacing.screenEdge) }.background(HorselyColor.background)
            }
            .environment(environment),
            name: "passport-without-ride-params", variant: .light
        )
    }

    private func settings(_ model: RideSettingsModel, _ environment: AppEnvironment, anchor: UnitPoint = .top) -> some View {
        NavigationStack { RideSettingsView(model: model) }
            .defaultScrollAnchor(anchor)
            .environment(environment)
    }

    func testRideSettingsScreen() async throws {
        for variant in SnapshotVariant.allCases {
            let environment = makeEnvironment(mode: .standalone, variant: variant)
            await environment.prepareStore()
            let model = await RideSettingsFixtures.settingsModel(environment)
            await assertSettledScreen(settings(model, environment), name: "ride-settings", variant: variant)
            let bottom = await RideSettingsFixtures.settingsModel(environment)
            await assertSettledScreen(settings(bottom, environment, anchor: .bottom), name: "ride-settings-bottom", variant: variant)
        }
    }

    /// Błędy pod polami po „Zapisz” (z paskiem „wstecz” pytającym o porzucenie zmian).
    func testRideSettingsErrors() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        await environment.prepareStore()
        let model = await RideSettingsFixtures.settingsModel(environment)
        model.setText(.walkMax, "1")
        model.setText(.trotMax, "abc")
        _ = await model.save(using: environment)
        await assertSettledScreen(settings(model, environment), name: "ride-settings-errors", variant: .light)
    }

    func testSettingsHubListsRideSettings() async throws {
        let environment = makeEnvironment(mode: .standalone, variant: .light)
        await assertSettledScreen(NavigationStack { SettingsHubView() }.environment(environment), name: "settings-hub", variant: .light)
    }
}
