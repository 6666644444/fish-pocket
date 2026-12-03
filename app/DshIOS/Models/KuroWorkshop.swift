import Foundation
import UniformTypeIdentifiers

struct WorkshopCredit: Codable, Equatable, Sendable {
    let slug: String
    let title: String
    let author: String
    let authorURL: URL?

    static let site = URL(string: "https://workshop.kurocat.cc/")!
}

enum KuroWorkshop {
    static let homepage = URL(string: "https://kurocat.cc/")!
    static let repository = URL(string: "https://github.com/chanke17/KuroCat")!

    enum Kind: String, Sendable {
        case cat = "kurocat", keyboard = "kurokb"

        var type: UTType { UTType(importedAs: "cc.kurocat.\(rawValue)", conformingTo: .json) }
        var limit: Int { self == .cat ? 8 << 20 : 64 << 10 }
    }

    static var importTypes: [UTType] { [Kind.cat.type, Kind.keyboard.type] }

    enum AssetError: LocalizedError {
        case invalid, artwork, unsupportedVersion, invalidLink

        var errorDescription: String? {
            switch self {
            case .invalid: String(localized: "无法读取工坊素材。")
            case .artwork: String(localized: "这款外观依赖独立插画，暂不支持安装。")
            case .unsupportedVersion: String(localized: "暂不支持此工坊文件的格式版本。")
            case .invalidLink: String(localized: "请粘贴 KuroCat 工坊的作品链接。")
            }
        }
    }

    struct Asset: Sendable {
        let kind: Kind
        let data: Data
        let credit: WorkshopCredit

        init(kind: Kind, data: Data, name: String, slug: String) throws {
            struct Header: Decodable {
                let formatVersion: Int?
                let name: String?
                let author: String?
                let authorUrl: String?
            }
            guard !data.isEmpty, data.count <= kind.limit,
                  let header = try? JSONDecoder().decode(Header.self, from: data) else { throw AssetError.invalid }
            guard let version = header.formatVersion,
                  (1...(kind == .cat ? 2 : 1)).contains(version) else { throw AssetError.unsupportedVersion }
            func label(_ value: String?, fallback: String) -> String {
                guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return fallback }
                return String(value.prefix(80))
            }
            let authorURL = header.authorUrl.flatMap { URL(string: $0) }.flatMap { url in
                url.scheme == "https" && url.host != nil ? url : nil
            }
            self.kind = kind
            self.data = data
            self.credit = WorkshopCredit(slug: slug, title: label(header.name, fallback: name),
                                         author: label(header.author, fallback: "KuroCat"), authorURL: authorURL)
        }
    }

    static func asset(at file: URL) async throws -> Asset {
        guard file.isFileURL, let kind = Kind(rawValue: file.pathExtension.lowercased()) else { throw AssetError.invalid }
        return try await Task.detached(priority: .userInitiated) {
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: kind.limit + 1) ?? Data()
            return try Asset(kind: kind, data: data, name: file.deletingPathExtension().lastPathComponent,
                             slug: UUID().uuidString)
        }.value
    }

    static func destination(for link: String) throws -> (kind: Kind, slug: String, url: URL) {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == WorkshopCredit.site.host,
              parts.user == nil, parts.password == nil, parts.port == nil else { throw AssetError.invalidLink }
        let path = parts.percentEncodedPath.split(separator: "/").map(String.init)
        let fragment = parts.percentEncodedFragment?.split(separator: "/").map(String.init) ?? []
        let kind: Kind, slug: String, filename: String
        if (path.isEmpty || path == ["index.html"]), fragment.count == 2, fragment[0] == "plaza" {
            // The workshop shares this public URL from the skin's detail sheet.
            (kind, slug, filename) = (.cat, fragment[1], "skin.kurocat")
        } else if path.count == 3, path[0] == "community", path[2] == "skin.kurocat" {
            (kind, slug, filename) = (.cat, path[1], path[2])
        } else if path.count == 3, path[0] == "community-keyboards", path[2] == "keyboard.json" {
            (kind, slug, filename) = (.keyboard, path[1], path[2])
        } else {
            throw AssetError.invalidLink
        }
        guard !slug.isEmpty, slug.utf8.count <= 100, slug.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw AssetError.invalidLink }
        let folder = kind == .cat ? "community" : "community-keyboards"
        let url = WorkshopCredit.site.appending(path: folder).appending(path: slug).appending(path: filename)
        return (kind, slug, url)
    }

    static func asset(from link: String) async throws -> Asset {
        let (kind, slug, url) = try destination(for: link)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength <= Int64(kind.limit) else { throw AssetError.invalid }
        var data = Data()
        for try await byte in bytes {
            guard data.count < kind.limit else { throw AssetError.invalid }
            data.append(byte)
        }
        return try Asset(kind: kind, data: data, name: slug, slug: slug)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

struct WorkshopKeyboard: Codable, Equatable, Sendable {
    let credit: WorkshopCredit
    let json: String

    init(credit: WorkshopCredit, data: Data) throws {
        struct Theme: Decodable {
            let formatVersion: Int
            let colors: [String: ColorValue]
        }
        let theme = try JSONDecoder().decode(Theme.self, from: data)
        guard theme.formatVersion == 1 else { throw KuroWorkshop.AssetError.unsupportedVersion }
        let keys = ["mouseBody", "mouseBorder", "wheel", "base", "deck", "key", "keyBorder", "accent"]
        guard keys.allSatisfy({ key in
            guard case .string(let value)? = theme.colors[key] else { return false }
            return Self.isColor(value)
        }) else { throw KuroWorkshop.AssetError.invalid }
        self.credit = credit
        self.json = String(decoding: data, as: UTF8.self)
    }

    private enum ColorValue: Decodable {
        case string(String), bool

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let string = try? value.decode(String.self) { self = .string(string) }
            else { _ = try value.decode(Bool.self); self = .bool }
        }
    }

    static func isColor(_ value: String) -> Bool {
        let digits = value.dropFirst().utf8
        return value.first == "#" && (digits.count == 6 || digits.count == 8) && digits.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }
}
