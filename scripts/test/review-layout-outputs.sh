#!/usr/bin/env bash
# Native structural review on Linux or macOS. Requires Swift 6 and Node 24.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
core="$repo/app/DshIOS/Core"
swiftc -swift-version 5 -parse-as-library \
    "$core"/{JSON,MarkdownBlock,MathSyntax,ViewFormula,IntelligentLayout,IntelligentLayoutPlotData}.swift \
    "$repo/scripts/test/review-layout-outputs.swift" -o "$work/decode"
node "$repo/scripts/test/review-layout-outputs.mjs" --decoder "$work/decode" "$@"
