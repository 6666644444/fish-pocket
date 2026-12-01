import ImageIO
import SwiftUI

struct KuroWorkshopView: View {
    @Environment(AppModel.self) private var app
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle
    @AppStorage(PetDefaults.enabled) private var enabled = false
    @State private var kind: KuroWorkshop.Kind = .cats
    @State private var entries: [WorkshopEntry] = []
    @State private var loading = true
    @State private var failed = false
    @State private var reload = 0
    @State private var installing: String?
    @State private var pending: WorkshopEntry?
    @State private var thumbnails = WorkshopThumbnails()
    private var library: DeskPetLibrary { .shared }

    var body: some View {
        List {
            Section {
                Picker("KuroCat 工坊", selection: $kind) {
                    Text("猫咪外观").tag(KuroWorkshop.Kind.cats)
                    Text("键盘主题").tag(KuroWorkshop.Kind.keyboards)
                }
                .pickerStyle(.segmented)
                .disabled(installing != nil)
                Link(destination: WorkshopCredit.site) {
                    Label("打开工坊原站", systemImage: "arrow.up.right.square")
                }
            } footer: {
                Text("素材从 KuroCat 工坊下载，作者信息会保留在本机。工坊作品仅供个人使用。")
            }
            .groupedRow()

            if kind == .keyboards, let theme = library.keyboard {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: theme.credit.title).font(.headline)
                        WorkshopAuthor(credit: theme.credit)
                    }
                    Button("恢复默认键盘") {
                        do { try library.selectKeyboard(nil) }
                        catch { app.showToast(error.localizedDescription, tone: .warning) }
                    }
                    .disabled(installing != nil)
                }
                .groupedRow()
            }

            Section {
                if loading {
                    ProgressView()
                } else if failed {
                    Button("重试") { reload += 1 }
                } else if entries.isEmpty {
                    Text("暂无工坊作品").foregroundStyle(Palette.secondary)
                } else {
                    ForEach(entries) { entry in
                        Button { pending = entry } label: { row(entry, kind: kind) }
                            .buttonStyle(.plain)
                            .disabled(installing != nil)
                    }
                }
            }
            .groupedRow()
        }
        .groupedList()
        .inkTint()
        .navigationTitle("KuroCat 工坊")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(kind.rawValue):\(reload)") { await load(kind) }
        .confirmationDialog("下载并使用", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { entry in
            Button("下载并使用") {
                let selectedKind = kind
                installing = entry.slug
                Task { await install(entry, kind: selectedKind) }
            }
        } message: { entry in
            Text(verbatim: entry.title)
        }
    }

    private func row(_ entry: WorkshopEntry, kind: KuroWorkshop.Kind) -> some View {
        HStack(spacing: 12) {
            WorkshopThumbnail(entry: entry, kind: kind,
                              keyboard: kind == .cats ? library.keyboard : nil, cache: thumbnails)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: entry.title).font(.headline).foregroundStyle(Palette.ink)
                Text(verbatim: entry.author).font(.subheadline).foregroundStyle(Palette.secondary)
                swatches(entry).accessibilityHidden(true)
                if let description = entry.description, !description.isEmpty {
                    Text(verbatim: description).font(.caption).foregroundStyle(Palette.secondary)
                }
            }
            Spacer(minLength: 4)
            if installing == entry.slug { ProgressView() }
            else if selected(entry) { Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.link) }
            else { Image(systemName: "arrow.down.circle").foregroundStyle(Palette.link) }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected(entry) ? .isSelected : [])
    }

    private func swatches(_ entry: WorkshopEntry) -> some View {
        HStack(spacing: 3) {
            ForEach(Array(entry.swatches.enumerated()), id: \.offset) { _, value in
                if WorkshopKeyboard.isColor(value), let rgb = UInt32(value.dropFirst(), radix: 16) {
                    let rgba = value.utf8.count == 9 ? rgb : (rgb << 8) | 255
                    Capsule().fill(Color(red: Double((rgba >> 24) & 255) / 255,
                                         green: Double((rgba >> 16) & 255) / 255,
                                         blue: Double((rgba >> 8) & 255) / 255,
                                         opacity: Double(rgba & 255) / 255))
                        .frame(width: 11, height: 6)
                        .overlay { Capsule().strokeBorder(Palette.stroke) }
                }
            }
        }
    }

    private func selected(_ entry: WorkshopEntry) -> Bool {
        if kind == .keyboards { return library.keyboard?.credit.slug == entry.slug }
        return library.pets.contains { $0.workshop?.slug == entry.slug && $0.id.uuidString == style }
    }

    private func load(_ requested: KuroWorkshop.Kind) async {
        loading = true
        failed = false
        entries = []
        do {
            let next = try await KuroWorkshop.catalog(requested)
            guard !Task.isCancelled, requested == kind else { return }
            entries = next
            loading = false
        } catch {
            guard !Task.isCancelled, requested == kind else { return }
            failed = true
            loading = false
        }
    }

    private func install(_ entry: WorkshopEntry, kind: KuroWorkshop.Kind) async {
        defer { installing = nil }
        do {
            if kind == .cats {
                let pet: StoredDeskPet
                if let existing = library.pets.first(where: { $0.workshop?.slug == entry.slug }) {
                    pet = existing
                } else {
                    let data = try await KuroWorkshop.asset(entry, kind: kind)
                    pet = try await library.installSkin(data, credit: entry.credit)
                }
                style = pet.id.uuidString
                enabled = true
            } else {
                let data = try await KuroWorkshop.asset(entry, kind: kind)
                let theme = try WorkshopKeyboard(credit: entry.credit, data: data)
                try library.selectKeyboard(theme)
                if !PetDefaults.kuroCatSelected {
                    guard let cat = library.styles.first(where: { $0.usesKuroCat }) else { return }
                    style = cat.id
                }
                enabled = true
            }
        } catch {
            app.showToast(error.localizedDescription, tone: .warning)
        }
    }
}

