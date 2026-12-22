#!/usr/bin/env bash
# Run after the candidate on the same hosted simulator. Only the two reference
# tests are selected. The archived iOS sources and DerivedData are disposable.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
baseline=453f598733ce2fc8ad6a9ac018cf2909c9d185a9
fixture=app/DshIOSTests/IntelligentLayoutVisualTests.swift
out="$root/app/build"
result="$out/LayoutBaseline.xcresult"
review="$out/layout-evidence"
: "${SIM_DEVICE:?Pass the simulator UDID used for the successful candidate XCTest run}"
: "${RUNNER_TEMP:?Run this on the hosted candidate runner}"
test -s "$review/candidate/manifest.json"
test ! -e "$result"
test ! -e "$review/baseline"
test -d "$root/vendor"
test -d "$out/nodejs-project"
source "$root/scripts/test/simulator-ci.sh"
git merge-base --is-ancestor "$baseline" HEAD
git diff --exit-code HEAD -- "$fixture"
echo "Layout baseline $baseline, hosted fixture and assembled engine from $(git rev-parse HEAD)"

work="$(mktemp -d "$RUNNER_TEMP/firefly-layout.XXXXXX")"
trap 'rm -rf "$work"' EXIT
git archive "$baseline" app native | tar -xf - -C "$work"
test ! -e "$work/$fixture"
cp "$fixture" "$work/$fixture"
ln -s "$root/vendor" "$work/vendor"
mkdir -p "$work/app/build/DerivedData"
# Xcode must copy a real engine resource folder, not embed an external symlink.
cp -R "$out/nodejs-project" "$work/app/build/"
if [[ -d "$out/DerivedData/SourcePackages" ]]; then
    cp -R "$out/DerivedData/SourcePackages" "$work/app/build/DerivedData/"
fi

(
    cd "$work/app"
    xcodegen generate --quiet
    entitlements=DshIOS/DshIOS.entitlements
    /usr/libexec/PlistBuddy -c 'Add :application-identifier string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
    /usr/libexec/PlistBuddy -c 'Add :keychain-access-groups array' "$entitlements"
    /usr/libexec/PlistBuddy -c 'Add :keychain-access-groups:0 string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)' "$entitlements"
    # Keep the earlier host's app container, app group, URL schemes and keychain isolated.
    bootstatus_with_timeout "$SIM_DEVICE" || {
        cp "build/xctest-bootstatus-$SIM_DEVICE.log" "$out/xctest-layout-baseline-boot.log"
        exit 1
    }
    # Rebuilding the isolated reference app can take as long as the candidate.
    simulator_command 1440 "$out/xctest-layout-baseline.log" xcodebuild -project DshIOS.xcodeproj -scheme DshIOS \
        -destination "platform=iOS Simulator,id=$SIM_DEVICE" \
        -derivedDataPath build/DerivedData -skipPackagePluginValidation \
        -resultBundlePath "$result" -parallel-testing-enabled NO \
        -only-testing:DshIOSTests/IntelligentLayoutVisualTests/testMarkdownReferenceMatrix \
        -only-testing:DshIOSTests/IntelligentLayoutVisualTests/testComponentReferenceMatrix \
        ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
        DSH_BUNDLE_ID=com.wsw.dsh-ios.layoutbaseline DSH_APP_GROUP=group.com.wsw.dsh-ios.layoutbaseline \
        DSH_URL_SCHEME=fireflylayoutbaseline DSH_LEGACY_URL_SCHEME=fireflylayoutlegacy \
        test
    tail -n 8 "$out/xctest-layout-baseline.log"
)
python3 scripts/test/export-layout-evidence.py baseline "$result" "$review/baseline" --require-candidate
