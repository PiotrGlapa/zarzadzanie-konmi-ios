import HorselyCore
import HorselyKit
import SwiftUI

/// Ekrany nagrywania na pełnym ekranie nad kartami (Task 17; Android: trasy `ride/start?horseId=`, `ride/recording`, `ride/finish/{id}`).
/// Trasę trzyma `DeepLinkRouter.ride`; zmiana trasy podmienia ekran bez zamykania okna.
struct RideFlowView: View {
    let environment: AppEnvironment
    let route: RideFlowRoute

    var body: some View {
        Group {
            switch route {
            case let .start(horseId):
                NavigationStack {
                    RideStartView(
                        model: RideStartModel(environment: environment, preselectedHorseId: horseId),
                        onClose: close,
                        onRecording: { environment.router.ride = .recording },
                        onFinish: { environment.router.openRideFinish(sessionId: $0) }
                    )
                }
            case .recording:
                NavigationStack {
                    RideRecordingView(
                        model: RideRecordingModel(environment: environment),
                        onClose: close,
                        onFinish: { environment.router.openRideFinish(sessionId: $0) }
                    )
                }
            case let .finish(sessionId):
                // Formularz treningu ma własny `NavigationStack` (`EntryFormView`).
                RideFinishView(model: RideFinishModel(sessionId: sessionId, ports: AppRideFinishPorts(environment: environment)), onClose: close)
            }
        }
        .id(route)
        .environment(environment)
        .tint(HorselyColor.primary)
        .preferredColorScheme(environment.theme.colorScheme)
    }

    private func close() {
        environment.router.ride = nil
    }
}
