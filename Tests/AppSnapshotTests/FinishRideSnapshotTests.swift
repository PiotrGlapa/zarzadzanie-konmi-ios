import HorselyCore
import HorselyKit
import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import Horsely

// Ekran zakończenia jazdy (Task 21 = Android 3.0.2 `FinishRideFlowTest.kt`): wypełniony formularz treningu, rodzaj z ustawień jazd,
// „Anuluj” z pytaniem, za krótka jazda, jazda z jednym punktem, przycinanie i błąd zapisu — na zaślepkach źródeł (`RideFinishPorts`),
// bez bazy jazd. Migawki: formularz z kartą „Nagranie” i ekran przycinania (tytuły w wierszu, bez dużych tytułów — stan globalny UIKit
// opisany w `TrainingsRideFlowSnapshotTests` ich nie dotyczy; nazwa klasy i tak sortuje ją po klasach z dużymi tytułami).

/// Zaślepka źródeł ekranu zakończenia: zapamiętuje zapisy i odrzucenia.
@MainActor
final class FakeRideFinishPorts: RideFinishPorts {
    var ride: FinishedRide?
    var types: [LocalDictionaryItem]
    var saveError: (any Error)?
    var discardFails = false
    var keptOnDiscard = 0
    /// Wstrzymanie zapisu albo odrzucenia w połowie (przeplot zapisu z odrzuceniem).
    var holdSave = false
    var holdDiscard = false
    private(set) var saveStarted = false
    private(set) var discardStarted = false
    private(set) var saved: [(input: TrainingInput, ride: FinishedRide)] = []
    private(set) var discarded: [String] = []
    let zone = TimeZone(identifier: "Europe/Warsaw")!
    let now = LocalDateTime("2026-10-05T14:30:00")!

    init(ride: FinishedRide?, types: [LocalDictionaryItem]) {
        self.ride = ride
        self.types = types
    }

    struct Damaged: Error {}
    struct Failure: Error {}

    func finish(sessionId: String) async throws -> FinishedRide {
        guard let ride else { throw Damaged() }
        return ride
    }

    func trainingTypes() async -> [LocalDictionaryItem] { types }

    func rideDefaults(types: [LocalDictionaryItem]) async -> RideDefaults {
        RideFinishModel.effectiveRideDefaults(types)
    }

    func save(_ input: TrainingInput, ride: FinishedRide) async throws -> EntrySaved {
        saveStarted = true
        while holdSave { await Task.yield() }
        if let saveError { throw saveError }
        saved.append((input, ride))
        return EntrySaved(record: nil, effects: [], warnings: [:], batchId: nil, undo: EntryUndo.combine([]))
    }

    func discard(sessionId: String) async throws -> Int {
        discardStarted = true
        while holdDiscard { await Task.yield() }
        if discardFails { throw Failure() }
        discarded.append(sessionId)
        return keptOnDiscard
    }
}

/// Jazdy do testów ekranu zakończenia: start 2026-10-05 12:05 UTC (14:05 w Warszawie), punkty co 5 s, ok. 2,2 m/s.
@MainActor
enum FinishRideFixtures {
    static let startedAt = Date(timeIntervalSince1970: 1_791_201_900)
    static let params: EffectiveRideParameters = RideParameters.resolve(RideDefaults.builtIn, nil)
    static let stamp = LocalDateTime("2026-01-01T10:00:00")!

