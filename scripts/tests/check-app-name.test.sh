#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECKER="$ROOT/scripts/check-app-name.sh"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

pass=0
fail=0

assert_allow() {
  local name="$1"
  if "$CHECKER" "$name" >/dev/null; then
    echo "PASS allow: $name"
    pass=$((pass + 1))
  else
    echo "FAIL allow: $name"
    fail=$((fail + 1))
  fi
}

assert_deny() {
  local name="$1" needle="$2"
  local output
  if output=$("$CHECKER" "$name" 2>&1); then
    echo "FAIL deny: $name unexpectedly allowed"
    fail=$((fail + 1))
  elif [[ "$output" == *"$needle"* ]]; then
    echo "PASS deny: $name"
    pass=$((pass + 1))
  else
    echo "FAIL deny: $name returned unexpected message: $output"
    fail=$((fail + 1))
  fi
}

assert_allow qwickapps-mcp-live
assert_allow qwickapps-projects-dev
assert_allow qwickwos
assert_deny zz-guardtest-build "forbidden oci-main slot"
assert_deny foo-uat-dev "forbidden oci-main slot"
assert_deny x-stable-p "forbidden oci-main slot"
assert_deny not-allowlisted "not allowlisted"
assert_deny 'bad/name' "invalid oci-main CapRover app name"

if OCI_MAIN_APP_POLICY="$TMPDIR/missing" "$CHECKER" qwickapps-mcp-live >"$TMPDIR/missing.out" 2>&1; then
  echo "FAIL missing policy unexpectedly allowed an app"
  fail=$((fail + 1))
elif grep -qF "allowlist is missing or unreadable" "$TMPDIR/missing.out"; then
  echo "PASS missing policy fails closed"
  pass=$((pass + 1))
else
  echo "FAIL missing policy returned unexpected output"
  fail=$((fail + 1))
fi

cat > "$TMPDIR/malformed.txt" <<'POLICY'
qwickapps-mcp live extra
POLICY
if OCI_MAIN_APP_POLICY="$TMPDIR/malformed.txt" "$CHECKER" qwickapps-mcp-live >"$TMPDIR/malformed.out" 2>&1; then
  echo "FAIL malformed policy unexpectedly allowed an app"
  fail=$((fail + 1))
elif grep -qF "malformed oci-main app allowlist" "$TMPDIR/malformed.out"; then
  echo "PASS malformed policy fails closed"
  pass=$((pass + 1))
else
  echo "FAIL malformed policy returned unexpected output"
  fail=$((fail + 1))
fi

echo "Tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
