#!/usr/bin/env bash
# Run actual Foundation parser/validator code and shared XCTest on Linux or macOS.
# Does not exercise SwiftUI, Charts, application lifecycle, or the iOS device.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Sources/DshIOS" "$work/Tests/Contract"
for name in JSON MarkdownBlock MarkdownStreamParser MathSyntax ViewFormula IntelligentLayout IntelligentLayoutPlotData; do
    cp "$repo/app/DshIOS/Core/$name.swift" "$work/Sources/DshIOS/"
done
cp "$repo/app/DshIOSTests/IntelligentLayoutTests.swift" "$work/Tests/Contract/"
cp "$repo/app/DshIOSTests/IntelligentLayoutPlotTests.swift" "$work/Tests/Contract/"
cp "$repo/app/DshIOSTests/MarkdownStreamParserTests.swift" "$work/Tests/Contract/"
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
