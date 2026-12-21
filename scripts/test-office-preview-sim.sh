#!/usr/bin/env bash
# Capture the app preview using the exact files the Python smoke edited or published.
# Check mounted worksheet values, slide content, Quick Look for DOCX and input bytes. Review screenshot contents and export separately.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
evidence="$(cd "${1:?usage: test-office-preview-sim.sh <office evidence directory>}" && pwd -P)"
device="${SIM_DEVICE:?select the booted simulator with SIM_DEVICE}"
app="$root/app/build/DerivedData/Build/Products/Debug-iphonesimulator/DshIOS.app"
bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
(cd "$evidence" && shasum -a 256 -c SHA256SUMS)
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
test -d "$container"
token="$(uuidgen)"
[[ "$token" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]
stage="$container/Library/Application Support/dsh-ios/root/home/dsh/office-preview-$token"
mkdir -p "$(dirname "$stage")"
mkdir "$stage"
cleanup() {
  xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
  for ext in docx xlsx pptx; do rm -f "$stage/edited.$ext" "$stage/edited.$ext.mounted"; done
  rmdir "$stage"
}
trap cleanup EXIT
for ext in docx xlsx pptx; do cp "$evidence/edited.$ext" "$stage/"; done
verify_copies() {
  # Recompute the three expected entries, so a shortened manifest cannot silently omit one.
  (cd "$stage" && shasum -a 256 edited.docx edited.xlsx edited.pptx) | cmp - "$evidence/SHA256SUMS"
}
verify_copies
for ext in docx xlsx pptx; do
  xcrun simctl launch --terminate-running-process "$device" "$bundle" \
    -dshOpen officepreview -dshOfficeRun "$token" -dshOfficeFormat "$ext"
  marker="$stage/edited.$ext.mounted"
  for ((attempt=0; attempt<50; attempt++)); do
    [ ! -s "$marker" ] || break
    sleep 1
  done
  case "$ext" in
    docx) expected='workspace-stat-and-quick-look-mount' ;;
    xlsx) expected='worksheet 5 9 14' ;;
    pptx) expected='slide 1 images 1 萤火虫 PPT 验证' ;;
  esac
  if ! grep -Fxq "$expected" "$marker"; then
    xcrun simctl io "$device" screenshot "$evidence/preview-$ext-failure.png" || true
    echo "Office preview missing or incorrect: $ext" >&2
    exit 1
  fi
  cp "$marker" "$evidence/preview-$ext.mounted"
  sleep 3
  xcrun simctl io "$device" screenshot "$evidence/early-$ext.png"
  sleep 12
  xcrun simctl io "$device" screenshot "$evidence/preview-$ext.png"
done
verify_copies
