import Foundation
import Testing
@testable import HorselyCore

/// Nagranie jazdy w kolejce, konfliktach i trybie samodzielnym — część rdzenia (zadanie 20 = Task 18 Androida 3.0.2, decyzje A5, A6, A9;
/// `RecordingQueueTest.kt`): rodzaje operacji i ścieżki, wstrzymanie bez `trainingRecordings`, łączenie `PutRecording`, podsumowania
/// konfliktu, rozpoznanie „tylko pogoda”, `training-has-recording` i kosz treningu z nagraniem.
struct RecordingQueueTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let stamp = LocalDateTime(year: 2026, month: 9, day: 1, hour: 10)!
    private let dates = FixedDateProvider(today: LocalDate(year: 2026, month: 9, day: 28)!)

    private func sample() throws -> Recording {
        var recording = try Recording(json: JSONValue.parseKeepingScale(Fixtures.data("v3/recording.json")))
        recording.trackData = nil
        return recording
    }

    private func op(
        _ id: String, _ kind: OperationKind, record: String = "r1", type: RecordType = .trainingRecording, state: OutboxState = .pending,
        payload: JSONValue = .object(["trainingId": .string("t1")]), base: Int? = nil, dependsOn: [String] = [], sequence: Int64 = 0
    ) -> OutboxOperation {
        OutboxOperation(
            id: id, sequence: sequence, kind: kind, localRef: record, payload: payload, dependsOn: dependsOn, summary: "Nagranie jazdy · Grom · 01.09.2026",
            state: state, createdAt: now, updatedAt: now, recordType: type, recordId: record, baseVersion: base
        )
    }

    // MARK: Rodzaje operacji i ścieżki (A5)

    @Test func rideOperationKindsHaveTheirPathsAndRoles() {
        #expect(OperationKind.putRecording.rawValue == "PutRecording")
        #expect(OperationKind.putRideDefaults.rawValue == "PutRideDefaults")
        #expect(OperationKind.putHorseRideProfile.rawValue == "PutHorseRideProfile")
        #expect(OperationKind.putRecording.path == "trainings/{trainingId}/recording")
        #expect(OperationKind.putRideDefaults.path == "settings/ride-defaults")
        #expect(OperationKind.putHorseRideProfile.path == "horses/{id}")
        #expect(OperationKind.putRecording.isRecordingPut && !OperationKind.putRecording.isUpdate && !OperationKind.putRecording.isCreate)
        #expect(OperationKind.putRideDefaults.isUpdate && OperationKind.putHorseRideProfile.isUpdate)
        #expect(OperationKind.allCases.filter(\.needsTrainingRecordings) == [.putRecording, .putRideDefaults, .putHorseRideProfile])
        // `PutRecording` bez wersji bazowej tworzy nagranie, z wersją — zastępuje je.
        #expect(op("a", .putRecording).createsRecord && !op("a", .putRecording).changesRecord)
        #expect(op("a", .putRecording, base: 2).changesRecord && !op("a", .putRecording, base: 2).createsRecord)
    }

    @Test func recordingPathIsUnderItsTraining() {
        #expect(RecordPaths.item(.trainingRecording, id: "r1", parentId: "t1") == "trainings/t1/recording")
        #expect(RecordPaths.item(.trainingRecording, id: "r1") == nil, "nagranie bez treningu nie ma adresu")
        #expect(RecordPaths.create(.trainingRecording, parentId: "t1") == "trainings/t1/recording")
        #expect(RecordPaths.item(.rideDefaults, id: LocalRideDefaults.ID) == "settings/ride-defaults")
        #expect(RecordPaths.item(.horseRideProfile, id: "h1") == "horses/h1")
        #expect(RecordPaths.parentKey(.trainingRecording) == "trainingId")
        #expect(RecordPaths.parentKey(.competitionStart) == "competitionId")
        #expect(RecordPaths.parentKey(.note) == nil)
        #expect(RecordPaths.parentId(.trainingRecording, payload: .object(["trainingId": .string("t9")])) == "t9")
    }

    // MARK: Wstrzymanie bez `trainingRecordings` (A6)

    @Test func queueHoldsRecordingUntilServerHasTrainingRecordings() {
        let older = ProgramCapabilities(names: ["idempotencyKey", "trainingAttachments"])
        let newer = ProgramCapabilities(names: ["idempotencyKey", "trainingAttachments", "trainingRecordings"])
        for kind in [OperationKind.putRecording, .putRideDefaults, .putHorseRideProfile] {
            #expect(op("a", kind).waitsForProgramUpdate(older), "\(kind.rawValue) czeka na program 3.0")
            #expect(!op("a", kind).waitsForProgramUpdate(newer))
        }
        let training = op("att", .createAttachment, type: .attachment, payload: .object(["ownerType": .string("Training"), "ownerId": .string("t1")]))
        #expect(!training.waitsForProgramUpdate(older), "załącznik treningu zależy od `trainingAttachments`, nie od nagrań")
        #expect(!op("n", .createNote, type: .note, payload: .object([:])).waitsForProgramUpdate(.none))
    }

    // MARK: Łączenie (A9)

    @Test func aQueuedCreateAbsorbsLaterReplaces() {
        let create = op("c", .putRecording, dependsOn: ["op-t"], sequence: 1)
        let replace = op("u", .putRecording, base: nil)
        guard case let .merge(merged) = OperationCoalescer.decide(replace, queue: [create], now: now) else { Issue.record("brak połączenia"); return }
        #expect(merged.id == "c")
        #expect(merged.kind == .putRecording)
        #expect(merged.baseVersion == nil, "zostaje utworzeniem — bez `If-Match`")
        #expect(merged.dependsOn == ["op-t"])
    }

    @Test func aPendingReplaceAbsorbsTheNextReplaceWithTheFirstBaseVersion() {
        let first = op("u1", .putRecording, base: 1, sequence: 1)
        let next = op("u2", .putRecording, base: 1)
        guard case let .merge(merged) = OperationCoalescer.decide(next, queue: [first], now: now) else { Issue.record("brak połączenia"); return }
        #expect(merged.id == "u1")
        #expect(merged.kind == .putRecording)
        #expect(merged.baseVersion == 1)
    }

    @Test func deletingAQueuedRecordingCancelsItsCreateAndAReplaceTurnsIntoADelete() {
        let create = op("c", .putRecording, sequence: 1)
        let delete = op("d", .deleteRecord, base: nil)
        #expect(OperationCoalescer.decide(delete, queue: [create], now: now) == .cancel(removed: ["c"]))

        let replace = op("u", .putRecording, base: 3, sequence: 1)
        guard case let .merge(merged) = OperationCoalescer.decide(op("d", .deleteRecord, base: 3), queue: [replace], now: now) else {
            Issue.record("brak połączenia")
            return
        }
        #expect(merged.kind == .deleteRecord)
        #expect(merged.baseVersion == 3)
    }

    @Test func aRecordingInFlightIsNotMerged() {
        let sending = op("c", .putRecording, state: .sending, sequence: 1)
        #expect(OperationCoalescer.decide(op("u", .putRecording), queue: [sending], now: now) == .queue(op("u", .putRecording)))
    }

    // MARK: Konflikt z porównaniem podsumowań

    @Test func conflictOnReplaceShowsSummaryDiff() throws {
        var mine = try sample()
        mine.distanceMeters = 9000
        mine.trimmedEndSeconds = 30
        var theirs = try sample()
        theirs.version = 2
        theirs.distanceMeters = 7000
        theirs.trimmedStartSeconds = 15
        let date = LocalDate(year: 2026, month: 9, day: 1)!
        let conflict = Conflict(
            id: "k1", operationId: "u", recordType: .trainingRecording, recordId: mine.id, kind: .editEdit,
            mine: try RecordCodec.encodeString(LocalTrainingRecording(recording: mine, horseId: "h1", trainingDate: date)),
            theirs: try RecordCodec.encodeString(LocalTrainingRecording(recording: theirs, horseId: "h1", trainingDate: date)), theirsVersion: 2, detectedAt: now
        )

        let diff = try #require(conflict.recordingDiff)

        #expect(diff.mine?.distanceMeters == 9000)
        #expect(diff.theirs?.distanceMeters == 7000)
        #expect(diff.mine?.trimmedEndSeconds == 30)
        #expect(diff.theirs?.trimmedStartSeconds == 15)
        #expect(diff.theirs?.version == 2)
        #expect(diff.mine?.walkSeconds == 2400 && diff.mine?.trotSeconds == 1200 && diff.mine?.canterSeconds == 300 && diff.mine?.totalSeconds == 3900)
        #expect(Set(diff.differing) == ["distanceMeters", "trimmedStartSeconds", "trimmedEndSeconds"])
        #expect(RecordingConflictDiff(mine: nil, theirs: diff.theirs).differing.isEmpty)
        let note = Conflict(id: "k2", operationId: "u", recordType: .note, recordId: "n1", kind: .editEdit, mine: nil, theirs: nil, theirsVersion: nil, detectedAt: now)
        #expect(note.recordingDiff == nil)
    }

    // MARK: Ponowienie konfliktu samej pogody (A9)

    @Test func weatherOnlyDifferenceIsRecognisedBothWays() throws {
        var base = try sample()
        base.weatherStatus = .pending
        base.weatherTempC = nil
        let mine = LocalTrainingRecording(recording: base.withWeather(of: try sample()), horseId: "h1", trainingDate: LocalDate(year: 2026, month: 9, day: 1)!)
        var theirs = base
        theirs.version = 2
        theirs.weatherStatus = .failed
        let theirsJSON = theirs.toJSON()

        #expect(RecordingCompare.differsOnlyIn(mine: mine.inputWithoutTrack(), theirs: theirsJSON, ignored: Recording.weatherFields))
        #expect(!RecordingCompare.differsOnlyIn(mine: mine.inputWithoutTrack(), theirs: theirsJSON, ignored: []), "pogoda jednak się różni")

        var moved = theirs
        moved.distanceMeters = 1
        #expect(!RecordingCompare.differsOnlyIn(mine: mine.inputWithoutTrack(), theirs: moved.toJSON(), ignored: Recording.weatherFields))
        // Dodatkowe pole po stronie programu też jest różnicą.
        guard case var .object(extra) = theirsJSON else { Issue.record("nagranie nie jest obiektem"); return }
        extra["note"] = .string("x")
        #expect(!RecordingCompare.differsOnlyIn(mine: mine.inputWithoutTrack(), theirs: .object(extra), ignored: Recording.weatherFields))

        let merged = theirs.withWeather(of: mine.recording)
        #expect(merged.weatherStatus == .fetched)
        #expect(merged.weatherTempC.map(DecimalText.text) == "17.4")
        #expect(merged.version == 2)
        #expect(RecordingCompare.matches(mine: LocalTrainingRecording(recording: merged, horseId: "h1", trainingDate: mine.trainingDate), theirs: merged.toJSON()))
    }

    // MARK: `training-has-recording`

    @Test func trainingHasRecordingMapsToNeedsFix() throws {
        let bare = ApiProblem(type: "https://zarzadzanie-konmi/errors/training-has-recording/", status: 409)
        #expect(bare.isTrainingHasRecording)
        #expect(bare.message == nil)
        #expect(bare.withKnownMessage().message == "Trening ma nagranie jazdy — usuń nagranie, aby zmienić konia lub datę.")
        let described = ApiProblem(type: "https://zarzadzanie-konmi/errors/training-has-recording", status: 409, detail: "Opis programu")
        #expect(described.withKnownMessage().message == "Opis programu", "komunikat programu ma pierwszeństwo")
        #expect(!ApiProblem(status: 409).isTrainingHasRecording)
        #expect(ApiProblem(status: 409).withKnownMessage().message == nil)
        // Tekst = klucz `error_training_has_recording` z `strings.xml` Androida (kopia w `App/Resources/android`).
        #expect(try androidString("error_training_has_recording") == Messages.trainingHasRecording)
    }

    @Test func currentOfAConflictKeepsTheScaleOfNumbers() {
        let body = Data(#"{"reason":"VersionMismatch","current":{"maxSpeedKmh":24.60,"version":2}}"#.utf8)
        let problem = ApiProblem.parse(status: 409, body: body)
        #expect(problem.current?["maxSpeedKmh"]?.decimalValue.map(DecimalText.text) == "24.60")
        #expect(problem.current?["version"]?.intValue == 2)
    }

    // MARK: Tryb samodzielny: kosz i blokada konia/daty

    private func standaloneSource() throws -> InMemoryRecordSource {
        let date = LocalDate(year: 2026, month: 9, day: 1)!
        let horse = LocalHorse(id: "h1", createdAt: stamp, updatedAt: stamp, version: 1, name: "Grom", passportNumber: "PL-1")
        let other = LocalHorse(id: "h2", createdAt: stamp, updatedAt: stamp, version: 1, name: "Iskra", passportNumber: "PL-2")
        let type = LocalDictionaryItem(id: "type-1", createdAt: stamp, updatedAt: stamp, version: 1, dictionaryType: .trainingType, value: "Ujeżdżenie", sortOrder: 1)
        let training = LocalTraining(id: "t1", createdAt: stamp, updatedAt: stamp, version: 1, horseId: "h1", trainingDate: date, trainingTypeId: "type-1")
        var recording = try sample()
        recording.id = "r1"
        recording.trainingId = "t1"
        let records: [any LocalRecord] = [horse, other, type, training, LocalTrainingRecording(recording: recording, horseId: "h1", trainingDate: date)]
        return InMemoryRecordSource(rows: records.map { SourceRow(record: $0, dateKey: $0.dateKey) })
    }

    private func apply(_ outcome: RuleOutcome, to source: InMemoryRecordSource) throws -> RuleSaved {
        let saved = try #require(outcome.saved, "\(String(describing: outcome.problem))")
        for write in saved.writes {
            source.upsert(SourceRow(record: write.record, dateKey: write.dateKey, isDeleted: write.deletedAt != nil, deletionBatchId: write.deletionBatchId))
        }
        return saved
    }

    @Test func standaloneDeleteOfTrainingTrashesRecordingInTheSameBatchAndRestoreBringsItBack() throws {
        let source = try standaloneSource()

        let deleted = try apply(RuleEngine(source: source, dates: dates).delete(.training, id: "t1"), to: source)

        #expect(deleted.batchId == "t1")
        let trashed = try #require(try source.get(.trainingRecording, id: "r1"))
        #expect(trashed.isDeleted)
        #expect(trashed.deletionBatchId == "t1", "ta sama partia kosza co trening")
        #expect(try source.byBatch("t1").map(\.record.id).sorted() == ["r1", "t1"])
        let entry = try #require(TrashCatalog.entries(try source.byBatch("t1").map { ($0, stamp) }, source: source).first)
        #expect(entry.dependentCount == 1)
        #expect(TrashCatalog.describe(trashed.record, source: source).0 == "Nagranie jazdy 01.09.2026")

        _ = try apply(RuleEngine(source: source, dates: dates).restore(batchId: "t1"), to: source)

        #expect(try source.get(.trainingRecording, id: "r1")?.isDeleted == false)
        #expect(try source.get(.training, id: "t1")?.isDeleted == false)
        // Purge partii zabiera nagranie (trasę kasuje magazyn razem z wierszem).
        _ = try apply(RuleEngine(source: source, dates: dates).delete(.training, id: "t1"), to: source)
        let plan = try TrashCatalog.purgePlan(source: source, batchId: "t1", now: stamp)
        #expect(plan.deletes.contains { $0.type == .trainingRecording && $0.id == "r1" })
    }

    @Test func aRecordingAloneCannotBeRestoredWhileItsTrainingIsInTheTrash() throws {
        let source = try standaloneSource()
        _ = try apply(RuleEngine(source: source, dates: dates).delete(.trainingRecording, id: "r1"), to: source)
        _ = try apply(RuleEngine(source: source, dates: dates).delete(.training, id: "t1"), to: source)

        let blocked = RuleEngine(source: source, dates: dates).restore(batchId: "r1")

        #expect(blocked.problem == .conflict(reason: .invalidState, message: Messages.parentIsDeleted))
    }

    @Test func standaloneTrainingWithARecordingKeepsItsHorseAndDate() throws {
        let source = try standaloneSource()
        var input = TrainingInput()
        input.horseId = "h2"
        input.trainingDate = LocalDate(year: 2026, month: 9, day: 1)
        input.trainingTypeId = "type-1"

        let moved = RuleEngine(source: source, dates: dates).updateTraining(id: "t1", input, expectedVersion: 1)
        #expect(moved.problem == .conflict(reason: .invalidState, message: "Trening ma nagranie jazdy — usuń nagranie, aby zmienić konia lub datę."))

        input.horseId = "h1"
        input.trainingDate = LocalDate(year: 2026, month: 9, day: 2)
        #expect(RuleEngine(source: source, dates: dates).updateTraining(id: "t1", input, expectedVersion: 1).problem != nil, "data też jest zablokowana")

        input.trainingDate = LocalDate(year: 2026, month: 9, day: 1)
        input.description = "Inny opis"
        #expect(RuleEngine(source: source, dates: dates).updateTraining(id: "t1", input, expectedVersion: 1).saved != nil)
    }

    // MARK: Pomocnicze

    /// Wartość klucza z `App/Resources/android/strings.xml` (kopia z Androida).
    private func androidString(_ key: String) throws -> String? {
        var url = URL(fileURLWithPath: #filePath)
        while url.pathComponents.count > 1, !FileManager.default.fileExists(atPath: url.appendingPathComponent("App/Resources/android/strings.xml").path) {
            url.deleteLastPathComponent()
        }
        let text = try String(contentsOf: url.appendingPathComponent("App/Resources/android/strings.xml"), encoding: .utf8)
        guard let start = text.range(of: "<string name=\"\(key)\">"), let end = text.range(of: "</string>", range: start.upperBound ..< text.endIndex) else {
            return nil
        }
        return String(text[start.upperBound ..< end.lowerBound])
    }
}
