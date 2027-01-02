#!/usr/bin/env bash
# Sourced by separate workflow steps. Keep a record even if CoreSimulator
# or xcodebuild never returns. Only stop the command started by this call.
simulator_command() {
  local seconds="$1" log="$2" pid watchdog result started elapsed next_report
  shift 2
  mkdir -p "$(dirname "$log")" || return 1
  started=$SECONDS
  "$@" >"$log" 2>&1 &
  pid=$!
  (
    next_report=60
    while kill -0 "$pid" 2>/dev/null; do
      sleep 2
      # Loaded hosts can take minutes to schedule a two-second sleep.
      elapsed=$((SECONDS - started))
      if [ "$elapsed" -ge "$seconds" ]; then
        kill -TERM "$pid" 2>/dev/null || exit 0
        sleep 8
        kill -KILL "$pid" 2>/dev/null || true
        exit 0
      fi
      if (( elapsed >= next_report )); then
        next_report=$((elapsed + 60))
        echo "[$log] ${elapsed}s, $(wc -c < "$log") bytes" >&2
        tail -n 2 "$log" | cut -c1-220 >&2
      fi
    done
  ) >/dev/null &
  watchdog=$!
  if wait "$pid"; then result=0; else result=$?; fi
  elapsed=$((SECONDS - started))
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  # bootstatus can exit successfully while the watchdog is waking or handling TERM.
  if (( elapsed >= seconds )); then
    echo "Timed out after ${elapsed}s in $log (limit ${seconds}s)" >&2
    # Collect diagnostics after termination, never delay TERM behind a process dump.
    ps -axo pid,ppid,etime,pcpu,rss,comm 2>/dev/null |
      grep -E 'xcodebuild|swift-frontend|CoreSimulator|xctest|DshIOS' > "${log%.log}-processes.log" || true
    result=124
  fi
  if [ "$result" -ne 0 ]; then
    grep -E 'error:|failed|Failing tests:' "$log" | tail -n 35 | cut -c1-600 >&2 || true
    tail -n 24 "$log" | cut -c1-600 >&2
  fi
  return "$result"
}

bootstatus_with_timeout() {
  simulator_command "${2:-90}" "build/xctest-bootstatus-$1.log" xcrun simctl bootstatus "$1" -b
}

# Prefer a requested runtime when present, otherwise start with the oldest.
# Try another runtime before a second phone on a potentially missing image.
simulator_candidates() {
  awk -F'OS:' -v preferred="${1:-}" '
    NF > 1 && /platform:iOS Simulator,/ && /arch:arm64,/ && /name:iPhone / &&
      !/name:iPhone (Duo|Fold)|error:/ {
      split($2,a,","); split(a[1],v,"[.]")
      printf "%d%04d%04d%04d\t%d\t%s\n", (a[1] != preferred), v[1],v[2],v[3], ($0 !~ /name:iPhone [0-9]+( Pro)? *\}/), $0
    }' | LC_ALL=C sort | awk -F'\t' '{
      id=$0; sub(/^.*id:/,"",id); sub(/,.*/,"",id)
      if (length(id) != 36 || id !~ /^[0-9A-F-]+$/ || seen[id]++) next
      printf "%04d\t%s\n", rank[$1]++, $0
    }' | LC_ALL=C sort | cut -f4-
}

simulator_is_booted_and_available() {
  local log="build/xctest-availability-$1.log" limit=30
  # A cold hosted device can finish bootstatus well before CoreSimulator
  # answers list. Keep checking the exact UDID and reject late/partial output.
  if [ "${2:-}" = github-hosted ]; then limit=300; fi
  simulator_command "$limit" "$log" xcrun simctl list devices available -j || return 1
  jq -se --arg id "$1" '
    length == 1 and
    ([.[0].devices[][] | select(.udid == $id)] |
      length == 1 and .[0].isAvailable == true and .[0].state == "Booted")
  ' "$log" >/dev/null
}

prepare_simulator() {
  local environment="$1" udid="$2"
  if [ "$environment" = github-hosted ]; then
    # Only erase disposable hosted devices. A shutdown device can reject shutdown.
    local stopped=1
    simulator_command 90 "build/xctest-shutdown-$udid.log" xcrun simctl shutdown "$udid" || stopped=0
    if ! simulator_command 60 "build/xctest-erase-$udid.log" xcrun simctl erase "$udid"; then
      if [ "$stopped" = 0 ]; then
        simulator_command 60 "build/xctest-cleanup-all-$udid.log" xcrun simctl shutdown all || return 2
      fi
      return 1
    fi
  fi
  # The scheme was already queried before boot. Recheck the selected device
  # without making Xcode resolve every destination during iOS cold start.
  if bootstatus_with_timeout "$udid" 240 &&
     simulator_is_booted_and_available "$udid" "$environment"; then
    return 0
  fi
  if [ "$environment" = github-hosted ]; then
    simulator_command 90 "build/xctest-cleanup-$udid.log" xcrun simctl shutdown "$udid" ||
      simulator_command 60 "build/xctest-cleanup-all-$udid.log" xcrun simctl shutdown all || return 2
  fi
  return 1
}

