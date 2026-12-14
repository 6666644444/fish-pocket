#!/usr/bin/env bash
# Run only on the disposable simulator used for CI. No device, API key or external provider.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
device="${SIM_DEVICE:?select the booted simulator with SIM_DEVICE}"
app="$root/app/build/DerivedData/Build/Products/Debug-iphonesimulator/DshIOS.app"
bundle="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")"
mkdir -p "$root/app/build/firefly-visual"
out="$(mktemp -d "$root/app/build/firefly-visual/run.XXXXXXXX")"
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
sim install "$device" "$app"
previous_appearance="$(sim ui "$device" appearance)"
case "$previous_appearance" in light|dark) ;; *) previous_appearance="";; esac
xcrun --sdk macosx swiftc "$root/scripts/check-visual-labels.swift" -o "$tmp/check-labels"

capture() {
  local route="$1" appearance="$2"
  shift 2
  local image="$out/$route-$appearance.png"
  local probe="$out/$route-$appearance.pending.png"
  sim ui "$device" appearance "$appearance"
  sim launch --terminate-running-process "$device" "$bundle" \
    -dshOpen "$route" -dsh.lastPlace sessions -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN
  # This checks the captured pixels, not process readiness or a stale accessibility node.
  # Require independent matching captures to avoid sampling just one animation frame.
  local consecutive=0 attempt
  for ((attempt=0; attempt<24; attempt++)); do
    sim io "$device" screenshot "$probe" >/dev/null
    if "$tmp/check-labels" "$probe" "$@" >"$out/$route-$appearance.ocr.txt"; then
      consecutive=$((consecutive + 1))
      if [ "$consecutive" -eq 2 ]; then
        mv "$probe" "$image"
        cat "$out/$route-$appearance.ocr.txt"
        shasum -a 256 "$image"
        return
      fi
    else
      consecutive=0
    fi
    sleep 2
  done
  cat "$out/$route-$appearance.ocr.txt" >&2
  echo "$route/$appearance: expected rendered text was not shown" >&2
  return 1
}

# Keep the original route smoke. These are separate, content-aware screenshots.
capture question light '抖音需要登录' '改看精选页'
capture studylayout light '求根公式' '没有实数根' '中文分式'
capture studylayout dark '求根公式' '没有实数根' '中文分式'
