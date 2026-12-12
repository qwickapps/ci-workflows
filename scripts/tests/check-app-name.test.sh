#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECKER="$ROOT/scripts/check-app-name.sh"
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TEST_TMPDIR"' EXIT

pass=0
fail=0

record_pass() {
  echo "PASS $1"
  pass=$((pass + 1))
}

record_fail() {
  echo "FAIL $1"
  fail=$((fail + 1))
}

assert_allow() {
  local name="$1"
  if "$CHECKER" "$name" >/dev/null; then
    record_pass "allow: $name"
  else
    record_fail "allow: $name"
  fi
}

assert_deny() {
  local name="$1" needle="$2"
  local output
  if output=$("$CHECKER" "$name" 2>&1); then
    record_fail "deny: $name unexpectedly allowed"
  elif [[ "$output" == *"$needle"* ]]; then
    record_pass "deny: $name"
  else
    record_fail "deny: $name returned unexpected message: $output"
  fi
}

assert_policy_allow() {
  local policy="$1" name="$2"
  if OCI_MAIN_APP_POLICY="$policy" "$CHECKER" "$name" >/dev/null; then
    record_pass "fixture allow: $name"
  else
    record_fail "fixture allow: $name"
  fi
}

assert_policy_deny() {
  local policy="$1" name="$2" needle="$3"
  local output
  if output=$(OCI_MAIN_APP_POLICY="$policy" "$CHECKER" "$name" 2>&1); then
    record_fail "fixture deny: $name unexpectedly allowed"
  elif [[ "$output" == *"$needle"* ]]; then
    record_pass "fixture deny: $name"
  else
    record_fail "fixture deny: $name returned unexpected message: $output"
  fi
}

# Exercise representative entries from the checked-in production policy.
assert_allow qwickapps-mcp-live
assert_allow qwickapps-mcp-dev
assert_allow qwickapps-documents-dev
assert_allow qwickapps-projects-dev
assert_allow qwickwos
assert_deny zz-guardtest-build "forbidden oci-main slot"
assert_deny alpha-build "forbidden oci-main slot"
assert_deny alpha-uat-build "forbidden oci-main slot"
assert_deny alpha-live-build "forbidden oci-main slot"
assert_deny alpha-stable-build "forbidden oci-main slot"
assert_deny alpha-uat-dev "forbidden oci-main slot"
assert_deny alpha-live-dev "forbidden oci-main slot"
assert_deny alpha-stable-dev "forbidden oci-main slot"
assert_deny alpha-stable-p "forbidden oci-main slot"
assert_deny not-allowlisted "not allowlisted"
assert_deny 'bad/name' "invalid oci-main CapRover app name"

# Exact product/slot pairs, explicit bare products, multiple slots, and comments.
FIXTURE="$TEST_TMPDIR/policy.txt"
cat > "$FIXTURE" <<'POLICY'
# Explicit grammar is preferred for new entries.
slot alpha bare
slot alpha dev
slot alpha live # inline comments are ignored
slot multi uat
slot multi stable
exception legacy-special
exception legacy-special-two
POLICY
assert_policy_allow "$FIXTURE" alpha
assert_policy_allow "$FIXTURE" alpha-dev
assert_policy_allow "$FIXTURE" alpha-live
assert_policy_allow "$FIXTURE" multi-uat
assert_policy_allow "$FIXTURE" multi-stable
assert_policy_allow "$FIXTURE" legacy-special
assert_policy_allow "$FIXTURE" legacy-special-two

# Matching is exact: listed products do not authorize guessed slots or prefixes.
assert_policy_deny "$FIXTURE" alpha-uat "not allowlisted"
assert_policy_deny "$FIXTURE" multi "not allowlisted"
assert_policy_deny "$FIXTURE" alpha-live-extra "not allowlisted"
assert_policy_deny "$FIXTURE" legacy-special-extra "not allowlisted"

# Exceptions cannot override the unconditional forbidden build/dev patterns.
cat > "$FIXTURE" <<'POLICY'
exception alpha-live-build
exception alpha-uat-dev
POLICY
assert_policy_deny "$FIXTURE" alpha-live-build "forbidden oci-main slot"
assert_policy_deny "$FIXTURE" alpha-uat-dev "forbidden oci-main slot"

