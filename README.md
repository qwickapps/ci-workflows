# ci-workflows

Shared CI workflow scripts for QwickApps repositories. Used as a **git submodule** to provide consistent, centralised CI tooling across all projects.

---

## Contents

```
ci-workflows/
├── .github/workflows/
│   ├── fetch-secrets.yml       # Reusable deploy secrets fetcher
│   ├── security-scan.yml       # Reusable govulncheck + Semgrep security scan
│   ├── merge-gate.yml          # Reusable merge-gate pass/fail status + PR comment
│   └── merge-gate-audit.yml    # Reusable post-merge bypass audit -> P0 Kanban card
└── scripts/
    ├── attribution-check.sh    # Detects AI co-authorship in PR commits
    └── pr-status-comment.sh    # Posts CI validation results as a PR comment
```

---

## Adding as a submodule

```bash
git submodule add https://github.com/qwickapps/ci-workflows.git .ci-workflows
git commit -m "chore: add ci-workflows submodule"
```

Update to the latest version later with:

```bash
git submodule update --remote .ci-workflows
git commit -m "chore: update ci-workflows submodule"
```

---

## Reusable Workflows

### `.github/workflows/fetch-secrets.yml`

Fetches one or more secrets from the QwickApps secrets service, masks their
values in the Actions log, and emits them as a single JSON object so caller
jobs can reference individual values with
`${{ fromJson(needs.fetch-secrets.outputs.secrets_json).KEY }}`.

#### Required secret

| Secret | Description |
|---|---|
| `DEPLOY_READ_TOKEN` | Read token for the QwickApps secrets service. Set as an org-level GitHub secret. |

#### Inputs

| Input | Required | Default | Description |
|---|---|---|---|
| `project` | yes | — | QwickApps project name (e.g. `memories`, `forge`). |
| `env` | yes | — | Target environment (e.g. `prod`, `uat`, `dev`). |
| `keys` | yes | — | JSON array of secret key names to fetch (e.g. `["TS_AUTHKEY"]`). |
| `secrets_url` | yes | — | API base URL of the secrets service. This must be explicit; `https://secrets.qwickapps.com` is a landing site, not an API. |
| `runs_on` | no | `["self-hosted","macmini"]` | Deprecated compatibility input; secret retrieval always uses the owner-approved `[self-hosted, macmini]` runner labels. |

#### Output

| Output | Description |
|---|---|
| `secrets_json` | Compact JSON object mapping each requested key to its value. |

#### Caller example

```yaml
jobs:
  fetch-secrets:
    uses: qwickapps/ci-workflows/.github/workflows/fetch-secrets.yml@main
    secrets: inherit
    with:
      project: memories
      env: prod
      keys: '["TS_AUTHKEY","SOME_OTHER_KEY"]'
      secrets_url: http://qwickapps-secrets.taile324e7.ts.net

  deploy:
    needs: [build, fetch-secrets]
    runs-on: [self-hosted, macmini]
    steps:
      - name: Write env file
        run: |
          printf '%s\n' \
            "TS_AUTHKEY=${{ fromJson(needs.fetch-secrets.outputs.secrets_json).TS_AUTHKEY }}" \
            > /tmp/app.env
```

> **Note**: `DEPLOY_READ_TOKEN` must be set as a GitHub org secret before
> callers can use this workflow. Contact ops to provision it.

---

### `.github/workflows/security-scan.yml`

Runs govulncheck and Semgrep, then opens a 72-hour SLA security issue only when there are confirmed findings:

- govulncheck alerts require parsed vulnerability findings greater than zero.
- SAST alerts require parsed Semgrep findings greater than zero at the configured severity.
- Scanner non-zero exits without parsed findings are logged as warnings and do not create security issues.

#### Caller example

```yaml
name: Security Scan

on:
  push:
    branches: [main, dev]
  pull_request:
  schedule:
    - cron: '0 6 * * 1'

permissions:
  contents: read
  issues: write

jobs:
  security-scan:
    uses: qwickapps/ci-workflows/.github/workflows/security-scan.yml@main
```

---

### `.github/workflows/merge-gate.yml` + `.github/workflows/merge-gate-audit.yml`

merge-gates design step S2 (see `docs/merge-gate.md` for the full scope note
and the S1 dependency). `merge-gate.yml` posts an advisory pass/fail status
and a per-gate PR comment at the exact head SHA. `merge-gate-audit.yml`
flags any merge commit to `main` with no merge-gate audit evidence and opens
a P0 Kanban card. **Read `docs/merge-gate.md` before adopting this** — until
design step S1 ships, the audit job will flag every merge, by design.

#### Caller example

