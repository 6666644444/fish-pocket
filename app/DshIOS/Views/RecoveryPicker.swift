import SwiftUI
import UniformTypeIdentifiers

/// Keep one presenter on the page (not on a lazy Form row). The system may
/// deliver both a delegate event and an interactive dismissal. Consume at most
/// one result. The dismissal handler also covers a swipe without a callback.
struct RecoveryPicker: UIViewControllerRepresentable {
    enum Kind { case zip, restoreFolder, backupFolder }

    @MainActor final class Request: Identifiable {
        let kind: Kind
        private(set) var result: Result<URL, FishArchive.Failure>?
        private var finished = false

        init(_ kind: Kind) { self.kind = kind }

        @discardableResult
        func finish(_ urls: [URL]?) -> Bool {
            guard !finished else { return false }
            finished = true
            if let urls {
                if urls.count == 1, let url = urls.first, url.isFileURL {
                    result = .success(url)
                } else {
                    result = .failure(.access)
                }
            }
            return true
        }
    }

    let request: Request
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(request: request, close: close) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        Self.makePicker(for: request.kind, delegate: context.coordinator)
    }

    static func makePicker(for kind: Kind, delegate: Coordinator) -> UIDocumentPickerViewController {
        // Ask Files only for a URL. BackupFolder owns the coordinated,
        // bounded copy so the app can report read failures and cancel.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: kind == .zip ? [.zip] : [.folder],
                                                    asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = delegate
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let request: Request
        private let close: () -> Void

        init(request: Request, close: @escaping () -> Void) {
            self.request = request
            self.close = close
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            if request.finish(nil) { close() }
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if request.finish(urls) { close() }
        }
    }
}
