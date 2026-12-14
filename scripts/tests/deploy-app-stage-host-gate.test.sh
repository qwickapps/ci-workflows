#!/usr/bin/env bash
#
# Dynamic (execution-based) test for ci-workflows#153 checks 1 and 2, both
# implemented in the resolve-stage job's embedded script in deploy-app.yml:
#
#   Check 1 (stage/host agreement): a caller deploying stage=build to
#   anything but oci-dev (captain.dev.qwickforge.com), or
#   stage=uat/live/stable to anything but oci-main
#   (captain.app.qwickforge.com), is refused. `stable` was exempted from
#   this check until ci-workflows#187 closed the gap left once deploy-stable
#   started deploying through CapRover (mcp#392, ci-workflows#186).
#
#   Check 2 (no per-environment build slots): a computed CapRover app name
#   matching -(uat|live|stable)-build$ is refused outright.
#
# Unlike this repo's other deploy-app.yml tests (which grep the YAML for
# static structure), this test EXTRACTS the resolve-stage step's actual
# `run:` script via a real YAML parse, substitutes `${{ inputs.X }}` / `${{
# env.X }}` references with shell variable expansions, and EXECUTES it under
# bash with controlled inputs -- a genuine dynamic proof that a violating
# input set fails (red) and the equivalent compliant input set succeeds
# (green), not just a check that certain strings exist in the file.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$SCRIPTS_DIR/.." && pwd)"
WORKFLOW="$ROOT_DIR/.github/workflows/deploy-app.yml"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

pass=0
fail=0

# Extract resolve-stage's run script, substitute GH Actions expressions with
# shell variable references so it can execute standalone.
extract_script() {
  python3 -c "
import yaml
with open('$WORKFLOW') as f:
    doc = yaml.safe_load(f)
for step in doc['jobs']['resolve-stage']['steps']:
    if step.get('name') == 'Resolve canonical stage contract':
        print(step['run'])
        break
else:
    raise SystemExit('resolve-stage contract step not found')
" | sed -E \
    -e 's#\.ci-workflows-policy/scripts/stable-host-policy\.sh#'"$ROOT_DIR"'/scripts/stable-host-policy.sh#g' \
    -e 's/\$\{\{ env\.REGISTRY \}\}/$REGISTRY/g' \
    -e 's/\$\{\{ env\.OWNER \}\}/$OWNER/g' \
    -e 's/\$\{\{ inputs\.app_name \}\}/$IN_APP_NAME/g' \
    -e 's/\$\{\{ inputs\.bootstrap_first_stable \}\}/$IN_BOOTSTRAP_FIRST_STABLE/g' \
    -e 's/\$\{\{ inputs\.caprover_host \}\}/$IN_CAPROVER_HOST/g' \
    -e 's/\$\{\{ inputs\.caprover_url \}\}/$IN_CAPROVER_URL/g' \
    -e 's/\$\{\{ inputs\.container_port \}\}/$IN_CONTAINER_PORT/g' \
    -e 's/\$\{\{ inputs\.dockerfile_only \}\}/$IN_DOCKERFILE_ONLY/g' \
    -e 's/\$\{\{ inputs\.gateway_stable_url \}\}/$IN_GATEWAY_STABLE_URL/g' \
    -e 's/\$\{\{ inputs\.health_path \}\}/$IN_HEALTH_PATH/g' \
    -e 's/\$\{\{ inputs\.image_ref \}\}/$IN_IMAGE_REF/g' \
    -e 's/\$\{\{ inputs\.package_json_path \}\}/$IN_PACKAGE_JSON_PATH/g' \
    -e 's/\$\{\{ inputs\.run_migrations \}\}/$IN_RUN_MIGRATIONS/g' \
    -e 's/\$\{\{ inputs\.stage \}\}/$IN_STAGE/g'
}

extract_script > "$TMPDIR/resolve-stage.sh"
# Sanity: no unsubstituted GH Actions expressions left.
if grep -q '\${{' "$TMPDIR/resolve-stage.sh"; then
  echo "FAIL: extraction left unsubstituted \${{ }} expressions -- test needs updating for a new input"
  grep '\${{' "$TMPDIR/resolve-stage.sh"
  exit 1