    /// `seconds` s jazdy z pauzą `pause` (sekundy od startu) — punkty w pauzie pomijane; `singlePoint` — jeden punkt.
    static func ride(
        horseId: String = "h1", seconds: Int = 75 * 60, pause: (Int, Int)? = (30 * 60, 35 * 60), singlePoint: Bool = false, media: Int = 0
    ) -> FinishedRide {
        let start = Int64(startedAt.timeIntervalSince1970 * 1000)
        let moments = singlePoint ? [0] : Array(stride(from: 0, through: seconds, by: 5)).filter { second in
            guard let pause else { return true }
            return second <= pause.0 || second >= pause.1
        }
        // Pętla ok. 150 m promienia: stęp (1,5 m/s), kłus (3,5 m/s) i krótki galop (6 m/s) na zmianę — pasek chodów ma wszystkie kolory.
        var travelled = 0.0
        var previous = 0
        let points = moments.map { second -> TrackPoint in
            let speed = Self.speed(at: second)
            travelled += speed * Double(second - previous)
            previous = second
            let angle = travelled / 150
            return TrackPoint(
                tMillis: start + Int64(second) * 1_000, lat: 52.0 + 0.00135 * sin(angle), lon: 21.0 + 0.0022 * cos(angle),
                altM: 100, speedMs: speed, hAccM: 5, cadence: nil, intensity: nil
            )
        }
        let pauses = pause.map { [Pause(startMillis: start + Int64($0.0) * 1_000, endMillis: start + Int64($0.1) * 1_000)] } ?? []
        let track = Track(startedAtMillis: start, points: points, pauses: pauses)
        let ended = singlePoint ? start : start + Int64(seconds) * 1_000
        let stats = RideStatsCalculator.compute(track: track, endedAtMillis: ended, params: params)
        let files = (0 ..< media).map { index in
            RideMedia(
                uri: "ride-media/zdjecie-\(index).jpg", contentType: "image/jpeg", capturedAt: startedAt.addingTimeInterval(Double(600 * (index + 1))),
                latitude: 52.0, longitude: 21.0
            )
        }
        return FinishedRide(
            sessionId: "s1", horse: HorseRef(id: horseId, name: "Grom", passportNumber: nil), track: track, stats: stats, startedAt: startedAt,
            endedAt: Date(timeIntervalSince1970: TimeInterval(ended) / 1000), timeZone: "Europe/Warsaw", media: files,
            tooShort: FinishedRide.isTooShort(stats, pointCount: points.count), params: params
        )
    }

    /// Prędkość w danej sekundzie jazdy: co 10 min — 6 min stępa, 3 min kłusa i 1 min galopu.
    private static func speed(at second: Int) -> Double {
        switch second % 600 {
        case ..<360: 1.5
        case ..<540: 3.5
        default: 6.0
        }
    }

    static func type(_ id: String, _ name: String, active: Bool = true) -> LocalDictionaryItem {
        LocalDictionaryItem(id: id, createdAt: stamp, updatedAt: stamp, version: 1, dictionaryType: .trainingType, value: name, sortOrder: 1, isActive: active)
    }
}

/// Logika ekranu zakończenia jazdy (Android `FinishRideFlowTest.kt`).
@MainActor
final class FinishRideFlowLogicTests: XCTestCase {
    private let types = [FinishRideFixtures.type("type-dressage", "Ujeżdżenie"), FinishRideFixtures.type("type-teren", " teren ")]

    private func loaded(_ ports: FakeRideFinishPorts) async -> RideFinishModel {
        let model = RideFinishModel(sessionId: "s1", ports: ports)
        await model.load()
        return model
    }