@MainActor
private final class WorkshopThumbnails {
    private let images = NSCache<NSString, UIImage>()
    private var page: KuroWorkshopPage?
    private var rendering = false

    init() { images.totalCostLimit = 12 << 20 }

    func image(for entry: WorkshopEntry, kind: KuroWorkshop.Kind, keyboard: WorkshopKeyboard?, key: String) async -> UIImage? {
        if let image = images.object(forKey: key as NSString) { return image }
        do {
            // The official image includes its original keyboard. Render the selected combination locally.
            if keyboard == nil || kind == .keyboards,
               let data = try? await KuroWorkshop.preview(entry, kind: kind), let image = Self.decode(data) {
                return remember(image, key: key)
            }
            let data = try await KuroWorkshop.asset(entry, kind: kind)
            if kind == .cats {
                struct Skin: Decodable { let renderStyle: String? }
                if let style = (try? JSONDecoder().decode(Skin.self, from: data))?.renderStyle,
                   let artwork = try? await KuroWorkshop.illustration(style: style), let image = Self.decode(artwork) {
                    return remember(image, key: key)
                }
            }
            let skin = kind == .cats ? String(decoding: data, as: UTF8.self) : nil
            let theme = kind == .cats ? keyboard : try WorkshopKeyboard(credit: entry.credit, data: data)
            while rendering { try await Task.sleep(for: .milliseconds(25)) }
            try Task.checkCancellation()
            if let image = images.object(forKey: key as NSString) { return image }
            rendering = true
            defer { rendering = false }
            if page == nil { page = KuroWorkshopPage() }
            if let rendered = try? await page?.workshopThumbnail(skin: skin, keyboard: theme, keyboardOnly: kind == .keyboards),
               let image = Self.decode(rendered) { return remember(image, key: key) }
            if kind == .cats, let image = Self.embeddedPreview(in: data) {
                return remember(image, key: key)
            }
        } catch { }
        if !Task.isCancelled, keyboard != nil,
           let data = try? await KuroWorkshop.preview(entry, kind: kind), let image = Self.decode(data) {
            return remember(image, key: key)
        }
        return nil
    }

    private func remember(_ image: UIImage, key: String) -> UIImage {
        images.setObject(image, forKey: key as NSString, cost: image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        return image
    }

    private static func embeddedPreview(in data: Data) -> UIImage? {
        struct Preview: Decodable { let preview: String? }
        guard let encoded = (try? JSONDecoder().decode(Preview.self, from: data))?.preview else { return nil }
        let prefix = "data:image/png;base64,"
        let base64 = encoded.hasPrefix(prefix) ? String(encoded.dropFirst(prefix.count)) : encoded
        guard base64.utf8.count <= 4 << 20, let image = Data(base64Encoded: base64) else { return nil }
        return decode(image)
    }

    private static func decode(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 240,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

private struct WorkshopThumbnail: View {
    let entry: WorkshopEntry
    let kind: KuroWorkshop.Kind
    let keyboard: WorkshopKeyboard?
    let cache: WorkshopThumbnails
    @State private var image: UIImage?
    @State private var loadedKey: String?
    @State private var loading = true

    private var key: String { "\(kind.rawValue)/\(entry.slug)/\(keyboard?.json ?? "")" }

    var body: some View {
        Group {
            if loadedKey == key, let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if loading || loadedKey != key {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: kind == .cats ? "cat" : "keyboard").foregroundStyle(Palette.secondary)
            }
        }
        .frame(width: 80, height: 72)
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 10))
        .task(id: key) {
            let request = key
            loading = true
            let result = await cache.image(for: entry, kind: kind, keyboard: keyboard, key: request)
            guard !Task.isCancelled else { return }
            image = result
            loadedKey = request
            loading = false
        }
    }
}

struct WorkshopAuthor: View {
    let credit: WorkshopCredit

    var body: some View {
        HStack(spacing: 8) {
            if let url = credit.authorURL { Link(destination: url) { Text(verbatim: credit.author) } }
            else { Text(verbatim: credit.author) }
            Link("KuroCat 工坊", destination: WorkshopCredit.site)
        }
        .font(.caption)
        .foregroundStyle(Palette.secondary)
    }
}
