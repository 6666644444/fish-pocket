#!/usr/bin/env bash
# Diagnostics only. Both arms use the exact same full-suite xctestrun; no signing or IPA job.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
test "$GITHUB_ACTIONS" = true
test "$RUNNER_ENVIRONMENT" = github-hosted
test "$GITHUB_REF" = refs/heads/diagnostics/firefly-webkit-boot
test "$(git rev-parse HEAD^)" = d19744d039ac5941f0224ec1ec5c1a9f7ef713de
git diff --quiet HEAD^ HEAD -- app/DshIOS app/project.yml engine
git diff --quiet HEAD -- app/DshIOS app/DshIOSTests
cd app
out="$PWD/build/webkit-boot"
mkdir -p "$out"
git rev-parse HEAD HEAD^ > "$out/revisions.txt"
xcodebuild -version | tee "$out/xcode.txt"
entitlements=DshIOS/DshIOS.entitlements
/usr/libexec/PlistBuddy -c 'Add :application-identifier string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
/usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' "$entitlements"
/usr/libexec/PlistBuddy -c 'Add :keychain-access-groups:0 string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
destination="platform=iOS Simulator,id=$DIAGNOSTIC_DEVICE"
xcodebuild -project DshIOS.xcodeproj -scheme DshIOS \
    -destination "$destination" -derivedDataPath build/DerivedData \
    -skipPackagePluginValidation -parallel-testing-enabled NO \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
    build-for-testing -quiet
products="$PWD/build/DerivedData/Build/Products"
configs=("$products"/*.xctestrun)
test "${#configs[@]}" -eq 1
config="${configs[0]}"
test -f "$config"
app="$products/Debug-iphonesimulator/DshIOS.app"
testbundle="$app/PlugIns/DshIOSTests.xctest"
if [ ! -d "$testbundle" ]; then testbundle="$products/Debug-iphonesimulator/DshIOSTests.xctest"; fi
# No app or test bundle is uploaded. Check for mutations between the two runs.
fingerprint() {
    shasum -a 256 "$config" "$app/DshIOS" "$testbundle/DshIOSTests"
    if [ -f "$app/DshIOS.debug.dylib" ]; then shasum -a 256 "$app/DshIOS.debug.dylib"; fi
}
fingerprint > "$out/build.sha256"
for arm in existing erased; do
    if [ "$arm" = erased ]; then
        # B must not inherit data written by arm A. Reset only this ephemeral CI simulator.
        if xcrun simctl list devices --json | jq -e --arg id "$DIAGNOSTIC_DEVICE" 'any(.devices[][]; .udid==$id and .state=="Booted")' >/dev/null; then
            xcrun simctl shutdown "$DIAGNOSTIC_DEVICE"
        fi
        xcrun simctl erase "$DIAGNOSTIC_DEVICE"
        xcrun simctl boot "$DIAGNOSTIC_DEVICE"
    fi
    xcrun simctl bootstatus "$DIAGNOSTIC_DEVICE" -b
    xcrun simctl list devices --json | jq -e --arg id "$DIAGNOSTIC_DEVICE" '
      [.devices|to_entries[] | .key as $runtime | .value[] | select(.udid==$id and .state=="Booted") | {runtime:$runtime,name,udid}]
      | if length==1 then .[0] else error("no exact booted simulator") end' | tee "$out/$arm.device.json"
    fingerprint | cmp "$out/build.sha256" -
    date -u +"%FT%TZ $arm: starting full XCTest" | tee "$out/$arm.utc"
    set +e
    xcodebuild -xctestrun "$config" -destination "$destination" -parallel-testing-enabled NO \
        -resultBundlePath "$out/$arm.xcresult" test-without-building -quiet 2>&1 | tee "$out/$arm.log"
    codes=("${PIPESTATUS[@]}")
    set -e
    test "${codes[1]}" -eq 0
    printf '%s\n' "${codes[0]}" > "$out/$arm.exit"
    xcrun xcresulttool get test-results summary --path "$out/$arm.xcresult" --compact \
        | tee "$out/$arm.summary.json"
done
cmp "$out/existing.device.json" "$out/erased.device.json"
python3 - "$out" <<'PY'
import json, pathlib, sqlite3, sys
root = pathlib.Path(sys.argv[1])
order = None
expected = 'FireflyStabilityTests/testWebKitParkedVisibleRemountedAndFailedNavigation'
ok = True
for arm in ('existing', 'erased'):
    summary = json.loads((root / (arm + '.summary.json')).read_text())
    device = json.loads((root / (arm + '.device.json')).read_text())
    configs = summary['devicesAndConfigurations']
    assert len(configs) == 1 and configs[0]['device']['deviceId'] == device['udid'], 'wrong destination'
    assert summary['totalTestCount'] == 178 and summary['skippedTests'] == 0, 'incomplete suite'
    db = root / (arm + '.xcresult') / 'database.sqlite3'
    with sqlite3.connect(db.as_uri() + '?mode=ro', uri=True) as connection:
        rows = list(connection.execute('SELECT identifierURL,result,duration FROM TestCaseRuns ORDER BY rowid'))
    sequence = [row[0] for row in rows]
    assert len(rows) == len(set(sequence)) == 178, 'incomplete or duplicate tests'
    assert sequence[34].endswith(expected), 'unexpected fixture position'
    assert order is None or sequence == order, 'test order differs between arms'
    order = sequence
    (root / (arm + '.order.json')).write_text(json.dumps(rows))
    print(arm, 'fixture #35', rows[34], 'overall', summary['result'])
    ok &= (root / (arm + '.exit')).read_text().strip() == '0' and summary['passedTests'] == 178
if not ok:
    sys.exit('A failed arm stays failed. These two diagnostics never grant IPA acceptance.')
PY