    /// Android: `form is prefilled from recording and last training` — koń, dzień startu, rodzaj „Teren”, 70 min (75 min jazdy, 5 min
    /// pauzy), a jeździec i koszt z ostatniego treningu konia.
    func testFormIsPrefilledFromRecordingAndLastTraining() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let horses = try await SnapshotHorses.seed(env)
        try await env.entries.seedDictionariesIfNeeded()
        let dictionary = try await env.entries.allDictionaryItems()
        let grom = try XCTUnwrap(horses.first { $0.name == "Grom" }?.id)
        let teren = try XCTUnwrap(dictionary.first { $0.dictionaryType == .trainingType && $0.value == "Teren" }?.id)
        let contact = try await env.entries.saveContact(ContactInput(name: "Anna Nowak", types: [.rider]))
        let anna = try XCTUnwrap(contact.saved?.record?.id)
        var last = TrainingInput()
        last.horseId = grom
        last.trainingDate = LocalDate("2026-09-08")
        last.trainingTypeId = dictionary.first { $0.dictionaryType == .trainingType && $0.value == "Ujeżdżenie" }?.id
        last.durationMinutes = 45
        last.riderContactId = anna
        last.coaching = TrainingCoachingInput(cost: Money(150))
        let input = last
        _ = try await env.entries.perform { $0.createTraining(input) }

        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(horseId: grom), types: dictionary.filter { $0.dictionaryType == .trainingType })
        let model = await loaded(ports)
        let form = try XCTUnwrap(model.form)
        await form.load(using: env)

        XCTAssertEqual(model.phase, .ready)
        XCTAssertFalse(model.shortDialog)
        XCTAssertEqual(form.draft.horseId, grom)
        XCTAssertEqual(form.draft.date, LocalDate(year: 2026, month: 10, day: 5))
        XCTAssertEqual(form.draft.trainingTypeId, teren)
        XCTAssertEqual(form.draft.duration, "70")
        XCTAssertEqual(form.draft.riderId, anna)
        XCTAssertEqual(form.draft.cost, MoneyInput.format(Money(150)))
        XCTAssertFalse(form.isDirty, "podpowiedzi nie są zmianą użytkownika")

        let saved = await form.save(using: env)
        XCTAssertNotNil(saved)
        let call = try XCTUnwrap(ports.saved.first)
        XCTAssertEqual(call.input.durationMinutes, 70)
        XCTAssertEqual(call.input.trainingTypeId, teren)
        XCTAssertEqual(call.input.riderContactId, anna)
        XCTAssertEqual(call.ride.sessionId, "s1")
    }

    /// Android: `inactive recorded ride type leaves type empty`.
    func testInactiveRecordedRideTypeLeavesTypeEmpty() async throws {
        let inactive = [FinishRideFixtures.type("type-teren", "Teren", active: false)]
        let model = await loaded(FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: inactive))
        XCTAssertNil(model.form?.draft.trainingTypeId)

        var defaults = RideDefaults.builtIn
        defaults.recordedRideTrainingTypeId = "type-teren"
        let form = EntryFormModel.forRide(
            FinishRideFixtures.ride(), zone: TimeZone(identifier: "Europe/Warsaw")!, defaults: defaults, types: inactive,
            now: LocalDateTime("2026-10-05T14:30:00")!
        ) { _, _ in throw FakeRideFinishPorts.Failure() }
        XCTAssertNil(form.draft.trainingTypeId, "pozycja nieaktywna — rodzaj pusty")
        XCTAssertEqual(RideFinishModel.effectiveRideDefaults(types).recordedRideTrainingTypeId, "type-teren", "„Teren” po nazwie, bez spacji i wielkości liter")
    }

    /// Android: `cancel asks and discards session`.
    func testCancelAsksAndDiscardsSession() async {
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        ports.keptOnDiscard = 2
        let model = await loaded(ports)

        model.requestCancel()
        XCTAssertTrue(model.cancelDialog)
        XCTAssertTrue(ports.discarded.isEmpty, "najpierw pytanie")
        model.dismissCancel()
        XCTAssertFalse(model.cancelDialog)
        XCTAssertTrue(ports.discarded.isEmpty)

        model.requestCancel()
        await model.confirmCancel()
        XCTAssertEqual(ports.discarded, ["s1"])
        XCTAssertEqual(model.exit, .discarded(kept: 2))
    }

    func testCancelIsIgnoredWhileSaving() async {
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        let model = await loaded(ports)
        model.setSaving(true)

        model.requestCancel()
        await model.confirmCancel()

        XCTAssertFalse(model.cancelDialog)
        XCTAssertTrue(ports.discarded.isEmpty)
        XCTAssertNil(model.exit)
    }

    func testFailedDiscardKeepsTheScreen() async {
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        ports.discardFails = true
        let model = await loaded(ports)

        model.requestCancel()
        await model.confirmCancel()

        XCTAssertNil(model.exit)
        XCTAssertEqual(model.message, tr(RideRecovery.discardFailedKey))
        XCTAssertFalse(model.discarding)
        XCTAssertEqual(model.form?.isLocked, false, "po nieudanym odrzuceniu można zapisać")
    }

    /// Runda poprawek 1 (I2): ponowne `.task` widoku (np. po zamknięciu przycinania na pełnym ekranie) nie buduje formularza od nowa —
    /// przycięcie i wpisane pola zostają.
    func testReloadKeepsTrimAndTypedFields() async throws {
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        let model = await loaded(ports)
        let form = try XCTUnwrap(model.form)
        model.openTrim()
        model.applyTrim(cutStartSeconds: 0, cutEndSeconds: 10 * 60)
        form.draft.duration = "55"
        form.draft.trainingTypeId = "type-dressage"
        let trimmed = model.ride

        await model.load()

        XCTAssertTrue(model.form === form)
        XCTAssertEqual(model.ride, trimmed)
        XCTAssertEqual(form.ride, trimmed)
        XCTAssertEqual(form.draft.duration, "55")
        XCTAssertEqual(form.draft.trainingTypeId, "type-dressage")
        XCTAssertFalse(model.shortDialog)
    }

    /// Ponowna próba po błędzie wczytania nadal działa.
    func testLoadRetriesAfterFailure() async {
        let ports = FakeRideFinishPorts(ride: nil, types: types)
        let model = await loaded(ports)
        XCTAssertEqual(model.phase, .failed)

        ports.ride = FinishRideFixtures.ride()
        await model.load()

        XCTAssertEqual(model.phase, .ready)
        XCTAssertNotNil(model.form)
    }

    /// Runda poprawek 1 (I3): w czasie odrzucania „Zapisz” nic nie robi (formularz zablokowany).
    func testSaveIsBlockedWhileDiscarding() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        let model = await loaded(ports)
        let form = try XCTUnwrap(model.form)
        ports.holdDiscard = true

        let discarding = Task { await model.confirmCancel() }
        while !ports.discardStarted { await Task.yield() }
        XCTAssertTrue(model.discarding)
        XCTAssertTrue(form.isLocked)

        let saved = await form.save(using: env)
        XCTAssertNil(saved)
        XCTAssertTrue(ports.saved.isEmpty, "zapis nie ruszył w czasie odrzucania")

        ports.holdDiscard = false
        await discarding.value
        XCTAssertEqual(model.exit, .discarded(kept: 0))
        XCTAssertTrue(ports.saved.isEmpty)
    }

    /// Runda poprawek 1 (I3): w czasie zapisu odrzucenie nic nie robi — także zanim widok przekaże sygnał `onSavingChanged`.
    func testDiscardIsBlockedWhileSaving() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(seconds: 30, pause: nil), types: types)
        let model = await loaded(ports)
        let form = try XCTUnwrap(model.form)
        model.keepShortRide()
        ports.holdSave = true

        let saving = Task { await form.save(using: env) }
        while !ports.saveStarted { await Task.yield() }
        XCTAssertTrue(model.saving)

        model.requestCancel()
        XCTAssertFalse(model.cancelDialog)
        await model.confirmCancel()
        await model.discardShortRide()
        XCTAssertTrue(ports.discarded.isEmpty, "odrzucenie nie ruszyło w czasie zapisu")

        ports.holdSave = false
        let saved = await saving.value
        XCTAssertNotNil(saved)
        XCTAssertEqual(ports.saved.count, 1)
    }

    /// Android: `short ride proposes discard`.
    func testShortRideProposesDiscard() async {
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(seconds: 30, pause: nil), types: types)
        let model = await loaded(ports)
        XCTAssertTrue(model.shortDialog)

        model.keepShortRide()
        XCTAssertFalse(model.shortDialog, "„Zapisz mimo to”")
        XCTAssertEqual(model.form?.draft.duration, "1")

        let again = await loaded(ports)
        await again.discardShortRide()
        XCTAssertEqual(ports.discarded, ["s1"])
        XCTAssertEqual(again.exit, .discarded(kept: 0))
    }

    /// Android: `single point ride cannot be saved` — zostaje tylko „Odrzuć”, przycinanie wyłączone.
    func testSinglePointRideCannotBeSaved() async {
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(singlePoint: true), types: types)
        let model = await loaded(ports)

        XCTAssertTrue(model.shortDialog)
        XCTAssertEqual(model.ride?.canSave, false)
        model.keepShortRide()
        XCTAssertTrue(model.shortDialog, "jazdy z jednym punktem nie da się zapisać")
        await model.discardShortRide()
        XCTAssertEqual(ports.discarded, ["s1"])
    }

    func testDamagedSessionCanOnlyBeDiscarded() async {
        let ports = FakeRideFinishPorts(ride: nil, types: types)
        let model = await loaded(ports)
        XCTAssertEqual(model.phase, .failed)
        XCTAssertNil(model.form)

        model.requestCancel()
        await model.confirmCancel()
        XCTAssertEqual(ports.discarded, ["s1"])
    }

    func testTrimUpdatesDurationUnlessEditedAndRefusesTooMuch() async throws {
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        let model = await loaded(ports)
        let form = try XCTUnwrap(model.form)

        model.openTrim()
        model.applyTrim(cutStartSeconds: 0, cutEndSeconds: 10 * 60)
        XCTAssertFalse(model.trimming)
        XCTAssertEqual(form.draft.duration, "60")
        XCTAssertEqual(model.ride?.trimmedEndSeconds, 600)
        XCTAssertEqual(form.ride?.trimmedEndSeconds, 600, "zapis dostanie przyciętą jazdę")

        form.draft.duration = "55"
        model.openTrim()
        model.applyTrim(cutStartSeconds: 5 * 60, cutEndSeconds: 0)
        XCTAssertEqual(form.draft.duration, "55", "czasu wpisanego ręcznie przycięcie nie nadpisuje")

        model.openTrim()
        let before = model.ride
        model.applyTrim(cutStartSeconds: 30 * 60, cutEndSeconds: 30 * 60 - 1)
        XCTAssertTrue(model.trimRefused)
        XCTAssertTrue(model.trimming)
        XCTAssertEqual(model.ride, before, "jazda bez zmian")
        model.closeTrim()
        XCTAssertFalse(model.trimRefused)
    }

    func testSaveFailureShowsMessageAndKeepsTheRide() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        ports.saveError = RideSaveError.unavailable
        let model = await loaded(ports)
        let form = try XCTUnwrap(model.form)

        let saved = await form.save(using: env)

        XCTAssertNil(saved)
        XCTAssertEqual(form.failure, tr("ride_save_failed"))
        XCTAssertNil(model.exit)
        XCTAssertFalse(form.isSaving)
    }

    func testRejectedSaveShowsFieldErrors() async throws {
        let env = makeEnvironment(mode: .standalone, variant: .light)
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(), types: types)
        ports.saveError = RecordingWriteError.rejected(.validation(errors: ["trainingTypeId": ["Pole wymagane."]], warnings: [:]))
        let model = await loaded(ports)
        let form = try XCTUnwrap(model.form)

        let saved = await form.save(using: env)

        XCTAssertNil(saved)
        XCTAssertFalse(form.errors.isEmpty)
        XCTAssertNil(form.failure)
    }
}

