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
