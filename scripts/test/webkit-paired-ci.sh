#!/usr/bin/env bash
# Paired diagnostic only. Never consumed by any IPA acceptance gate.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
: "${DIAGNOSTIC_DEVICE:?A disposable GitHub-hosted simulator is required}"
: "${GITHUB_ACTIONS:?Only run in the disposable CI runner}"
test "$GITHUB_ACTIONS" = true
test "${RUNNER_ENVIRONMENT:-}" = github-hosted
base=be4284717e26956ea36f2205cf012772814f3f8f
candidate=d19744d039ac5941f0224ec1ec5c1a9f7ef713de
browser=app/DshIOS/Views/BrowserView.swift
testsource=app/DshIOSTests/FireflyStabilityTests.swift
git diff --quiet "$base" "$candidate" -- "$browser"
here="$PWD"
out="$here/app/build/paired-webkit"
mkdir -p "$out"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp "$browser" "$tmp/browser.swift"
cp "$testsource" "$tmp/tests.swift"
test "$(git rev-parse HEAD~1)" = "$candidate"
xcodebuild -version | tee "$out/xcode.txt"
xcrun simctl list devices --json | jq --arg udid "$DIAGNOSTIC_DEVICE" '
    [.devices | to_entries[] | .key as $runtime | .value[] | select(.udid == $udid) | {runtime:$runtime, name, udid}]
    | if length == 1 then .[0] else error("expected one exact diagnostic simulator") end' | tee "$out/simulator.json"
for arm in stable candidate; do
    if [ "$arm" = stable ]; then rev="$base"; else rev="$candidate"; fi
    git checkout --detach "$rev"
    test "$(git rev-parse HEAD)" = "$rev"
    printf '%s\n' "$rev" | tee "$out/$arm.sha"
    cp "$tmp/browser.swift" "$browser"
    cp "$tmp/tests.swift" "$testsource"
    entitlements=app/DshIOS/DshIOS.entitlements
    git show "$rev:$entitlements" > "$entitlements"
    /usr/libexec/PlistBuddy -c 'Add :application-identifier string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
    /usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' "$entitlements"
    /usr/libexec/PlistBuddy -c 'Add :keychain-access-groups:0 string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
    scripts/build-engine.sh
    (
        cd app
        xcodegen generate --quiet
        xcrun simctl shutdown "$DIAGNOSTIC_DEVICE" || true
        xcrun simctl erase "$DIAGNOSTIC_DEVICE"
        xcrun simctl boot "$DIAGNOSTIC_DEVICE"
        xcrun simctl bootstatus "$DIAGNOSTIC_DEVICE" -b
        set +e
        xcodebuild -project DshIOS.xcodeproj -scheme DshIOS \
            -destination "platform=iOS Simulator,id=$DIAGNOSTIC_DEVICE" \
            -derivedDataPath build/DerivedData -skipPackagePluginValidation \
            -resultBundlePath "$out/$arm.xcresult" -parallel-testing-enabled NO \
            ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
            test -quiet 2>&1 | tee "$out/$arm.log"
        result="${PIPESTATUS[0]}"
        set -e
        printf '%s\n' "$result" > "$out/$arm.exit"
        xcrun xcresulttool get test-results summary --path "$out/$arm.xcresult" --compact | tee "$out/$arm.summary.json"
        jq -e '.totalTestCount > 0' "$out/$arm.summary.json" >/dev/null
    )
    # Restore only the files this script instrumented, before changing revision.
    git restore --worktree -- "$browser" "$testsource" "$entitlements"
done
# Red native assertions remain red in this workflow; both arms are archived.
test "$(cat "$out/stable.exit")" = 0 && test "$(cat "$out/candidate.exit")" = 0
