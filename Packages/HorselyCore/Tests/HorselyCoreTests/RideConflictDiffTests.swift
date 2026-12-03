// Porównanie konfliktu rekordów jazd czytelne jak w Androidzie 3.0.2 (`ui/conflicts/ConflictDiff.kt`, Task 27).

import Testing
import Foundation
@testable import HorselyCore

private let names = ["h1": "Grom", "t1": "Teren", "t2": "Ujeżdżenie"]

private func rows(_ mine: String?, _ theirs: String?) -> [[String]] {
    ConflictDiff.rideFields(mine: mine, theirs: theirs, names: names, yes: "Tak", no: "Nie").map { [$0.field, $0.mine ?? "?", $0.theirs ?? "?"] }
}

@Test func onlyRideRecordsUseTheRideComparison() {
    #expect(RecordType.allCases.filter { ConflictDiff.isRideRecord($0) }.map(\.rawValue).count == 3)
    #expect(ConflictDiff.isRideRecord(.rideDefaults))
    #expect(ConflictDiff.isRideRecord(.horseRideProfile))
    #expect(ConflictDiff.isRideRecord(.trainingRecording))
    #expect(!ConflictDiff.isRideRecord(.horse))
}

@Test func horseProfileConflictShowsTheHorseNameAndTheValuesWithoutJson() {
    let mine = #"{"horseId":"h1","profile":{"loadWeightTrot":2.5,"gaitWalkMaxKmh":8},"createdAt":"2026-01-01T10:00:00","updatedAt":"2026-09-01T10:00:00","version":1}"#
    let theirs = #"{"horseId":"h1","profile":{"gaitWalkMaxKmh":8.0},"createdAt":"2026-01-01T10:00:00","updatedAt":"2026-09-02T10:00:00","version":2}"#

    // Różnica na początku; pola profilu w kolejności ekranu; `version` i czasy pominięte; liczby w zapisie z treści (jak w Androidzie).
    #expect(rows(mine, theirs) == [
        ["profile", "gaitWalkMaxKmh: 8; loadWeightTrot: 2.5", "gaitWalkMaxKmh: 8.0"],
        ["horseId", "Grom", "Grom"]
    ])
}

@Test func rideDefaultsConflictShowsTheTrainingTypeByNameWithoutTheVersion() {
    func text(_ trot: String, _ type: String, _ version: Int) -> String {
        #"{"defaults":{"version":\#(version),"recordedRideTrainingTypeId":"\#(type)","heavyRidePoints":60,"loadWeightTrot":\#(trot),"gaitStopMaxKmh":1.5},"createdAt":"2026-01-01T10:00:00","updatedAt":"2026-01-01T10:00:00"}"#
    }

    #expect(rows(text("2.5", "t1", 1), text("2", "t2", 2)) == [[
        "defaults",
        "gaitStopMaxKmh: 1.5; loadWeightTrot: 2.5; heavyRidePoints: 60; recordedRideTrainingTypeId: Teren",
        "gaitStopMaxKmh: 1.5; loadWeightTrot: 2; heavyRidePoints: 60; recordedRideTrainingTypeId: Ujeżdżenie"
    ]])
}

@Test func recordingConflictFormatsDatesBooleansAndLists() {
    let mine = #"{"recording":{"id":"r1","version":1,"startedAt":"2026-09-01T08:30:00Z","accelerometerUsed":true,"segments":[],"gaitThresholdsUsed":{"walkMaxKmh":7,"stopMaxKmh":1.5}},"horseId":"h1","trainingDate":"2026-09-01"}"#

    #expect(rows(mine, nil) == [
        ["recording", "startedAt: 01.09.2026 08:30; gaitThresholdsUsed: stopMaxKmh: 1.5; walkMaxKmh: 7; accelerometerUsed: Tak; segments: —", "—"],
        ["horseId", "Grom", "—"],
        ["trainingDate", "01.09.2026", "—"]
    ])
}