fi

# Run resolve-stage.sh with a given input set. Returns exit code; stderr+stdout
# captured to $1 (a file path passed as first positional after --).
run_resolve_stage() {
  local out_file="$1"
  (
    export REGISTRY=ghcr.io OWNER=qwickapps
    export IN_APP_NAME="${IN_APP_NAME:-}" IN_BOOTSTRAP_FIRST_STABLE="${IN_BOOTSTRAP_FIRST_STABLE:-false}" IN_CAPROVER_HOST="${IN_CAPROVER_HOST:-}" \
           IN_CAPROVER_URL="${IN_CAPROVER_URL:-}" IN_CONTAINER_PORT="${IN_CONTAINER_PORT:-8080}" \
           IN_DOCKERFILE_ONLY="${IN_DOCKERFILE_ONLY:-true}" IN_GATEWAY_STABLE_URL="${IN_GATEWAY_STABLE_URL:-}" \
           IN_HEALTH_PATH="${IN_HEALTH_PATH:-/health}" IN_IMAGE_REF="${IN_IMAGE_REF:-}" \
           IN_PACKAGE_JSON_PATH="${IN_PACKAGE_JSON_PATH:-}" IN_RUN_MIGRATIONS="${IN_RUN_MIGRATIONS:-false}" \
           IN_STAGE="${IN_STAGE:-}"
    export GITHUB_SHA="0123456789abcdef0123456789abcdef01234567"
    export GITHUB_OUTPUT="$TMPDIR/gh-output-$$"
    : > "$GITHUB_OUTPUT"
    bash "$TMPDIR/resolve-stage.sh"
  ) > "$out_file" 2>&1
}

assert_fails_with() {
  local desc="$1" needle="$2"
  local out="$TMPDIR/out-$RANDOM"
  set +e
  run_resolve_stage "$out"
  local rc=$?
  set -e
  if [ "$rc" -ne 0 ] && grep -qF "$needle" "$out"; then
    echo "  PASS (red):  $desc"
    pass=$((pass + 1))
  else
    echo "  FAIL (red):  $desc -- expected exit!=0 with message containing: $needle"
    echo "    actual exit=$rc, output:"
    sed 's/^/      /' "$out"
    fail=$((fail + 1))
  fi
}

assert_succeeds() {
  local desc="$1"
  local out="$TMPDIR/out-$RANDOM"
  set +e
  run_resolve_stage "$out"
  local rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    echo "  PASS (green): $desc"
    pass=$((pass + 1))
  else
    echo "  FAIL (green): $desc -- expected exit=0, got $rc"
    sed 's/^/      /' "$out"
    fail=$((fail + 1))
  fi
}

echo "== Check 1: stage/host agreement =="

# 2026-09-27 (t_7e71b4a8): oci-dev's CapRover was scaled to 0 and the host
# repurposed as gateway-2 (t_e7df7236); every build/dev-stage deploy started
# failing at CapRover login with an nginx 404. Decision (prime, final): do
# not revive oci-dev CapRover, repoint the build/dev stage to the same
# oci-main CapRover uat/live/stable already use. Check 1 now requires
# captain.app.qwickforge.com for ALL four stages, and captain.dev.qwickforge.com
# is refused everywhere (there is no live CapRover behind it any more).

# RED (owner rule 2026-12-14): the build stage is refused on every host. It runs as one short container on oci-dev,
# not on a CapRover (oci-dev ports 80/443 belong to gateway-2). The old "repointed to oci-main" green case is void.
IN_STAGE=build IN_APP_NAME=demo IN_CAPROVER_HOST=captain.dev.qwickforge.com \
  assert_fails_with "build stage targeting the oci-dev host is refused" \
  "stage 'build' is refused"

IN_STAGE=build IN_APP_NAME=demo IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_fails_with "build stage targeting the oci-main host is refused" \
  "stage 'build' is refused"

