#!/usr/bin/env bash
# Smoke-test a built app on a booted simulator, for the check every engine or
# plugin upgrade owes: screenshot every screen `-dshOpen` reaches, then assert
# through the engine's HTTP API that the versions and backends the app ships
# actually run. Screens are for the reviewer's eyes; the assertions fail the run.
#
#   scripts/smoke-sim.sh [output dir]        (default: app/build/smoke/<time>-<device>)
#   SIM_DEVICE picks the simulator (default: the first booted one).
#   SMOKE_SCREENS=key limits the sweep to the screens a matrix run needs.
#   SMOKE_PORT (default 3080) keeps parallel simulators off one another's port.
#
# Installs app/build/DerivedData's build when the simulator has none, so a matrix
# run after one build needs no manual step.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
device="${SIM_DEVICE:-$(xcrun simctl list devices booted | sed -nE 's/.*\(([0-9A-F-]{36})\) \(Booted\).*/\1/p' | head -1)}"
[ -n "$device" ] || { echo "no booted simulator; boot one or set SIM_DEVICE" >&2; exit 1; }
bundle="${DSH_BUNDLE_ID:-com.wsw.dsh-ios}"
port="${SMOKE_PORT:-3080}"
out="${1:-$root/app/build/smoke/$(date +%Y%m%d-%H%M%S)-$(printf '%s' "$device" | tr -d '-' | cut -c1-8)}"
mkdir -p "$out"

built="$root/app/build/DerivedData/Build/Products/Debug-iphonesimulator/DshIOS.app"
# Install the build under test over whatever the simulator has: a stale install
# from an earlier run would pass while testing the old engine.
if [ -d "$built" ]; then
  xcrun simctl install "$device" "$built"
  app_dir="$(xcrun simctl get_app_container "$device" "$bundle" app)"
elif ! app_dir="$(xcrun simctl get_app_container "$device" "$bundle" app 2>/dev/null)"; then
  echo "no build in $built and none installed; run scripts/run-sim.sh first" >&2
  exit 1
fi
engine="$app_dir/nodejs-project"
[ -d "$engine" ] || { echo "no engine in $app_dir; install the app first" >&2; exit 1; }

# The versions the bundle actually carries, against the ones the repo pins.
dsh="$(node -p "require('$engine/node_modules/@deepseek-ai/dsh/package.json').version")"
bot="$(node -p "require('$engine/node_modules/ds-bot/package.json').version")"
imagegen="$(node -p "require('$engine/node_modules/dsh-image-gen/package.json').version")"
pinned_dsh="$(node -p "require('$root/engine/package.json').dependencies['@deepseek-ai/dsh']")"
pinned_bot="$(node -p "require('$root/engine/plugins/ios-host/pins.json')['ds-bot'].version")"
pinned_imagegen="$(node -p "require('$root/engine/plugins/ios-host/pins.json')['dsh-image-gen'].version")"
app_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_dir/Info.plist")"
app_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app_dir/Info.plist")"
printf 'app %s (%s) · engine dsh %s · ds-bot %s · dsh-image-gen %s\n' "$app_version" "$app_build" "$dsh" "$bot" "$imagegen"

# Every screen the Debug build routes by launch argument (MainView.openForChecks,
# ConversationView). Each is terminated first so the launch argument is re-read.
if [ "${SMOKE_SCREENS:-full}" = key ]; then
  screens=(home settings imagegen plugins store schedules connectors capabilities miniapps whatsnew todo deskpet export callscreen remotenew approval question)
else
  screens=(home drawer settings imagegen plugins store schedules signin support share watch connectors
           whatsnew capabilities phonecontrol remote remotenew start fishpocket topup miniapps workbench
           filesearch approval question timeline)
