import SwiftUI
import UniformTypeIdentifiers

struct DeskPetGallery: View {
    @Binding var style: String
    @Binding var enabled: Bool
    var onRevise: ((StoredDeskPet.CreationOrigin) -> Void)?
    @Environment(AppModel.self) private var app
    @State private var renameTarget: StoredDeskPet?
    @State private var previewTarget: StoredDeskPet?
    @State private var deleteTarget: StoredDeskPet?
    @State private var name = ""
    @State private var exporting = false
    @State private var document: PetExport?
    @State private var filename = ""
    private var library: DeskPetLibrary { .shared }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 12)], spacing: 12) {
            ForEach(library.styles, id: \.id) { option in tile(option) }
        }
        .padding(.vertical, 8)
        .alert("重命名", isPresented: presented($renameTarget), presenting: renameTarget) { pet in
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") {
                do { try library.rename(pet, to: name) }
                catch { report(error) }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("删除宠物？", isPresented: presented($deleteTarget), titleVisibility: .visible, presenting: deleteTarget) { option in
            Button("删除", role: .destructive) {
                do { try library.remove(option) }
                catch { report(error) }
            }
        } message: { option in
            Text(verbatim: option.name)
        }
        .sheet(item: $previewTarget) { pet in
            SheetStack {
                DeskPetPreview(pet: pet) { origin in
                    previewTarget = nil
                    onRevise?(origin)
                }
            }.sheetNotices()
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: document?.type ?? .png, defaultFilename: filename) { result in
            if case .failure(let error) = result { report(error) }
            document = nil
        }
    }

    private func tile(_ option: DeskPetStyle) -> some View {
        let selected = option.id == style
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                style = option.id
                enabled = true
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    ZStack(alignment: .topTrailing) {
                        option.thumbnail
                            .frame(height: 66)
                            .frame(maxWidth: .infinity)
                            .accessibilityHidden(true)
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Palette.link)
                                .accessibilityHidden(true)
                        }
                    }
                    option.title.font(.subheadline.weight(selected ? .semibold : .regular))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(Palette.ink)
                .background(selected ? Palette.bubble : Palette.field, in: RoundedRectangle(cornerRadius: 14))
                .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Palette.link : Palette.stroke) }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityActions {
                if case .custom(let pet) = option {
                    Button("重命名") { beginRename(pet) }
                    Button("删除") { deleteTarget = pet }
                }
            }
            HStack(spacing: 4) {
                if case .custom(let pet) = option, let credit = pet.workshop {
                    WorkshopAuthor(credit: credit)
                }
                Spacer(minLength: 0)
                if case .custom(let pet) = option {
                    Menu { actions(pet) } label: {
                        Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(Text("管理宠物"))
                }
            }
        }
    }

    @ViewBuilder private func actions(_ pet: StoredDeskPet) -> some View {
        Button { previewTarget = pet } label: { Label("预览宠物", systemImage: "eye") }
        Button { beginRename(pet) } label: { Label("重命名", systemImage: "pencil") }
        if pet.workshop == nil {
            Button {
                do {
                    let (data, type) = try library.export(pet)
                    document = PetExport(data: data, type: type)
                    filename = pet.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
                    exporting = true
                } catch { report(error) }
            } label: { Label("导出宠物", systemImage: "square.and.arrow.up") }
        }
        Button(role: .destructive) { deleteTarget = pet } label: { Label("删除", systemImage: "trash") }
    }

    private func beginRename(_ pet: StoredDeskPet) { name = pet.name; renameTarget = pet }

    private func presented<Value>(_ target: Binding<Value?>) -> Binding<Bool> {
        Binding(get: { target.wrappedValue != nil }, set: { if !$0 { target.wrappedValue = nil } })
    }

    private func report(_ error: Error) {
        if (error as NSError).code != NSUserCancelledError { app.showToast(error.localizedDescription, tone: .warning) }
    }
}

private struct PetExport: FileDocument {
    static let readableContentTypes: [UTType] = [.png, .jpeg, .gif, .webP, KuroWorkshop.Kind.cat.type]
    let data: Data
    let type: UTType

    init(data: Data, type: UTType) { self.data = data; self.type = type }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
        type = configuration.contentType
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct DeskPetPreview: View {
    let pet: StoredDeskPet
    var onRevise: ((StoredDeskPet.CreationOrigin) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle
    @AppStorage(PetDefaults.enabled) private var enabled = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                DeskPetStyle.custom(pet).sprite(activity: .resting)
                    .frame(maxWidth: 240).frame(height: 200)
                    .accessibilityHidden(true)
                Text(verbatim: pet.name).font(.headline)
                Button("立即使用") {
                    guard DeskPetLibrary.shared.pets.contains(where: { $0.id == pet.id }) else { dismiss(); return }
                    style = pet.id.uuidString
                    enabled = true
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                if let origin = pet.creation, let onRevise {
                    Button("继续修改") { onRevise(origin) }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(20)
        }
        .background(Palette.background)
        .navigationTitle("预览宠物")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DeskPetImportPreview: View {
    let preview: DeskPetLibrary.ImportPreview
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var activity = PetActivity.resting
    @State private var animation = 0

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                KuroWorkshopScene(skin: skin, keyboard: preview.keyboard, activity: activity.workshopName)
                    .id(animation)
                    .frame(maxWidth: 280)
                    .frame(height: 220)
                    .accessibilityHidden(true)
                Text(verbatim: preview.asset.credit.title).font(.headline)
                if !preview.asset.isGenerated { WorkshopAuthor(credit: preview.asset.credit) }
                Button("播放动作") {
                    activity = .celebrating
                    animation += 1
                }
                .buttonStyle(.bordered)
                Button("安装并使用") {
                    do {
                        try DeskPetLibrary.shared.install(preview)
                        dismiss()
                        app.showToast(String(localized: "已安装工坊素材"), tone: .success)
                    } catch {
                        app.showToast(error.localizedDescription, tone: .warning)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(20)
        }
        .background(Palette.background)
        .navigationTitle("预览")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
        }
    }

    private var skin: String? {
        guard preview.asset.kind == .cat else { return nil }
        return String(data: preview.asset.data, encoding: .utf8)
    }
}