# The legacy '<product> <slot>' grammar remains exact and backward compatible.
cat > "$FIXTURE" <<'POLICY'
legacy bare
legacy live
POLICY
assert_policy_allow "$FIXTURE" legacy
assert_policy_allow "$FIXTURE" legacy-live
assert_policy_deny "$FIXTURE" legacy-dev "not allowlisted"

# Missing and non-file policies fail closed.
if OCI_MAIN_APP_POLICY="$TEST_TMPDIR/missing" "$CHECKER" alpha >"$TEST_TMPDIR/missing.out" 2>&1; then
  record_fail "missing policy unexpectedly allowed an app"
elif grep -qF "allowlist is missing or unreadable" "$TEST_TMPDIR/missing.out"; then
  record_pass "missing policy fails closed"
else
  record_fail "missing policy returned unexpected output"
fi

if OCI_MAIN_APP_POLICY="$TEST_TMPDIR" "$CHECKER" alpha >"$TEST_TMPDIR/non-file.out" 2>&1; then
  record_fail "non-file policy unexpectedly allowed an app"
elif grep -qF "allowlist is missing or unreadable" "$TEST_TMPDIR/non-file.out"; then
  record_pass "non-file policy fails closed"
else
  record_fail "non-file policy returned unexpected output"
fi

UNREADABLE_POLICY="$TEST_TMPDIR/unreadable.txt"
printf 'slot alpha bare\n' > "$UNREADABLE_POLICY"
chmod 000 "$UNREADABLE_POLICY"
if OCI_MAIN_APP_POLICY="$UNREADABLE_POLICY" "$CHECKER" alpha >"$TEST_TMPDIR/unreadable.out" 2>&1; then
  record_fail "unreadable regular policy unexpectedly allowed an app"
elif grep -qF "allowlist is missing or unreadable" "$TEST_TMPDIR/unreadable.out"; then
  record_pass "unreadable regular policy fails closed"
else
  record_fail "unreadable regular policy returned unexpected output"
fi
chmod 600 "$UNREADABLE_POLICY"

# Empty policies and malformed entries fail closed.
: > "$FIXTURE"
assert_policy_deny "$FIXTURE" alpha "not allowlisted"

cat > "$FIXTURE" <<'POLICY'
slot alpha live extra
POLICY
assert_policy_deny "$FIXTURE" alpha-live "malformed oci-main app allowlist"

cat > "$FIXTURE" <<'POLICY'
slot alpha preview
POLICY
assert_policy_deny "$FIXTURE" alpha-preview "malformed oci-main app allowlist"

cat > "$FIXTURE" <<'POLICY'
exception Bad_Name
POLICY
assert_policy_deny "$FIXTURE" alpha "malformed oci-main app allowlist"

cat > "$FIXTURE" <<'POLICY'
alpha live extra
POLICY
assert_policy_deny "$FIXTURE" alpha-live "malformed oci-main app allowlist"

# Reproduce resolve-stage's exact sparse checkout. The wrapper must remain
# executable with every sourced dependency included by deploy-app.yml.
SPARSE_ROOT="$TEST_TMPDIR/sparse-checkout"
SPARSE_PATHS="$TEST_TMPDIR/sparse-paths.txt"
python3 - "$ROOT/.github/workflows/deploy-app.yml" > "$SPARSE_PATHS" <<'PY'
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as stream:
    workflow = yaml.safe_load(stream)

checkout = next(
    step
    for step in workflow["jobs"]["resolve-stage"]["steps"]
    if step.get("name") == "Checkout stable-host policy"
)
if checkout["with"]["repository"] != "${{ job.workflow_repository }}":
    raise SystemExit("policy checkout must use the reusable workflow repository")
if checkout["with"]["ref"] != "${{ job.workflow_sha }}":
    raise SystemExit("policy checkout must use the exact reusable workflow SHA")
print(checkout["with"]["sparse-checkout"], end="")
PY

while IFS= read -r sparse_path; do
  [ -n "$sparse_path" ] || continue
  mkdir -p "$SPARSE_ROOT/$(dirname "$sparse_path")"
  cp "$ROOT/$sparse_path" "$SPARSE_ROOT/$sparse_path"
done < "$SPARSE_PATHS"

if "$SPARSE_ROOT/scripts/check-app-name.sh" qwickapps-mcp-live >/dev/null; then
  record_pass "resolve-stage sparse checkout includes validator dependencies"
else
  record_fail "resolve-stage sparse checkout cannot execute the validator"
fi

echo "Tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
