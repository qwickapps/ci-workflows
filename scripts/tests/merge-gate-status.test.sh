#!/usr/bin/env bash
# scripts/tests/merge-gate-status.test.sh
#
# Unit tests for the pure decision logic embedded in
# .github/workflows/merge-gate.yml (merge-gates design S2). Each function
# below mirrors the corresponding bash logic in the workflow's `run:` block
# so it can be exercised without GitHub Actions or network access. Keep
# these in sync with the workflow by hand -- if you change one, change both.
#
# Test cases:
#   T1  — blast radius under limits                           (PASS)
#   T2  — blast radius over limits, no large-change label      (FAIL)
#   T3  — blast radius over limits, large-change label present (PASS)
#   T4  — lockfiles excluded from blast-radius file count       (PASS)
#   T5  — Kanban: t_xxxx in PR body is recognized               (PASS)
#   T6  — Closes #N in PR body is recognized                    (PASS)
#   T7  — PR body with neither is not recognized                (WARN)
#   T8  — protected path match flags qwick-guard                (FLAG)
#   T9  — protected path match flags .github/workflows/deploy   (FLAG)
#   T10 — unrelated path does not flag as protected              (PASS)
#   T11 — migrations/ path requires migration label + Rollback:  (FAIL without)
#   T12 — migrations/ path passes with label + Rollback: line    (PASS)

set -euo pipefail

PASS=0
FAIL=0

