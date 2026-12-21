import SwiftUI

/// Uses the same scoped file (or downloaded temporary copy) as sharing.
/// The original is never rewritten or sent to an online converter.
struct OfficePreviewView: View {
    let url: URL
    let name: String
    @State private var document: OfficeDocument?
    @State private var failed = false
    @State private var selectedSheet = ""

    var body: some View {
        Group {
            if let document {
                switch document {
                case .sheets(let sheets):
                    if let sheet = sheets.first(where: { $0.id == selectedSheet }) ?? sheets.first {
                        VStack(alignment: .leading, spacing: 10) {
                            if sheets.count > 1 {
                                Picker("工作表", selection: $selectedSheet) {
                                    ForEach(sheets) { item in Text(verbatim: item.name).tag(item.id) }
                                }.pickerStyle(.menu)
                            } else {
                                Text(verbatim: sheet.name).font(.headline).padding(.horizontal)
                            }
                            Text("显示原始数值。仅重算简单公式，其余显示公式原文。")
                                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                            if sheet.truncated { Text("仅显示部分内容").font(.footnote).padding(.horizontal) }
                            OfficeGrid(sheet: sheet).id(sheet.id)
                        }
                        .padding(.top, 10)
                    }
                case .slides(let slides):
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            Text("内容预览可能省略部分格式、图表或动画。")
                                .font(.footnote).foregroundStyle(.secondary)
                            ForEach(slides) { slide in
                                SlidePreview(slide: slide)
                            }
                        }.padding()
                    }
                }
            } else if failed {
                ContentUnavailableView {
                    Label("无法完整预览此文件", systemImage: "doc.questionmark")
                } description: {
                    Text("请从菜单打开原件并在办公软件中核对。")
                }
            } else { ProgressView("文档渲染中...") }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            document = nil
            failed = false
            let source = url, filename = name
            let work = Task.detached(priority: .userInitiated) {
                try OfficeDocument.load(url: source, name: filename)
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: { work.cancel() }
                try Task.checkCancellation()
                if case .sheets(let sheets) = result { selectedSheet = sheets.first?.id ?? "" }
                document = result
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .background {
            if let document {
                Color.clear.onAppear { OfficePreviewCheck.recordContent(url, document: document) }
            }
        }
        #endif
    }
}

private struct OfficeGrid: View {
    let sheet: OfficeSheet
    @ScaledMetric(relativeTo: .body) private var cellWidth: CGFloat = 156

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 1, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(sheet.rows, id: \.self) { row in
                        HStack(alignment: .top, spacing: 1) {
                            header(String(row), width: 60)
                            ForEach(sheet.columns, id: \.self) { column in
                                let address = OfficeSheet.Address(row, column)
                                let value = sheet.values[address] ?? ""
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: value)
                                        .monospacedDigit().textSelection(.enabled)
                                    if let formula = sheet.formulas[address], !value.hasPrefix("="), !formula.isEmpty {
                                        Text(verbatim: "=" + String(formula.prefix(256)))
                                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(9)
                                .frame(width: cellWidth, alignment: .leading)
                                .background(Color(uiColor: .systemBackground))
                            }
                        }
                    }
                } header: {
                    HStack(spacing: 1) {
                        header("", width: 60)
                        ForEach(sheet.columns, id: \.self) { column in
                            header(OfficeSheet.Address.label(column), width: cellWidth)
                        }
                    }
                }
            }
            .background(Color(uiColor: .separator))
        }
    }

    private func header(_ label: String, width: CGFloat) -> some View {
        Text(verbatim: label).font(.subheadline.bold())
            .frame(width: width).padding(.vertical, 9)
            .background(Color(uiColor: .secondarySystemBackground))
    }
}

private struct SlidePreview: View {
    let slide: OfficeSlide
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "\(slide.number)").font(.caption.bold()).foregroundStyle(.secondary)
            if slide.items.contains(where: { $0.frame != nil }) {
                Color.white.aspectRatio(slide.ratio, contentMode: .fit)
                    .overlay {
                        GeometryReader { reader in
                            ForEach(slide.items) { item in
                                if let frame = item.frame {
                                    let size = reader.size
                                    Group {
                                        if let image = item.image {
                                            Image(decorative: image, scale: 1).resizable().scaledToFit()
                                        } else {
                                            Text(verbatim: item.text)
                                                .font(.system(size: max(9, item.font * size.width)))
                                                .foregroundStyle(.black).minimumScaleFactor(0.6)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .frame(width: frame.width * size.width, height: frame.height * size.height, alignment: .leading)
                                    .position(x: frame.midX * size.width, y: frame.midY * size.height)
                                }
                            }
                        }
                    }
                    .clipped()
                    .overlay(Rectangle().stroke(.secondary.opacity(0.3)))
            }
            // Accessible full text also covers inherited placeholder coordinates,
            // grouped shapes, tables and text too small for the miniature.
            ForEach(slide.items) { item in
                if !item.text.isEmpty { Text(verbatim: item.text).textSelection(.enabled) }
                if item.frame == nil, let image = item.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                }
            }
            if slide.items.isEmpty { Text("无法完整预览此文件").foregroundStyle(.secondary) }
            else if slide.truncated { Text("仅显示部分内容").font(.footnote).foregroundStyle(.secondary) }
            Divider()
        }
    }
}
