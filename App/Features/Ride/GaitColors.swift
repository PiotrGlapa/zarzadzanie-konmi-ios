import HorselyCore
import SwiftUI

/// Kolory chodów (decyzja A11, [WYM] 11; Android `GaitColors.kt`): postój szary, stęp zielony, kłus pomarańczowy, galop czerwony. W ciemnym
/// motywie te same — mają zachować kontrast także na mapie. Kolor nigdy nie jest jedynym nośnikiem informacji: obok zawsze stoi nazwa chodu.
enum GaitColors {
    static let stop = Color(hex: 0x9E9E9E)
    static let walk = Color(hex: 0x43A047)
    static let trot = Color(hex: 0xFB8C00)
    static let canter = Color(hex: 0xE53935)
    /// Znaczniki startu i mety śladu w kolorach chodów (Android `TrackCanvas.kt`).
    static let start = Color(hex: 0x1E88E5)
    static let finish = Color(hex: 0x212121)
    /// Znaczniki na mapie w odcieniach pinezek Androida (`RideMapScreen.kt`): start błękitny, meta fioletowa, zdjęcia i filmy różowe,
    /// dotknięty punkt śladu żółty.
    static let mapStart = Color(hex: 0x007FFF)
    static let mapFinish = Color(hex: 0x7F00FF)
    static let mapPin = Color(hex: 0xFF007F)
    static let mapSelected = Color(hex: 0xFFD600)

    static func of(_ gait: Gait) -> Color {
        switch gait {
        case .stop: stop
        case .walk: walk
        case .trot: trot
        case .canter: canter
        }
    }
}