/// Migawki ekranu zakończenia jazdy: formularz z kartą „Nagranie” i ekran przycinania.
@MainActor
final class TrainingsFinishRideSnapshotTests: XCTestCase {
    private func finishScreen(_ variant: SnapshotVariant) async throws -> (AppEnvironment, RideFinishModel) {
        let env = makeEnvironment(mode: .standalone, variant: variant)
        let horses = try await SnapshotHorses.seed(env)
        try await env.entries.seedDictionariesIfNeeded()
        let types = try await env.entries.allDictionaryItems().filter { $0.dictionaryType == .trainingType }
        let grom = try XCTUnwrap(horses.first { $0.name == "Grom" }?.id)
        let ports = FakeRideFinishPorts(ride: FinishRideFixtures.ride(horseId: grom, media: 2), types: types)
        let model = RideFinishModel(sessionId: "s1", ports: ports)
        await model.load()
        return (env, model)
    }

    func testFinishForm() async throws {
        for variant in SnapshotVariant.allCases {
            let (env, model) = try await finishScreen(variant)
            // Karta nagrania bez kafli MapKit (z sieci — niepowtarzalne): w miejscu małej mapy stoi sam ślad.
            await assertSettledScreen(
                RideFinishContent(model: model).environment(env).environment(\.rideMapTiles, false), name: "ride-finish-form", variant: variant
            )
        }
    }

    func testTrimScreen() async throws {
        for variant in [SnapshotVariant.light, .dark] {
            let ride = FinishRideFixtures.ride()
            let view = NavigationStack {
                TrimView(
                    track: ride.track, endedAtMillis: Int64((ride.endedAt.timeIntervalSince1970 * 1000).rounded()), params: ride.params,
                    totalSeconds: ride.stats.totalSeconds, onApply: { _, _ in }, onBack: {}
                )
            }
            assertScreen(view, name: "ride-trim", variant: variant)
        }
    }
}
