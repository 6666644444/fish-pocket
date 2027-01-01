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

# The same for a native capability (native/ios-native), whose rules are Objective-C.
run_objc() {
  local name="$1"; shift
  xcrun clang -fobjc-arc -Inative/ios-native -framework Foundation -framework EventKit \
    -o "$out/$name" "$@" "app/UnitTests/$name.m"
  "$out/$name"
}

python3 scripts/test/check-heartbeat-revocation.py
python3 scripts/test/check-cold-command-send.py
python3 scripts/test/check-failed-draft-isolation.py
python3 scripts/test/check-reference-model.py
python3 scripts/test/check-command-draft-ack.py
python3 scripts/test/check-regeneration-source.py
python3 scripts/test/check-candidate-identity.py
run ImageGenFailureTests app/DshIOS/Models/ImageGenFailure.swift
run StreamMuxTests app/DshIOS/Core/JSON.swift app/DshIOS/Core/EngineClient.swift app/DshIOS/Core/StreamMux.swift
run SessionMentionDraftTests app/DshIOS/Models/SessionMentionDraft.swift
run DraftEditorCaptureTests app/DshIOS/Models/SessionMentionDraft.swift app/DshIOS/Models/DraftEditorCapture.swift
run DraftQuoteRestoreTests app/DshIOS/Core/JSON.swift app/DshIOS/Models/MessageQuotes.swift
run DraftReferenceRecordTests app/DshIOS/Core/JSON.swift app/DshIOS/Models/MessageQuotes.swift app/DshIOS/Models/SessionMentionDraft.swift app/DshIOS/Models/DraftReferenceRecord.swift
run BrowserOwnershipTests app/DshIOS/Browser/BrowserOwnership.swift
run BrowserUploadSourceTests app/DshIOS/Browser/BrowserUploadSource.swift
run FishPocketBillingTests app/DshIOS/Core/JSON.swift app/DshIOS/Models/FishPocketBilling.swift
run BrowserPreviewSettingTests app/DshIOS/Browser/BrowserPreviewSetting.swift
run GroupMembersTests app/DshIOS/Browser/GroupMembers.swift
run OutputCutTests app/DshIOS/Core/OutputCut.swift
run BareLinksTests app/DshIOS/Core/BareLinks.swift
run BottomDocksTests app/DshIOS/Core/BottomDocks.swift
run CallFarewellTests app/DshIOS/Call/CallFarewell.swift
run ThinkingLevelTests app/DshIOS/Models/ThinkingLevel.swift
TZ=America/New_York run_objc AlarmDateTests native/ios-native/caps_alarm.m
run DeviceOutcomeTests app/DshIOS/Core/JSON.swift app/DshIOS/Models/DeviceOutcome.swift
python3 scripts/test/check-voice-handoff.py
python3 scripts/test/check-attachment-isolation.py
