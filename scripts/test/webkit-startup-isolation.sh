#!/usr/bin/env bash
# Diagnostic comparison only, never accepted as a release gate.
set -euo pipefail
test "${GITHUB_ACTIONS:-}" = true && test "${RUNNER_ENVIRONMENT:-}" = github-hosted
: "${DIAGNOSTIC_DEVICE:?A disposable GitHub-hosted simulator is required}"
cd app
out="$PWD/build/webkit-startup"
mkdir -p "$out"
xcodebuild -version | tee "$out/xcode.txt"
xcrun simctl list devices --json | jq --arg udid "$DIAGNOSTIC_DEVICE" '
    [.devices | to_entries[] | .key as $runtime | .value[] | select(.udid == $udid) | {runtime:$runtime, name, udid}]
    | if length == 1 then .[0] else error("expected one exact diagnostic simulator") end' | tee "$out/simulator.json"
entitlements=DshIOS/DshIOS.entitlements
/usr/libexec/PlistBuddy -c 'Add :application-identifier string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
/usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' "$entitlements"
/usr/libexec/PlistBuddy -c 'Add :keychain-access-groups:0 string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
xcodebuild -project DshIOS.xcodeproj -scheme DshIOS \
    -destination "platform=iOS Simulator,id=$DIAGNOSTIC_DEVICE" \
    -derivedDataPath build/DerivedData -skipPackagePluginValidation \
    -parallel-testing-enabled NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build-for-testing -quiet
products="$PWD/build/DerivedData/Build/Products"
configs=("$products"/*.xctestrun)
test "${#configs[@]}" -eq 1 && test -f "${configs[0]}"
for arm in with-node-start without-node-start; do
    # Keep xctestrun beside the source file so __TESTROOT__ still resolves to Products.
    testconfig="$products/$arm.xctestrun"
    python3 - "${configs[0]}" "$testconfig" "$arm" <<'PY'
import plistlib, sys
src, dst, arm = sys.argv[1:]
with open(src, 'rb') as stream:
    root = plistlib.load(stream)
targets = []
for config in root.get('TestConfigurations', []):
    targets.extend(config.get('TestTargets', []))
if not targets:
    targets = [value for value in root.values() if isinstance(value, dict) and 'TestBundlePath' in value]
chosen = [
    target for target in targets if 'DshIOSTests.xctest' in str(target.get('TestBundlePath', ''))
    or target.get('BlueprintName') == 'DshIOSTests'
]
assert len(chosen) == 1, f'Expected exactly one DshIOSTests host, found {len(chosen)}'
for key in ('EnvironmentVariables', 'TestingEnvironmentVariables'):
    chosen[0].setdefault(key, {})['FIREFLY_WEBKIT_STARTUP_ARM'] = arm
with open(dst, 'wb') as stream:
    plistlib.dump(root, stream)
PY
    xcrun simctl shutdown "$DIAGNOSTIC_DEVICE" || true
    xcrun simctl erase "$DIAGNOSTIC_DEVICE"
    xcrun simctl boot "$DIAGNOSTIC_DEVICE"
    xcrun simctl bootstatus "$DIAGNOSTIC_DEVICE" -b
    set +e
    xcodebuild -xctestrun "$testconfig" \
        -destination "platform=iOS Simulator,id=$DIAGNOSTIC_DEVICE" \
        -only-testing:DshIOSTests/FireflyStabilityTests/testWebKitParkedVisibleRemountedAndFailedNavigation \
        -resultBundlePath "$out/$arm.xcresult" -parallel-testing-enabled NO \
        test-without-building -quiet 2>&1 | tee "$out/$arm.log"
    result="${PIPESTATUS[0]}"
    set -e
    printf '%s\n' "$result" > "$out/$arm.exit"
    xcrun xcresulttool get test-results summary --path "$out/$arm.xcresult" --compact | tee "$out/$arm.summary.json"
    jq -e '.totalTestCount == 1 and .skippedTests == 0' "$out/$arm.summary.json" >/dev/null
done
test "$(cat "$out/with-node-start.exit")" = 0 && test "$(cat "$out/without-node-start.exit")" = 0
