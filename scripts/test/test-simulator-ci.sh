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
  preferred="$(simulator_candidates 27.2 < devices | sed -nE 's/.*id:([0-9A-F-]{36}),.*/\1/p')"
  test "$preferred" = "$(printf '%s\n' "$c" "$a" "$b")"
  test "$(simulator_candidates 27.1 < devices)" = "$(simulator_candidates < devices)"
  mkdir -p build
  available="$(jq -cn --arg id "$a" '{devices:{ios:[{udid:$id,state:"Booted",isAvailable:true}]}}')"
  device_list="$available"
  list_result=0
  list_seconds=0
  cleanup_result=0
  all_result=0
  reset_result=0
  simulator_command() {
    printf '%s\n' "$5" >> actions
    if [ "$5" = list ]; then
      [ "$6 $7 $8" = "devices available -j" ] || return 1
      printf '%s\n' "$device_list" > "$2"
      if [ "$list_seconds" -ge "$1" ]; then return 124; fi
      return "$list_result"
    elif [ "$5" = shutdown ]; then
      if [ "$6" = all ]; then return "$all_result"; fi
      if [[ "$2" = *cleanup* ]]; then return "$cleanup_result"; fi
      return "$reset_result"
    elif [ "$5" = erase ]; then
      return "$reset_result"
    fi
    if [ "$5" = bootstatus ]; then
      [ "$7" = -b ] || return 1
      return "$boot_result"
    fi
  }
  boot_result=0
  prepare_simulator self-hosted "$a"
  test "$(cat actions)" = "$(printf '%s\n' bootstatus list)"
  # Run 397: bootstatus finished on all four devices, then the list query
  # hit its 30s deadline. A slow healthy device should not be erased again.
  : > actions
  list_seconds=120
  prepare_simulator github-hosted "$a"
  test "$(cat actions)" = "$(printf '%s\n' shutdown erase bootstatus list)"
  list_seconds=29
  simulator_is_booted_and_available "$a" self-hosted
  list_seconds=30
  if simulator_is_booted_and_available "$a" self-hosted; then exit 1; fi
  list_seconds=299
  simulator_is_booted_and_available "$a" github-hosted
  # Do not trust a timed-out query even when stdout contains a valid device.
  list_seconds=300
  if simulator_is_booted_and_available "$a" github-hosted; then exit 1; fi
  list_seconds=0
  list_result=124
  : > actions
  if prepare_simulator github-hosted "$a"; then exit 1; fi
  test "$(cat actions)" = "$(printf '%s\n' shutdown erase bootstatus list shutdown)"
  list_result=0
  for device_list in "" "not JSON" "$available $available"; do
    if simulator_is_booted_and_available "$a" 2>/dev/null; then exit 1; fi
  done
  device_list="$available"
  : > actions
  if prepare_simulator github-hosted "$d"; then exit 1; fi
  test "$(cat actions)" = "$(printf '%s\n' shutdown erase bootstatus list shutdown)"
  for change in '.devices.ios[0].state="Shutdown"' '.devices.ios[0].isAvailable=false' '.devices.ios += .devices.ios' '.devices.ios=[]'; do
    device_list="$(jq -c "$change" <<< "$available")"
    if simulator_is_booted_and_available "$a"; then exit 1; fi
  done
  boot_result=124
  : > actions
  if prepare_simulator self-hosted "$a"; then exit 1; fi
  test "$(cat actions)" = bootstatus
  : > actions
  if prepare_simulator github-hosted "$a"; then exit 1; fi
  test "$(cat actions)" = "$(printf '%s\n' shutdown erase bootstatus shutdown)"
  cleanup_result=124
  for all_result in 0 124; do
    : > actions
    status=0
    prepare_simulator github-hosted "$a" || status=$?
    test "$status" -eq "$((1 + (all_result != 0)))"
    test "$(cat actions)" = "$(printf '%s\n' shutdown erase bootstatus shutdown shutdown)"
  done
  : > actions
  reset_result=124
  status=0
  prepare_simulator github-hosted "$a" || status=$?
  test "$status" -eq 2
  test "$(cat actions)" = "$(printf '%s\n' shutdown erase shutdown)"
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

# Xcode represents this installation error as one failed pseudo-test even
# though no test case ran. Require both the summary and the install log.
install_summary="$(jq -cn '{
  result:"Failed", totalTestCount:1, passedTests:0, failedTests:1, skippedTests:0,
  testFailures:[{testName:"DshIOS encountered an error",
    failureText:"Failed to install or launch the test runner. (Underlying Error: Invalid device state. (Underlying Error: The operation couldn’t be completed. (Mach error -308 - (ipc/mig) server died)))"}]
}')"
cat > "$work/install.log" <<'LOG'
Domain: com.apple.CoreSimulator.SimError
Code: 405
    SimCallingSelector = "installApplication:withOptions:installationInfo:error:";
