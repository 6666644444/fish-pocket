#!/usr/bin/env bash
# Run only on the disposable simulator used for CI. No device, API key or external provider.
set -euo pipefail
mode="${1:-}"
if [[ "$#" -gt 1 || ( -n "$mode" && "$mode" != "--study-diagnostics" ) ]]; then
  echo "Usage: $0 [--study-diagnostics]" >&2
  exit 64
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
device="${SIM_DEVICE:?select the booted simulator with SIM_DEVICE}"
app="$root/app/build/DerivedData/Build/Products/Debug-iphonesimulator/DshIOS.app"
bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
mkdir -p "$root/app/build/firefly-visual"
prefix=run
if [[ "$mode" == "--study-diagnostics" ]]; then prefix=diagnostic; fi
out="$(mktemp -d "$root/app/build/firefly-visual/$prefix.XXXXXXXX")"
tmp="$(mktemp -d)"
sim() { xcrun simctl "$@"; }
cleanup() {
  sim terminate "$device" "$bundle" >/dev/null 2>&1 || true
  if [ -n "${previous_appearance:-}" ]; then
    sim ui "$device" appearance "$previous_appearance" >/dev/null 2>&1 || true
  fi
  rm -f "$tmp/check-labels"
  rmdir "$tmp"
}
trap cleanup EXIT
sim bootstatus "$device" -b
previous_appearance="$(sim ui "$device" appearance)"
case "$previous_appearance" in light|dark) ;; *) previous_appearance="";; esac
xcrun --sdk macosx swiftc "$root/scripts/check-visual-labels.swift" -o "$tmp/check-labels"

# Use the real panel from the preceding original smoke route. Re-launching this same
# scene in another lifecycle gave an unrelated credential sheet in #359. Do not
# let a failed OCR host silently fall back to process readiness or file existence.
status=0
if [[ "$mode" == "--study-diagnostics" ]]; then
  echo "Study screenshots only: original XCTest/release gates are still failed."
else
  questions=("$root"/app/build/smoke/*/question.png)
  if [[ "${#questions[@]}" != 1 || ! -s "${questions[0]}" ]]; then
    echo "Need exactly one question screenshot from this run's original route smoke" >&2
    exit 1
  fi
  cp "${questions[0]}" "$out/question-light.pending.png"
  if "$tmp/check-labels" "$out/question-light.pending.png" '抖音需要登录' '改看精选页' >"$out/question-light.ocr.txt"; then
    mv "$out/question-light.pending.png" "$out/question-light.png"
    cat "$out/question-light.ocr.txt"
    shasum -a 256 "$out/question-light.png"
  else
    cat "$out/question-light.ocr.txt" >&2
    status=1
  fi
fi
# Same engine launch configuration as smoke. A per-process nonce selects only
# the Debug simulator fixture; it never provisions an account or persists a choice.
port="${SMOKE_PORT:-3080}"
visual_run="$(uuidgen)"


capture() {
  local route="$1" appearance="$2"
  shift 2
  local image="$out/$route-$appearance.png"
  local probe="$out/$route-$appearance.pending.png"
  sim ui "$device" appearance "$appearance" || return
  SIMCTL_CHILD_DSH_IOS_PORT="$port" SIMCTL_CHILD_FIREFLY_VISUAL_RUN="$visual_run" \
    sim launch --terminate-running-process "$device" "$bundle" \
    -dshOpen "$route" -dsh.lastPlace sessions -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN || return
  # This checks the captured pixels, not process readiness or a stale accessibility node.
  # Require independent matching captures to avoid sampling just one animation frame.
  local consecutive=0 attempt failure
  for ((attempt=0; attempt<24; attempt++)); do
    sim io "$device" screenshot "$probe" >/dev/null || return
    if "$tmp/check-labels" "$probe" "$@" >"$out/$route-$appearance.ocr.txt"; then
      consecutive=$((consecutive + 1))
      if [ "$consecutive" -eq 2 ]; then
        mv "$probe" "$image" || return
        cat "$out/$route-$appearance.ocr.txt" || return
        shasum -a 256 "$image"
        return
      fi
    else
      failure=$?
      # Host OCR failure is not an unloaded scene and another frame won't help.
      if [[ "$failure" != 1 ]]; then
        cat "$out/$route-$appearance.ocr.txt" >&2
        return "$failure"
      fi
      consecutive=0
    fi
    sleep 2
  done
  cat "$out/$route-$appearance.ocr.txt" >&2
  echo "$route/$appearance: expected rendered text was not shown" >&2
  return 1
}

# Verify the native study conversation in both appearances.
capture studylayout light '求根公式' '没有实数根' '中文分式' || status=1
capture studylayout dark '求根公式' '没有实数根' '中文分式' || status=1
exit "$status"
