import SwiftUI
import XCTest
@testable import DshIOS

final class IntelligentLayoutInteractionTests: XCTestCase {
    private let card = #"""
    {"version":1,"fallback":"切换解法并调节数量","root":{"type":"stack","children":[
      {"type":"details","id":"opened","title":"过程","children":[{"type":"text","text":"说明"}]},
      {"type":"tabs","id":"mode","options":[
        {"label":"数量","value":"input","children":[{"type":"slider","id":"n","label":"数量","min":1,"max":12,"value":2,"step":1}]},
        {"label":"结果","value":"output","children":[{"type":"metric","label":"合计","value":{"=":"n*5"}}]}
      ]}
    ]}}
    """#

    @MainActor
    func testHorizontalLineSharesOnlyItsOwnSliderAndKeepsYAxisStable() throws {
        let source = #"""
        {"version":1,"fallback":"可读说明","root":
        {"type":"stack","children":[
          {"type":"slider","id":"a","label":"a","min":-2,"max":3,"step":0.25,"value":0.5},
          {"type":"plot","min":-1,"max":1,"series":[{"name":"square","y":{"=":"x*x"}},{"name":"level","y":{"=":"a"}}]},
          {"type":"metric","label":"offset","value":{"=":"a+2"}}
        ]}
        }
        """#
        let root = try XCTUnwrap(IntelligentLayout.decode(source)?.root)
        let node = root["children"][1]
        let model = IntelligentLayoutState(root: root, stateKey: nil)
        let control = try XCTUnwrap(PlotLineControl(node: node, root: root, inputs: model.inputs))
        XCTAssertEqual(control.id, "a")
        let origin = PlotLineControl.DragStart(value: control.value, pointsPerUnit: 40)
        XCTAssertEqual(control.moved(from: origin, by: -21), 1)
        XCTAssertEqual(control.moved(from: origin, by: 1000), -2)
        XCTAssertEqual(control.moved(from: origin, by: -1000), 3)
        XCTAssertEqual(control.moved(from: origin, by: .nan), 0.5)
        XCTAssertEqual(control.moved(from: .init(value: 0.5, pointsPerUnit: 0), by: 30), 0.5)
        let initial = IntelligentLayoutPlotData(node: node, scope: ViewFormula.Scope(inputs: model.inputs, lets: .null, inlineMath: true), sliderRange: control.range)
        model.edit([control.id: .number(control.moved(from: origin, by: -80))])
        let scope = ViewFormula.Scope(inputs: model.inputs, lets: .null, inlineMath: true)
        let moved = IntelligentLayoutPlotData(node: node, scope: scope, sliderRange: control.range)
        XCTAssertEqual(initial.yDomain, moved.yDomain)
        XCTAssertEqual(moved.readings(at: 0).map(\.y), [0, 2.5])
        XCTAssertEqual(scope.value(of: "a+2"), .number(4.5))
        let linked = try XCTUnwrap(IntelligentLayout.decode(source.replacingOccurrences(of: "x*x", with: "10*a*x"))?.root)
        let updated = try XCTUnwrap(PlotLineControl(node: linked["children"][1], root: linked, inputs: model.inputs))
        XCTAssertEqual(updated.value, 2.5)
        XCTAssertEqual(updated.moved(from: origin, by: -80), 2.5)
        XCTAssertEqual(updated.moved(from: origin, by: 0), 0.5)
        model.reset()
        XCTAssertEqual(model.inputs["a"]?.double, 0.5)
        XCTAssertNil(PlotLineControl(node: node, root: .null, inputs: model.inputs))
        XCTAssertNil(PlotLineControl(node: node, root: root, inputs: [:]))
        let curve = try XCTUnwrap(IntelligentLayout.decode(source.replacingOccurrences(of: #""=":"a""#, with: #""=":"a*x""#))?.root)
        XCTAssertNil(PlotLineControl(node: curve["children"][1], root: curve, inputs: model.inputs))
    }

    @MainActor
    func testDisclosureAndTabRestoreIsolatedByMessageAndConversation() throws {
        let root = try XCTUnwrap(IntelligentLayout.decode(card)?.root)
        let suite = "layout-navigation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        @MainActor func open(_ key: String?) -> IntelligentLayoutState {
            IntelligentLayoutState(root: root, stateKey: key, defaults: defaults)
        }
        let first = open("a:1:0")
        let initial: [String: JSON] = ["opened": false, "mode": "input", "n": 2]
        let edited: [String: JSON] = ["opened": true, "mode": "output", "n": 7]
        XCTAssertEqual(first.inputs, initial)
        first.edit(edited)
        first.flush()
        let restored = open("a:1:0")
        XCTAssertEqual(restored.inputs, edited)
        XCTAssertEqual(ViewFormula.Scope(inputs: restored.inputs, lets: .null).value(of: "n*5"), .number(35))
        XCTAssertEqual(open("a:2:0").inputs, initial)
        XCTAssertEqual(open("b:1:0").inputs, initial)
        XCTAssertEqual(open(nil).inputs, initial)
        let saved = try XCTUnwrap(defaults.data(forKey: IntelligentLayoutState.storageKey))
        let text = String(decoding: saved, as: UTF8.self)
        for privateText in ["opened", "output", "mode", "a:1:0", "过程"] {
            XCTAssertFalse(text.contains(privateText))
        }
        restored.edit(["opened": false, "mode": "invalid", "n": 7])
        XCTAssertEqual(restored.inputs, edited)
        restored.reset()
        XCTAssertEqual(open("a:1:0").inputs, initial)
    }

    func testPendingAndRejectedLayoutsNeverBecomeActiveByCacheReuse() {
        func show(_ input: String, closed: Bool = true, live: Bool = false, slot: Int = 0) -> IntelligentLayout.Presentation {
            IntelligentLayout.presentation(input, closed: closed, endsAtEOF: true, ordinal: slot, streaming: live)
        }
        guard case .ready = show(card) else { return XCTFail("Expected a valid component") }
        XCTAssertEqual(show(card, live: true), .pending)
        XCTAssertEqual(show(card, closed: false), .fallback(summary: "切换解法并调节数量", reason: .incomplete))
        for slot in [4, 5, 6, 127] {
            XCTAssertEqual(show(card, slot: slot), show(card))
            XCTAssertEqual(show(card, live: true, slot: slot), .pending)
            XCTAssertEqual(show(card, closed: false, slot: slot), .fallback(summary: "切换解法并调节数量", reason: .incomplete))
            XCTAssertEqual(show(card.replacingOccurrences(of: "n*5", with: "missing*5"), slot: slot),
                           .fallback(summary: "切换解法并调节数量", reason: .formula))
        }
        XCTAssertEqual(show(card, slot: -1), .fallback(summary: nil, reason: .malformed))
        XCTAssertEqual(show(card.replacingOccurrences(of: "n*5", with: "missing*5")),
                       .fallback(summary: "切换解法并调节数量", reason: .formula))
        XCTAssertEqual(show("{"), .fallback(summary: nil, reason: .malformed))
        XCTAssertEqual(show(String(repeating: "中", count: 4097)), .fallback(summary: nil, reason: .budget))
        guard case .ready = show(card) else { return XCTFail("A rejection poisoned another card") }
    }

    @MainActor
    func testLiveTextCacheRechecksSourceStyleAndPreservesFormulaSelection() throws {
        let live = SelectableMarkdownBuilder.LivePrefix()
        let bucket = UUID().uuidString
        @MainActor func build(_ text: String, _ size: DynamicTypeSize, streaming: Bool) -> SelectableMarkdownBuilder.BuiltResult {
            SelectableMarkdownBuilder.buildCached(cacheKey: bucket, source: streaming ? "" : text,
                blocks: MarkdownBlock.parse(text), dark: false, linksFiles: false,
                fileMentions: [:], scope: nil, style: .init(dynamicTypeSize: size), livePrefix: streaming ? live : nil)
        }
        let source = "# 结论\n\n> 核对单位\n\n变化很小。"
        _ = build(String(source.dropLast()), .large, streaming: true)
        let current = build(source, .large, streaming: true)
        let finished = build(source, .large, streaming: false)
        XCTAssertEqual(current.attributed.string, finished.attributed.string)
        XCTAssertEqual(current.quoteRanges, finished.quoteRanges)
        XCTAssertEqual(current.quoteRanges.count, 1)
        let continued = source + "\n\n> 下一项\n\n还有"
        let extended = build(continued, .large, streaming: true)
        let extendedFinal = build(continued, .large, streaming: false)
        XCTAssertEqual(extended.quoteRanges, extendedFinal.quoteRanges)
        XCTAssertEqual(extended.quoteRanges.count, 2)
        XCTAssertEqual(extended.quoteRanges.first, current.quoteRanges.first)
        let math = "计算 $\\frac{a+b+c}{3}$\n\n"
        _ = build(math + "第", .large, streaming: true)
        let answer = build(math + "第一步", .large, streaming: true)
        let comparison = build(math + "第一步", .large, streaming: false)
        XCTAssertGreaterThan(answer.minimumWidth, 0)
        XCTAssertEqual(answer.minimumWidth, comparison.minimumWidth)
        let plain = build("改为正文", .large, streaming: true)
        XCTAssertTrue(plain.quoteRanges.isEmpty)
        XCTAssertEqual(plain.minimumWidth, 0)
        let larger = build(source, .accessibility2, streaming: false)
        let old = try XCTUnwrap(finished.attributed.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        let new = try XCTUnwrap(larger.attributed.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        XCTAssertGreaterThan(new.pointSize, old.pointSize)
        let changed = build(source.replacingOccurrences(of: "结论", with: "说明"), .large, streaming: true)
        XCTAssertTrue(changed.attributed.string.hasPrefix("说明"))
        let value = NSMutableAttributedString(string: "前\u{FFFC}\u{200B}\u{FFFC}后")
        value.addAttribute(SelectableMarkdownBuilder.formulaAttribute, value: "x^2", range: NSRange(location: 1, length: 3))
        XCTAssertEqual(SelectableMarkdownBuilder.readableSelection(in: value, range: NSRange(location: 0, length: value.length)), "前x^2后")
    }

    @MainActor
    func testStreamUpdatesOnlyVerifiedAttributedTailsAndRebuildsChangedPrefixes() throws {
        let live = SelectableMarkdownBuilder.LivePrefix()
        @MainActor func render(_ source: String, dark: Bool = false, finished: Bool = false) -> InlineSelectableTextView {
            let built = SelectableMarkdownBuilder.buildCached(cacheKey: "stream-test", source: finished ? source : "",
                blocks: MarkdownBlock.parse(source), dark: dark, linksFiles: false, fileMentions: [:],
                scope: nil, livePrefix: finished ? nil : live)
            return InlineSelectableTextView(attributedText: built.attributed, signature: built.signature,
                menuContext: MessageMenuContext(), renderInputs: built.inputs, streamingPrefix: built.streamingPrefix,
                allowsSelection: finished, quoteRanges: built.quoteRanges)
        }
        let initial = render("# 标题\n\n> 单位\n\n正在**计")
        let coordinator = initial.makeCoordinator()
        let view = initial.makeTextView(coordinator: coordinator)
        let wide = try XCTUnwrap(initial.fittedSize(width: 340, view: view, coordinator: coordinator))
        _ = initial.fittedSize(width: 132, view: view, coordinator: coordinator)
        XCTAssertEqual(initial.fittedSize(width: 340, view: view, coordinator: coordinator), wide)
        XCTAssertEqual(coordinator.sizes.map { $0.width }, [340, 132])
        let next = render("# 标题\n\n> 单位\n\n正在**计算**📐")
        XCTAssertNotNil(coordinator.writtenPrefix)
        XCTAssertTrue(next.streamingPrefix?.reused === coordinator.writtenPrefix)
        next.updateTextView(view, coordinator: coordinator)
        XCTAssertTrue(coordinator.sizes.isEmpty)
        _ = next.fittedSize(width: 340, view: view, coordinator: coordinator)
        XCTAssertEqual(coordinator.sizes.count, 1)
        XCTAssertEqual(view.attributedText.string, next.attributedText.string)
        let expanded = render("# 标题\n\n> 单位\n\n正在**计算**📐\n\n答案")
        expanded.updateTextView(view, coordinator: coordinator)
        XCTAssertTrue(coordinator.sizes.isEmpty)
        XCTAssertEqual(view.attributedText.string, expanded.attributedText.string)
        #if DEBUG && targetEnvironment(simulator)
        XCTAssertEqual(coordinator.tailWrites, 2)
        #endif
        _ = render("# 改写\n\n> 单位\n\n正在**计算**📐\n\n答案")
        let changed = render("# 改写\n\n> 单位\n\n正在**计算**📐\n\n后文")
        XCTAssertFalse(changed.streamingPrefix?.reused === coordinator.writtenPrefix)
        changed.updateTextView(view, coordinator: coordinator)
        XCTAssertEqual(view.attributedText.string, changed.attributedText.string)
        let restyled = render("# 改写\n\n> 单位\n\n正在**计算**📐\n\n后文", dark: true)
        XCTAssertNil(restyled.streamingPrefix?.reused)
        restyled.updateTextView(view, coordinator: coordinator)
        let completed = render("# 改写\n\n> 单位\n\n正在**计算**📐\n\n后文", dark: true, finished: true)
        completed.updateTextView(view, coordinator: coordinator)
        XCTAssertTrue(view.isSelectable)
        XCTAssertNil(coordinator.writtenPrefix)
        XCTAssertEqual(view.attributedText.string, completed.attributedText.string)
        #if DEBUG && targetEnvironment(simulator)
        XCTAssertEqual(coordinator.tailWrites, 2)
        #endif
    }

    @MainActor
    func testLongReplyMountsCardsNearViewportAndReusesMeasuredHeight() async throws {
        @MainActor final class Probe {
            var first = 0
            var later = 0
        }
        let probe = Probe()
        let first: FishCardWitness = { if case .mounted = $0 { probe.first += 1 } }
        let later: FishCardWitness = { if case .mounted = $0 { probe.later += 1 } }
        let one = ["~~~firefly-view", card, "~~~"].joined(separator: "\n")
        let reply = String(repeating: one + "\n\n", count: 7)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let scrollBox = TimelineScroll.Box()
        let host = UIHostingController(rootView:
            ScrollView {
                VStack(spacing: 0) {
                    MarkdownView(text: one, intelligentScope: "first", persistIntelligentState: true)
                        .environment(\.fishCardWitness, first)
                    Color.clear.frame(height: 1_800)
                    MarkdownView(text: reply, intelligentScope: "later", persistIntelligentState: true)
                        .environment(\.fishCardWitness, later)
                    Color.clear.frame(height: 400)
                }
            }
            .frame(width: 300, height: 400)
            .environment(\.timelineScroll, TimelineScroll(scrollBox, top: 0, height: 400))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        @MainActor func findScroll(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.contentSize.height > 1_800 { return scroll }
            for child in view.subviews {
                if let found = findScroll(child) { return found }
            }
            return nil
        }
        @MainActor func settle() async throws {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            host.view.layoutIfNeeded()
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while probe.first == 0 && ContinuousClock.now < deadline { try await settle() }
        try await settle()
        XCTAssertEqual(probe.first, 1)
        XCTAssertEqual(probe.later, 0, "A far-off reply should build no controls")
        let scroll = try XCTUnwrap(findScroll(host.view))
        var y: CGFloat = 1_600
        while probe.later < 7 && ContinuousClock.now < deadline {
            let end = scroll.contentSize.height - scroll.bounds.height
            scroll.setContentOffset(CGPoint(x: 0, y: min(y, end)), animated: false)
            try await settle()
            y += 200
        }
        XCTAssertEqual(probe.later, 7)
        try await settle()
        let measured = scroll.contentSize.height
        scroll.setContentOffset(.zero, animated: false)
        while probe.first < 2 && ContinuousClock.now < deadline { try await settle() }
        try await settle()
        XCTAssertEqual(probe.first, 2, "The first card should have been released and mounted again")
        XCTAssertEqual(scroll.contentSize.height, measured, accuracy: 1, "Unloading must keep the measured space")
    }

    @MainActor
    func testTimelineNeverFollowsDuringScrollOrHistoryRestoration() {
        final class Scroll: UIScrollView {
            var trackingOverride = false
            var draggingOverride = false
            var coasting = false
            override var isTracking: Bool { trackingOverride }
            override var isDragging: Bool { draggingOverride }
            override var isDecelerating: Bool { coasting }
        }
        let box = TimelineScroll.Box()
        let scroll = Scroll()
        box.scrollView = scroll
        XCTAssertTrue(box.canFollow)
        scroll.trackingOverride = true
        XCTAssertFalse(box.canFollow)
        scroll.trackingOverride = false
        scroll.draggingOverride = true
        XCTAssertFalse(box.canFollow)
        scroll.draggingOverride = false
        scroll.coasting = true
        XCTAssertFalse(box.canFollow)
        scroll.coasting = false
        box.preservePosition()
        XCTAssertFalse(box.canFollow)
        box.cancelRestoration()
        XCTAssertTrue(box.canFollow)
    }
}
