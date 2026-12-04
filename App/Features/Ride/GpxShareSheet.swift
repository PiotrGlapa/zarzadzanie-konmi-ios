import LinkPresentation
import SwiftUI
import UIKit

// Arkusz „Udostępnij” z plikiem GPX (MAP-06; Android 3.0.2 `GpxShareEffect.kt`). `UIActivityViewController` zamiast `ShareLink`:
// arkusz otwiera się dopiero, gdy plik jest gotowy (jedno dotknięcie), i mówi, kiedy się skończył — wtedy plik ze współrzędnymi znika.

/// Systemowy arkusz „Udostępnij” dla jednego pliku; `onDone` — arkusz ma się zamknąć.
struct GpxShareSheet: UIViewControllerRepresentable {
    let file: URL
    let onDone: @MainActor () -> Void

    /// Czy po tym zdarzeniu arkusz się kończy: po wykonanej czynności albo zamknięciu bez wyboru. Rezygnacja z wybranej czynności
    /// (np. porzucona wiadomość) zostawia arkusz, więc plik musi jeszcze być.
    nonisolated static func closes(activityChosen: Bool, completed: Bool) -> Bool {
        completed || !activityChosen
    }

    func makeCoordinator() -> GpxShareItem {
        GpxShareItem(file: file)
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [context.coordinator], applicationActivities: nil)
        let onDone = self.onDone
        controller.completionWithItemsHandler = { activity, completed, _, _ in
            guard Self.closes(activityChosen: activity != nil, completed: completed) else { return }
            Task { @MainActor in onDone() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Udostępniany plik: temat to nazwa pliku bez rozszerzenia (Android `EXTRA_SUBJECT`), nagłówek arkusza „Udostępnij trasę”.
final class GpxShareItem: NSObject, UIActivityItemSource {
    private let file: URL

    init(file: URL) {
        self.file = file
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        file
    }

    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        file
    }

    func activityViewController(_ activityViewController: UIActivityViewController, subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
        file.deletingPathExtension().lastPathComponent
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = tr("ride_stats_share_gpx_title")
        return metadata
    }
}