ok()   { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad()  { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { local desc="$1"; shift; if "$@"; then ok "$desc"; else bad "$desc"; fi; }

LOCKFILE_RE='(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|Cargo\.lock|go\.sum|poetry\.lock|uv\.lock)$'
PROTECTED_RE='(^|/)(hermes-plugins/qwick-guard/|aos/guard/|rules\.json$|allow\.json$|environments\.yml$|qwick-secrets-|\.github/workflows/)'
MIGRATION_RE='(^|/)(migrations/|.*\.sql$)'

# over_blast_radius FILES_STR NUM_LINES MAX_LINES MAX_FILES HAS_LARGE_LABEL
# echoes "fail" or "pass"
over_blast_radius() {
  local files="$1" lines="$2" max_lines="$3" max_files="$4" has_label="$5"
  local n_files
  n_files=$(printf '%s\n' "$files" | grep -vE "$LOCKFILE_RE" | grep -c . || true)
  if [ "$lines" -gt "$max_lines" ] || [ "$n_files" -gt "$max_files" ]; then
    [ "$has_label" = "true" ] && echo "pass" || echo "fail"
  else
    echo "pass"
  fi
}

linked_to_work() {
  local body="$1"
  if printf '%s' "$body" | grep -qE 'Kanban: *t_[0-9a-f]+'; then
    echo "true"; return
  fi
  if printf '%s' "$body" | grep -qiE 'Closes #[0-9]+'; then
    echo "true"; return
  fi
  echo "false"
}

touches_protected() {
  printf '%s' "$1" | grep -qE "$PROTECTED_RE" && echo "true" || echo "false"
}

migration_gate() {
  local files="$1" has_label="$2" has_rollback="$3"
  if printf '%s' "$files" | grep -qE "$MIGRATION_RE"; then
    if [ "$has_label" = "true" ] && [ "$has_rollback" = "true" ]; then
      echo "pass"
    else
      echo "fail"
    fi
  else
    echo "pass"
  fi
}

# T1
[ "$(over_blast_radius "$(printf 'a.ts\nb.ts')" 100 800 40 false)" = "pass" ] \
  && ok "T1 blast radius under limits passes" || bad "T1 blast radius under limits passes"

# T2
[ "$(over_blast_radius "$(printf 'a.ts\nb.ts')" 900 800 40 false)" = "fail" ] \
  && ok "T2 over limits, no label fails" || bad "T2 over limits, no label fails"

# T3
[ "$(over_blast_radius "$(printf 'a.ts\nb.ts')" 900 800 40 true)" = "pass" ] \
  && ok "T3 over limits, large-change label passes" || bad "T3 over limits, large-change label passes"

# T4: 41 files but one of them is package-lock.json -> 40 non-lock files, exactly at the limit, passes
FILES_WITH_LOCK=$(printf 'f1.ts\nf2.ts\nf3.ts\nf4.ts\nf5.ts\nf6.ts\nf7.ts\nf8.ts\nf9.ts\nf10.ts\nf11.ts\nf12.ts\nf13.ts\nf14.ts\nf15.ts\nf16.ts\nf17.ts\nf18.ts\nf19.ts\nf20.ts\nf21.ts\nf22.ts\nf23.ts\nf24.ts\nf25.ts\nf26.ts\nf27.ts\nf28.ts\nf29.ts\nf30.ts\nf31.ts\nf32.ts\nf33.ts\nf34.ts\nf35.ts\nf36.ts\nf37.ts\nf38.ts\nf39.ts\nf40.ts\npackage-lock.json')
[ "$(over_blast_radius "$FILES_WITH_LOCK" 10 800 40 false)" = "pass" ] \
  && ok "T4 lockfiles excluded from file count" || bad "T4 lockfiles excluded from file count"

# T5
[ "$(linked_to_work 'fixes a bug

Kanban: t_abc12345')" = "true" ] && ok "T5 Kanban: t_xxxx recognized" || bad "T5 Kanban: t_xxxx recognized"

# T6
[ "$(linked_to_work 'fixes a bug

Closes #123')" = "true" ] && ok "T6 Closes #N recognized" || bad "T6 Closes #N recognized"

# T7
[ "$(linked_to_work 'fixes a bug, no links')" = "false" ] && ok "T7 no link recognized as absent" || bad "T7 no link recognized as absent"

# T8
[ "$(touches_protected "$(printf 'hermes-plugins/qwick-guard/__init__.py')")" = "true" ] \
  && ok "T8 qwick-guard path flags protected" || bad "T8 qwick-guard path flags protected"

# T9
[ "$(touches_protected "$(printf '.github/workflows/deploy-app.yml')")" = "true" ] \
  && ok "T9 deploy-app.yml flags protected" || bad "T9 deploy-app.yml flags protected"

# T10
[ "$(touches_protected "$(printf 'src/widgets/button.tsx')")" = "false" ] \
  && ok "T10 unrelated path not flagged" || bad "T10 unrelated path not flagged"

# T11
[ "$(migration_gate "$(printf 'migrations/0001_init.sql')" false false)" = "fail" ] \
  && ok "T11 migration without label+rollback fails" || bad "T11 migration without label+rollback fails"

# T12
[ "$(migration_gate "$(printf 'migrations/0001_init.sql')" true true)" = "pass" ] \
  && ok "T12 migration with label+rollback passes" || bad "T12 migration with label+rollback passes"

echo ""
# Exercise the actual Actions shell block with fixture responses, not a copy
# of its predicates. No GitHub writes or runner secrets are needed.
scratch=$(mktemp -d)
trap 'rm -f "$scratch/step.sh" "$scratch/result" "$scratch/report" "$scratch/polled" "$scratch/comment-target"; rmdir "$scratch"' EXIT
repo_root=$(cd "$(dirname "$0")/../.." && pwd)
awk '/^        run: \|$/ { step=1; next } step { print substr($0, 11) }' \
  "$repo_root/.github/workflows/merge-gate.yml" > "$scratch/step.sh"
run_step() (
  gh() {
    case "$*" in
      *'/actions/runs?'*)
        printf '%s\n' '{"workflow_runs":[{"id":100,"check_suite_id":10,"workflow_id":8,"event":"pull_request","head_branch":"feature","head_repository":{"id":1}},{"id":200,"check_suite_id":20,"workflow_id":8,"event":"pull_request","head_branch":"feature","head_repository":{"id":1}},{"id":300,"check_suite_id":30,"workflow_id":9,"event":"pull_request","head_branch":"feature","head_repository":{"id":1}}]}' ;;
      *'/check-runs'*)
        printf '%s\n' '{"check_runs":[{"name":"first","status":"completed","conclusion":"success"},{"name":"status / merge-gate status","status":"in_progress","conclusion":null}]}'
        if [ "$fixture" = neutral ]; then
          printf '%s\n' '{"check_runs":[{"name":"required build","status":"completed","conclusion":"neutral"}]}'
        elif [ "$fixture" = paginated ]; then
          printf '%s\n' '{"check_runs":[{"name":"second","status":"completed","conclusion":"failure"}]}'
        elif [ "$fixture" = superseded ] || [ "$fixture" = independent ]; then
          printf '%s\n' '{"check_runs":[{"id":21,"name":"build","app":{"slug":"github-actions","id":1},"check_suite":{"id":20},"status":"completed","conclusion":"success"}]}'
          printf '%s\n' '{"check_runs":[{"id":11,"name":"build","app":{"slug":"github-actions","id":1},"check_suite":{"id":10},"status":"completed","conclusion":"failure"}]}'
          if [ "$fixture" = independent ]; then
            printf '%s\n' '{"check_runs":[{"id":31,"name":"build","app":{"slug":"github-actions","id":1},"check_suite":{"id":30},"status":"completed","conclusion":"failure"}]}'
          fi
        fi ;;
      *'/status '*)
        if [ "$fixture" = pending ] || { [ "$fixture" = transitions ] && [ ! -e "$fixture_dir/polled" ]; }; then
          printf '%s\n' '{"statuses":[{"context":"external-ci","state":"pending"}]}'
          : > "$fixture_dir/polled"
        else
          printf '%s\n' '{"statuses":[{"context":"external-ci","state":"success"}]}'
        fi ;;
      'pr view '*body*) printf '%s\n' 'Kanban: t_deadbeef'; if [ "${rollback:-false}" = true ]; then printf '%s\n' 'Rollback: revert'; fi ;;
      'pr view '*labels*large-change*) printf '%s\n' "${large_label:-false}" ;;
      'pr view '*labels*migration*)
        if [ "${labels_error:-false}" = true ]; then return 1; fi
        printf '%s\n' "${migration_label:-false}" ;;
      *'/pulls/1 '*) printf '%s\n' "${live_head:-$HEAD_SHA}" ;;
      'api -X POST '*'/issues/1/comments'*)
        if [ "${comment_error:-false}" = true ]; then return 1; fi
        printf '%s\n' "${6#body=}" > "$fixture_dir/report" ;;
      'api -X PATCH '*'/issues/comments/'*)
        printf '%s\n' "$4" > "$fixture_dir/comment-target"
        printf '%s\n' "${6#body=}" > "$fixture_dir/report" ;;
      'api -X POST '*'/statuses/'*) printf '%s\n' "$*" > "$fixture_dir/result" ;;
      *'/issues/1/comments'*)
        local comments='[]'
        case "$fixture" in
          human_marker|bot_report)
            comments='[{"id":101,"user":{"login":"alice","type":"User"},"body":"<!-- merge-gate-report -->"},{"id":102,"user":{"login":"other-app[bot]","type":"Bot"},"body":"<!-- merge-gate-report -->"}]' ;;
        esac
        if [ "$fixture" = bot_report ]; then
          comments=$(jq -c '. + [{id:103,user:{login:"github-actions[bot]",type:"Bot"},body:"<!-- merge-gate-report -->"}]' <<< "$comments")
        fi
        if [[ $* == *' --jq '* ]]; then
          jq -r "${!#}" <<< "$comments"
        else
          printf '%s\n' "$comments"
        fi ;;
      *) printf 'Unexpected gh invocation: %s\n' "$*" >&2; return 2 ;;
    esac
  }
  git() {
    case "$*" in
      *--shortstat*) case "$fixture" in metadata) printf '%s\n' '1 file changed, 801 insertions(+)' ;; lockfile) : ;; *) printf '%s\n' '1 file changed, 1 insertion(+)' ;; esac ;;
      *'--name-only -z'*)
        case "$fixture" in
          metadata) printf '%s\0' migrations/0001.sql ;;
          ordinary_workflow) printf '%s\0' .github/workflows/ordinary-ci.yml ;;
          migration_rename) printf '%s\0' migrations/001.sql archived.txt ;;
          filename_only|added_delete) printf '%s\0' docs/how-to-delete.md ;;
        esac ;;
      *--name-only*)
        case "$fixture" in
          metadata) printf '%s\n' migrations/0001.sql ;;
          ordinary_workflow) printf '%s\n' .github/workflows/ordinary-ci.yml ;;
          migration_rename) printf '%s\n' archived.txt ;;
          filename_only|added_delete) printf '%s\n' docs/how-to-delete.md ;;
        esac ;;
      *)
        case "$fixture" in
          diff_error) return 128 ;;
          filename_only|added_delete)
            printf '%s\n' 'diff --git a/docs/how-to-delete.md b/docs/how-to-delete.md' '--- /dev/null' '+++ b/docs/how-to-delete.md' '@@ -0,0 +1 @@'
            if [ "$fixture" = added_delete ]; then printf '%s\n' '+DELETE FROM accounts;'; else printf '%s\n' '+Routine prose.'; fi ;;
        esac ;;
    esac
  }
  gitleaks() { return 0; }
  command() {
    if [ "$fixture" = no_scanner ] && [ "$*" = '-v gitleaks' ]; then return 1; fi
    builtin command "$@"
  }
  sleep() { :; }
  rm -f "$scratch/polled" "$scratch/report" "$scratch/result" "$scratch/comment-target"
  fixture=$1
  fixture_dir=$scratch
  export fixture fixture_dir live_head rollback large_label migration_label comment_error labels_error
  export -f gh git gitleaks command sleep
  REPO=local/fixture PR_NUMBER=1 HEAD_SHA=${event_head:-abcdef123456} BASE_SHA=123456abcdef \
    REQUIRED_CHECKS=${required_checks-'["first","external-ci"]'} \
    RUN_URL=https://example.invalid/run MAX_LINES=800 MAX_FILES=30 TMPDIR="$scratch" \
    /bin/bash "$scratch/step.sh"
)