```yaml
# .github/workflows/merge-gate.yml
name: merge-gate
on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review, edited, labeled, unlabeled]
jobs:
  status:
    permissions:
      actions: read
      contents: read
      statuses: write
      pull-requests: write
      checks: read
    uses: qwickapps/ci-workflows/.github/workflows/merge-gate.yml@main
    with:
      required_checks: '["build", "test"]' # Replace with this repo's exact check names.
```

```yaml
# .github/workflows/merge-gate-audit.yml
name: merge-gate-audit
on:
  push:
    branches: [main]
jobs:
  audit:
    permissions:
      contents: read
      statuses: read
      issues: write
    uses: qwickapps/ci-workflows/.github/workflows/merge-gate-audit.yml@main
```

## Scripts

### `scripts/blue-green-workflow-guard.sh`

Enforces ADR 56623128 for workflow changes. Any changed file matching
`.github/workflows/*deploy*.yml` or `.github/workflows/*deploy*.yaml` must
either call the canonical reusable deploy workflow:

```yaml
uses: qwickapps/ci-workflows/.github/workflows/deploy-app.yml@main
```

or include an explicit exemption with a reason:

```yaml
# blue-green-exempt: <reason>
```

This check is wired into `workflows/main-push-guard.yml` and can also be run
locally:

```bash
./scripts/blue-green-workflow-guard.sh
```

### `scripts/attribution-check.sh`

Scans every commit in a PR for AI co-authorship `Co-Authored-By` trailers.
Exits **1** if any are found, **0** if the range is clean.

#### Detected patterns

| Tool / Service | Example trailer |
|---|---|
| Claude / Anthropic | `Co-Authored-By: Claude Sonnet <noreply@anthropic.com>` |
| GitHub Copilot | `Co-Authored-By: GitHub Copilot <copilot@...>` |
| GPT / OpenAI / ChatGPT | `Co-Authored-By: GPT-4 <noreply@openai.com>` |
| Google Gemini | `Co-Authored-By: Gemini <...>` |
| OpenAI Codex | `Co-Authored-By: Codex <...>` |
| Generic AI Assistant | `Co-Authored-By: AI Assistant <...>` |

#### Usage

```bash
# Positional arguments
./scripts/attribution-check.sh <base_sha> <head_sha>

# Environment variables
BASE_SHA=abc123  HEAD_SHA=def456  ./scripts/attribution-check.sh

# With PR number for richer log output
BASE_SHA=abc123  HEAD_SHA=def456  PR_NUMBER=42  ./scripts/attribution-check.sh
```

#### GitHub Actions example

```yaml
- name: Checkout (full history)
  uses: actions/checkout@v4
  with:
    fetch-depth: 0

- name: Attribution check
  run: .ci-workflows/scripts/attribution-check.sh
  env:
    BASE_SHA: ${{ github.event.pull_request.base.sha }}
    HEAD_SHA: ${{ github.event.pull_request.head.sha }}
    PR_NUMBER: ${{ github.event.pull_request.number }}
```

---

### `scripts/pr-status-comment.sh`

Posts a formatted CI validation summary as a comment on the GitHub PR.

#### Required environment variables

| Variable | Description |
|---|---|
| `GITHUB_TOKEN` | GitHub token with `repo` (or `pull_requests: write`) scope |
| `GITHUB_REPO` | Repository in `owner/repo` format |
| `PR_NUMBER` | Pull request number |
| `CHECK_STATUS` | `pass` or `fail` |
| `CHECK_OUTPUT` | Human-readable summary text to include in the comment body |

#### Optional environment variables

| Variable | Description |
|---|---|
| `COMMENT_HEADER` | Override the default `## CI Validation Report` heading |
| `DRY_RUN` | Set to `true` to print the comment without posting |

#### Usage

```bash
export GITHUB_TOKEN="ghp_..."
export GITHUB_REPO="qwickapps/myapp"
export PR_NUMBER="42"
export CHECK_STATUS="fail"
export CHECK_OUTPUT="$(./scripts/attribution-check.sh $BASE $HEAD 2>&1)"

./scripts/pr-status-comment.sh
```

#### GitHub Actions example (combined with attribution-check)