fi
# The engine prints its URL with the launch token into the app's data container;
# every launch has a new token, so a 303 means this launch's engine is up.
data_dir() { xcrun simctl get_app_container "$device" "$bundle" data; }
data_suffix="/Library/Application Support/dsh-ios/root/home/dsh/.ios"
data="$(data_dir)$data_suffix"
engine_url() { cat "$data/web-url" 2>/dev/null; }
log_size() { wc -c 2>/dev/null < "$data/engine.log"; }
startup_diagnostic() {
  # The URL contains a bearer token. Do not copy it to public CI logs.
  printf 'screen=%s launch=%s endpoint=%s http=%s container=%s engine_log=%s\n' \
    "$1" "$2" "$3" "$4" "$container_status" "$engine_log_status" >&2
  if [ -r "$data/recovery-state.json" ]; then
    node -e 'try { const r=JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8")); console.error(JSON.stringify({state:r.state,thirdPartyStarting:r.thirdPartyStarting,relaunch:r.relaunch,pluginRestart:r.pluginRestart})); } catch { console.error("recovery state unreadable"); }' \
      "$data/recovery-state.json"
  fi
}
# iPhone Duo has more than one screen and `simctl io` wants to be told which:
# display 1 is its primary one. The posture is set in Device Hub by hand; this
# captures the one the simulator is in and does not open or close it.
shot() {
  xcrun simctl io "$device" screenshot "$1" >/dev/null 2>&1 ||
    xcrun simctl io "$device" screenshot --display=1 "$1" >/dev/null 2>&1
}
missed=0
web_url=""
jar="$(mktemp "${TMPDIR:-/tmp}/dsh-smoke.XXXXXX")"
trap 'rm -f "$jar"' EXIT
for name in "${screens[@]}"; do
  started=$SECONDS
  printf 'launching screen %s\n' "$name"
  previous_url="$(engine_url || true)"
  previous_data="$data"
  previous_log_size="$(log_size || true)"
  container_status=unknown
  engine_log_status=unknown
  args=()
  [ "$name" = home ] || args+=(-dshOpen "$name")
  # These two are a tab and a page of a tab: the conversation the app would
  # restore on top of the tabs hides them, so it starts on the session list.
  case "$name" in store|miniapps|todo|deskpet) args+=(-dsh.lastPlace sessions) ;; esac
  # The first launch after a cold boot of an older runtime can fail with "the
  # system shell probably crashed"; the next attempt finds it up.
  launched=no
  for attempt in 1 2 3; do
    if SIMCTL_CHILD_DSH_IOS_PORT="$port" xcrun simctl launch --terminate-running-process "$device" "$bundle" ${args[@]+"${args[@]}"}; then
      launched=yes
      break
    fi
    [ "$attempt" = 3 ] || sleep 6
  done
  [ "$launched" = yes ] || { startup_diagnostic "$name" failed none none; exit 1; }
  # Bind the readiness check to the container returned after this launch. The
  # previous address is still refused even if it appears under a moved container.
  if container="$(data_dir)" && [ -n "$container" ]; then
    data="$container$data_suffix"
    container_status=same
    [ "$data" = "$previous_data" ] || container_status=changed
  else
    startup_diagnostic "$name" ok missing none
    exit 1
  fi
  # A page drawn before the engine answers is a skeleton: wait for the engine,
  # then for the page to settle. Do not accept an endpoint from a previous launch.
  endpoint=missing
  code=none
  web_url=""
  for _ in $(seq 45); do
    candidate="$(engine_url || true)"
    if [ -n "$candidate" ]; then
      if [ "$candidate" = "$previous_url" ]; then
        endpoint=stale
      else
        endpoint=fresh
        code="$(curl -s -c "$jar" -o /dev/null -m 3 -w '%{http_code}' "$candidate" || true)"
        if [ "$code" = 303 ]; then web_url="$candidate"; break; fi
      fi
    fi
    sleep 1
  done
  if [ -z "$web_url" ]; then
    if [ ! -r "$data/engine.log" ]; then
      engine_log_status=missing
    elif [ "$container_status" = changed ]; then
      engine_log_status=present
    elif [ "$(log_size || true)" != "$previous_log_size" ]; then
      engine_log_status=changed
    else
      engine_log_status=unchanged
    fi
    startup_diagnostic "$name" ok "$endpoint" "$code"
    exit 1
  fi
  sleep 10
  shot "$out/$name.png" || { echo "no screenshot of $name" >&2; missed=$((missed + 1)); }
  printf 'checked screen %s in %s s\n' "$name" "$((SECONDS - started))"
done
echo "screens: $out"

# A built-in plugin may have restarted the last screen's engine while it settled.
current_url="$(engine_url || true)"
if [ "$current_url" != "$web_url" ]; then
  [ -n "$current_url" ] || { startup_diagnostic "$name" ok missing none; exit 1; }
  code="$(curl -s -c "$jar" -o /dev/null -m 3 -w '%{http_code}' "$current_url" || true)"
  [ "$code" = 303 ] || { startup_diagnostic "$name" ok changed "$code"; exit 1; }
  web_url="$current_url"
fi
host="$(printf '%s' "$web_url" | sed -E 's#^[a-z]+://([^/]+)/.*#\1#')"
printf 'engine at %s\n' "$host"
call() { # call <endpoint> <args json>
  curl -sS -m 15 -b "$jar" -H 'Content-Type: application/json' \
    -d "{\"type\":\"client-request\",\"rpcId\":\"smoke\",\"method\":\"$1\",\"payload\":{\"args\":$2}}" \
    "http://$host/api/$1"
}

