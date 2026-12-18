#!/usr/bin/env bash
# Run actual Foundation parser/validator code and shared XCTest on Linux or macOS.
# Does not exercise SwiftUI, Charts, application lifecycle, or the iOS device.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Sources/DshIOS" "$work/Tests/Contract"
for name in JSON MarkdownBlock MarkdownStreamParser MathSyntax ViewFormula IntelligentLayout IntelligentLayoutPlotData LegacyLayout TimelineViewport; do
    cp "$repo/app/DshIOS/Core/$name.swift" "$work/Sources/DshIOS/"
done
cp "$repo/app/DshIOSTests/IntelligentLayoutTests.swift" "$work/Tests/Contract/"
cp "$repo/app/DshIOSTests/IntelligentLayoutPlotTests.swift" "$work/Tests/Contract/"
cp "$repo/app/DshIOSTests/IntelligentLayoutRenderingTests.swift" "$work/Tests/Contract/"
cp "$repo/app/DshIOSTests/MarkdownStreamParserTests.swift" "$work/Tests/Contract/"
# Decode the actual prompt object and shared fixtures, never Swift re-creations.
export FIREFLY_EXAMPLES="$work/examples.json"
(
    cd "$repo"
    node --input-type=module > "$FIREFLY_EXAMPLES" <<'NODE'
import { readFileSync } from 'node:fs';
import { LAYOUT_EXAMPLE, LAYOUT_GUIDE } from './engine/plugins/learning/layout-guide.mjs';
const examples = JSON.parse(readFileSync('engine/test/fixtures/intelligent-layout-examples.json', 'utf8'));
if (examples.length !== 6 || !LAYOUT_GUIDE.includes(JSON.stringify(LAYOUT_EXAMPLE))) {
    throw Error('Unexpected layout corpus or prompt mismatch');
}
console.log(JSON.stringify([...examples, { id: 'active-guide', card: LAYOUT_EXAMPLE }]));
NODE
)
cat > "$work/Tests/Contract/GuideTests.swift" <<'SWIFT'
import Foundation
import XCTest
@testable import DshIOS

final class GuideTests: XCTestCase {
    func testActualPromptAndSharedExamplesDecode() throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["FIREFLY_EXAMPLES"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let examples = try JSONDecoder().decode([JSON].self, from: data)
        XCTAssertEqual(examples.count, 7)
        for example in examples {
            let name = try XCTUnwrap(example["id"].string)
            let body = String(decoding: try JSONEncoder().encode(example["card"]), as: UTF8.self)
            let decoded = try XCTUnwrap(IntelligentLayout.decode(body), name)
            XCTAssertNotNil(decoded.root, "\(name) rejected: \(String(describing: decoded.rejection))")
            XCTAssertEqual(decoded.fallback, example["card"]["fallback"].string)
        }
    }
}
SWIFT
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FireflyLayoutContract",
    targets: [.target(name: "DshIOS"), .testTarget(name: "Contract", dependencies: ["DshIOS"])],
    swiftLanguageModes: [.v5]
)
SWIFT
(
    cd "$work"
    swift test
)