```yaml
- name: Checkout
  uses: actions/checkout@v4
  with:
    fetch-depth: 0

- name: Run attribution check
  id: attr_check
  run: |
    set +e
    OUTPUT=$(.ci-workflows/scripts/attribution-check.sh 2>&1)
    EXIT_CODE=$?
    set -e
    echo "output<<EOF" >> "$GITHUB_OUTPUT"
    echo "$OUTPUT" >> "$GITHUB_OUTPUT"
    echo "EOF" >> "$GITHUB_OUTPUT"
    echo "status=$([ $EXIT_CODE -eq 0 ] && echo pass || echo fail)" >> "$GITHUB_OUTPUT"
    exit $EXIT_CODE
  env:
    BASE_SHA: ${{ github.event.pull_request.base.sha }}
    HEAD_SHA: ${{ github.event.pull_request.head.sha }}
    PR_NUMBER: ${{ github.event.pull_request.number }}

- name: Post PR comment
  if: always()
  run: .ci-workflows/scripts/pr-status-comment.sh
  env:
    GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
    GITHUB_REPO: ${{ github.repository }}
    PR_NUMBER: ${{ github.event.pull_request.number }}
    CHECK_STATUS: ${{ steps.attr_check.outputs.status }}
    CHECK_OUTPUT: ${{ steps.attr_check.outputs.output }}
```

---

## Contributing

1. All changes go through a PR on `main`.
2. After merging, downstream repos update via `git submodule update --remote`.

---

## Reference

- Design doc 37421058, section 4.5 - PR Pipeline architecture
- ADR doc-id 56623128 - Blue-Green (Build -> Live -> Stable) is the
  mandatory deploy contract

---

## Blue-Green Deploy Contract

Issue qwickapps/ci-workflows#7 publishes the canonical QwickApps deploy SOP.
Product repositories should remove vendored deploy pipelines and call the
central workflow from their caller workflow:

```yaml
jobs:
  deploy:
    uses: qwickapps/ci-workflows/.github/workflows/deploy-app.yml@main
    secrets: inherit
    with:
      app_name: billing
      environment: ${{ needs.resolve-env.outputs.environment }}
      dockerfile_path: Dockerfile
      package_json_path: package.json
      workspace_packages: ""
      image_ref: ""
      container_port: "3000"
      health_path: /_health
      caprover_host: ${{ needs.resolve-env.outputs.caprover_host }}
      caprover_url: ""
      public_url: ${{ needs.resolve-env.outputs.public_url }}
      smoke_test_path: ""
      smoke_test_command: ""
```

### `deploy-app.yml`

Required inputs:

| Input | Description |
|---|---|
| `app_name` | Lowercase product/app slug used for CapRover slot names. |
| `environment` | `dev`, `uat`, or `prod`. |
| `dockerfile_path` | Dockerfile path in the caller repository. |
| `package_json_path` | `package.json` path used to derive the image version tag. |
| `container_port` | Container port exposed through CapRover. |
| `health_path` | Health endpoint. Must start with `/`. |
| `caprover_host` | Hostname fallback when `caprover_url` and OCI URL secrets are absent. |
| `public_url` | Public URL for the target environment. |

Common optional inputs:

| Input | Default | Description |
|---|---:|---|
| `workspace_packages` | `schema,logging,auth,react-framework,auth-client,cms,server` | Comma-separated workspace packages to build before Docker. Use `""` for standalone repos. |
| `image_ref` | `""` | Prebuilt image ref. When set, the workflow skips its build job. |
| `caprover_url` | `""` | Explicit CapRover URL; otherwise the workflow uses the OCI CapRover URL secret for the environment. |
| `run_migrations` | `false` | Whether the traffic-light deploy runs migrations. |
| `run_e2e` | `false` | Whether the traffic-light deploy runs E2E tests. |
| `smoke_test_path` | `""` | HTTP path to check after build-slot health validation. |
| `smoke_test_command` | `""` | Shell command run after health validation with `APP_URL`, `HEALTH_PATH`, `IMAGE_REF`, `APP_NAME`, and `ENVIRONMENT` exported. |
| `critical_subsystems` | `postgres` | Comma-separated subsystem names that block deploy when unhealthy. |
| `warning_subsystems` | `""` | Comma-separated non-blocking subsystem names. |
| `prod_critical_subsystems` | `""` | Subsystems promoted from warning to critical outside `dev`. |
| `cmd` | `""` | Optional container CMD override. Use `__clear__` to remove an existing override. |

Required inherited secrets:

| Secret | Used for |
|---|---|
| `OCI_DEV_CAPROVER_URL`, `OCI_DEV_CAPROVER_PASSWORD` | Dev CapRover deploys. |
| `OCI_MAIN_CAPROVER_URL`, `OCI_MAIN_CAPROVER_PASSWORD` | UAT and prod CapRover deploys. |
| `OCI_GATEWAY_CAPROVER_URL`, `OCI_GATEWAY_CAPROVER_PASSWORD` | QwickWay route updates. |

