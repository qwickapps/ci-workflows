#!/usr/bin/env bash
# Re-provisioning an existing gateway must not undo settings made on it:
# env keys, health path, serviceUpdateOverride (Docker health interval) and the
# recorded image. Runs the real script against a fake curl.
set -euo pipefail
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/setup-qwickway-route.sh"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

cat > "$WORK/bin/curl" <<'STUB'
#!/usr/bin/env bash
url=""; payload=""; prev=""
for a in "$@"; do
  case "$a" in http://*|https://*) url="$a" ;; esac
  [ "$prev" = "-d" ] && payload="$a"
  prev="$a"
done
case "$url" in
  */api/v2/login) printf '{"status":100,"data":{"token":"t"}}' ;;
  */appDefinitions/register) printf '{"status":1901}' ;;
  */appDefinitions/update) printf '%s' "$payload" > "$STATE/update.json"; printf '{"status":100}' ;;
  */appDefinitions) cat "$STATE/appdef.json" ;;
  */registries) printf '{"status":100,"data":{"registries":[],"defaultPushRegistryId":""}}' ;;
  */apps/appData/*) echo called >> "$STATE/image_deploys"; printf '{"status":100}' ;;
  */gateway/health*) printf '200' ;;
  */api/*) printf '{"status":100}' ;;
  *) printf '200' ;;
esac
STUB
chmod +x "$WORK/bin/curl"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"; chmod +x "$WORK/bin/sleep"

fail=0
check() { if jq -e "$2" "$STATE/update.json" >/dev/null; then echo "  PASS: $1"; else echo "  FAIL: $1"; fail=1; fi; }
no_image_deploy() { if [ ! -f "$STATE/image_deploys" ]; then echo "  PASS: $1"; else echo "  FAIL: $1"; fail=1; fi; }

run() { # <case> <instanceCount> <deployedVersion> <envVars json> [extra args...]
  STATE="$WORK/$1"; mkdir -p "$STATE"; export STATE
  jq -n --argjson n "$2" --argjson v "$3" --argjson env "$4" '{status:100, data:{appDefinitions:[{appName:"gw",
    instanceCount:$n, deployedVersion:$v, envVars:$env, serviceUpdateOverride:"TaskTemplate:\n  ContainerSpec:\n    Healthcheck:\n      Interval: 60000000000",
    versions:[{version:$v, deployedImageName:"ghcr.io/x/qwickway@sha256:abc"}]}]}}' > "$STATE/appdef.json"
  shift 4
  PATH="$WORK/bin:$PATH" bash "$SCRIPT" --gateway-app-name gw --target-app-url https://new.example \
    --route-caprover-url https://cap.example --route-caprover-password p --github-token g "$@" > "$STATE/log" 2>&1 \
    || { echo "  FAIL: script exit"; tail -20 "$STATE/log"; fail=1; }
}

TUNED='[{"key":"TARGET_APP","value":"https://old.example"},{"key":"HEALTH_CHECK_PATH","value":"/api/health"},
 {"key":"HEALTH_CHECK_RETRIES","value":"5"},{"key":"HEALTH_CHECK_TIMEOUT","value":"15s"},
 {"key":"HEALTH_CHECK_TIMEOUT_RETRIES","value":"6"},{"key":"MAINTENANCE_THRESHOLD","value":"10"},
 {"key":"CUSTOM","value":"keep"},{"key":"STABLE_APP","value":"https://stable.example"},{"key":"TS_HOSTNAME","value":"gw-ts"}]'
val() { echo "([.envVars[] | select(.key == \"$1\") | .value] == [\"$2\"])"; }

echo "case: tuned gateway, caller passes no health path"
run keep 1 1 "$TUNED" --default-health-check-path /api/health/full
check "TARGET_APP updated" "$(val TARGET_APP https://new.example)"
check "health path kept" "$(val HEALTH_CHECK_PATH /api/health)"
for kv in HEALTH_CHECK_RETRIES=5 HEALTH_CHECK_TIMEOUT=15s HEALTH_CHECK_TIMEOUT_RETRIES=6 MAINTENANCE_THRESHOLD=10 CUSTOM=keep STABLE_APP=https://stable.example TS_HOSTNAME=gw-ts; do
  check "${kv%%=*} kept" "$(val "${kv%%=*}" "${kv#*=}")"
done
check "no duplicate keys" '[.envVars[].key] | length == (unique | length)'
check "health interval override kept" '.serviceUpdateOverride | contains("Interval: 60000000000")'
no_image_deploy "pinned image not replaced"

echo "case: explicit health path and stable app win"
run explicit 1 1 "$TUNED" --health-check-path /ready --stable-app-url https://s2.example
check "explicit health path applied" "$(val HEALTH_CHECK_PATH /ready)"
check "explicit stable app applied" "$(val STABLE_APP https://s2.example)"

echo "case: scaled to 0, first recorded version is pinned"
run zero 0 0 "$TUNED"
no_image_deploy "pinned image not replaced when scaled to 0"

echo "case: gateway with no health path yet"
run new 1 1 '[]' --default-health-check-path /api/health
check "default health path used" "$(val HEALTH_CHECK_PATH /api/health)"

echo "case: first-time gateway, nothing deployed yet"
STATE="$WORK/first"; mkdir -p "$STATE"; export STATE
printf '{"status":100,"data":{"appDefinitions":[{"appName":"gw","instanceCount":1,"deployedVersion":0,"versions":[],"envVars":[]}]}}' > "$STATE/appdef.json"
PATH="$WORK/bin:$PATH" bash "$SCRIPT" --gateway-app-name gw --target-app-url https://new.example \
  --route-caprover-url https://cap.example --route-caprover-password p --github-token g > "$STATE/log" 2>&1 \
  || { echo "  FAIL: script exit"; tail -20 "$STATE/log"; fail=1; }
if [ -f "$STATE/image_deploys" ]; then echo "  PASS: image deployed"; else echo "  FAIL: image deployed"; fail=1; fi

[ "$fail" = 0 ] && echo "all preserve tests passed"
exit "$fail"
