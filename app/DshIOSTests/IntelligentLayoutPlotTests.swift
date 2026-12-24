import XCTest
@testable import DshIOS

final class IntelligentLayoutPlotTests: XCTestCase {
    private func card(_ root: String) -> String {
        #"{"version":1,"fallback":"可读说明","root":\#(root)}"#
    }

    func testFunctionPlotAndMortgageFormulaValidateInOneCard() throws {
        let source = card(#"""
        {"type":"stack","children":[
            {"type":"slider","id":"v","label":"初速度","min":10,"max":30,"step":0.1,"value":19.6},
            {"type":"plot","title":"位移","min":0,"max":4,"series":[{"name":"s","y":{"=":"v*x-4.9*x*x"}}]},
            {"type":"metric","label":"月供","value":{"=":"pmt(1000000,0.03/12,360)"}}
        ]}
        """#)
        let layout = try XCTUnwrap(IntelligentLayout.decode(source))
        XCTAssertNil(layout.rejection)
        let root = try XCTUnwrap(layout.root)
        let scope = ViewFormula.Scope(inputs: ["v": 19.6], lets: .null, inlineMath: true)
        let expression = try XCTUnwrap(root["children"][1]["series"][0]["y"]["="].string)
        let tree = try XCTUnwrap(ViewFormula.inlineExpression(expression))
        XCTAssertEqual(try XCTUnwrap(scope.ordinate(of: tree, at: 2)), 19.6, accuracy: 0.0001)
        guard case .number(let payment)? = scope.value(of: "pmt(1000000,0.03/12,360)") else {
            return XCTFail("Valid loan must produce a numeric payment")
        }
        XCTAssertEqual(payment, 4216.04033729456, accuracy: 1e-7)
        XCTAssertEqual(scope.value(of: "format(pmt(1000000,0.03/12,360),2)"), .text("4,216.04"))
        XCTAssertNil(ViewFormula.parse("pmt(1000000,0.03/12,360)"), "Do not change show_view's grammar")
    }

    func testSingleInlineCardCanPlotCountIntersectionsAndOfferPractice() throws {
        let source = #"""
        {"version":1,"fallback":"a=0.5 时水平线与曲线有四个交点。","root":{"type":"stack","children":[
          {"type":"slider","id":"a","label":"a","min":-1,"max":2,"step":0.05,"value":0.5},
          {"type":"plot","min":0,"max":4,"series":[{"name":"曲线","y":{"=":"abs(x*x-4*x+3)"}},{"name":"水平线","y":{"=":"a"}}]},
          {"type":"metric","label":"交点数","value":{"=":"a<0?0:a==0?2:a<1?4:a==1?3:2"}},
          {"type":"details","id":"tips","title":"提示","children":[{"type":"text","text":"看水平线与中间顶点的位置。"}]},
          {"type":"choice","id":"guess","label":"a=1 时有几个交点？","options":[{"label":"三个","value":"three"},{"label":"四个","value":"four"}]}
        ]}}
        """#
        XCTAssertLessThan(source.utf8.count, 1024)
        let layout = try XCTUnwrap(IntelligentLayout.decode(source))
        XCTAssertNil(layout.rejection)
        let nodes = try XCTUnwrap(layout.root)["children"]
        let count = try XCTUnwrap(nodes[2]["value"]["="].string)
        let cases: [(Double, Double)] = [(-0.5, 0), (0, 2), (0.5, 4), (1, 3), (1.5, 2)]
        for (height, expected) in cases {
            let scope = ViewFormula.Scope(inputs: ["a": .number(height)], lets: .null, inlineMath: true)
            XCTAssertEqual(scope.value(of: count), .number(expected))
            let plot = IntelligentLayoutPlotData(node: nodes[1], scope: scope)
            XCTAssertEqual(plot.samples.count, 162)
        }
    }

    @MainActor
    func testHorizontalLineSharesOnlyItsOwnSliderAndKeepsYAxisStable() throws {
        let source = card(#"""
        {"type":"stack","children":[
          {"type":"slider","id":"a","label":"a","min":-2,"max":3,"step":0.25,"value":0.5},
          {"type":"plot","min":-1,"max":1,"series":[{"name":"square","y":{"=":"x*x"}},{"name":"level","y":{"=":"a"}}]},
          {"type":"metric","label":"offset","value":{"=":"a+2"}}
        ]}
        """#)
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

    func testPlotCannotStealAnInputNamedXOrUseUnknownNames() {
        let hasX = card(#"""
        {"type":"stack","children":[
            {"type":"slider","id":"x","label":"x","min":0,"max":1,"step":0.1},
            {"type":"plot","min":0,"max":1,"series":[{"name":"f","y":{"=":"x*x"}}]}
        ]}
        """#)
        let unknown = card(#"{"type":"plot","min":0,"max":1,"series":[{"name":"f","y":{"=":"missing*x"}}]}"#)
        XCTAssertEqual(IntelligentLayout.decode(hasX)?.rejection, .formula)
        XCTAssertEqual(IntelligentLayout.decode(unknown)?.rejection, .formula)
    }

    func testPlotBudgetAndFormulaFunctionsStayBounded() {
        let many = Array(repeating: #"{"name":"f","y":{"=":"sin(x)"}}"#, count: 3).joined(separator: ",")
        let oversized = card(#"{"type":"plot","min":0,"max":1,"series":[\#(many)]}"#)
        XCTAssertEqual(IntelligentLayout.decode(oversized)?.rejection, .component)
        let unsupported = card(#"{"type":"metric","label":"x","value":{"=":"random(1)"}}"#)
        XCTAssertEqual(IntelligentLayout.decode(unsupported)?.rejection, .formula)
        let scope = ViewFormula.Scope(inputs: [:], lets: .null, inlineMath: true)
        XCTAssertEqual(scope.value(of: "pmt(100,0,4)"), .number(25))
        XCTAssertEqual(scope.value(of: "sin(0)+cos(0)+log(exp(1))"), .number(2))
        XCTAssertNil(scope.value(of: "log(0)"))
        XCTAssertNil(scope.value(of: "pmt(1,0,1.5)"))
        XCTAssertNil(scope.value(of: "pmt(1,-1,4)"))
        XCTAssertNil(scope.value(of: "pmt(1,1,0)"))
        XCTAssertNil(scope.value(of: "exp(9999)"))
        XCTAssertNil(scope.value(of: "format(1/0,2)"))
        XCTAssertNil(scope.value(of: "sqrt(-1)"))
        XCTAssertNil(scope.value(of: "1/0"))
        XCTAssertEqual(scope.value(of: "0==0?0:1/0"), .number(0), "Only evaluate the chosen side")
    }

    func testUndefinedSamplesBreakLinesAndKeepBothSeriesAtSelection() throws {
        let payload = card(#"{"type":"plot","min":-1,"max":1,"series":[{"name":"f","y":{"=":"1/x"}},{"name":"g","y":{"=":"x*x"}}]}"#)
        let root = try XCTUnwrap(IntelligentLayout.decode(payload)?.root)
        let scope = ViewFormula.Scope(inputs: [:], lets: .null, inlineMath: true)
        let plot = IntelligentLayoutPlotData(node: root, scope: scope)
        XCTAssertEqual(plot.samples.count, 161)
        XCTAssertEqual(Set(plot.samples.map(\.id)).count, 161)
        let left = try XCTUnwrap(plot.samples.first { $0.series == "f" && $0.index == 39 })
        let right = try XCTUnwrap(plot.samples.first { $0.series == "f" && $0.index == 41 })
        XCTAssertNotEqual(left.segment, right.segment, "No synthetic line through a pole")
        XCTAssertEqual(plot.readings(at: 0).map(\.series), ["g"])
        XCTAssertEqual(plot.readings(at: 0.5).map(\.series), ["f", "g"])
        XCTAssertEqual(plot.readings(at: 0.5).map(\.y), [2, 0.25])
        XCTAssertTrue(plot.readings(at: .nan).isEmpty)
        XCTAssertTrue(plot.readings(at: 1.1).isEmpty)
        XCTAssertEqual(plot.samples.last?.x, 1)
        XCTAssertTrue(plot.hasGaps)
    }

    func testGraphReadoutUsesActualSampleAndKeepsSmallChangesVisible() throws {
        let source = card(#"{"type":"plot","min":-2,"max":4,"series":[{"name":"f","y":{"=":"(x-2)*(x-2)-3"}}]}"#)
        let scope = ViewFormula.Scope(inputs: [:], lets: .null, inlineMath: true)
        let plot = IntelligentLayoutPlotData(node: try XCTUnwrap(IntelligentLayout.decode(source)?.root), scope: scope)
        let point = try XCTUnwrap(plot.readings(at: 2).first)
        XCTAssertEqual(point.x, 1.975, accuracy: 1e-10)
        XCTAssertEqual(point.y, -2.999375, accuracy: 1e-10)
        for sign in ["", "-"] {
            let offset = card(#"{"type":"plot","min":0,"max":1,"series":[{"name":"f","y":{"=":"\#(sign)10000+x"}}]}"#)
            let graph = IntelligentLayoutPlotData(node: try XCTUnwrap(IntelligentLayout.decode(offset)?.root), scope: scope)
            XCTAssertEqual(graph.samples.count, IntelligentLayout.plotSamples)
            XCTAssertTrue(graph.samples.allSatisfy { graph.yDomain.contains($0.y) })
            XCTAssertLessThan(graph.yDomain.upperBound - graph.yDomain.lowerBound, 1.5)
        }
    }

    func testTimelineDisclosureAndTabsAreBoundedAndReadOnly() throws {
        let root = #"""
        {"type":"stack","children":[
            {"type":"timeline","items":[{"label":"1 月","title":"播种"},{"label":"3 月","title":"开花","detail":"气温回升"}]},
            {"type":"details","id":"open","title":"解法","children":[{"type":"text","text":"展开后阅读"}]},
            {"type":"tabs","id":"mode","options":[
              {"label":"甲","value":"a","children":[{"type":"number","id":"n","label":"数量","min":0,"max":10,"step":1}]},
              {"label":"乙","value":"b","children":[{"type":"metric","label":"数量","value":{"=":"n*2"}}]}
            ]}
        ]}
        """#
        XCTAssertNotNil(try XCTUnwrap(IntelligentLayout.decode(card(root))).root)
        for bad in [
            root.replacingOccurrences(of: #""id":"n""#, with: #""id":"mode""#),
            root.replacingOccurrences(of: #""value":"b""#, with: #""value":"a""#),
            root.replacingOccurrences(of: #""type":"metric""#, with: #""type":"submit""#),
            root.replacingOccurrences(of: #""title":"播种""#, with: #""title":"播种","url":"https://example.org""#),
            root.replacingOccurrences(of: #""title":"解法""#, with: #""title":"解法","value":"not a flag""#)
        ] {
            XCTAssertNil(try XCTUnwrap(IntelligentLayout.decode(card(bad))).root)
        }
    }
}