Optional legacy secrets (ephemeral-token-first policy, ci-workflows#204):

| Secret | Used for |
|---|---|
| `GHCR_PUSH_TOKEN` | Legacy fallback for the `build`/`retag` jobs' GHCR writes, only consulted if the job's own ephemeral `github.token` can't reach the target image. |
| `GHCR_PULL_TOKEN` | Legacy fallback for GHCR pulls, and the preferred credential CapRover's shared `ghcr.io` registry entry is refreshed with (see below) -- it's long-lived and org-wide, so it stays valid on CapRover after the job that set it ends, unlike `github.token`. |

`deploy-app.yml` no longer trusts "is the secret merely set" as a proxy for
"does it still work" -- every GHCR operation probes candidate tokens
directly against `ghcr.io` (token endpoint + manifest fetch) and uses the
first one that actually succeeds, never a token that failed validation.
The runner-side jobs (`build`, `verify-provenance`, `retag`) prefer the
job's own ephemeral `github.token` and only fall back to the legacy PAT
above if `github.token` can't pull the image; `build` uses `github.token`
unconditionally, since the package it pushes to always belongs to the
calling repo. `deploy-caprover`/`deploy-stable` invert that preference:
they prefer the PAT (when it validates) because whatever token they export
overwrites CapRover's **shared** `ghcr.io` registry entry for every app on
that instance, and the PAT outlives this one job's lifetime while
`github.token` does not. Neither `GHCR_PUSH_TOKEN` nor `GHCR_PULL_TOKEN` is
required for a caller whose `github.token` already has adequate `packages`
access -- they exist purely as a fallback for callers/targets it can't
reach.

### Manual Promotion

Repository-local operator workflows can wrap the central promotion jobs:

```yaml
jobs:
  promote:
    uses: qwickapps/ci-workflows/.github/workflows/promote-to-live.yml@main
    secrets: inherit
    with:
      app_name: billing
      image_ref: ghcr.io/qwickapps/img-billing-prod:1.2.3
      environment: prod
      health_path: /_health
```

`promote-to-stable.yml` accepts the same `app_name`, `image_ref`,
`environment`, `health_path`, `image_name`, and `caprover_url` inputs, then
re-tags the promoted image as stable and deploys it to the stable slot.

---

## Topology registry: CapRover live preflight + Coolify (momo) coverage (t_fbb1ae02)

`config/service-identities.json` is the single versioned registry of
canonical hostnames (see `scripts/topology-admission.py`). Two independent
layers consume it in `deploy-app.yml`'s `deploy-caprover` job:

1. **Topology admission before mutation** -- static input-tuple check
   (`scripts/topology-admission.py`): denies a declared host/app/hostname
   combination that doesn't match the registry, before any CapRover call.
2. **Live-state topology preflight** (`scripts/topology-live-preflight.py`,
   runs immediately after #1, still before any mutation) -- reads REAL
   state: `docker service ls`/`inspect` over SSH on every CapRover host this
   runner has credentials for, Tailscale device state via the tailnet API,
   and Coolify application state via the Coolify API on momo. Fail-closed:
   an unreachable source denies the deploy, it never skips the check.
3. **Post-deploy topology conflict check + rollback**
   (`scripts/topology-rollback.py`), right after the new slot's health
   check passes: re-reads the same live state; if a conflict now exists
   that didn't exist at preflight time (a race against a concurrent
   deploy), it scales this deploy's new claimant to 0 and restores the
   previous owner's recorded replica count/image. It never renames or
   edits the registry's own canonical app identity.

### CapRover hosts covered

Both new steps pass every registered CapRover host explicitly:
`oci-gateway`, `oci-main`, and `server1-qwickforge`. This is intentional:
a claimant on a different host is the incident shape this guard prevents.
If any of those SSH reads is unreachable or cannot return Docker service
state, the deploy is denied before mutation; coverage is never silently
reduced to make a deploy pass.

### Coolify (momo) coverage

Coolify is queried as a required live claimant source by both CapRover-side
checks above: `--coolify-token` makes `topology-live-preflight.py` read every
momo application and its `TS_HOSTNAME` environment setting. Any Coolify
claimant of a registry hostname denies the CapRover deploy before mutation.

Read-only API evidence, rechecked on **2026-10-17** with the scoped momo
Coolify deploy token:

- all 32 current momo applications returned no `TS_HOSTNAME` environment
  value;
- their application-detail records had no `docker_registry_image_name`
  containing `qwickway` or `qwickapps-mcp`; and
- an organization-wide GitHub code search found no controlled Coolify deploy
  workflow/API caller other than the retired generic Coolify compatibility
  paths in this repository.

Therefore no current Coolify workload holds or is configured to claim the
only registered canonical hostname, `qwickapps-mcp`; a new Coolify deployment
cannot silently collide with it from the CapRover direction because the
CapRover preflight queries Coolify live state. Before any future Coolify app
is configured with a registry canonical hostname or a QwickWay image, its
deployment entry point must gain the same fail-closed preflight before that
configuration is applied.
