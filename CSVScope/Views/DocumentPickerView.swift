import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native `UIDocumentPickerViewController` wrapper allowing selection of ANY file (`UTType.item`).
///
/// Why not SwiftUI `.fileImporter` with `[.commaSeparatedText, .plainText]`?
/// On iOS, `.csv` files arriving from WeChat, QQ, Safari, Windows Excel, or cloud drives
/// often carry `public.data` or custom `dyn.*` UTTypes, causing `.fileImporter` to grey them
/// out as unselectable. Presenting `UIDocumentPickerViewController(forOpeningContentTypes: [.item])`
/// ensures every CSV/TSV/TXT file is selectable and immune to SwiftUI presentation glitches.
struct DocumentPickerView: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            CrashReporter.shared.recordEvent("DocumentPicker picked: \(url.lastPathComponent) (scheme=\(url.scheme ?? "nil"))")
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            CrashReporter.shared.recordEvent("DocumentPicker cancelled")
            onCancel()
        }
    }
}
