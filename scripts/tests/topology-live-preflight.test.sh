#!/usr/bin/env bash
# Tests for scripts/topology-live-preflight.py using:
#   - a fake `ssh` binary on PATH (simulates docker service ls/inspect on
#     each CapRover host)
#   - a local HTTP mock server (simulates the Tailscale + Coolify APIs)
#
# Fixture replays the real 2026-10-08 finding: a hand-made swarm service
# "qwickapps-mcp-gateway-canary-20261003" owns qwickapps-mcp live, while the
# registered srv-captain--qwickapps-mcp sits at replicas=0. A deploy of
# srv-captain--qwickapps-mcp must be DENIED until the other claimant is
# scaled to 0.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"; [[ -n "${MOCK_PID:-}" ]] && kill "$MOCK_PID" 2>/dev/null || true' EXIT

pass=0; fail=0
expect_pass() { local label="$1"; shift; if "$@" >"$TMP/out.$label.log" 2>&1; then echo "PASS $label"; pass=$((pass+1)); else echo "FAIL expected pass: $label"; cat "$TMP/out.$label.log" >&2; fail=$((fail+1)); fi; }
expect_deny() { local label="$1"; shift; if "$@" >"$TMP/out.$label.log" 2>&1; then echo "FAIL expected deny: $label"; cat "$TMP/out.$label.log" >&2; fail=$((fail+1)); else echo "PASS denied $label"; pass=$((pass+1)); fi; }

# A loaded Swarm manager can need more than the SSH connection timeout to
# serialize every service specification. Keep connection establishment tight,
# but give the bounded remote command enough time to finish.
if python3 - "$ROOT/scripts/topology-live-preflight.py" <<'PY'
import importlib.util
import subprocess
import sys
from unittest import mock

spec = importlib.util.spec_from_file_location("topology_live_preflight", sys.argv[1])
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)
with mock.patch.object(
    module.subprocess,
    "run",
    return_value=subprocess.CompletedProcess(["ssh"], 0, stdout="", stderr=""),
) as run:
    module.run_ssh("oci-main", "docker service inspect example")
call = run.call_args
assert call.kwargs["timeout"] >= 60, call.kwargs["timeout"]
assert f"ConnectTimeout={module.SSH_CONNECT_TIMEOUT_SECONDS}" in call.args[0]
PY
then
  echo "PASS SSH command budget is distinct from connect timeout"; pass=$((pass+1))
else
  echo "FAIL SSH command budget is distinct from connect timeout"; fail=$((fail+1))
fi

# Keep the workflow and script defaults pinned to the complete active CapRover
# fleet. Build the retired hostname in pieces so this test does not preserve it
# as a live-source-looking literal.
if python3 - "$ROOT" <<'PY'
from pathlib import Path
import ast
import re
import sys

root = Path(sys.argv[1])
workflow_path = root / ".github/workflows/deploy-app.yml"
script_path = root / "scripts/topology-live-preflight.py"
registry_path = root / "config/service-identities.json"
readme_path = root / "README.md"
active = ["oci-gateway", "oci-main"]
retired = "server1-" + "qwickforge"

workflow = workflow_path.read_text(encoding="utf-8")
host_lists = re.findall(r"--caprover-hosts ([a-z0-9-]+(?: [a-z0-9-]+)*) \\", workflow)
assert len(host_lists) == 2, host_lists
assert all(hosts.split() == active for hosts in host_lists), host_lists

module = ast.parse(script_path.read_text(encoding="utf-8"))
defaults = None
for node in module.body:
    if isinstance(node, ast.Assign) and any(
        isinstance(target, ast.Name) and target.id == "DEFAULT_CAPROVER_HOSTS"
        for target in node.targets
    ):
        defaults = ast.literal_eval(node.value)
        break
assert defaults == active, defaults

for source in (workflow_path, script_path, registry_path, readme_path):
    assert retired not in source.read_text(encoding="utf-8"), source
PY
then
  echo "PASS active CapRover host lists are exact"; pass=$((pass+1))
else
  echo "FAIL active CapRover host list regression"; fail=$((fail+1))
fi

# --- fake ssh: simulates `docker service ls` / `docker service inspect` ---
# Scenario is selected via $FAKE_SWARM_SCENARIO so different tests can set
# different live states without re-writing the binary.
cat > "$TMP/ssh" <<'FAKESSH'
#!/usr/bin/env bash
# args: -o ... -o ... user@host "command"
host=""
cmd=""
for a in "$@"; do
  case "$a" in
    *@*) host="${a#*@}" ;;
  esac