if run_step paginated && grep -Fq 'state=failure' "$scratch/result" && grep -Fq '1 failing check-run(s)' "$scratch/report"; then
  ok 'G1 aggregates paginated check-runs including a failure on page two'
else
  bad 'G1 aggregates paginated check-runs including a failure on page two'
fi
if run_step pending && grep -Fq 'state=failure' "$scratch/result" && grep -Fq 'timed out: 0 pending check-run(s), 1 pending status(es)' "$scratch/report"; then
  ok 'G1 is not ready while an external commit status is pending'
else
  bad 'G1 is not ready while an external commit status is pending'
fi
if run_step green && grep -Fq 'state=success' "$scratch/result" && IFS= read -r first < "$scratch/report" && [ "$first" = '<!-- merge-gate-report -->' ]; then
  ok 'report starts with the upsert marker and publishes status under native Bash/sed'
else
  bad 'report starts with the upsert marker and publishes status under native Bash/sed'
fi

if run_step transitions && grep -Fq 'state=success' "$scratch/result" && [ -e "$scratch/polled" ]; then
  ok 'G1 observes pending-to-success on the same head'
else
  bad 'G1 observes pending-to-success on the same head'
fi
if required_checks='["first","required build"]' run_step green &&
   grep -Fq 'state=failure' "$scratch/result" && grep -Fq 'required build' "$scratch/report"; then
  ok 'G1 does not pass with a successful check and an absent required check'