Domain: NSMachErrorDomain
Code: -308
** TEST EXECUTE FAILED **
LOG
simulator_install_interrupted github-hosted "$install_summary" "$work/install.log"

reject_install_retry() {
  if simulator_install_interrupted "$1" "$2" "$3" 2>/dev/null; then
    echo "Unexpectedly authorized a simulator install retry" >&2
    exit 1
  fi
}
reject_install_retry self-hosted "$install_summary" "$work/install.log"
reject_install_retry github-hosted "$install_summary" "$work/missing.log"
reject_install_retry github-hosted "$install_summary$install_summary" "$work/install.log"
reject_install_retry github-hosted "$empty_title" "$work/install.log"
for change in '.totalTestCount=2' '.passedTests=1' '.failedTests=2' '.skippedTests=1' '.result="Passed"' \
    '.testFailures+=.testFailures' '.testFailures[0].testName="testContent()"' \
    '.testFailures[0].failureText|=sub("server died";"timeout")'; do
  reject_install_retry github-hosted "$(jq -c "$change" <<< "$install_summary")" "$work/install.log"
done
for pattern in SimCallingSelector CoreSimulator NSMachErrorDomain 'Code: -308' 'Code: 405'; do
  grep -v "$pattern" "$work/install.log" > "$work/partial.log"
  reject_install_retry github-hosted "$install_summary" "$work/partial.log"
done
for marker in 'Test Suite started' 'Test Case started' 'XCTAssertEqual failed' 'Failing tests:'; do
  { cat "$work/install.log"; echo "$marker"; } > "$work/mixed.log"
  reject_install_retry github-hosted "$install_summary" "$work/mixed.log"
done
echo "Only a pre-test hosted simulator installation service failure may reset the device."

(
  cd "$work"
  mkdir -p app/build
  export SIM_DEVICE=11111111-1111-1111-1111-111111111111
  cat > spawn.log <<'LOG'
2027-01-02 06:21:32.863 simctl[61259:151061] Malformed bundle does not contain an identifier at /path/to/iOS 27.2.simruntime
An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=404):
Invalid device: The specified device is not available for spawning processes.
Underlying error (domain=com.apple.CoreSimulator.SimError, code=401):
	The com.apple.CoreSimulator.SimRuntime.iOS-27-2 simulator runtime is not available.
	runtime profile not found using “System” match policy
LOG
  bootstatus_with_timeout() { [ "$1" = "$SIM_DEVICE" ] && return "$boot"; return 1; }
  simulator_is_booted_and_available() { [ "$1" = "$SIM_DEVICE" ] && [ "$2" = github-hosted ] && return "$available"; return 1; }
  check_learning() {
    calls=$((calls + 1))
    if [ "$calls" -eq 1 ]; then cat "$fixture"; return "$first"; fi
    echo "second invocation"
    return "$second"
  }
  expect_learning() {
    local calls=0 rc=0 fixture="$1" first="$2" second="$3" boot="$4" available="$5"
    run_learning_simulator "$6" check_learning >stdout.log 2>stderr.log || rc=$?
    [ "$calls" = "$7" ] && [ "$rc" = "$8" ] || {
      echo "learning attempts $calls (expected $7), status $rc (expected $8)" >&2
      exit 1
    }
  }
  expect_learning spawn.log 148 0 0 0 github-hosted 2 0
  cmp spawn.log app/build/xctest-learning-first.log
  grep -q 'second invocation' stdout.log
  expect_learning spawn.log 148 42 0 0 github-hosted 2 42
  expect_learning spawn.log 148 148 0 0 github-hosted 2 148
  expect_learning spawn.log 148 0 0 0 self-hosted 1 148
  expect_learning spawn.log 148 0 1 0 github-hosted 1 148
  expect_learning spawn.log 148 0 0 1 github-hosted 1 148
  for code in 0 1 124 137; do
    expect_learning spawn.log "$code" 0 0 0 github-hosted 1 "$code"
  done
  for pattern in 'code=404' 'code=401' 'spawning processes' 'runtime is not available' 'profile not found'; do
    grep -v "$pattern" spawn.log > partial.log
    expect_learning partial.log 148 0 0 0 github-hosted 1 148
  done
  { echo "SQLite assertion failed"; cat spawn.log; } > mixed.log
  expect_learning mixed.log 148 0 0 0 github-hosted 1 148
  { cat spawn.log; echo "started harness"; } > mixed.log
  expect_learning mixed.log 148 0 0 0 github-hosted 1 148
)
echo "Only a hosted pre-spawn runtime loss may relaunch the entire learning test, once."
