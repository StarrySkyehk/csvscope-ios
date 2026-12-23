import UIKit
import UniformTypeIdentifiers

/// Presents `UIDocumentPickerViewController` directly via UIKit from the active key window's
/// topmost view controller, using `asCopy: true` and `[.item]`.
///
/// Why this avoids the "only previously-shared files can be selected / tap does nothing" bug:
/// 1. `asCopy: false` requires in-place File Provider / sandbox permission negotiation, which
///    silently fails or blocks taps on never-opened files in sideloaded apps, iCloud Drive,
///    and third-party providers (WeChat/QQ/OneDrive). `asCopy: true` lets iOS materialize &
///    clone the file into our app's Inbox with full local read access (APFS COW clone for local files).
/// 2. Direct UIKit `present(...)` avoids SwiftUI `.sheet` + remote view controller dismissal conflicts.
@MainActor
public final class DocumentPickerPresenter: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var activeInstance: DocumentPickerPresenter?

    private let onPick: (URL) -> Void
    private let onCancel: () -> Void
    private let onError: (String) -> Void

    private init(
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onPick = onPick
        self.onCancel = onCancel
        self.onError = onError
    }

    public static func present(
        onPick: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void = {},
        onError: @escaping (String) -> Void = { _ in }
    ) {
        guard let presenter = topViewController() else {
            let msg = "无法获取当前界面窗口，请重试。"
            CrashReporter.shared.recordEvent("DocumentPickerPresenter ERROR: \(msg)")
            onError(msg)
            return
        }

        // Prevent stacking two pickers on rapid double-tap
        if presenter is UIDocumentPickerViewController {
            CrashReporter.shared.recordEvent("DocumentPickerPresenter skipped: picker already visible")
            return
        }

        let coordinator = DocumentPickerPresenter(onPick: onPick, onCancel: onCancel, onError: onError)
        activeInstance = coordinator

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = coordinator
        picker.presentationController?.delegate = coordinator
        picker.modalPresentationStyle = .formSheet

        CrashReporter.shared.recordEvent("DocumentPickerPresenter presenting (asCopy=true, types=[.item])")
        presenter.present(picker, animated: true)
    }

    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        defer { Self.activeInstance = nil }
        guard let url = urls.first else {
            CrashReporter.shared.recordEvent("DocumentPicker didPickDocumentsAt returned empty array")
            onCancel()
            return
        }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path))
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let readable = FileManager.default.isReadableFile(atPath: url.path)
        CrashReporter.shared.recordEvent("DocumentPicker picked: \(url.lastPathComponent) (size=\(size), readable=\(readable), scheme=\(url.scheme ?? "nil"))")
        DispatchQueue.main.async {
            self.onPick(url)
        }
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        defer { Self.activeInstance = nil }
        CrashReporter.shared.recordEvent("DocumentPicker cancelled by user")
        onCancel()
    }

    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        defer { Self.activeInstance = nil }
        CrashReporter.shared.recordEvent("DocumentPicker dismissed interactively")
        onCancel()
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
