import PhotosUI
import SwiftUI
import UIKit

struct PhotoQuizPage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var selections: [PhotosPickerItem] = []
    @State private var photos: [Data] = []
    @State private var routes: [Route] = []
    @State private var selected: Route?
    @State private var rubric = ""
    @State private var camera = false
    @State private var loadingModels = true
    @State private var loadingPhotos = false
    @State private var grading = false
    @State private var error: String?
    @State private var result: Reply?

    private var client: LearningClient { LearningClient(engine: app.client) }

    var body: some View {
        List {
            Section {
                ForEach(Array(photos.enumerated()), id: \.offset) { index, data in
                    HStack {
                        if let image = UIImage(data: data) {
                            Image(uiImage: image).resizable().scaledToFit().frame(width: 64, height: 72)
                                .accessibilityHidden(true)
                        }
                        Text("照片 \(index + 1)")
                        Spacer()
                        Button(role: .destructive) {
                            photos.remove(at: index)
                            result = nil
                        } label: {
                            Image(systemName: "minus.circle").accessibilityLabel("移除")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                PhotosPicker(selection: $selections, maxSelectionCount: max(1, 4 - photos.count), selectionBehavior: .ordered, matching: .images) {
                    Label("从相册添加", systemImage: "photo.on.rectangle")
                }
                .disabled(photos.count >= 4)
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button { camera = true } label: { Label("拍一张照片", systemImage: "camera") }
                        .disabled(photos.count >= 4)
                }
                if loadingPhotos { ProgressView() }
            } header: {
                Text("题目与作答")
            } footer: {
                Text("请把题目和作答一起拍清楚。一次最多 4 张、20 小题。")
            }
            .disabled(grading || loadingPhotos)

            Section {
                TextField("参考答案或评分标准（选填）", text: $rubric, axis: .vertical)
                    .lineLimit(2...6)
                if loadingModels {
                    ProgressView()
                } else if routes.isEmpty {
                    Text("没有找到支持图片的模型，请在模型设置里添加。")
                    Button("重新读取") { Task { await loadModels() } }
                } else {
                    Picker("批改模型", selection: $selected) {
                        ForEach(routes) { route in Text(verbatim: route.name).tag(Optional(route)) }
                    }
                }
            } footer: {
                Text("照片会发送给所选模型。批改完成后，答错和部分答对的题会自动进入错题本。")
            }
            .disabled(grading)

            Section {
                Button { Task { await grade() } } label: {
                    if grading { ProgressView() } else { Label("开始批改", systemImage: "checkmark.seal") }
                }
                .disabled(photos.isEmpty || selected == nil || grading || loadingPhotos)
                if let error { Text(verbatim: error).foregroundStyle(.red).font(.footnote) }
            }
            if let result { gradeResults(result) }
        }
        .groupedList()
        .navigationTitle("拍照批改")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() }.disabled(grading) } }
        .interactiveDismissDisabled(grading)
        .task { await loadModels() }
        .onChange(of: selections) { _, items in
            guard !items.isEmpty else { return }
            Task { await addPhotos(items) }
        }
        .fullScreenCover(isPresented: $camera) {
            CameraPicker { image in append(image) }.ignoresSafeArea()
        }
    }

    private func gradeResults(_ reply: Reply) -> some View {
        Section("批改结果") {
            if reply.items.allSatisfy({ $0.earned != nil && $0.possible != nil }) {
                let earned = reply.items.compactMap(\.earned).reduce(0, +)
                let possible = reply.items.compactMap(\.possible).reduce(0, +)
                LabeledContent("总分", value: "\(earned.formatted()) / \(possible.formatted())")
            }
            ForEach(reply.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(item.label, value: item.status)
                    if !item.prompt.isEmpty { Text(verbatim: item.prompt) }
                    if !item.given.isEmpty { LabeledContent("你的作答", value: item.given) }
                    if !item.expected.isEmpty { LabeledContent("参考答案", value: item.expected) }
                    if let earned = item.earned, let possible = item.possible {
                        LabeledContent("得分", value: "\(earned.formatted()) / \(possible.formatted())")
                    }
                    if !item.reason.isEmpty { Text(verbatim: item.reason).foregroundStyle(.secondary) }
                    if item.questionId != nil {
                        Label("已加入错题本", systemImage: "checkmark.circle").font(.footnote)
                    }
                }
            }
        }
    }

    private func loadModels() async {
        loadingModels = true
        error = nil
        defer { loadingModels = false }
        do {
            routes = try await client.call("quiz.photo.models", timeout: 60)
            selected = routes.first
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        loadingPhotos = true
        defer { loadingPhotos = false; selections = [] }
        for item in items {
            do {
                if let data = try await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    append(image)
                } else {
                    error = String(localized: "无法读取这张照片。")
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func append(_ image: UIImage) {
        guard photos.count < 4, image.size.width > 0, image.size.height > 0 else { return }
        let factor = min(1, 2_400 / max(image.size.width, image.size.height))
        let size = CGSize(width: max(1, image.size.width * factor), height: max(1, image.size.height * factor))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let prepared = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        for quality: CGFloat in [0.86, 0.72, 0.55, 0.4] {
            if let data = prepared.jpegData(compressionQuality: quality), data.count <= 1_000_000 {
                photos.append(data)
                result = nil
                error = nil
                return
            }
        }
        error = String(localized: "这张照片太大，请裁掉多余部分后再试。")
    }

    private func grade() async {
        guard let route = selected, !grading else { return }
        grading = true
        error = nil
        result = nil
        defer { grading = false }
        do {
            result = try await client.call("quiz.photo.grade", [
                "photos": .array(photos.map { .string($0.base64EncodedString()) }),
                "provider": .string(route.provider), "model": .string(route.model),
                "rubric": .string(rubric),
                "tzOffset": .number(Double(TimeZone.current.secondsFromGMT() / 60)),
            ], timeout: 180)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct Route: Decodable, Hashable, Identifiable {
        let provider: String
        let model: String
        let name: String
        var id: String { "\(provider)/\(model)" }
    }

    private struct Reply: Decodable {
        let items: [Item]
    }

    private struct Item: Decodable, Identifiable {
        let index: Int
        let label: String
        let prompt: String
        let given: String
        let expected: String
        let reason: String
        let verdict: String
        let earned: Double?
        let possible: Double?
        let questionId: Int?
        var id: Int { index }

        var status: String {
            switch verdict {
            case "correct": String(localized: "正确")
            case "partial": String(localized: "部分正确")
            case "incorrect": String(localized: "错误")
            default: String(localized: "无法确认")
            }
        }
    }
}
