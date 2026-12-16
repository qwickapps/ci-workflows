#!/usr/bin/env bash
# scripts/tests/merge-gate-audit.test.sh
#
# Runs the audit workflow's actual shell step against isolated Git history
# and stubbed API responses, without creating cards or GitHub issues.

set -euo pipefail

PASS=0
FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }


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
  if [ "$mode" = jsonl ]; then
    # Stub only the blob read: a commit cannot contain its own hash in a real fixture.
    before=0000000000000000000000000000000000000000
  fi
  gh() {
    if [[ "$2" == repos/local/fixture/commits/*/status ]]; then
      printf '%s\n' "$2" >> "$seen"
      case "$mode" in
        paginated)
          for arg in "$@"; do
            if [ "$arg" = --paginate ]; then
              printf '%s\n' '{"statuses":[{"context":"another-check","state":"success"}]}'
              printf '%s\n' '{"statuses":[{"context":"merge-gate/audit","state":"success"}]}'
              return
            fi
          done
          printf '%s\n' '' ;;
        api_error) return 1 ;;
        *)
          case "$mode" in jsonl|delivery) status=failure ;; pending) status=pending ;; missing) status= ;; *) status=success ;; esac
          if [ "${3:-}" = --jq ]; then printf '%s\n' "$status"
          elif [ -z "$status" ]; then printf '%s\n' '{"statuses":[]}'
          else printf '{"statuses":[{"context":"merge-gate/audit","state":"%s"}]}\n' "$status"
          fi ;;
      esac
    else
      return 2
    fi
  }
  hermes() { return 2; }
  git() {
    if [ "$mode" = jsonl ] && [ "$*" = "show $after:.merge-gate/audit.jsonl" ]; then
      printf '{"merge_sha":"%s"}\n' "$after"

    else
      command git "$@"
    fi
  }
  export mode after
  export -f gh hermes git
  if [ "$mode" = creation ]; then
    before=0000000000000000000000000000000000000000
    jq -n --arg sha "$omitted" '{commits:[range(2048) | {id:$sha,message:("x" * 800)}]}' > "$scratch/event.json"
  else
    printf '{"commits":[{"id":"%s"}]}\n' "$after" > "$scratch/event.json"
  fi
  : > "$seen"
  : > "$GITHUB_OUTPUT"
  if [ "$mode" = api_error ]; then
    rc=0
    REPO=local/fixture RUN_URL=https://example.invalid/run BEFORE_SHA=$before AFTER_SHA=$after \
      GITHUB_EVENT_PATH="$scratch/event.json" /bin/bash "$scratch/step.sh" || rc=$?
    [ "$rc" -eq 1 ] && [ "$(wc -l < "$seen" | tr -d ' ')" -eq 2 ] &&
      grep -qx 'lookup_errors=2' "$GITHUB_OUTPUT" && grep -qx 'unaudited=0' "$GITHUB_OUTPUT"
    return $?
  fi
  if [[ "$mode" =~ ^(delivery|jsonl|pending|missing)$ ]]; then
    rc=0
    REPO=local/fixture RUN_URL=https://example.invalid/run BEFORE_SHA=$before AFTER_SHA=$after \
      GITHUB_EVENT_PATH="$scratch/event.json" /bin/bash "$scratch/step.sh" || rc=$?
    if [ "$mode" != jsonl ]; then
      [ "$rc" -eq 1 ] && [ "$(wc -l < "$seen" | tr -d ' ')" -eq 2 ] &&
        grep -qx 'unrecorded=2' "$GITHUB_OUTPUT"
    else
      [ "$rc" -eq 1 ] && grep -qx 'unrecorded=1' "$GITHUB_OUTPUT"
    fi
    return $?
  fi
  REPO=local/fixture RUN_URL=https://example.invalid/run BEFORE_SHA=$before AFTER_SHA=$after \
    GITHUB_EVENT_PATH="$scratch/event.json" /bin/bash "$scratch/step.sh" &&
    grep -Fq "/commits/$omitted/status" "$seen" &&
    grep -Fq "/commits/$after/status" "$seen" &&
    [ "$(wc -l < "$seen" | tr -d ' ')" -eq 2 ] &&
    grep -qx 'unaudited=0' "$GITHUB_OUTPUT"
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
if audit_range jsonl; then
  ok 'audit requires a successful status even if a matching blob is returned'
else
  bad 'audit requires a successful status even if a matching blob is returned'
fi
if audit_range delivery; then
  ok 'audit checks the remaining commits then fails if both destinations failed'
else
  bad 'audit checks the remaining commits then fails if both destinations failed'
fi
if audit_range pending; then
  ok 'pending audit status does not count as evidence'
else
  bad 'pending audit status does not count as evidence'
fi
if audit_range missing; then
  ok 'missing audit status does not count as evidence'
else
  bad 'missing audit status does not count as evidence'
fi
if audit_range paginated; then
  ok 'audit finds successful evidence on the second status page'
else
  bad 'audit finds successful evidence on the second status page'
fi
if audit_range api_error; then
  ok 'audit reports lookup failures without classifying commits as bypasses'
else
  bad 'audit reports lookup failures without classifying commits as bypasses'
fi
rm -rf "$db"
echo "merge-gate-audit.test.sh: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