else
  bad 'G1 does not pass with a successful check and an absent required check'
fi
if required_checks='["required build"]' run_step neutral &&
   grep -Fq 'state=failure' "$scratch/result" && grep -Fq '1 failing check-run(s)' "$scratch/report"; then
  ok 'G1 rejects a neutral required check'
else
  bad 'G1 rejects a neutral required check'
fi
if required_checks='[]' run_step green && grep -Fq 'state=failure' "$scratch/result" &&
   grep -Fq 'required check coverage unverified' "$scratch/report"; then
  ok 'G1 does not pass when no expected checks are configured'
else
  bad 'G1 does not pass when no expected checks are configured'
fi
if run_step lockfile && grep -Fq 'state=success' "$scratch/result" && grep -Fq '0 lines / 0 files' "$scratch/report"; then
  ok 'G7 counts a lockfile-only diff as zero'
else
  bad 'G7 counts a lockfile-only diff as zero'
fi
if run_step ordinary_workflow && grep -Fq 'state=success' "$scratch/result" &&
   grep -Fq '  - .github/workflows/ordinary-ci.yml' "$scratch/report"; then
  ok 'G8 flags an ordinary workflow without failing the gate'
else
  bad 'G8 flags an ordinary workflow without failing the gate'
fi

if run_step superseded && grep -Fq 'state=success' "$scratch/result"; then
  ok 'G1 replaces an earlier failure from the same workflow on the same head'
else
  bad 'G1 replaces an earlier failure from the same workflow on the same head'
fi
if run_step independent && grep -Fq '1 failing check-run(s)' "$scratch/report"; then
  ok 'G1 retains a same-name failure from an independent workflow'
else
  bad 'G1 retains a same-name failure from an independent workflow'
fi
if run_step green && grep -Fq 'abcdef123456' "$scratch/report" &&
   live_head=abcdef123456 event_head=aaaaaaaaaaaa run_step green &&
   [ ! -e "$scratch/report" ] && grep -Fq '/statuses/aaaaaaaaaaaa' "$scratch/result"; then
  ok 'older run finishing after current head publishes only its SHA status'