fail=0
check() { # check <label> <node expression over $r> <json>
  local label="$1" expr="$2" json="$3"
  if printf '%s' "$json" | node -e "let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{const r=JSON.parse(s);process.exit((${expr})?0:1)})"; then
    printf 'ok   %s\n' "$label"
  else
    printf 'FAIL %s\n' "$label"
    fail=1
  fi
}

bundles="$(call pluginManager/listBundles '{}')"
[ "$dsh" = "$pinned_dsh" ] || { echo "FAIL engine/package.json pins dsh $pinned_dsh, bundle has $dsh"; fail=1; }
check "every DSH bundle the engine lists is $dsh" \
  "r.result.value.filter(b => b.name.startsWith('@deepseek-ai/') && b.version).every(b => b.version === '$dsh')" "$bundles"
check "ds-bot bundle is $bot (pins.json says $pinned_bot)" \
  "r.result.value.some(b => b.name === 'ds-bot' && b.version === '$bot')" "$bundles"
[ "$bot" = "$pinned_bot" ] || { echo "FAIL pins.json pins ds-bot $pinned_bot, bundle has $bot"; fail=1; }
check "dsh-image-gen bundle is $imagegen (pins.json says $pinned_imagegen)" \
  "r.result.value.some(b => b.name === 'dsh-image-gen' && b.version === '$imagegen')" "$bundles"
[ "$imagegen" = "$pinned_imagegen" ] || { echo "FAIL pins.json pins dsh-image-gen $pinned_imagegen, bundle has $imagegen"; fail=1; }

rows="$(call pluginManager/listPlugins '{}')"
check "bot row mounted without error" \
  "r.result.value.some(x => (x.entryId === 'include:bot') && x.enabled === true && !x.error)" "$rows"
check "image-gen row mounted without error" \
  "r.result.value.some(x => /(^|:)image-gen$/.test(x.entryId) && x.enabled === true && !x.error)" "$rows"
check "no plugin row reports an error" "r.result.value.every(x => !x.error)" "$rows"

check "learning and local jobs mounted" \
  "['learning', 'ios-jobs'].every(id => r.result.value.some(x => (x.entryId === id || x.entryId?.endsWith(':' + id)) && x.enabled === true && !x.error))" "$rows"
check "Firefly companion route responds" "r.ok === true && Array.isArray(r.result.heartbeatEngineIds)" \
  "$(curl -fsS -m 15 -b "$jar" -H 'Content-Type: application/json' -d '{}' "http://$host/api/learning/companion.meta")"
check "Firefly observation settings are served by the running engine" \
  "r.ok === true && r.available === true && typeof r.enabled === 'boolean'" \
  "$(curl -fsS -m 15 -b "$jar" "http://$host/api/firefly/observation")"

# Both the immutable bundle and the writable profile must contain the six plugins on a fresh install.
chat_profile="$(data_dir)/Library/Application Support/dsh-ios/root/home/dsh/.dsh/profiles/web"
for plugin in dsh-feiyu-mood dsh-fish-tone dsh-fish-tone-flavor dsh-memewiki @ssamurias/dsh-fish @kanadego/dsh-heartbeat; do
  if [ -f "$engine/chat-plugins/$plugin/package.json" ] && [ -f "$chat_profile/node_modules/$plugin/package.json" ]; then
    printf 'ok   bundled and installed %s\n' "$plugin"
  else
    printf 'FAIL missing from bundle or simulator profile: %s\n' "$plugin"
    fail=1
  fi
done

state="$(curl -sS -m 15 -b "$jar" -H 'Content-Type: application/json' -d '{"endpoint":"state","payload":{}}' \
  "http://$host/api/bot")"
check "ds-bot backend answers /api/bot" "r.ok === true && Array.isArray(r.value.bots)" "$state"

check "image-gen settings are served" "r.result.ok === true && r.result.value.namespaces.some(n => n.ns === 'image-gen')" \
  "$(call settings/describe '{}')"
health="$(curl -sS -m 15 -b "$jar" "http://$host/plugins/dsh-image-gen/settings-health")"
check "dsh-image-gen answers its settings-health route" "typeof r === 'object' && r !== null" "$health"

check "session list reads" "r.result.ok === true && Array.isArray(r.result.value.items)" \
  "$(call session/list '{"_request":{}}')"

[ "$missed" -eq 0 ] || { echo "FAIL $missed screens have no screenshot"; fail=1; }
[ "$fail" -eq 0 ] || { echo 'smoke: FAILED'; exit 1; }
echo 'smoke: passed — screenshots in '"$out"
