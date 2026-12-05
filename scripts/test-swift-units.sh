#!/bin/bash
# Checks of the app's rules that need no app around them: each test in app/UnitTests is built
# with the plain Foundation sources it names and run on this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

run() {
  local name="$1"; shift
  xcrun swiftc -parse-as-library -o "$out/$name" "$@" "app/UnitTests/$name.swift"
  "$out/$name"
}

run BrowserOwnershipTests app/DshIOS/Browser/BrowserOwnership.swift
run FishPocketBillingTests app/DshIOS/Core/JSON.swift app/DshIOS/Models/FishPocketBilling.swift
run BrowserPreviewSettingTests app/DshIOS/Browser/BrowserPreviewSetting.swift
run GroupMembersTests app/DshIOS/Browser/GroupMembers.swift
run OutputCutTests app/DshIOS/Core/OutputCut.swift
run BareLinksTests app/DshIOS/Core/BareLinks.swift
run BottomDocksTests app/DshIOS/Core/BottomDocks.swift
run CallFarewellTests app/DshIOS/Call/CallFarewell.swift
run ThinkingLevelTests app/DshIOS/Models/ThinkingLevel.swift
