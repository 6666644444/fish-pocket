import SwiftUI
import UIKit
import XCTest
@testable import DshIOS

/// Hosted XCTest only. The normal app has no fixture route, launch argument or screenshot hook.
/// Capture the mounted hierarchy: SwiftUI ImageRenderer can omit UITextView and UIKit controls.
final class IntelligentLayoutVisualTests: XCTestCase {
    // Keep the reference tests source-compatible with the pre-redesign checkout. The exact same
    // Markdown and component payloads can then be run there without substituting an imitation UI.
    private static let prose = #"""
    # 怎样读懂一次实验？

    先看**变化的方向**，再看幅度。把相同条件下的 3 次观测记为 `samples`。

    ## 先做两步检查

    1. 确认每次测量的单位都是米（m）。
       - 保留原始读数，不把缺失项当成零。
    2. 用平均值 $\frac{a+b+c}{3}$ 描述这组数据。

    > 单次偏差不一定代表趋势。先检查仪器，再决定是否重测。
    """#

    private static let markdown = prose + "\n\n" + #"""
    ---

    ### 记录与核对

    | 次数 | 读数 | 环境 |
    | --- | --- | --- |
    | 1 | 2.1 m | 室内 |
    | 2 | 2.3 m | 室内 |
    | 3 | 2.2 m | 室内 |

    ```swift
    let mean = samples.reduce(0, +) / 3
    ```

