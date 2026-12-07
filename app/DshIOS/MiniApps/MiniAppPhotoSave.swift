import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

enum MiniAppPhotoSave {
    static let byteLimit = 50 * 1024 * 1024

    struct Payload: Equatable, Sendable {
        let base64: String
        let mimeType: String

        init?(_ fields: [String: Any]) {
            guard fields.count == 3, let data = fields["data"] as? String,
                  !data.isEmpty, data.utf16.count <= ((byteLimit + 2) / 3) * 4,
                  let mimeType = fields["type"] as? String, mimeType.utf16.count <= 128 else { return nil }
            base64 = data
            self.mimeType = mimeType.lowercased()
        }
    }

    enum Asset: Sendable {
        case photo(Data)
        case video(URL)

        func removeTemporaryFile() {
            if case .video(let url) = self { try? FileManager.default.removeItem(at: url) }
        }

        func save() async throws {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                switch self {
                case .photo(let data): request.addResource(with: .photo, data: data, options: nil)
                case .video(let url): request.addResource(with: .video, fileURL: url, options: nil)
                }
            }
        }
    }

    actor Decoder {
        static let shared = Decoder()

        func prepare(_ payload: Payload) async -> Asset? {
            guard !Task.isCancelled, let data = Data(base64Encoded: payload.base64),
                  !data.isEmpty, data.count <= byteLimit else { return nil }
            if let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) > 0,
               let format = CGImageSourceGetType(image),
               let type = UTType(format as String), type.conforms(to: .image), !type.conforms(to: .svg) {
                return .photo(data)
            }
            guard let type = UTType(mimeType: payload.mimeType), type.conforms(to: .movie),
                  let ext = type.preferredFilenameExtension, ["mov", "mp4", "m4v"].contains(ext) else { return nil }
            let file = FileManager.default.temporaryDirectory.appending(path: "miniapp-\(UUID().uuidString).\(ext)")
            let asset = Asset.video(file)
            do {
                try data.write(to: file, options: [.atomic, .completeFileProtection])
                let movie = AVURLAsset(url: file)
                let tracks = try await movie.loadTracks(withMediaType: .video)
                guard !tracks.isEmpty, !Task.isCancelled else {
                    asset.removeTemporaryFile()
                    return nil
                }
                return asset
            } catch {
                asset.removeTemporaryFile()
                return nil
            }
        }
    }
}
