#!/usr/bin/env bash
# Regression test for t_8978238f: main-push-guard must publish and verify
# a linux/amd64 + linux/arm64 manifest list rather than a host-only image.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WORKFLOW="$ROOT_DIR/.github/workflows/main-push-guard.yml"

python3 - "$WORKFLOW" <<'PY'
import sys

try:
    import yaml
except ImportError:
    sys.stderr.write("::error::PyYAML is required for this test\n")
    raise SystemExit(2)

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as fh:
    doc = yaml.safe_load(fh)

steps = (((doc.get("jobs") or {}).get("build-push") or {}).get("steps") or [])
errors = []

qemu_steps = [step for step in steps if step.get("uses") == "docker/setup-qemu-action@v3"]
if len(qemu_steps) != 1:
    errors.append("build-push must set up QEMU exactly once")

buildx_steps = [step for step in steps if step.get("uses") == "docker/setup-buildx-action@v3"]
if len(buildx_steps) != 1:
    errors.append("build-push must set up Docker Buildx exactly once")
else:
    config = buildx_steps[0].get("with") or {}
    if config.get("name") != "builder-${{ github.run_id }}":
        errors.append("Buildx builder name must be scoped to github.run_id")
    if config.get("cleanup") is not True:
        errors.append("Buildx setup must enable cleanup")

build_steps = [step for step in steps if step.get("name") == "Build and push multi-platform Docker image"]
if len(build_steps) != 1:
    errors.append("multi-platform build step is missing or duplicated")
else:
    script = build_steps[0].get("run") or ""
    required_fragments = (
        'docker --config "$DOCKER_CONFIG" buildx build',
        '--platform "linux/amd64,linux/arm64"',
        '--push',
        '--provenance=false',
    )
    for fragment in required_fragments:
        if fragment not in script:
            errors.append(f"multi-platform build step is missing {fragment!r}")
    if "docker build " in script or "docker push " in script:
        errors.append("multi-platform build step must not fall back to plain docker build/push")

verify_steps = [step for step in steps if step.get("name") == "Verify published image platforms"]
if len(verify_steps) != 1:
    errors.append("post-push platform verification step is missing or duplicated")
else:
    verify_index = steps.index(verify_steps[0])
    build_index = steps.index(build_steps[0]) if len(build_steps) == 1 else -1
    if verify_index <= build_index:
        errors.append("platform verification must run after the push")
    script = verify_steps[0].get("run") or ""
    required_fragments = (
        'buildx imagetools inspect',
        'linux/amd64 linux/arm64',
        'grep -qxF "$required"',
        'exit 1',
    )
    for fragment in required_fragments:
        if fragment not in script:
            errors.append(f"platform verification step is missing {fragment!r}")
    if "|| true" in script:
        errors.append("platform verification must fail closed, not suppress inspect/assertion errors")

if errors:
    for error in errors:
        sys.stderr.write(f"FAIL: {error}\n")
    raise SystemExit(1)

print("PASS: main-push-guard builds and verifies linux/amd64 + linux/arm64")
PY