    平均值是 **2.2 m**。下一次也按相同条件记录。
    """#

    // Semantically equal to the engine evaluation corpus. These constants live only in the
    // test target, so neither a source checkout on the simulator nor network access is needed.
    private static let quantity = #"""
    {"version":1,"fallback":"每件 5 元，2 件共 10 元。","root":{"type":"stack","children":[
      {"type":"slider","id":"n","label":"件数","min":1,"max":10,"step":1,"value":2},
      {"type":"metric","label":"合计（元）","value":{"=":"n*5"}}
    ]}}
    """#

    private static let mortgage = #"""
    {"version":1,"fallback":"等额本息示例，贷款 100 万元，年利率 3%，30 年，月供约 4216.04 元。",
     "root":{"type":"stack","title":"等额本息试算","children":[
       {"type":"slider","id":"p","label":"本金（万元）","min":10,"max":500,"step":1,"value":100},
       {"type":"slider","id":"r","label":"年利率（%）","min":0,"max":10,"step":0.05,"value":3},
       {"type":"slider","id":"y","label":"期限（年）","min":1,"max":30,"step":1,"value":30},
       {"type":"row","children":[
         {"type":"metric","label":"月供（元）","value":{"=":"format(pmt(p*10000,r/1200,y*12),2)"}},
         {"type":"metric","label":"总利息（万元）","value":{"=":"format(pmt(p,r/1200,y*12)*y*12-p,2)"}}
       ]}
     ]}}
    """#

    private static let motion = #"""
    {"version":1,"fallback":"忽略空气阻力。竖直向上初速为 19.6 米/秒时，2 秒到达最高点，4 秒回到起点。",
     "root":{"type":"stack","children":[
       {"type":"slider","id":"v","label":"初速度（米/秒）","min":10,"max":30,"step":0.1,"value":19.6},
       {"type":"plot","title":"竖直上抛的位移","xLabel":"时间（秒）","yLabel":"位移（米）","min":0,"max":4,
        "series":[{"name":"位移","y":{"=":"v*x-4.9*x*x"}}]},
       {"type":"metric","label":"到达最高点（秒）","value":{"=":"round(v/9.8,2)"}}
     ]}}
    """#

    private struct Phone {
        let width: CGFloat
        let dark: Bool
        var accessible = false
        var name: String {
            "\(Int(width))-\(dark ? "dark" : "light")-\(accessible ? "ax1" : "large")"
        }
    }

    private static let phones = [false, true].flatMap { dark in
        [Phone(width: 320, dark: dark), Phone(width: 430, dark: dark),
         Phone(width: 320, dark: dark, accessible: true)]
    }

    @MainActor
    private func reply(_ text: String, live: Bool = false) -> MarkdownView {
        MarkdownView(text: text, cached: !live, linksFiles: !live, selectable: !live,
                     intelligentScope: "layout-visual-fixture", persistIntelligentState: !live)
    }

    private func fence(_ payload: String) -> String {
        "```firefly-view\n" + payload + "\n```"
    }

    @MainActor
    func testMarkdownReferenceMatrix() throws {
        var timings: [Timing] = []
        for phone in Self.phones {
            try autoreleasepool {
                let stage = try Stage(phone)
                defer { stage.close() }
                let frame = try firstLayout(stage, source: Self.markdown, label: "a-markdown", timings: &timings)
                let views = stage.textViews
                let first = try XCTUnwrap(views.first { $0.text.contains("怎样读懂一次实验") })
                XCTAssertTrue(first.isSelectable)
                XCTAssertGreaterThanOrEqual(first.bounds.width, phone.width - 34, "A short fraction must not narrow the entire reply")
                XCTAssertTrue(views.contains { $0.text.contains("下一次也按相同条件记录") })
                XCTAssertTrue(views.contains { $0.text.contains("保留原始读数") })
                XCTAssertFalse(views.contains { $0.text.contains("**") })
                XCTAssertGreaterThan(frame.height, 300)
                XCTAssertTrue(frame.hasInkAtBothEnds, "Missing first or last section of the mounted reply")
                var formula = false
                for view in views {
                    let storage = view.textStorage
                    storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
                        if let attachment = value as? NSTextAttachment, attachment.image != nil { formula = true }
                    }
                    let rect = view.convert(view.bounds, to: stage.host.view)
                    XCTAssertGreaterThanOrEqual(rect.minX, -1)
                    XCTAssertLessThanOrEqual(rect.maxX, phone.width + 1)
                    XCTAssertLessThanOrEqual(rect.maxY, frame.height + 1)
                }
                XCTAssertTrue(formula, "The fraction must be drawn inside the actual reading view")
            }
        }
        try attach(timings, label: "a-markdown")
        try profileStreaming()
    }

    @MainActor
    func testComponentReferenceMatrix() throws {
        var timings: [Timing] = []
        let source = "每件 5 元，拖动滑杆试试不同的件数。\n\n" + fence(Self.quantity) + "\n\n合计会随件数变化。"
        XCTAssertNotNil(IntelligentLayout.decode(Self.quantity)?.root)
        for phone in Self.phones {
            try autoreleasepool {
                let stage = try Stage(phone)
                defer { stage.close() }
                let card = try firstLayout(stage, source: source, label: "c-quantity", timings: &timings)
                XCTAssertGreaterThan(card.height, 190)
                XCTAssertTrue(stage.textViews.contains { $0.text.contains("合计会随件数变化") })
                XCTAssertFalse(stage.textViews.contains { $0.text.contains("firefly-view") })
            }
        }
        try attach(timings, label: "c-quantity")
    }

    @MainActor
    func testStreamingKeepsTextGeometryAndEnablesSelection() throws {
        var standardHeight: CGFloat = 0
        var standardBody: CGFloat = 0
        for accessible in [false, true] {
            // Exercise both live and selectable text at the actual window edge.
            // Moving the comparison fixture below the status bar must not mask a blur here.
            let stage = try Stage(Phone(width: 320, dark: false, accessible: accessible), atWindowEdge: true)
            defer { stage.close() }
            stage.mount(reply(Self.prose, live: true))
            let live = try capture(stage, "a-stream")
            let before = try XCTUnwrap(stage.textViews.first { $0.text.contains("先看") })
            XCTAssertFalse(before.isSelectable)
            let text = before.textStorage.string
            let bounds = before.convert(before.bounds, to: stage.host.view)
            XCTAssertGreaterThanOrEqual(bounds.width, stage.phone.width - 34)
            stage.mount(reply(Self.prose))
            let final = try capture(stage, "a-final")
            let after = try XCTUnwrap(stage.textViews.first { $0.text.contains("先看") })
            XCTAssertTrue(after.isSelectable)
            XCTAssertEqual(after.textStorage.string, text)
            XCTAssertEqual(live.height, final.height, accuracy: 1)
            let finalBounds = after.convert(after.bounds, to: stage.host.view)
            XCTAssertEqual(bounds.width, finalBounds.width, accuracy: 1)
            XCTAssertEqual(bounds.minY, finalBounds.minY, accuracy: 1)
            XCTAssertEqual(bounds.height, finalBounds.height, accuracy: 1)
            let selected = (text as NSString).range(of: "先看")
            guard selected.location != NSNotFound else { return XCTFail("Missing selectable body") }
            after.selectedRange = selected
            XCTAssertEqual(after.selectedRange, selected)
            let font = try XCTUnwrap(after.textStorage.attribute(.font, at: selected.location, effectiveRange: nil) as? UIFont)
            if accessible {
                XCTAssertGreaterThan(font.pointSize, standardBody)
                XCTAssertGreaterThan(final.height, standardHeight)
            } else {
                standardBody = font.pointSize
                standardHeight = final.height
            }
        }
    }

    @MainActor
    func testMortgageWaitsForClosingFenceBeforeShowingControls() throws {
        let root = try XCTUnwrap(IntelligentLayout.decode(Self.mortgage)?.root)
        XCTAssertEqual(root["children"].array.filter { $0["type"].string == "slider" }.count, 3)
        let opening = "按等额本息试算，调整下面三个参数可比较月供。\n\n"
        for phone in [Phone(width: 430, dark: false), Phone(width: 320, dark: true, accessible: true)] {
            let stage = try Stage(phone)
            defer { stage.close() }
            stage.mount(reply(opening + "```firefly-view\n" + String(Self.mortgage.prefix(180)), live: true))
            let partial = try capture(stage, "c-mortgage-partial")
            stage.mount(reply(opening + fence(Self.mortgage), live: true))
            let tail = try capture(stage, "c-mortgage-tail")
            XCTAssertEqual(partial.height, tail.height, accuracy: 1, "The EOF fence may still receive a suffix")
            stage.mount(reply(opening + fence(Self.mortgage)))
            let final = try capture(stage, "c-mortgage-final")
            XCTAssertGreaterThan(final.height, tail.height + 140)
            XCTAssertFalse(stage.textViews.contains { $0.text.contains("pmt(") })
        }
    }

    @MainActor
    func testInvalidCardsKeepFallbackAndHideRejectedInput() throws {
        let invalid = #"{"version":1,"fallback":"预计用时约 20 分钟。","root":{"type":"metric","label":"时间","value":{"=":"unknownA(1)"}}}"#
        let alternate = invalid.replacingOccurrences(of: "unknownA(1)", with: "untrustedLongExpression(99999999)")
        let layout = try XCTUnwrap(IntelligentLayout.decode(invalid))
        XCTAssertNil(layout.root)
        XCTAssertEqual(layout.fallback, "预计用时约 20 分钟。")
        XCTAssertNil(IntelligentLayout.decode(alternate)?.root)
        let stage = try Stage(Phone(width: 320, dark: true))
        defer { stage.close() }
        stage.mount(reply(fence(invalid)))
        let rejected = try capture(stage, "c-rejected")
        let summary = try XCTUnwrap(stage.textViews.first { $0.text.contains(layout.fallback) })
        XCTAssertGreaterThan(summary.convert(summary.bounds, to: stage.host.view).minY, 26,
                             "The failure notice must be visible above the text fallback")
        stage.mount(reply(fence(alternate)))
        let second = try capture(stage, "c-rejected-alternate")
        XCTAssertEqual(second.height, rejected.height, accuracy: 1)
        XCTAssertTrue(second.pixels == rejected.pixels, "Rejected expression text must not affect the image")
        stage.mount(reply("```firefly-view\n{\"version\":1,\"root\":"))
        let malformed = try capture(stage, "c-malformed")
        XCTAssertFalse(malformed.pixels == rejected.pixels)
        XCTAssertFalse(stage.textViews.contains { $0.text.contains("version") })
    }

    /// Drive the same two-way input binding as the production control. This tests the observed
    /// update, plot and persistence together. It does not claim a physical drag was performed.
    @MainActor
    func testPlotReactsToBoundInputAndRestores() async throws {
        let root = try XCTUnwrap(IntelligentLayout.decode(Self.motion)?.root)
        let suite = "layout-visual-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = IntelligentLayoutState(root: root, stateKey: "motion", defaults: defaults)
        let didEdit = expectation(description: "SwiftUI observed the new speed")
        let control = BoundBody(root: root, model: model) { didEdit.fulfill() }
        let stage = try Stage(Phone(width: 390, dark: false))
        defer { stage.close() }
        stage.mount(control)
        let initial = try await capturePlot(stage, "c-motion-initial")
        XCTAssertEqual(model.inputs["v"], .number(19.6))
        control.inputs.wrappedValue = ["v": 29.4]
        await fulfillment(of: [didEdit], timeout: 3)
        let edited = try await capturePlot(stage, "c-motion-edited")
        XCTAssertEqual(model.inputs["v"], .number(29.4))
        XCTAssertGreaterThan(edited.plotDifference(from: initial), 30, "The native plot did not update")
        let metric = root["children"][2]["value"]
        XCTAssertEqual(BotViewBody.number(metric, ViewFormula.Scope(inputs: model.inputs, lets: .null)), 3)
        model.flush()
        let reopened = IntelligentLayoutState(root: root, stateKey: "motion", defaults: defaults)
        XCTAssertEqual(reopened.inputs, model.inputs)
        let didReset = expectation(description: "SwiftUI observed the reset")
        // A retained chart from the edit must not stand in for a restored one.
        let restoredStage = try Stage(stage.phone)
        defer { restoredStage.close() }
        restoredStage.mount(BoundBody(root: root, model: reopened) { didReset.fulfill() })
        let restored = try await capturePlot(restoredStage, "c-motion-restored")
        XCTAssertEqual(restored.height, edited.height, accuracy: 1)
        XCTAssertLessThan(restored.plotDifference(from: edited), restored.plotDifference(from: initial))
        reopened.reset()
        await fulfillment(of: [didReset], timeout: 3)
        let reset = try await capturePlot(restoredStage, "c-motion-reset")
        XCTAssertFalse(reopened.modified)
        XCTAssertEqual(reopened.inputs["v"], .number(19.6))
        XCTAssertEqual(BotViewBody.number(metric, ViewFormula.Scope(inputs: reopened.inputs, lets: .null)), 2)
        XCTAssertEqual(reset.height, initial.height, accuracy: 1)
        XCTAssertLessThan(reset.plotDifference(from: initial), reset.plotDifference(from: restored))
        XCTAssertNil(defaults.data(forKey: IntelligentLayoutState.storageKey))
    }

    // onChange reports the inputs, not the presentation of Swift Charts. Allow
    // one full display interval after layout, then capture exactly once. A stale
    // curve still fails the pixel assertions, with no polling for a desired image.
    @MainActor
    private func capturePlot(_ stage: Stage, _ label: String) async throws -> Frame {
        let view = try fit(stage, label)
        let ready = expectation(description: "Display interval for \(label)")
        let observer = DisplayInterval(ready)
        let link = CADisplayLink(target: observer, selector: #selector(DisplayInterval.tick(_:)))
        defer { link.invalidate() }
        link.add(to: .main, forMode: .common)
        await fulfillment(of: [ready], timeout: 3)
        return try capture(stage, label, fitted: view)
    }

    @MainActor
    private final class DisplayInterval: NSObject {
        private let ready: XCTestExpectation
        private var started = false

        init(_ ready: XCTestExpectation) { self.ready = ready }

        @objc func tick(_ link: CADisplayLink) {
            guard started else { started = true; return }
            link.invalidate()
            ready.fulfill()
        }
    }

    @MainActor
    private struct BoundBody: View {
        let root: JSON
        @ObservedObject var model: IntelligentLayoutState
        let didUpdate: () -> Void
        var inputs: Binding<[String: JSON]> {
            Binding(get: { model.inputs }, set: { model.edit($0) })
        }
        var body: some View {
            BotViewBody(root: root, inlineInputs: inputs, send: nil)
                .onChange(of: model.inputs) { _, _ in didUpdate() }
        }
    }

    @MainActor
    private final class Stage {
        let phone: Phone
        let window: UIWindow
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        let atWindowEdge: Bool
        private let previous: UIWindow?

        init(_ phone: Phone, atWindowEdge: Bool = false) throws {
            self.phone = phone
            self.atWindowEdge = atWindowEdge
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
            previous = scene.keyWindow
            window = UIWindow(windowScene: scene)
            let container = UIViewController()
            window.overrideUserInterfaceStyle = phone.dark ? .dark : .light
            window.rootViewController = container
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            host.safeAreaRegions = []
            host.traitOverrides.preferredContentSizeCategory = phone.accessible ? .accessibilityMedium : .large
            container.addChild(host)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        func mount<Content: View>(_ content: Content) {
            host.rootView = AnyView(content
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .background(Palette.background)
                .tint(Palette.ink)
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .environment(\.colorScheme, phone.dark ? .dark : .light)
                .environment(\.dynamicTypeSize, phone.accessible ? .accessibility1 : .large)
                .transaction { $0.disablesAnimations = true })
        }

        var textViews: [InlineSelectableTextView.SizingTextView] {
            func descend(_ node: UIView) -> [InlineSelectableTextView.SizingTextView] {
                guard !node.isHidden, node.alpha > 0, node.window === window else { return [] }
                if let text = node as? InlineSelectableTextView.SizingTextView {
                    return text.bounds.isEmpty ? [] : [text]
                }
                return node.subviews.flatMap(descend)
            }
            return descend(host.view)
        }
    }

    private struct Frame {
        let height: CGFloat
        let pixels: [UInt8]
        var hasInkAtBothEnds: Bool {
            let background = Int(pixels[0])
            let band = pixels.count / 5
            return [pixels.prefix(band), pixels.suffix(band)].allSatisfy { rows in
                rows.filter { abs(Int($0) - background) > 30 }.count > 12
            }
        }

        /// The plot occupies the middle half. A moving thumb or a new numeric caption
        /// at either end cannot satisfy this check if the plotted curve stays frozen.
        func plotDifference(from other: Frame) -> Int {
            let quarter = pixels.count / 4
            return (quarter..<(3 * quarter)).filter { abs(Int(pixels[$0]) - Int(other.pixels[$0])) > 24 }.count
        }
    }

    // Monotonic main-thread time from inserting a reply in a mounted host through layout.
    // This is not a network latency, display FPS or cold application launch measurement.
    private struct Timing: Encodable {
        let viewport: String
        let pass: Int
        let phase: String
        let utf8Bytes: Int
        let heightPt: CGFloat
        let layoutMs: Double
    }

    @MainActor
    private func attach(_ timings: [Timing], label: String) throws {
        XCTAssertFalse(timings.isEmpty)
        XCTAssertTrue(timings.allSatisfy { $0.layoutMs.isFinite && $0.layoutMs >= 0 })
        let data = try JSONEncoder().encode(timings)
        let attachment = XCTAttachment(string: String(decoding: data, as: UTF8.self))
        attachment.name = "firefly-metrics-" + label
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func firstLayout(_ stage: Stage, source: String, label: String, timings: inout [Timing]) throws -> Frame {
        let started = ProcessInfo.processInfo.systemUptime
        stage.mount(reply(source))
        let view = try fit(stage, label)
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        timings.append(Timing(viewport: stage.phone.name, pass: 1, phase: "first-layout",
                              utf8Bytes: source.utf8.count, heightPt: view.bounds.height, layoutMs: elapsed * 1_000))
        return try capture(stage, label, fitted: view)
    }

    @MainActor
    private func profileStreaming() throws {
        let source = Array(repeating: Self.prose, count: 4).joined(separator: "\n\n")
        // Materialize each prefix outside the timing window, then replace the root of the
        // same controller in order. One full live frame precedes the identical final text.
        let prefixes = stride(from: 16, to: source.count, by: 16).map { String(source.prefix($0)) } + [source]
        var samples: [Timing] = []
        for pass in 1...3 {
            let stage = try Stage(Phone(width: 390, dark: false))
            defer { stage.close() }
            for (index, text) in (prefixes + [source]).enumerated() {
                try autoreleasepool {
                    let live = index < prefixes.count
                    let started = ProcessInfo.processInfo.systemUptime
                    stage.mount(reply(text, live: live))
                    let view = try fit(stage, "a-stream")
                    let elapsed = ProcessInfo.processInfo.systemUptime - started
                    samples.append(Timing(viewport: stage.phone.name, pass: pass, phase: live ? "stream" : "final",
                                          utf8Bytes: text.utf8.count, heightPt: view.bounds.height, layoutMs: elapsed * 1_000))
                }
            }
            XCTAssertTrue(stage.textViews.contains { $0.text.contains("再决定是否重测") })
        }
        XCTAssertEqual(samples.count, (prefixes.count + 1) * 3)
        try attach(samples, label: "a-stream")
    }

    @MainActor
    private func fit(_ stage: Stage, _ name: String) throws -> UIView {
        let size = stage.host.sizeThatFits(in: CGSize(width: stage.phone.width, height: 4_096))
        guard size.width.isFinite, abs(size.width - stage.phone.width) <= 1,
              size.height.isFinite, (20..<4_096).contains(size.height) else {
            throw NSError(domain: "FireflyLayout", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid native fitting size for \(name): \(size)"
            ])
        }
        let view = try XCTUnwrap(stage.host.view)
        // Compare both revisions in the reading area, outside system bar overlays.
        // Only the host's window position changes. Capture the same full view bounds.
        let top = stage.atWindowEdge ? 0 : stage.window.safeAreaInsets.top
        view.frame = CGRect(x: 0, y: top, width: stage.phone.width, height: ceil(size.height))
        view.setNeedsLayout()
        view.layoutIfNeeded()
        return view
    }

    // These fixtures start with high-contrast Chinese text after 16 pt of padding.
    // Ink coverage alone passes a completely blurred first line. Count adjacent
    // pixel transitions within that line, away from the margins and second row.
    private func verifyOpeningText(_ image: CGImage, name: String) throws {
        let band = try XCTUnwrap(image.cropping(to: CGRect(x: 36, y: 44, width: 512, height: 36)))
        let width = band.width, height = band.height
        var gray = [UInt8](repeating: 0, count: width * height)
        try gray.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(band, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var edges = 0
        for index in 1..<gray.count where index % width != 0 {
            if abs(Int(gray[index]) - Int(gray[index - 1])) > 60 { edges += 1 }
        }
        XCTAssertGreaterThan(edges, 24, "Missing or blurred first line in \(name)")
    }

    @MainActor
    private func capture(_ stage: Stage, _ label: String, fitted: UIView? = nil) throws -> Frame {
        let name = "firefly-layout-\(label)-\(stage.phone.name)"
        let view = try fitted ?? fit(stage, name)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        var complete = false
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            complete = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(complete, "UIKit reported missing layers in \(name)")

        // A transparent, blank or wrong-appearance attachment must fail even if the host fit.
        let cgImage = try XCTUnwrap(image.cgImage)
        if label.hasPrefix("a-") || label == "c-quantity" || label.hasPrefix("c-mortgage-") {
            try verifyOpeningText(cgImage, name: name)
        }
        let width = 128, height = 192
        var pixels = [UInt8](repeating: 0, count: width * height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        }
        let background = Int(pixels[0])
        XCTAssertTrue(stage.phone.dark ? background < 70 : background > 185, name)
        XCTAssertGreaterThan(pixels.filter { abs(Int($0) - background) > 30 }.count, 20, name)
        return Frame(height: view.bounds.height, pixels: pixels)
    }
}