else
  bad 'older run finishing after current head publishes only its SHA status'
fi

caller_handles_metadata() {
  local caller action
  for caller in .github/workflows/merge-gate-self-check.yml README.md docs/merge-gate.md; do
    for action in edited labeled unlabeled; do
      grep -Eq "types: \\[.*[ [,]${action}([] ,])" "$repo_root/$caller" || return 1
    done
  done
}
check 'self-check and caller examples trigger on metadata edits and label additions/removals' caller_handles_metadata

same_head_metadata() {
  local state=$1
  shift
  "$@" && grep -F '/statuses/abcdef123456' "$scratch/result" | grep -Fq "state=$state"
}
if rollback=false large_label=true migration_label=true same_head_metadata failure run_step metadata &&
   rollback=true large_label=true migration_label=true same_head_metadata success run_step metadata &&
   rollback=true large_label=true migration_label=false same_head_metadata failure run_step metadata &&
   rollback=true large_label=false migration_label=true same_head_metadata failure run_step metadata; then
  ok 'same head reflects rollback edits and removal of either relevant label'
else
  bad 'same head reflects rollback edits and removal of either relevant label'
fi
if rollback=true large_label=true migration_label=true same_head_metadata success run_step metadata &&
   rc=0 && { rollback=true large_label=true migration_label=false comment_error=true run_step metadata || rc=$?; } &&
   [ "$rc" -ne 0 ] && [ ! -e "$scratch/report" ] && [ -e "$scratch/result" ] &&
   grep -Fq '/statuses/abcdef123456 -f state=failure' "$scratch/result"; then
  ok 'same-head failure status is published even if comment delivery fails'
else
  bad 'same-head failure status is published even if comment delivery fails'
fi
if run_step migration_rename && grep -Fq 'state=failure' "$scratch/result" &&
   grep -Fq 'migration/destructive diff present, missing' "$scratch/report"; then
  ok 'G9 flags a migration renamed out of its original directory'
else
  bad 'G9 flags a migration renamed out of its original directory'
fi

if rollback=true large_label=true migration_label=true same_head_metadata success run_step metadata &&
   rc=0 && { error_log=$(rollback=true large_label=true labels_error=true run_step metadata 2>&1) || rc=$?; } &&
   [ "$rc" -ne 0 ] && [ ! -e "$scratch/report" ] && [ -e "$scratch/result" ] &&
   grep -Fq '/statuses/abcdef123456 -f state=pending' "$scratch/result" &&
   [[ $error_log == *'::error::Merge-gate evaluation did not complete'* ]]; then
  ok 'same-head lookup error leaves the gate pending and fails the step'
else
  bad 'same-head lookup error leaves the gate pending and fails the step'
fi

if run_step bot_report && [ -e "$scratch/comment-target" ] &&
   grep -Fxq 'repos/local/fixture/issues/comments/103' "$scratch/comment-target"; then
  ok 'report updates the Actions bot comment, skipping earlier human and other-app markers'
else
  bad 'report updates the Actions bot comment, skipping earlier human and other-app markers'
fi
if run_step human_marker && [ -e "$scratch/report" ] && [ ! -e "$scratch/comment-target" ]; then
  ok 'report creates a bot comment when only human and other-app markers exist'
else
  bad 'report creates a bot comment when only human and other-app markers exist'
fi

if rc=0 && { error_log=$(run_step diff_error 2>&1) || rc=$?; } && [ "$rc" -ne 0 ] &&
   grep -Fq 'state=pending' "$scratch/result" && [[ $error_log == *'::error::Merge-gate evaluation did not complete'* ]]; then
  ok 'G9 leaves the status pending if patch generation fails'
else
  bad 'G9 leaves the status pending if patch generation fails'
fi
if run_step filename_only && grep -Fq 'state=success' "$scratch/result" &&
   run_step added_delete && grep -Fq 'state=failure' "$scratch/result"; then
  ok 'G9 scans added hunk lines but not patch filenames'
else
  bad 'G9 scans added hunk lines but not patch filenames'
fi

if run_step no_scanner && grep -Fq 'state=failure' "$scratch/result" &&
   grep -Fq 'gitleaks unavailable on runner' "$scratch/report"; then
  ok 'G5 does not pass an otherwise green run without the scanner'
else
  bad 'G5 does not pass an otherwise green run without the scanner'
fi

echo "merge-gate-status.test.sh: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