done
cmd="${*: -1}"

case "$FAKE_SWARM_SCENARIO" in
  conflict)
    if [[ "$host" == "oci-gateway" ]]; then
      if [[ "$cmd" == *"service ls"* ]]; then
        echo "qwickapps-mcp-gateway-canary-20261003"
        echo "srv-captain--qwickapps-mcp"
      elif [[ "$cmd" == *"service inspect"* ]]; then
        cat <<'JSON'
[
  {"Spec":{"Name":"qwickapps-mcp-gateway-canary-20261003","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:canary","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}},
  {"Spec":{"Name":"srv-captain--qwickapps-mcp","Mode":{"Replicated":{"Replicas":0}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:latest","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}}
]
JSON
      fi
    else
      [[ "$cmd" == *"service ls"* ]] && echo -n ""
    fi
    ;;
  clean)
    if [[ "$host" == "oci-gateway" ]]; then
      if [[ "$cmd" == *"service ls"* ]]; then
        echo "srv-captain--qwickapps-mcp"
      elif [[ "$cmd" == *"service inspect"* ]]; then
        cat <<'JSON'
[
  {"Spec":{"Name":"srv-captain--qwickapps-mcp","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:latest","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}}
]
JSON
      fi
    else
      [[ "$cmd" == *"service ls"* ]] && echo -n ""
    fi
    ;;
  bare_app_self)
    if [[ "$host" == "oci-gateway" ]]; then
      if [[ "$cmd" == *"service ls"* ]]; then
        echo "srv-captain--qwickapps-mcp"
      elif [[ "$cmd" == *"service inspect"* ]]; then
        cat <<'JSON'
[
  {"Spec":{"Name":"srv-captain--qwickapps-mcp","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:latest","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}}
]
JSON
      fi
    else
      [[ "$cmd" == *"service ls"* ]] && echo -n ""
    fi
    ;;
  prefixed_app_self)
    if [[ "$host" == "oci-gateway" ]]; then
      if [[ "$cmd" == *"service ls"* ]]; then
        echo "qwickapps-mcp"
      elif [[ "$cmd" == *"service inspect"* ]]; then
        cat <<'JSON'
[
  {"Spec":{"Name":"qwickapps-mcp","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:latest","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}}
]
JSON
      fi
    else
      [[ "$cmd" == *"service ls"* ]] && echo -n ""
    fi
    ;;
  name_conflict)
    if [[ "$host" == "oci-gateway" ]]; then
      if [[ "$cmd" == *"service ls"* ]]; then
        echo "qwickapps-mcp"
        echo "srv-captain--qwickapps-mcp"
      elif [[ "$cmd" == *"service inspect"* ]]; then
        cat <<'JSON'
[
  {"Spec":{"Name":"qwickapps-mcp","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/example/plain-service:latest","Env":[]}}}},
  {"Spec":{"Name":"srv-captain--qwickapps-mcp","Mode":{"Replicated":{"Replicas":0}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:latest","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}}
]
JSON
      fi
    else
      [[ "$cmd" == *"service ls"* ]] && echo -n ""
    fi
    ;;
  stage_slot)
    if [[ "$host" == "oci-gateway" ]]; then
      if [[ "$cmd" == *"service ls"* ]]; then
        echo "srv-captain--qwickapps-mcp-live"
      elif [[ "$cmd" == *"service inspect"* ]]; then
        cat <<'JSON'
[{"Spec":{"Name":"srv-captain--qwickapps-mcp-live","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:latest","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}}]
JSON
      fi
    else
      [[ "$cmd" == *"service ls"* ]] && echo -n ""
    fi
    ;;
  stage_slot_conflict)
    if [[ "$host" == "oci-gateway" ]]; then
      if [[ "$cmd" == *"service ls"* ]]; then
        echo "srv-captain--qwickapps-mcp-live"
        echo "racing-claimant"
      elif [[ "$cmd" == *"service inspect"* ]]; then
        cat <<'JSON'
[
  {"Spec":{"Name":"srv-captain--qwickapps-mcp-live","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:latest","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}},
  {"Spec":{"Name":"racing-claimant","Mode":{"Replicated":{"Replicas":1}},"TaskTemplate":{"ContainerSpec":{"Image":"ghcr.io/qwickapps/qwickway:racer","Env":["TS_HOSTNAME=qwickapps-mcp"]}}}}
]
JSON
      fi
    else
      [[ "$cmd" == *"service ls"* ]] && echo -n ""
    fi
    ;;
  unreachable)
    echo "ssh: connect to host $host port 22: Connection timed out" >&2
    exit 255
    ;;
esac
exit 0
FAKESSH
chmod +x "$TMP/ssh"

# --- mock HTTP server for Tailscale + Coolify APIs ---
cat > "$TMP/mock_server.py" <<'PYEOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

SCENARIO = sys.argv[1]

TS_DEVICES_CLEAN = {"devices": [
    {"name": "qwickapps-mcp.taile324e7.ts.net", "authorized": True, "online": True},
]}
TS_DEVICES_GHOST_ONLINE = {"devices": [
    {"name": "qwickapps-mcp.taile324e7.ts.net", "authorized": True, "online": False},
    {"name": "qwickapps-mcp-2.taile324e7.ts.net", "authorized": True, "online": True},
]}
COOLIFY_APPS_NO_CONFLICT = [{"uuid": "u1", "name": "agent-mail-clamd"}]
COOLIFY_ENVS_NO_CONFLICT = [{"key": "TS_HOSTNAME", "value": "agent-mail-clamd"}]
COOLIFY_APPS_CONFLICT = [{"uuid": "u2", "name": "rogue-momo-app"}]
COOLIFY_ENVS_CONFLICT = [{"key": "TS_HOSTNAME", "value": "qwickapps-mcp"}]


class Handler(BaseHTTPRequestHandler):
    def _send(self, body):
        payload = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        if "/tailnet/" in self.path:
            self._send(TS_DEVICES_GHOST_ONLINE if SCENARIO == "ts_ghost" else TS_DEVICES_CLEAN)
        elif self.path.endswith("/applications"):
            self._send(COOLIFY_APPS_CONFLICT if SCENARIO == "coolify_conflict" else COOLIFY_APPS_NO_CONFLICT)
        elif self.path.endswith("/envs"):
            self._send(COOLIFY_ENVS_CONFLICT if SCENARIO == "coolify_conflict" else COOLIFY_ENVS_NO_CONFLICT)
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, *a):
        pass


port = int(sys.argv[2])
HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PYEOF

start_mock() {
  local scenario="$1"
  local port="$2"
  python3 "$TMP/mock_server.py" "$scenario" "$port" &
  MOCK_PID=$!
  for _ in $(seq 1 20); do
    python3 -c "import socket; socket.create_connection(('127.0.0.1', $port), timeout=0.2).close()" 2>/dev/null && return 0
    sleep 0.1
  done
  echo "mock server failed to start" >&2; exit 1
}

PRE="$TMP/registry.json"
cat > "$PRE" <<'JSON'
{
  "version": 1,
  "change_control": "test",
  "services": [
    {"canonical_hostname": "qwickapps-mcp", "workload_owner": "mcp-platform", "repo": "qwickapps/mcp",
     "platform": "caprover", "app": "srv-captain--qwickapps-mcp", "required_host": "oci-gateway",
     "role": "load-balancer", "state": {"mode": "persistent", "volume": "/var/lib/tailscale"},
     "images": ["ghcr.io/qwickapps/qwickway"]}
  ]
}
JSON

PREFLIGHT=(python3 "$ROOT/scripts/topology-live-preflight.py" --registry "$PRE"
  --hostname qwickapps-mcp --app srv-captain--qwickapps-mcp --target-host oci-gateway
  --caprover-hosts oci-gateway oci-main --ts-api-key dummy --coolify-token dummy)
PREFLIGHT_BARE_APP=(python3 "$ROOT/scripts/topology-live-preflight.py" --registry "$PRE"
  --hostname qwickapps-mcp --app qwickapps-mcp --target-host oci-gateway
  --caprover-hosts oci-gateway oci-main --ts-api-key dummy --coolify-token dummy)

echo "== bare workflow app matches the target CapRover Docker service => admit =="
start_mock clean 18900
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=bare_app_self "${PREFLIGHT_BARE_APP[@]}" --tailscale-base-url "http://127.0.0.1:18900" --coolify-base-url "http://127.0.0.1:18900" \
  && { echo "PASS bare app self-claim admitted"; pass=$((pass+1)); } \
  || { echo "FAIL expected pass: bare app self-claim"; fail=$((fail+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== prefixed workflow app matches a bare live CapRover app => admit =="
start_mock clean 18909
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=prefixed_app_self "${PREFLIGHT[@]}" --tailscale-base-url "http://127.0.0.1:18909" --coolify-base-url "http://127.0.0.1:18909" \
  && { echo "PASS prefixed app self-claim admitted"; pass=$((pass+1)); } \
  || { echo "FAIL expected pass: prefixed app self-claim"; fail=$((fail+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== real 2026-10-08 finding: hand-made canary owns hostname live, registered app r=0 =="
start_mock clean 18901
CONFLICT_RESULT="$TMP/conflict-result.json"
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=conflict "${PREFLIGHT[@]}" --tailscale-base-url "http://127.0.0.1:18901" --coolify-base-url "http://127.0.0.1:18901" \
  --result-json-out "$CONFLICT_RESULT" \
  && { echo "FAIL expected deny: real finding replay"; fail=$((fail+1)); } \
  || { echo "PASS denied real finding replay"; pass=$((pass+1)); }
if python3 - "$CONFLICT_RESULT" <<'PY'
import json, sys
result = json.load(open(sys.argv[1], encoding="utf-8"))
assert result["status_code"] == 409
assert result["failure_type"] == "topology_conflict"
PY
then
  echo "PASS conflict structured result is 409/topology_conflict"; pass=$((pass+1))
else
  echo "FAIL conflict structured result is 409/topology_conflict"; fail=$((fail+1))
fi
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== bare workflow app does not exempt a separate live claimant => deny =="
start_mock clean 18908
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=conflict "${PREFLIGHT_BARE_APP[@]}" --tailscale-base-url "http://127.0.0.1:18908" --coolify-base-url "http://127.0.0.1:18908" \
  && { echo "FAIL expected deny: bare app separate claimant"; fail=$((fail+1)); } \
  || { echo "PASS denied bare app separate claimant"; pass=$((pass+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== clean live state: no other claimant, no ghost, no coolify conflict => admit =="
start_mock clean 18902
STATE_OUT="$TMP/pre-state.json"
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=clean "${PREFLIGHT[@]}" --tailscale-base-url "http://127.0.0.1:18902" --coolify-base-url "http://127.0.0.1:18902" \
  --pre-mutation-state-out "$STATE_OUT" \
  && { echo "PASS clean state admitted"; pass=$((pass+1)); } \
  || { echo "FAIL expected pass: clean state admitted"; fail=$((fail+1)); }
test -s "$STATE_OUT" && { echo "PASS pre-mutation snapshot written"; pass=$((pass+1)); } \
  || { echo "FAIL expected pass: pre-mutation snapshot written"; fail=$((fail+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== online Tailscale ghost (-2 suffix) => deny even with clean docker state =="
start_mock ts_ghost 18903
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=clean "${PREFLIGHT[@]}" --tailscale-base-url "http://127.0.0.1:18903" --coolify-base-url "http://127.0.0.1:18903" \
  && { echo "FAIL expected deny: online ghost"; fail=$((fail+1)); } \
  || { echo "PASS denied online ghost"; pass=$((pass+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== Coolify app on momo claims the same canonical hostname => deny =="
start_mock coolify_conflict 18904
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=clean "${PREFLIGHT[@]}" --tailscale-base-url "http://127.0.0.1:18904" --coolify-base-url "http://127.0.0.1:18904" \
  && { echo "FAIL expected deny: coolify conflict"; fail=$((fail+1)); } \
  || { echo "PASS denied coolify conflict"; pass=$((pass+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== unreachable SSH source => fail closed (deny), never skip =="
start_mock clean 18905
VERIFICATION_RESULT="$TMP/verification-result.json"
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=unreachable "${PREFLIGHT[@]}" --tailscale-base-url "http://127.0.0.1:18905" --coolify-base-url "http://127.0.0.1:18905" \
  --result-json-out "$VERIFICATION_RESULT" \
  && { echo "FAIL expected deny: ssh unreachable"; fail=$((fail+1)); } \
  || { echo "PASS denied ssh unreachable (fail-closed)"; pass=$((pass+1)); }
if python3 - "$VERIFICATION_RESULT" <<'PY'
import json, sys
result = json.load(open(sys.argv[1], encoding="utf-8"))
assert result["status_code"] == 503
assert result["failure_type"] == "verification_failure"
PY
then
  echo "PASS verification structured result is 503/verification_failure"; pass=$((pass+1))
else
  echo "FAIL verification structured result is 503/verification_failure"; fail=$((fail+1))
fi
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== missing Coolify token => fail closed (deny), never skip the 3rd source =="
start_mock clean 18906
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=clean python3 "$ROOT/scripts/topology-live-preflight.py" --registry "$PRE" \
  --hostname qwickapps-mcp --app srv-captain--qwickapps-mcp --target-host oci-gateway \
  --caprover-hosts oci-gateway oci-main --ts-api-key dummy --tailscale-base-url "http://127.0.0.1:18906" \
  --coolify-base-url "http://127.0.0.1:18906" \
  && { echo "FAIL expected deny: no coolify token"; fail=$((fail+1)); } \
  || { echo "PASS denied no coolify token (fail-closed)"; pass=$((pass+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== non-CapRover service name equals canonical hostname without TS_HOSTNAME => deny =="
start_mock clean 18907
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=name_conflict "${PREFLIGHT[@]}" --tailscale-base-url "http://127.0.0.1:18907" --coolify-base-url "http://127.0.0.1:18907" \
  && { echo "FAIL expected deny: service-name claimant"; fail=$((fail+1)); } \
  || { echo "PASS denied service-name claimant"; pass=$((pass+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== stage-derived app differs from registry app => deny before reading live state =="
start_mock clean 18908
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=clean python3 "$ROOT/scripts/topology-live-preflight.py" --registry "$PRE" \
  --hostname qwickapps-mcp --app qwickapps-mcp-live --target-host oci-gateway \
  --caprover-hosts oci-gateway oci-main --ts-api-key dummy --tailscale-base-url "http://127.0.0.1:18908" \
  --coolify-token dummy --coolify-base-url "http://127.0.0.1:18908" \
  && { echo "FAIL expected deny: registry app mismatch"; fail=$((fail+1)); } \
  || { echo "PASS denied registry app mismatch"; pass=$((pass+1)); }
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== stage slot uses a distinct registry identity but remains its own claimant =="
start_mock clean 18909
STAGE_STATE="$TMP/stage-state.json"
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=stage_slot python3 "$ROOT/scripts/topology-live-preflight.py" --registry "$PRE" \
  --hostname qwickapps-mcp --app srv-captain--qwickapps-mcp-live --registry-app srv-captain--qwickapps-mcp --target-host oci-gateway \
  --caprover-hosts oci-gateway oci-main --ts-api-key dummy --coolify-token dummy \
  --tailscale-base-url "http://127.0.0.1:18909" --coolify-base-url "http://127.0.0.1:18909" --pre-mutation-state-out "$STAGE_STATE" \
  && { echo "PASS stage slot redeploy admitted"; pass=$((pass+1)); } \
  || { echo "FAIL expected pass: stage slot redeploy admitted"; fail=$((fail+1)); }
if python3 - "$STAGE_STATE" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["previous_owner"]["name"] == "srv-captain--qwickapps-mcp-live"
PY
then
  echo "PASS stage slot snapshot preserves deployed claimant"; pass=$((pass+1))
else
  echo "FAIL stage slot snapshot preserves deployed claimant"; fail=$((fail+1))
fi
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "== post-mutation conflict preserves target slot for rollback =="
start_mock clean 18910
PATH="$TMP:$PATH" FAKE_SWARM_SCENARIO=stage_slot_conflict python3 "$ROOT/scripts/topology-live-preflight.py" --registry "$PRE" \
  --hostname qwickapps-mcp --app srv-captain--qwickapps-mcp-live --registry-app srv-captain--qwickapps-mcp --target-host oci-gateway \
  --caprover-hosts oci-gateway oci-main --ts-api-key dummy --coolify-token dummy \
  --tailscale-base-url "http://127.0.0.1:18910" --coolify-base-url "http://127.0.0.1:18910" \
  && { echo "FAIL expected deny: post-mutation competing claimant"; fail=$((fail+1)); } \
  || { echo "PASS denied post-mutation competing claimant"; pass=$((pass+1)); }
ROLLBACK_OUTPUT="$(python3 "$ROOT/scripts/topology-rollback.py" --pre-mutation-state "$STAGE_STATE" --new-claimant-host oci-gateway --new-claimant-app srv-captain--qwickapps-mcp-live --dry-run)"
if [[ "$ROLLBACK_OUTPUT" == *'"service": "srv-captain--qwickapps-mcp-live"'* ]] && [[ "$ROLLBACK_OUTPUT" != *'"service": "srv-captain--qwickapps-mcp"'* ]]; then
  echo "PASS rollback neutralizes target slot, not registry identity"; pass=$((pass+1))
else
  echo "FAIL rollback neutralizes target slot, not registry identity"; fail=$((fail+1))
fi
kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null || true

echo "Tests: $pass passed, $fail failed"
test "$fail" -eq 0
