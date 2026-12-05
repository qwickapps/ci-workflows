#!/usr/bin/env bash
# scripts/tests/merge-gate-audit.test.sh
#
# Unit tests for the audit-evidence decision in
# .github/workflows/merge-gate-audit.yml (merge-gates design S2). Mirrors
# the "is this commit audited" logic: audited if either (a) a
# merge-gate/audit commit status is success, or (b) .merge-gate/audit.jsonl
# at that commit has a line with the matching merge_sha. Keep in sync with
# the workflow by hand.
#
# Test cases:
#   T1 — status success alone => audited                        (PASS)
#   T2 — status failure/pending alone => not audited             (FAIL)
#   T3 — audit.jsonl line match alone => audited                 (PASS)
#   T4 — neither present => not audited                          (FAIL, by design -- true until S1/S3 ship)
#   T5 — audit.jsonl present but for a DIFFERENT sha => not audited (FAIL)

set -euo pipefail

PASS=0
FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

# is_audited STATUS_STATE AUDIT_JSONL_CONTENT SHA
is_audited() {
  local status_state="$1" jsonl="$2" sha="$3"
  if [ "$status_state" = "success" ]; then
    echo "true"; return
  fi
  if printf '%s' "$jsonl" | grep -qF "\"merge_sha\":\"${sha}\""; then
    echo "true"; return
  fi
  echo "false"
}

[ "$(is_audited "success" "" "abc123")" = "true" ] \
  && ok "T1 status success => audited" || bad "T1 status success => audited"

[ "$(is_audited "failure" "" "abc123")" = "false" ] \
  && ok "T2 status failure => not audited" || bad "T2 status failure => not audited"

[ "$(is_audited "" '{"merge_sha":"abc123","repo":"x"}' "abc123")" = "true" ] \
  && ok "T3 audit.jsonl match => audited" || bad "T3 audit.jsonl match => audited"

[ "$(is_audited "" "" "abc123")" = "false" ] \
  && ok "T4 neither present => not audited (expected during rollout)" || bad "T4 neither present => not audited"

[ "$(is_audited "" '{"merge_sha":"deadbeef","repo":"x"}' "abc123")" = "false" ] \
  && ok "T5 audit.jsonl for a different sha => not audited" || bad "T5 audit.jsonl for a different sha => not audited"

echo ""
# Exercise the actual audit step using real Git history, with API writes stubbed.
scratch=$(mktemp -d)
trap 'rm -f "$scratch/step.sh" "$scratch/output" "$scratch/seen" "$scratch/event.json"; rmdir "$scratch"' EXIT
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
awk '/^        run: \|$/ { step=1; next } step { print substr($0, 11) }' \
  "$repo_root/.github/workflows/merge-gate-audit.yml" > "$scratch/step.sh"
# Build three commits in an isolated object store without touching the repo.
db=$(mktemp -d "$scratch/objects.XXXXXX")
audit_range() (
  mode=$1
  export GIT_DIR="$db" GITHUB_OUTPUT="$scratch/output" seen="$scratch/seen"
  git init -q --bare
  export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
  export GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
  tree=$(git mktree </dev/null)
  before=$(git commit-tree "$tree" -m base)
  omitted=$(git commit-tree "$tree" -p "$before" -m omitted)
  after=$(git commit-tree "$tree" -p "$omitted" -m included)
  gh() {
    if [[ "$2" == repos/local/fixture/commits/*/status ]]; then
      printf '%s\n' "$2" >> "$seen"
      printf '%s\n' success
    else
      return 2
    fi
  }
  hermes() { return 2; }
  export -f gh hermes
  if [ "$mode" = creation ]; then
    before=0000000000000000000000000000000000000000
    jq -n --arg sha "$omitted" '{commits:[range(2048) | {id:$sha,message:("x" * 800)}]}' > "$scratch/event.json"
  else
    printf '{"commits":[{"id":"%s"}]}\n' "$after" > "$scratch/event.json"
  fi
  : > "$seen"
  REPO=local/fixture RUN_URL=https://example.invalid/run BEFORE_SHA=$before AFTER_SHA=$after \
    GITHUB_EVENT_PATH="$scratch/event.json" /bin/bash "$scratch/step.sh" &&
    grep -Fq "/commits/$omitted/status" "$seen" &&
    grep -Fq "/commits/$after/status" "$seen" &&
    [ "$(wc -l < "$seen" | tr -d ' ')" -eq 2 ]
)
if audit_range ordinary; then
  ok 'audit evaluates commits omitted from a nonempty push payload'
else
  bad 'audit evaluates commits omitted from a nonempty push payload'
fi
if audit_range creation && ! grep -q 'toJson(github.event.commits)' "$repo_root/.github/workflows/merge-gate-audit.yml"; then
  ok 'ref creation reads large event data from disk, deduplicates, and adds the tip without a bulk env value'
else
  bad 'ref creation reads large event data from disk, deduplicates, and adds the tip without a bulk env value'
fi
rm -rf "$db"
echo "merge-gate-audit.test.sh: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