# This method also checks stale screenshots, failed navigation and browser
# masking. Only its empty/nil title assertion is a known hosted cold start.
webkit_cold_start_retry() {
  [ "$1" = github-hosted ] || return 1
  jq -se '
    length == 1 and (.[0] |
      .result == "Failed" and .failedTests == 1 and .skippedTests == 0 and
      (.passedTests | type == "number" and . > 0) and
      (.testFailures | type == "array" and length == 1) and
      (.testFailures[0] |
        "testWebKitParkedVisibleRemountedAndFailedNavigation()" as $method |
        (.testName == $method or .testName == ("FireflyStabilityTests." + $method)
          or .testName == ("FireflyStabilityTests/" + $method)) and
        (.failureText == "XCTAssertEqual failed: (\"Optional(\"\")\") is not equal to (\"Optional(\"Local capture\")\")"
          or .failureText == "XCTAssertEqual failed: (\"nil\") is not equal to (\"Optional(\"Local capture\")\")")
      )
    )
  ' <<< "$2" >/dev/null
}

# Run the unchanged SQLite test. The hosted runtime can disappear after
# bootstatus succeeds, before simctl can start the NodeMobile process (#451).
# Reject mixed output, including any harness output. Never change the UDID.
run_learning_simulator() {
  local environment="$1" log=app/build/xctest-learning-first.log status
  shift
  if "$@" > "$log" 2>&1; then
    cat "$log"
    return
  else
    status=$?
  fi
  cat "$log" >&2 || return 1
  [ "$environment" = github-hosted ] && [ "$status" = 148 ] && [ -n "$SIM_DEVICE" ] || return "$status"
  LC_ALL=C awk '
    /^[[:space:]]*$/ { next }
    !n && /simctl\[[0-9:]+\] Malformed bundle does not contain an identifier at .*\.simruntime$/ { next }
    { sub(/^[[:space:]]+/, ""); n++ }
    n == 1 && $0 == "An error was encountered processing the command (domain=com.apple.CoreSimulator.SimError, code=404):" { next }
    n == 2 && $0 == "Invalid device: The specified device is not available for spawning processes." { next }
    n == 3 && $0 == "Underlying error (domain=com.apple.CoreSimulator.SimError, code=401):" { next }
    n == 4 && /^The com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+ simulator runtime is not available\.$/ { next }
    n == 5 && /^runtime profile not found using “System” match policy$/ { next }
    { bad=1; exit }
    END { exit (bad || n != 5) }
  ' "$log" || return "$status"
  echo "CoreSimulator lost its runtime before spawn. Rechecking the same device before one full retry." >&2
  (cd app && bootstatus_with_timeout "$SIM_DEVICE" 120 &&
    simulator_is_booted_and_available "$SIM_DEVICE" "$environment") || return "$status"
  "$@"
}

# Xcode 27 can lose the disposable simulator's install service before
# XCTest starts. Never treat a test failure, timeout or app crash as this.
simulator_install_interrupted() {
  [ "$1" = github-hosted ] && [ -s "$3" ] || return 1
  jq -se --rawfile log "$3" '
    length == 1 and (.[0] |
      .result == "Failed" and .totalTestCount == 1 and .failedTests == 1 and
      .passedTests == 0 and .skippedTests == 0 and
      (.testFailures | type == "array" and length == 1) and
      (.testFailures[0] |
        .testName == "DshIOS encountered an error" and
        (.failureText |
          startswith("Failed to install or launch the test runner. (Underlying Error: Invalid device state.") and
          endswith("(Mach error -308 - (ipc/mig) server died)))")))) and
    ($log |
      contains("Domain: com.apple.CoreSimulator.SimError\nCode: 405\n") and
      contains("SimCallingSelector = \"installApplication:withOptions:installationInfo:error:\";") and
      contains("Domain: NSMachErrorDomain\nCode: -308\n") and
      (test("Test (Suite|Case)|XCTAssert|Failing tests:") | not))
  ' <<< "$2" >/dev/null
}

simulator_destinations() {
  local log="build/xctest-destinations.log"
  simulator_command 180 "$log" xcodebuild -project DshIOS.xcodeproj \
    -scheme DshIOS -derivedDataPath build/DerivedData -skipPackagePluginValidation \
    -onlyUsePackageVersionsFromResolvedFile -showdestinations || return 1
  cat "$log"
}
