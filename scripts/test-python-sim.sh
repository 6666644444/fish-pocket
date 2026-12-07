#!/usr/bin/env bash
# Exercise the Python executable and signed package layout built by Xcode.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$root/app/build/DerivedData/Build/Products/Debug-iphonesimulator/DshIOS.app"
out="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/firefly-python-smoke.XXXXXX")" && pwd -P)"
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/container/root"
cp -cR "$app" "$out/DshIOS.app"
app="$out/DshIOS.app"
python="$root/vendor/python/rooted/Python.xcframework/ios-arm64-simulator"
if [ ! -d "$python" ]; then
  python="$root/vendor/python/rooted/Python.xcframework/ios-arm64_x86_64-simulator"
fi
xcrun --sdk iphonesimulator clang -target arm64-apple-ios17.0-simulator -D_DARWIN_C_SOURCE \
  "$root/native/root/test/harness.c" "$root/native/python/python.c" \
  -I "$root/vendor/nodejs-mobile/ios/include/node" -F "$python" -F "$app/Frameworks" \
  -framework DshRoot -framework NodeMobile -framework Python -Wl,-rpath,@executable_path/Frameworks \
  -o "$app/python-smoke"
cp "$root/native/root/test/python-packages.mjs" "$app/nodejs-project/"
cp "$root/docs/firefly-v3-evidence/office-fixture.py" "$app/nodejs-project/"
SIMCTL_CHILD_DSH_TEST_ROOT="$out/container/root" SIMCTL_CHILD_DSH_TEST_BUNDLE="$app" SIMCTL_CHILD_DSH_TEST_CONTAINER="$out/container" \
  xcrun simctl spawn "$SIM_DEVICE" "$app/python-smoke" \
    --import=file:///opt/dsh/nodejs-project/runtime/real-paths.mjs /opt/dsh/nodejs-project/python-packages.mjs

# Preserve the actual editable documents produced by bundled Python for review.
# Use the workspace-published XLSX as the preview input; retain its separate source.
fixtures="$out/container/root/home/dsh/office-smoke"
for name in edited.docx edited.xlsx edited.pptx workspace-copy.xlsx workspace-copy.docx; do test -s "$fixtures/$name"; done
evidence_root="$root/app/build/office-smoke"
mkdir -p "$evidence_root"
evidence="$(mktemp -d "$evidence_root/run.XXXXXX")"
cp "$fixtures/edited.pptx" "$evidence/"
cp "$fixtures/edited.docx" "$evidence/source.docx"
cp "$fixtures/workspace-copy.docx" "$evidence/edited.docx"
cp "$fixtures/edited.xlsx" "$evidence/source.xlsx"
cp "$fixtures/workspace-copy.xlsx" "$evidence/edited.xlsx"
(cd "$evidence" && shasum -a 256 source.xlsx > SOURCE-XLSX-SHA256)
(cd "$evidence" && shasum -a 256 edited.docx edited.xlsx edited.pptx > SHA256SUMS)
printf 'Office documents for preview and share verification: %s\n' "$evidence"
if [ -n "${GITHUB_OUTPUT:-}" ]; then printf 'office_evidence=%s\n' "$evidence" >> "$GITHUB_OUTPUT"; fi