# RED: uat stage pointed at oci-dev.
IN_STAGE=uat IN_APP_NAME=demo IN_CAPROVER_HOST=captain.dev.qwickforge.com \
  assert_fails_with "uat stage targeting oci-dev host is refused" \
  "stage 'uat' must deploy to 'captain.app.qwickforge.com'"

# GREEN: uat stage, correct oci-main host.
IN_STAGE=uat IN_APP_NAME=demo IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_succeeds "uat stage targeting oci-main host succeeds"

# RED: live stage pointed at oci-dev via the caprover_url override (not just
# caprover_host) -- confirms the override path is checked too.
IN_STAGE=live IN_APP_NAME=demo IN_CAPROVER_HOST=captain.app.qwickforge.com \
  IN_CAPROVER_URL=https://captain.dev.qwickforge.com \
  assert_fails_with "live stage's caprover_url override to oci-dev is refused" \
  "stage 'live' must deploy to 'captain.app.qwickforge.com'"

# GREEN: live stage, correct oci-main host.
IN_STAGE=live IN_APP_NAME=demo IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_succeeds "live stage targeting oci-main host succeeds"

# RED: ordinary stable slots remain on oci-main, so a non-Forge stable slot
# may not target the retired oci-dev host.
IN_STAGE=stable IN_APP_NAME=demo IN_CAPROVER_HOST=captain.dev.qwickforge.com \
  IN_GATEWAY_STABLE_URL=http://demo-stable.taile324e7.ts.net:8080 \
  assert_fails_with "ci-workflows#187: stable stage targeting oci-dev host is refused" \
  "stage 'stable' must deploy to 'captain.app.qwickforge.com'"

# GREEN: stable stage, correct oci-main host.
IN_STAGE=stable IN_APP_NAME=demo IN_CAPROVER_HOST=captain.app.qwickforge.com \
  IN_GATEWAY_STABLE_URL=http://demo-stable.taile324e7.ts.net:8080 \
  assert_succeeds "ci-workflows#187: stable stage targeting oci-main host succeeds"

# infra#41: Forge stable is the explicit placement exception. It must never
# use oci-main, and the resolver must instead require the macmini host before
# deploy-stable's own fail-closed unsupported-mechanism guard runs.
IN_STAGE=stable IN_APP_NAME=qwickapps-forge IN_CAPROVER_HOST=captain.app.qwickforge.com \
  IN_GATEWAY_STABLE_URL=http://qwickapps-forge-stable.taile324e7.ts.net:8080 \
  assert_fails_with "infra#41: Forge stable targeting oci-main is refused" \
  "infra#41: qwickapps-forge-stable must run on macmini-devserver, not oci-main"

IN_STAGE=stable IN_APP_NAME=qwickapps-forge IN_CAPROVER_HOST=macmini-devserver \
  IN_GATEWAY_STABLE_URL=http://qwickapps-forge-stable.taile324e7.ts.net:8080 \
  assert_succeeds "infra#41: Forge stable resolves only to macmini-devserver"

# The explicit URL override must be classified against the canonical OCI-main
# hostname, not against itself. Otherwise a valid macmini URL override would
# be mislabeled OCI_MAIN and rejected before the later unsupported-mechanism
# guard can fail closed.
IN_STAGE=stable IN_APP_NAME=qwickapps-forge IN_CAPROVER_HOST=captain.app.qwickforge.com \
  IN_CAPROVER_URL=https://macmini-devserver \
  IN_GATEWAY_STABLE_URL=http://qwickapps-forge-stable.taile324e7.ts.net:8080 \
  assert_succeeds "infra#41: Forge stable explicit macmini caprover_url is classified as MACMINI_DEVSERVER"

# The suffix alone is not policy. An unlisted app ending in -forge must retain
# the default OCI-main stable placement.
IN_STAGE=stable IN_APP_NAME=example-forge IN_CAPROVER_HOST=captain.app.qwickforge.com \
  IN_GATEWAY_STABLE_URL=http://example-forge-stable.taile324e7.ts.net:8080 \
  assert_succeeds "unlisted -forge app retains the default OCI-main stable placement"

