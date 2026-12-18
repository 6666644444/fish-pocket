#!/usr/bin/env bash
# Sourced by separate workflow steps. Keep a record even if CoreSimulator
# or xcodebuild never returns. Only stop the command started by this call.
simulator_command() {
  local seconds="$1" log="$2" pid watchdog result
  shift 2
  mkdir -p "$(dirname "$log")" || return 1
  "$@" >"$log" 2>&1 &
  pid=$!
  (
    elapsed=0
    while kill -0 "$pid" 2>/dev/null; do
      sleep 2
      elapsed=$((elapsed + 2))
      if [ "$elapsed" -ge "$seconds" ]; then
        echo "::error::Timed out after ${elapsed}s in $log" >&2
        ps -axo pid,ppid,etime,pcpu,rss,comm | grep -E 'xcodebuild|swift-frontend|CoreSimulator|xctest|DshIOS' >&2 || true
        kill -TERM "$pid" 2>/dev/null || exit 0
        sleep 8
        kill -KILL "$pid" 2>/dev/null || true
        exit 0
      fi
      if (( elapsed % 60 == 0 )); then
        echo "[$log] ${elapsed}s, $(wc -c < "$log") bytes" >&2
        tail -n 2 "$log" | cut -c1-220 >&2
      fi
    done
  ) &
  watchdog=$!
  if wait "$pid"; then result=0; else result=$?; fi
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  if [ "$result" -ne 0 ]; then
    grep -E 'error:|failed|Failing tests:' "$log" | tail -n 35 | cut -c1-600 >&2 || true
    tail -n 24 "$log" | cut -c1-600 >&2
  fi
  return "$result"
}

bootstatus_with_timeout() {
  simulator_command 90 "build/xctest-bootstatus-$1.log" xcrun simctl bootstatus "$1" -b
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

simulator_destinations() {
  simulator_command 180 build/xctest-destinations.log xcodebuild -project DshIOS.xcodeproj \
    -scheme DshIOS -derivedDataPath build/DerivedData -showdestinations || return 1
  cat build/xctest-destinations.log
}
