#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/simulator-ci.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
simulator_command 5 "$work/text.log" echo "complete path"
grep -qx 'complete path' "$work/text.log"
status=0
simulator_command 5 "$work/fail.log" bash -c 'echo failed; exit 42' 2>"$work/failure" || status=$?
test "$status" -eq 42
grep -q 'failed' "$work/failure"
status=0
simulator_command 2 "$work/hang.log" sleep 30 2>"$work/timeout" || status=$?
test "$status" -eq 124
grep -q 'Timed out' "$work/timeout"
# A late successful exit (including a TERM handler) must not authorize a device.
finish_on_term() { trap 'exit 0' TERM; while :; do sleep 0.1; done; }
status=0
simulator_command 2 "$work/term.log" finish_on_term 2>"$work/term.err" || status=$?
test "$status" -eq 124
(
  # The watchdog wakes after the command has already returned 0, past its deadline.
  sleep() { command sleep 6; }
  status=0
  simulator_command 2 "$work/late.log" bash -c 'sleep 3' 2>"$work/late.err" || status=$?
  test "$status" -eq 124
)
echo "Simulator command deadline, success and failure propagation verified."

(
  cd "$work"
  a=11111111-1111-1111-1111-111111111111
  b=22222222-2222-2222-2222-222222222222
  c=33333333-3333-3333-3333-333333333333
  d=44444444-4444-4444-4444-444444444444
  cat > devices <<EOF
{ platform:iOS Simulator, arch:arm64, id:$a, OS:27.0, name:iPhone 18 Pro }
{ platform:iOS Simulator, arch:arm64, id:$a, OS:27.0, name:iPhone 18 Pro }
{ platform:iOS Simulator, arch:arm64, id:$b, OS:27.0, name:iPhone Air }
{ platform:iOS Simulator, arch:arm64, id:$c, OS:27.2, name:iPhone 17 }
{ platform:iOS Simulator, arch:arm64, id:$d, OS:27.0, name:iPhone 17, error:Unavailable }
{ platform:iOS Simulator, arch:arm64, id:$d, OS:27.1, name:iPhone Duo }
{ platform:iOS Simulator, arch:x86_64, id:$d, OS:27.2, name:iPhone 17 }
EOF
  got="$(simulator_candidates < devices | sed -nE 's/.*id:([0-9A-F-]{36}),.*/\1/p')"
  test "$got" = "$(printf '%s\n' "$a" "$c" "$b")"
  simulator_destinations() { cat devices; }
  simulator_command() {
    printf '%s\n' "$5" >> actions
    if [ "$5" = bootstatus ]; then
      [ "$7" = -b ] || return 1
      return "$boot_result"
    fi
  }
  boot_result=0
  prepare_simulator self-hosted "$a"
  test "$(cat actions)" = bootstatus
  : > actions
  if prepare_simulator github-hosted "$d"; then exit 1; fi
  test "$(cat actions)" = "$(printf '%s\n' shutdown erase bootstatus shutdown)"
  boot_result=124
  : > actions
  if prepare_simulator self-hosted "$a"; then exit 1; fi
  test "$(cat actions)" = bootstatus
  : > actions
  if prepare_simulator github-hosted "$a"; then exit 1; fi
  test "$(cat actions)" = "$(printf '%s\n' shutdown erase bootstatus shutdown)"
)
echo "Simulator runtime order, boot eligibility and hosted-only cleanup verified."

# xcresulttool reported the bare method name for the hosted title timeout.
# A different assertion in that same method must never authorize an erase.
method='testWebKitParkedVisibleRemountedAndFailedNavigation()'
title='XCTAssertEqual failed: ("Optional("")") is not equal to ("Optional("Local capture")")'
empty_title="$(jq -cn --arg test "$method" --arg failure "$title" '{
  result:"Failed", passedTests:240, failedTests:1, skippedTests:0,
  testFailures:[{testName:$test, failureText:$failure}]
}')"
for name in "$method" "FireflyStabilityTests.$method" "FireflyStabilityTests/$method"; do
  qualified="$(jq -c --arg name "$name" '.testFailures[0].testName = $name' <<< "$empty_title")"
  webkit_cold_start_retry github-hosted "$qualified"
done
nil_title="$(jq -c '.testFailures[0].failureText |= sub("Optional\\(\"\"\\)"; "nil")' <<< "$empty_title")"
webkit_cold_start_retry github-hosted "$nil_title"

reject_retry() {
  if webkit_cold_start_retry "$1" "$2" 2>/dev/null; then
    echo "Unexpectedly authorized WebKit retry for $1: $2" >&2
    exit 1
  fi
}
reject_retry self-hosted "$empty_title"
reject_retry "" "$empty_title"
for summary in "" "not JSON" "null" "{}" "$empty_title $empty_title"; do
  reject_retry github-hosted "$summary"
done
for change in \
  '.failedTests = 2' '.passedTests = 0' '.passedTests = "0"' '.skippedTests = 1' '.result = "Passed"' \
  '.testFailures += .testFailures' '.testFailures = []' 'del(.testFailures[0].failureText)' \
  '.testFailures[0].testName |= "UnrelatedTests." + .' '.testFailures[0].testName += "Extra"' \
  '.testFailures[0].failureText = "A reparented tab must discard a stale screenshot"' \
  '.testFailures[0].failureText = "A failed navigation should give a useful diagnostic"' \
  '.testFailures[0].failureText = "Failed to load Local capture"' \
  '.testFailures[0].failureText += "\nfailed: caught error: CancellationError()"'; do
  changed="$(jq -c "$change" <<< "$empty_title")"
  reject_retry github-hosted "$changed"
done
echo "Only an isolated hosted WebKit title timeout may retry."
