import SwiftUI

/// Read-only with respect to the agent. Moving a control recomputes the view locally.
struct IntelligentLayoutCard: View {
    let root: JSON
    let stateKey: String?
    var slot: IntelligentLayoutState.Slot? = nil
    @Environment(\.fishCardWitness) private var witness

    private struct Identity: Hashable {
        let scope: String?
        let root: JSON
    }

    var body: some View {
        Content(root: root, stateKey: stateKey, slot: slot)
            .id(Identity(scope: stateKey, root: root))
            .onAppear { witness?(.mounted) }
    }

    private struct Content: View {
        let root: JSON
        @StateObject private var state: IntelligentLayoutState
        @Environment(\.scenePhase) private var phase

        init(root: JSON, stateKey: String?, slot: IntelligentLayoutState.Slot?) {
            self.root = root
            _state = StateObject(wrappedValue: IntelligentLayoutState(root: root, stateKey: stateKey, slot: slot))
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                if root["type"].string == "stack", let title = root["title"].string {
                    Text(verbatim: title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .fixedSize(horizontal: false, vertical: true)
                }
                BotViewBody(root: root, inlineInputs: Binding(
                    get: { state.inputs }, set: { state.edit($0) }
                ), send: nil)
                .frame(maxWidth: .infinity, alignment: .leading)

                if state.hasControls {
                    Divider()
                    HStack(spacing: 8) {
                        Label("仅在本机计算", systemImage: "iphone")
                            .font(.caption)
                            .foregroundStyle(Palette.secondary)
                        Spacer(minLength: 0)
                        Button { state.reset() } label: {
                            Label("重置", systemImage: "arrow.counterclockwise")
                                .font(.footnote.weight(.medium))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!state.modified)
                    }
                }
            }
            .foregroundStyle(Palette.ink)
            .padding(.horizontal, state.hasControls ? 14 : 0)
            .padding(.top, state.hasControls ? 14 : 0)
            .padding(.bottom, state.hasControls ? 6 : 0)
            .background {
                if state.hasControls {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Palette.field.opacity(0.5))
                }
            }
            .overlay {
                if state.hasControls {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.stroke)
                }
            }
            .onChange(of: phase) { _, next in if next != .active { state.flush() } }
            .onDisappear { state.flush() }
        }
    }
}

/// The only drawing primitives on the inline surface. Coordinates are normalized, the
/// frame is bounded, and no web process, script, URL, or repeating timer is involved.
struct IntelligentLayoutDiagram: View {
    let node: JSON
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        let animate = node["animate"].bool == true && !reduceMotion
        let summary = node["summary"].string ?? ""
        VStack(alignment: .leading, spacing: 6) {
            Canvas { context, size in
                for shape in node["shapes"].array.prefix(48) {
                    func unit(_ key: String) -> CGFloat { CGFloat(shape[key].double ?? 0) }
                    let x = unit("x") * size.width
                    let y = unit("y") * size.height
                    let ink = GraphicsContext.Shading.color(Self.color(shape["tone"].string))
                    switch shape["kind"].string {
                    case "line":
                        var path = Path()
                        path.move(to: CGPoint(x: x, y: y))
                        path.addLine(to: CGPoint(x: unit("x2") * size.width, y: unit("y2") * size.height))
                        context.stroke(path, with: ink, lineWidth: 2)
                    case "rect":
                        let box = CGRect(x: x, y: y, width: unit("width") * size.width, height: unit("height") * size.height)
                        context.fill(Path(roundedRect: box, cornerRadius: 4), with: ink)
                    case "circle":
                        let r = unit("radius") * min(size.width, size.height)
                        context.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)), with: ink)
                    default: break
                    }
                }
            }
            .aspectRatio(2, contentMode: .fit)
            .frame(maxWidth: 540, maxHeight: 270)
            .clipped()
            .opacity(animate && !appeared ? 0.7 : 1)
            .scaleEffect(animate && !appeared ? 0.97 : 1)
            .animation(animate ? .easeOut(duration: 0.24) : nil, value: appeared)
            .onAppear { appeared = true }
            .accessibilityHidden(true)
            Text(verbatim: summary).font(.caption).foregroundStyle(Palette.secondary)
        }
    }

    private static func color(_ tone: String?) -> Color {
        switch tone {
        case "ink": Palette.ink
        case "accent", nil: Palette.link
        default: BotViewBody.tone(tone)
        }
    }
}

/// The same row wraps into fewer columns on compact devices and at large text sizes.
struct IntelligentLayoutRow<Content: View>: View {
    @ScaledMetric(relativeTo: .body) private var minimum: CGFloat = 120
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: min(minimum, 200)), spacing: 12, alignment: .topLeading)],
                  alignment: .leading, spacing: 12) {
            content
        }
    }
}

/// Native text and a decorative rail. There is no arbitrary path, image request,
/// link or submission action embedded in the timeline.
struct IntelligentLayoutTimeline: View {
    let items: [JSON]
    @ScaledMetric(relativeTo: .body) private var inset: CGFloat = 22

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                VStack(alignment: .leading, spacing: 4) {
                    if let label = item["label"].string {
                        Text(verbatim: label).font(.caption.weight(.medium)).foregroundStyle(Palette.secondary)
                    }
                    Text(verbatim: item["title"].string ?? "").font(.body.weight(.semibold))
                    if let detail = item["detail"].string {
                        Text(verbatim: detail).font(.callout).foregroundStyle(Palette.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, index + 1 == items.count ? 0 : 16)
                .padding(.leading, min(inset, 32))
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .topLeading) {
                    VStack(spacing: 3) {
                        Circle().fill(Palette.link).frame(width: 8, height: 8)
                        if index + 1 < items.count {
                            Rectangle().fill(Palette.stroke).frame(width: 1)
                        }
                    }
                    .padding(.top, 5).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
