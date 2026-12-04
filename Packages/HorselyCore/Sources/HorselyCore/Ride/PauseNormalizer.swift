// Normalizacja pauz nagrania — port `PauseNormalizer.kt` z Androida 3.0.2.

import Foundation

/// Jedyna reguła normalizacji pauz nagrania, wspólna dla statystyk jazdy (`RideStatsCalculator`: czas aktywny, okna) i przycinania
/// trasy (oś przycinania) — obie muszą liczyć ten sam czas aktywny `koniec − start − suma pauz`. Pauzy przycina się do `[start, end]`,
/// sortuje po początku i scala te, które się stykają lub zachodzą na siebie (`początek ≤ koniec poprzedniej`); wynik jest rosnący
/// i rozłączny. Pauzy odwrócone (`koniec < początek` po przycięciu) są odrzucane.
///
/// `keepEmpty` decyduje o pauzach o zerowej długości po przycięciu: kalkulator je zachowuje (`true` — liczą się jako „zakończona
/// pauza” przy kasowaniu kotwicy dystansu), przycinanie je odrzuca (`false`). Długość czasu aktywnego nie zależy od tego ustawienia.
func normalizePauses(_ pauses: [Pause], start: Int64, end: Int64, keepEmpty: Bool) -> [Pause] {
    let clipped = pauses
        .map { Pause(startMillis: max($0.startMillis, start), endMillis: min($0.endMillis, end)) }
        .filter { keepEmpty ? $0.endMillis >= $0.startMillis : $0.endMillis > $0.startMillis }
        .sorted { $0.startMillis < $1.startMillis }
    var merged: [Pause] = []
    for pause in clipped {
        if let previous = merged.last, pause.startMillis <= previous.endMillis {
            merged[merged.count - 1] = Pause(startMillis: previous.startMillis, endMillis: max(previous.endMillis, pause.endMillis))
        } else {
            merged.append(pause)
        }
    }
    return merged
}