echo ""
echo "== Check 2: the build stage is refused on oci-main CapRover (owner rule 2026-12-14) =="

# The old rule ("plain app_name + stage=build -> <app>-dev on oci-main is the one legal build/dev slot", t_7e71b4a8,
# 2026-09-27) is void: there is no build or dev slot on oci-main. Every build-stage input must fail closed, whatever
# the app name or casing, before anything is written. uat/live/stable are covered by the checks above and below.
IN_STAGE=build IN_APP_NAME=faabzi IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_fails_with "plain app_name + stage=build is refused" \
  "stage 'build' is refused"

IN_STAGE=build IN_APP_NAME=faabzi-uat IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_fails_with "app_name carrying a -uat suffix + stage=build is refused" \
  "stage 'build' is refused"

IN_STAGE=build IN_APP_NAME=faabzi-live IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_fails_with "app_name carrying a -live suffix + stage=build is refused" \
  "stage 'build' is refused"

IN_STAGE=build IN_APP_NAME=faabzi-stable IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_fails_with "app_name carrying a -stable suffix + stage=build is refused" \
  "stage 'build' is refused"

IN_STAGE=build IN_APP_NAME=faabzi-UAT IN_CAPROVER_HOST=captain.app.qwickforge.com \
  assert_fails_with "mixed-case -UAT suffix + stage=build is refused" \
  "stage 'build' is refused"

IN_STAGE=build IN_APP_NAME=faabzi IN_CAPROVER_HOST=captain.dev.qwickforge.com \
  assert_fails_with "stage=build on the oci-dev CapRover host is refused too (oci-dev ports 80/443 belong to gateway-2)" \
  "stage 'build' is refused"

echo ""
echo "== Check 1: case-insensitive host comparison =="

# GREEN: mixed-case resolved host must still match the canonical lowercase
# host -- DNS hostnames are case-insensitive, and the comparison must not
# reject a caller who happens to pass e.g. Captain.App.QwickForge.Com.
IN_STAGE=uat IN_APP_NAME=demo IN_CAPROVER_HOST=Captain.App.QwickForge.Com \
  assert_succeeds "mixed-case uat host still matches the canonical oci-main host"

echo ""
echo "== Check 2: refusal is the FIRST step, before checkout, and takes stage as env data =="
python3 - "$WORKFLOW" <<'PY' && { echo "  PASS: first resolve-stage step refuses build before checkout"; pass=$((pass + 1)); } || { echo "  FAIL: first resolve-stage step is not the refusal"; fail=$((fail + 1)); }
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))['jobs']['resolve-stage']['steps']
first = steps[0]
assert 'uses' not in first, 'first step must not be an action'
assert first.get('env', {}).get('STAGE_INPUT') == '${{ inputs.stage }}'
assert '${{' not in first['run'], 'stage must not be interpolated into the script'
assert "stage 'build' is refused" in first['run']
assert 'curl' not in first['run'] and 'secrets' not in first['run']
PY

# Execute the first step for real: build must exit nonzero, other stages zero.
FIRST_RUN="$TMPDIR/first-step.sh"
python3 -c "
import yaml,sys
print(yaml.safe_load(open('$WORKFLOW'))['jobs']['resolve-stage']['steps'][0]['run'])" > "$FIRST_RUN"
for st in build; do
  if STAGE_INPUT=$st bash "$FIRST_RUN" >/dev/null 2>&1; then echo "  FAIL: first step let stage=$st through"; fail=$((fail + 1)); else echo "  PASS (red): first step exits nonzero for stage=$st"; pass=$((pass + 1)); fi
done
for st in uat live stable; do
  if STAGE_INPUT=$st bash "$FIRST_RUN" >/dev/null 2>&1; then echo "  PASS (green): first step passes stage=$st"; pass=$((pass + 1)); else echo "  FAIL: first step blocked stage=$st"; fail=$((fail + 1)); fi
done

echo ""
echo "Tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
