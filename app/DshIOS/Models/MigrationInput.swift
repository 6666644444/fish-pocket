import Foundation
import UniformTypeIdentifiers

enum MigrationInput {
    case file(URL)
    case folder(URL)
    case paste(NSItemProvider)

    /// Called only by the system Paste button. Accept actual file contents,
    /// never a string, path or URL acquired from the clipboard.
    @MainActor static func pasted(_ providers: [NSItemProvider]) throws -> Self {
        guard providers.count == 1, let provider = providers.first,
              provider.hasItemConformingToTypeIdentifier(UTType.zip.identifier) else {
            throw FishArchive.Failure.access
        }
        return .paste(provider)
    }

    /// Files releases its temporary representation as soon as the handler
    /// returns. Finish copying inside that handler, even for a large archive.
    @MainActor static func receive(_ provider: NSItemProvider, to dest: URL) async throws -> RecoveryImport.Receipt {
        try Task.checkCancellation()
        let suggested = ((provider.suggestedName ?? "") as NSString).lastPathComponent
        let stream = AsyncThrowingStream<RecoveryImport.Receipt, Error> { continuation in
            let copying = Progress(totalUnitCount: 1)
            let loading = provider.loadFileRepresentation(forTypeIdentifier: UTType.zip.identifier) { file, error in
                do {
                    guard let file, error == nil else { throw FishArchive.Failure.access }
                    guard !copying.isCancelled else { throw CancellationError() }
                    let fingerprint = try RecoveryImport.copy(file, to: dest) {
                        if copying.isCancelled { throw CancellationError() }
                    }
                    let name = suggested.isEmpty ? file.lastPathComponent : suggested
                    continuation.yield(.init(name: name, modified: nil, fingerprint: fingerprint))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason {
                    copying.cancel()
                    loading.cancel()
                }
            }
        }
        for try await receipt in stream {
            try Task.checkCancellation()
            return receipt
        }
        throw CancellationError()
    }
}
