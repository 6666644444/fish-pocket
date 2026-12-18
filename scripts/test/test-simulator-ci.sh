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
test "$status" -ne 0
grep -q 'Timed out' "$work/timeout"
echo "Simulator command deadline, success and failure propagation verified."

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
