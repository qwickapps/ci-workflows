#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/resolve-ts-env-vars.sh
source "$SCRIPT_DIR/lib/resolve-ts-env-vars.sh"
# shellcheck source=lib/ghcr-token-select.sh
source "$SCRIPT_DIR/lib/ghcr-token-select.sh"

# Setup QwickWay Route Script
# Provisions a QwickWay gateway app on a CapRover instance (route.qwickforge.com).
# QwickWay is a reverse proxy that routes traffic from one CapRover server to apps
# on other CapRover servers via external URLs.
#
# Architecture:
#   route.qwickforge.com  - QwickWay gateway apps (public-facing)
#   app.qwickforge.com    - Prod/UAT apps (OCI_MAIN)
#
# The gateway uses external URLs for TARGET_APP because the servers are on
# separate Docker swarms and cannot communicate via internal hostnames.
#
# Usage:
#   ./setup-qwickway-route.sh \
#     --gateway-app-name <name> \
#     --target-app-url <url> \
#     --route-caprover-url <url> \
#     --route-caprover-password <password> \
#     --github-token <token> \
#     [--domain <custom-domain>] \
#     [--health-check-path <path>] \
#     [--default-health-check-path <path>] \
#     [--stable-app-url <url>] \
#     [--github-owner <owner>] \
#     [--ts-authkey <key>] \
#     [--ts-hostname <hostname>] \
#     [--ts-tags <tags>] \
#     [--ts-api-key <api-key>] \
#     [--ts-ephemeral-authkey <key>]
#
# --ts-ephemeral-authkey (brain#34): pass an EPHEMERAL, reusable Tailscale
# authkey to give this app a self-cleaning Tailscale identity. Use this
# instead of (or alongside) --ts-authkey for any gateway/LB app whose
# container restarts on every provisioning run (this script's own
# appDefinitions/update call restarts the container unconditionally) --
# without it, each restart mints a new, non-ephemeral device under the same
# hostname that Tailscale never garbage-collects, and duplicate-hostname
# devices accumulate run over run.
#
# Tailscale vars (TS_AUTHKEY, TS_EPHEMERAL_AUTHKEY, TS_HOSTNAME, TS_TAGS) already
# present in the CapRover app definition are preserved unless explicitly overridden
# by the corresponding --ts-* flags. This ensures that deploys which do not pass
# Tailscale parameters do not wipe the vars and knock the app off the Tailscale
# network. (Fixes qwickapps/ci-workflows#22.)

# Retry wrapper for CapRover API calls
# Usage: caprover_api_call <description> <curl_command...>
#
# Retries on two distinct classes of transient response:
#   - "busy" (CapRover already has an operation in progress for this app)
#   - status 1112 ("authentication failed") -- CapRover's DockerRegistryHelper
#     reports a transient `docker daemon -> ghcr.io` network timeout under the
#     SAME status code as a genuine bad credential (observed live: fm run
#     36567567640, oci-gateway captain log showed `Get "https://ghcr.io/v2/":
#     context deadline exceeded` for a registries/update call that CapRover
#     surfaced to the caller as 1112). Retrying 1112 here does not mask a real
#     auth failure: a real bad credential also returns 1112 every time, so it
#     still fails after max_retries -- callers must additionally probe the
#     credential directly against ghcr.io (see ghcr_probe_auth_only in
#     lib/ghcr-token-select.sh) before reporting the failure as an auth
#     problem specifically. On exhaustion, the last response is still printed
#     to stdout (not just stderr) so callers can inspect its status/description.
caprover_api_call() {
  local description="$1"
  shift
  # Overridable via env for tests (mirrors scripts/lib/caprover-api.sh's
  # CAPROVER_API_MAX_RETRIES/CAPROVER_API_INITIAL_RETRY_DELAY convention) so a
  # retry-exhaustion test doesn't have to sleep through the real backoff.
  local max_retries="${CAPROVER_API_MAX_RETRIES:-5}"
  local retry_delay="${CAPROVER_API_INITIAL_RETRY_DELAY:-10}"
  local attempt=1

  while [ $attempt -le $max_retries ]; do
    echo "  Attempt $attempt/$max_retries: $description" >&2

    # Execute curl command and capture response
    local response
    response=$("$@")

    local retry_reason=""
    if echo "$response" | grep -iq "another operation.*in progress\|operation.*still in progress\|please wait"; then
      retry_reason="busy"
    elif echo "$response" | jq -e '(.status // empty) == 1112' >/dev/null 2>&1; then
      retry_reason="1112"
    fi

    if [ -n "$retry_reason" ]; then
      if [ $attempt -lt $max_retries ]; then
        if [ "$retry_reason" = "busy" ]; then
          echo "  CapRover is busy with another operation" >&2
        else
          echo "  CapRover returned status 1112 (authentication failed) -- this can be a transient upstream registry timeout misreported as an auth failure; retrying" >&2
        fi
        echo "  Waiting ${retry_delay}s before retry..." >&2
        sleep $retry_delay

        # Exponential backoff: double the delay for next retry (max 60s)
        retry_delay=$((retry_delay * 2))
        if [ $retry_delay -gt 60 ]; then
          retry_delay=60
        fi

        attempt=$((attempt + 1))
        continue
      else
        if [ "$retry_reason" = "busy" ]; then
          echo "  CapRover still busy after $max_retries attempts" >&2
        else
          echo "  CapRover still returning 1112 after $max_retries attempts" >&2
        fi
        echo "  Response: $response" >&2
        echo "$response"
        return 1
      fi
    fi

    # Success - return response (to stdout only)
    echo "$response"
    return 0
  done

  # Should never reach here, but just in case
  return 1
}

# Delete all Tailscale devices whose hostname is the canonical gateway hostname
# or its numeric suffix variant. QwickWay gateway apps use ephemeral Tailscale
# identities and CapRover app-definition updates restart containers; when those
# restarts happen faster than Tailscale expires the old ephemeral node, MagicDNS
# can strand the canonical name on a dead node and move the live gateway to -1.
# Reaping the whole hostname family immediately before the intentional restart
# makes the next registration reclaim the canonical name instead of accumulating
# qwickapps-foo, qwickapps-foo-1, qwickapps-foo-2, ...
tailscale_reap_hostname_family() {
  local api_key="$1"
  local hostname="$2"
  local tailnet="${3:--}"

  if [ -z "$api_key" ] || [ -z "$hostname" ] || [ "$api_key" = "-" ]; then
    return 0
  fi

  echo "  Reaping Tailscale hostname family for ${hostname} before restart"
  local devices_json
  devices_json=$(curl -sS -H "Authorization: Bearer ${api_key}" \
    "https://api.tailscale.com/api/v2/tailnet/${tailnet}/devices?fields=all" 2>/dev/null || true)
  if ! echo "$devices_json" | jq -e '.devices' >/dev/null 2>&1; then
    echo "  Warning: Tailscale API did not return devices; skipping hostname reap"
    return 0
  fi

  local ids
  ids=$(echo "$devices_json" | jq -r --arg h_raw "$hostname" '
    ($h_raw | ascii_downcase) as $h
    | .devices[]?
    | select(
        (((.hostname // "") | ascii_downcase) == $h) or
        (((.hostname // "") | ascii_downcase) | test("^" + $h + "-[0-9]+$")) or
        (((.name // "") | ascii_downcase) | test("^" + $h + "(-[0-9]+)?\\."))
      )
    | .id
  ')

  local deleted=0
  local dev_id
  while IFS= read -r dev_id; do
    [ -z "$dev_id" ] && continue
    if curl -sf -X DELETE -H "Authorization: Bearer ${api_key}" \
      "https://api.tailscale.com/api/v2/device/${dev_id}" >/dev/null 2>&1; then
      echo "  Deleted stale Tailscale device ${dev_id}"
      deleted=$((deleted + 1))
    else
      echo "  Warning: failed to delete Tailscale device ${dev_id}"
    fi
  done <<< "$ids"

  if [ "$deleted" -gt 0 ]; then
    echo "  Waiting 10s for ${deleted} Tailscale deletion(s) to propagate"
    sleep 10
  else
    echo "  No existing Tailscale devices matched ${hostname}"
  fi
}

# Parse arguments
GATEWAY_APP_NAME=""
TARGET_APP_URL=""
ROUTE_CAPROVER_URL=""
ROUTE_CAPROVER_PASSWORD=""
DOMAIN=""
# Empty = keep what the gateway already has. The default applies only when it has none.
HEALTH_CHECK_PATH=""
DEFAULT_HEALTH_CHECK_PATH="/health"
STABLE_APP_URL=""
GITHUB_TOKEN=""
GITHUB_OWNER="qwickapps"
TS_AUTHKEY=""
TS_HOSTNAME=""
TS_TAGS=""
TS_API_KEY=""
TS_EPHEMERAL_AUTHKEY=""
# Single source of truth for the GHCR registry username (ci-workflows: username
# hygiene). Used for both the update and insert registry payloads below, and
# for the ghcr_probe_auth_only call that validates this exact credential pair
# on a registry-refresh failure -- the validated pair must equal the stored
# pair. Callers may override with --registry-user; ghcr.io accepts a classic
# PAT under any username, so x-access-token is just the conventional default.
REGISTRY_USER="x-access-token"

while [[ $# -gt 0 ]]; do
  case $1 in
    --gateway-app-name)
      GATEWAY_APP_NAME="$2"
      shift 2
      ;;
    --target-app-url)
      TARGET_APP_URL="$2"
      shift 2
      ;;
    --route-caprover-url)
      ROUTE_CAPROVER_URL="$2"
      shift 2
      ;;
    --route-caprover-password)
      ROUTE_CAPROVER_PASSWORD="$2"
      shift 2
      ;;
    --domain)
      DOMAIN="$2"
      shift 2
      ;;
    --health-check-path)
      HEALTH_CHECK_PATH="$2"
      shift 2
      ;;
    --default-health-check-path)
      DEFAULT_HEALTH_CHECK_PATH="$2"
      shift 2
      ;;
    --stable-app-url)
      STABLE_APP_URL="$2"
      shift 2
      ;;
    --github-token)
      GITHUB_TOKEN="$2"
      shift 2
      ;;
    --github-owner)
      GITHUB_OWNER="$2"
      shift 2
      ;;
    --ts-authkey)
      TS_AUTHKEY="$2"
      shift 2
      ;;
    --ts-hostname)
      TS_HOSTNAME="$2"
      shift 2
      ;;
    --ts-tags)
      TS_TAGS="$2"
      shift 2
      ;;
    --ts-api-key)
      TS_API_KEY="$2"
      shift 2
      ;;
    --ts-ephemeral-authkey)
      TS_EPHEMERAL_AUTHKEY="$2"
      shift 2
      ;;
    --registry-user)
      REGISTRY_USER="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1"
      exit 1
      ;;
  esac
done

# Validate required arguments
if [ -z "$GATEWAY_APP_NAME" ] || [ -z "$TARGET_APP_URL" ] || [ -z "$ROUTE_CAPROVER_URL" ] || [ -z "$ROUTE_CAPROVER_PASSWORD" ] || [ -z "$GITHUB_TOKEN" ]; then
  echo "Error: Missing required arguments"
  echo "Usage: $0 --gateway-app-name <name> --target-app-url <url> --route-caprover-url <url> --route-caprover-password <password> --github-token <token>"
  exit 1
fi

QWICKWAY_IMAGE="ghcr.io/$GITHUB_OWNER/qwickway:latest"

echo "========================================="
echo "Setup QwickWay Route"
echo "========================================="
echo "Gateway App: $GATEWAY_APP_NAME"
echo "Target URL:  $TARGET_APP_URL"
echo "Route CapRover: $ROUTE_CAPROVER_URL"
echo "Image: $QWICKWAY_IMAGE"
echo "Health Check Path: ${HEALTH_CHECK_PATH:-<keep existing, else $DEFAULT_HEALTH_CHECK_PATH>}"
if [ -n "$STABLE_APP_URL" ]; then
  echo "Stable fallback URL: $STABLE_APP_URL"
fi
if [ -n "$DOMAIN" ]; then
  echo "Domain: $DOMAIN"
fi
echo "========================================="

# Step 1: Authenticate with route CapRover instance
echo ""
echo "Authenticating with route CapRover..."
set +e
LOGIN_RESPONSE=$(curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/login" \
  -H "Content-Type: application/json" \
  -d "$(jq -n --arg pw "$ROUTE_CAPROVER_PASSWORD" '{password: $pw}')")
CURL_EXIT=$?
set -e

if [ $CURL_EXIT -ne 0 ]; then
  echo "Error: curl failed (exit $CURL_EXIT). Route CapRover may be unreachable (URL: $ROUTE_CAPROVER_URL)"
  exit 1
fi

if [ -z "$LOGIN_RESPONSE" ] || ! echo "$LOGIN_RESPONSE" | jq -e . >/dev/null 2>&1; then
  echo "Error: Route CapRover returned non-JSON response (URL: $ROUTE_CAPROVER_URL)"
  exit 1
fi

LOGIN_STATUS=$(echo "$LOGIN_RESPONSE" | jq -r '.status')
if [ "$LOGIN_STATUS" != "100" ]; then
  echo "Error: Authentication failed with route CapRover (status: $LOGIN_STATUS)"
  exit 1
fi

TOKEN=$(echo "$LOGIN_RESPONSE" | jq -r '.data.token')
if [ -z "$TOKEN" ] || [ "$TOKEN" = "null" ]; then
  echo "  Error: Failed to extract auth token from route CapRover"
  exit 1
fi

echo "  Authenticated"

# Step 2: Register gateway app (idempotent - handles already exists)
echo ""
echo "Registering gateway app..."
CREATE_RESPONSE=$(curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/apps/appDefinitions/register" \
  -H "Content-Type: application/json" \
  -H "x-captain-auth: $TOKEN" \
  -d "$(jq -n --arg name "$GATEWAY_APP_NAME" '{appName: $name, hasPersistentData: false}')")

if ! echo "$CREATE_RESPONSE" | jq -e . >/dev/null 2>&1; then
  echo "  Error: Invalid JSON response from CapRover:"
  echo "$CREATE_RESPONSE"
  exit 1
fi

CREATE_STATUS=$(echo "$CREATE_RESPONSE" | jq -r '.status')
APP_ALREADY_EXISTS=false

if [ "$CREATE_STATUS" = "100" ]; then
  echo "  App registered"
  APP_ALREADY_EXISTS=false
elif [ "$CREATE_STATUS" = "1901" ]; then
  echo "  App already exists"
  APP_ALREADY_EXISTS=true
else
  DESC=$(echo "$CREATE_RESPONSE" | jq -r '.description')
  if echo "$DESC" | grep -q "already exists"; then
    echo "  App already exists"
    APP_ALREADY_EXISTS=true
  else
    echo "  Warning: Unexpected response: $DESC"
    APP_ALREADY_EXISTS=false
  fi
fi

# Step 3: Read-then-write: fetch current app definition, merge settings
echo ""
echo "Fetching current app definition..."
ALL_DEFS=$(curl -s -k -X GET "$ROUTE_CAPROVER_URL/api/v2/user/apps/appDefinitions" \
  -H "x-captain-auth: $TOKEN")

CURRENT_DEF=$(echo "$ALL_DEFS" | jq --arg name "$GATEWAY_APP_NAME" '.data.appDefinitions[] | select(.appName == $name)')

if [ -z "$CURRENT_DEF" ] || [ "$CURRENT_DEF" = "null" ]; then
  echo "  Error: Could not fetch app definition for $GATEWAY_APP_NAME"
  exit 1
fi

echo "  Fetched app definition"

# Step 4: Ensure SSL is enabled at the route CapRover level.
# forceSsl cannot be enabled unless at least one SSL-enabled domain exists.
echo ""
echo "Ensuring route SSL is enabled..."
SSL_EMAIL="${SSL_EMAIL:-admin@example.com}"
SSL_ENABLE_RESPONSE=$(curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/system/enablessl" \
  -H "Content-Type: application/json" \
  -H "x-captain-auth: $TOKEN" \
  -d "$(jq -n --arg email "$SSL_EMAIL" '{emailAddress: $email}')")

if ! echo "$SSL_ENABLE_RESPONSE" | jq -e . >/dev/null 2>&1; then
  echo "  Error: Invalid JSON response when enabling SSL:"
  echo "  $SSL_ENABLE_RESPONSE"
  exit 1
fi

SSL_ENABLE_STATUS=$(echo "$SSL_ENABLE_RESPONSE" | jq -r '.status')
SSL_ENABLE_DESC=$(echo "$SSL_ENABLE_RESPONSE" | jq -r '.description // ""')
if [ "$SSL_ENABLE_STATUS" = "100" ]; then
  echo "  Route SSL enabled"
elif echo "$SSL_ENABLE_DESC" | grep -iq "already\|enabled\|exists"; then
  echo "  Route SSL already enabled"
else
  echo "  Error: Failed to enable route SSL: $SSL_ENABLE_DESC (status: $SSL_ENABLE_STATUS)"
  exit 1
fi

# Step 5: Refresh GHCR registry credentials on the route CapRover instance.
#
# Moved to run BEFORE the app-definition update that writes TARGET_APP
# (formerly Step 5b, now Step 8): a registry-refresh failure must leave the
# route untouched instead of mutating production first and only then
# reporting red (live incident: fm run 36567567640 flipped qwickfm-api's
# TARGET_APP to the blue slot the run deployed even though the run itself
# failed at this step).
#
# Why this is non-trivial: CapRover refuses to delete a registry entry that is
# currently set as the default push registry (returns status 1110 "Cannot
# remove the default push. First change the default push.") If we naively
# delete-then-insert, the delete silently fails, then insert appends a NEW
# entry on top of the stale one, leaving multiple ghcr.io entries with
# diverging credentials. The subsequent image-deploy call ends up using the
# stale default-push credentials and CapRover responds HTTP 500. (See
# qwickapps/slack#8.)
#
# Strategy:
#   1. Fetch the current default push registry id.
#   2. If a ghcr.io entry IS the default push, update it in place (no delete).
#   3. Delete any other ghcr.io entries.
#   4. If no ghcr.io entry is the default push, delete the non-default ghcr.io
#      entries, then insert a fresh one.
echo ""
echo "Refreshing GHCR registry credentials..."

REGISTRIES_RESPONSE=$(curl -s -k -X GET "$ROUTE_CAPROVER_URL/api/v2/user/registries" \
  -H "x-captain-auth: $TOKEN")

if ! echo "$REGISTRIES_RESPONSE" | jq -e . >/dev/null 2>&1; then
  echo "  Error: CapRover returned invalid JSON when listing registries"
  echo "  Response: $REGISTRIES_RESPONSE"
  exit 1
fi

DEFAULT_PUSH_ID=$(echo "$REGISTRIES_RESPONSE" | jq -r '.data.defaultPushRegistryId // ""')
GHCR_IDS=$(echo "$REGISTRIES_RESPONSE" | jq -r '.data.registries[] | select(.registryDomain == "ghcr.io") | .id' 2>/dev/null || true)

# Determine which ghcr.io entry (if any) is the default push registry.
PROTECTED_ID=""
if [ -n "$DEFAULT_PUSH_ID" ] && [ -n "$GHCR_IDS" ]; then
  while IFS= read -r registry_id; do
    [ -z "$registry_id" ] && continue
    if [ "$registry_id" = "$DEFAULT_PUSH_ID" ]; then
      PROTECTED_ID="$registry_id"
      break
    fi
  done <<< "$GHCR_IDS"
fi

# build_registry_id_payload <id> <key>
# CapRover registry IDs may be numeric or UUID strings. Emit JSON with the id
# typed correctly (number vs string) under the requested key.
build_registry_id_payload() {
  local id="$1"
  local key="$2"
  if echo "$id" | grep -qE '^[0-9]+$'; then
    jq -n --arg key "$key" --argjson id "$id" '{($key): $id}'
  else
    jq -n --arg key "$key" --arg id "$id" '{($key): $id}'
  fi
}

# Delete non-protected ghcr.io entries.
if [ -n "$GHCR_IDS" ]; then
  while IFS= read -r registry_id; do
    [ -z "$registry_id" ] && continue
    if [ "$registry_id" = "$PROTECTED_ID" ]; then
      continue
    fi
    DELETE_PAYLOAD=$(build_registry_id_payload "$registry_id" "registryId")
    DELETE_RESP=$(curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/registries/delete" \
      -H "Content-Type: application/json" \
      -H "x-captain-auth: $TOKEN" \
      -d "$DELETE_PAYLOAD")
    DELETE_ST=$(echo "$DELETE_RESP" | jq -r '.status' 2>/dev/null || echo "unknown")
    if [ "$DELETE_ST" = "100" ]; then
      echo "  Removed stale ghcr.io entry $registry_id"
    else
      DELETE_DESC=$(echo "$DELETE_RESP" | jq -r '.description // ""' 2>/dev/null || echo "")
      echo "  Warning: Failed to delete registry entry $registry_id (status: $DELETE_ST: $DELETE_DESC)"
    fi
  done <<< "$GHCR_IDS"
fi

if [ -n "$PROTECTED_ID" ]; then
  # Update the default-push ghcr.io entry in place so credentials stay fresh
  # without churning the default-push assignment.
  echo "  Updating default-push ghcr.io entry $PROTECTED_ID with fresh credentials"
  UPDATE_REGISTRY_PAYLOAD=$(jq -n \
    --arg id "$PROTECTED_ID" \
    --arg user "$REGISTRY_USER" \
    --arg pass "$GITHUB_TOKEN" \
    --arg domain "ghcr.io" \
    '{id: $id, registryUser: $user, registryPassword: $pass, registryDomain: $domain, registryImagePrefix: ""}')

  # caprover_api_call returns non-zero once it exhausts retries; run it with
  # errexit suspended so a persistent failure falls through to the
  # status/probe handling below instead of killing the script mid-retry
  # (set -e would otherwise abort on the failing command substitution here).
  set +e
  REGISTRY_RESPONSE=$(caprover_api_call "Update GHCR registry (default push)" \
    curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/registries/update" \
    -H "Content-Type: application/json" \
    -H "x-captain-auth: $TOKEN" \
    -d "$UPDATE_REGISTRY_PAYLOAD")
  set -e
else
  # No default-push ghcr.io entry — insert a fresh one.
  echo "  Inserting fresh ghcr.io credentials"
  INSERT_PAYLOAD=$(jq -n \
    --arg user "$REGISTRY_USER" \
    --arg pass "$GITHUB_TOKEN" \
    --arg domain "ghcr.io" \
    '{registryUser: $user, registryPassword: $pass, registryDomain: $domain, registryImagePrefix: ""}')

  set +e
  REGISTRY_RESPONSE=$(caprover_api_call "Insert GHCR registry" \
    curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/registries/insert" \
    -H "Content-Type: application/json" \
    -H "x-captain-auth: $TOKEN" \
    -d "$INSERT_PAYLOAD")
  set -e
fi

if ! echo "$REGISTRY_RESPONSE" | jq -e . >/dev/null 2>&1; then
  echo "  Error: CapRover returned invalid JSON when refreshing credentials"
  echo "  Response: $REGISTRY_RESPONSE"
  exit 1
fi

REGISTRY_STATUS=$(echo "$REGISTRY_RESPONSE" | jq -r '.status')
if [ "$REGISTRY_STATUS" != "100" ]; then
  REGISTRY_DESC=$(echo "$REGISTRY_RESPONSE" | jq -r '.description // "Unknown error"')
  echo "  Error: Failed to refresh registry credentials: $REGISTRY_DESC (status: $REGISTRY_STATUS)"
  # CapRover status 1112 is "authentication failed", but its
  # DockerRegistryHelper reports a transient docker-daemon-to-ghcr.io network
  # timeout under the SAME code (live incident: fm run 36567567640). Probe
  # the exact same credential pair directly against ghcr.io's token endpoint
  # (never logging the token value) so the failure is reported accurately
  # instead of always being blamed on the credential.
  if [ "$REGISTRY_STATUS" = "1112" ]; then
    echo "  Probing ghcr.io directly with the same credential pair (actor: $REGISTRY_USER)..."
    if ghcr_probe_auth_only "$REGISTRY_USER" "$GITHUB_TOKEN" "$GITHUB_OWNER"; then
      echo "  Error: registry reachability from CapRover host -- the same credential pair authenticates directly against ghcr.io, so this is NOT an auth failure. CapRover's oci-gateway host could not reach ghcr.io in time (a transient network/DNS issue on that host, not a bad token)."
    else
      echo "  Error: the credential pair also failed a direct ghcr.io auth probe -- this does look like a genuine authentication failure, not a reachability timeout."
    fi
  fi
  exit 1
fi

echo "  Registry credentials updated"

# Step 6: Deploy ghcr.io/qwickapps/qwickway:latest from GHCR (skip if already deployed)
echo ""
echo "Checking if QwickWay is already deployed..."

# Check if the app already has a deployed version (deployedVersion > 0 means something is running)
DEPLOYED_VERSION=$(echo "$CURRENT_DEF" | jq -r '.deployedVersion // 0')
INSTANCE_COUNT_CURRENT=$(echo "$CURRENT_DEF" | jq -r '.instanceCount // 0')

# Whatever image is already recorded (often a pinned digest) must survive: never
# replace it with :latest, even when the app is scaled to 0.
CURRENT_IMAGE=$(echo "$CURRENT_DEF" | jq -r '. as $d | [.versions[]? | select(.version == ($d.deployedVersion // 0)) | .deployedImageName // empty][0] // empty')

if [ "$DEPLOYED_VERSION" -gt 0 ] || [ -n "$CURRENT_IMAGE" ]; then
  echo "  QwickWay already deployed (version $DEPLOYED_VERSION, instances: $INSTANCE_COUNT_CURRENT)"
  echo "  Skipping redeploy"
else
  echo "  No existing deployment found. Deploying QwickWay image..."

  CAPTAIN_DEFINITION_JSON=$(jq -n \
    --arg imageName "$QWICKWAY_IMAGE" \
    '{schemaVersion: 2, imageName: $imageName}')

  DEPLOY_PAYLOAD=$(jq -n \
    --argjson captainDef "$CAPTAIN_DEFINITION_JSON" \
    '{captainDefinitionContent: ($captainDef | tostring)}')

  # CapRover deploy can take longer than nginx's proxy_read_timeout (120s),
  # causing a 504 Gateway Timeout even though the deploy continues in the
  # background and succeeds. Use --max-time 300 to avoid curl hanging
  # indefinitely, and treat non-JSON responses as "deploy triggered".
  DEPLOY_RESPONSE=$(caprover_api_call "Deploy QwickWay image" \
    curl -s -k --max-time 300 -X POST "$ROUTE_CAPROVER_URL/api/v2/user/apps/appData/$GATEWAY_APP_NAME" \
    -H "Content-Type: application/json" \
    -H "x-captain-auth: $TOKEN" \
    -d "$DEPLOY_PAYLOAD") || true

  if ! echo "$DEPLOY_RESPONSE" | jq -e . >/dev/null 2>&1; then
    # Non-JSON response is either a 504 Gateway Timeout (deploy continues async)
    # or a 500 Internal Server Error (real failure, e.g. stale registry entries).
    if echo "$DEPLOY_RESPONSE" | grep -qi "500\|internal server error"; then
      echo "  Error: CapRover returned HTTP 500 Internal Server Error"
      echo "  This is commonly caused by stale GHCR registry entries in CapRover."
      echo "  Check CapRover's registry settings and remove stale ghcr.io entries."
      echo "  Response (first 10 lines):"
      echo "$DEPLOY_RESPONSE" | head -10
      exit 1
    fi
    echo "  Warning: CapRover returned a non-JSON response (likely 504 timeout)"
    echo "  Response (first 5 lines):"
    echo "$DEPLOY_RESPONSE" | head -5
    echo ""
    echo "  The deploy request was sent. CapRover processes deploys"
    echo "  asynchronously, so the deployment likely continues in the"
    echo "  background. The health check step will verify actual status."
  else
    DEPLOY_STATUS=$(echo "$DEPLOY_RESPONSE" | jq -r '.status')

    if [ "$DEPLOY_STATUS" != "100" ] && [ "$DEPLOY_STATUS" != "1000" ]; then
      echo "  Error: Deployment failed"
      echo "  Response: $DEPLOY_RESPONSE"
      exit 1
    fi

    echo "  Deployment triggered"
  fi
fi

# Step 7: Enable SSL on base domain before the single app-definition update.
echo ""
echo "Enabling SSL on gateway base domain..."
SSL_BASE_RESPONSE=$(caprover_api_call "Enable base domain SSL" \
  curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/apps/appDefinitions/enablebasedomainssl" \
  -H "Content-Type: application/json" \
  -H "x-captain-auth: $TOKEN" \
  -d "$(jq -n --arg app "$GATEWAY_APP_NAME" '{appName: $app}')")

SSL_BASE_STATUS=$(echo "$SSL_BASE_RESPONSE" | jq -r '.status')
SSL_BASE_DESC=$(echo "$SSL_BASE_RESPONSE" | jq -r '.description // ""')
if [ "$SSL_BASE_STATUS" = "100" ]; then
  echo "  SSL enabled on base domain"
elif echo "$SSL_BASE_DESC" | grep -iq "already\|enabled"; then
  echo "  SSL already enabled on base domain"
else
  echo "  Warning: SSL enable response: $SSL_BASE_DESC (status: $SSL_BASE_STATUS)"
fi

# Re-fetch after SSL changes so the final update starts from the freshest app definition.
ALL_DEFS_UPDATED=$(curl -s -k -X GET "$ROUTE_CAPROVER_URL/api/v2/user/apps/appDefinitions" \
  -H "x-captain-auth: $TOKEN")
CURRENT_DEF_UPDATED=$(echo "$ALL_DEFS_UPDATED" | jq --arg name "$GATEWAY_APP_NAME" '.data.appDefinitions[] | select(.appName == $name)')
if [ -z "$CURRENT_DEF_UPDATED" ] || [ "$CURRENT_DEF_UPDATED" = "null" ]; then
  CURRENT_DEF_UPDATED="$CURRENT_DEF"
fi

# Step 8: Set env vars, container port, force HTTPS, and websocket support in
# one app-definition update. Multiple sequential app-definition writes each
# restart the ephemeral Tailscale gateway container; that creates runaway
# qwickapps-foo, qwickapps-foo-1, ... registrations while Tailscale catches up.
# TARGET_APP uses the external URL because the route and app servers are on
# separate Docker swarms and cannot communicate via internal hostnames.
#
# This step runs AFTER the GHCR registry refresh and image deploy (Steps 5-6)
# so a registry failure never reaches this point and never flips TARGET_APP.
echo ""
echo "Configuring gateway app definition atomically..."

# Read existing Tailscale vars from the current app definition so they survive
# deploys that do not pass --ts-* flags, and resolve the effective value for
# each (explicit --ts-* flag wins, otherwise fall back to the existing value,
# otherwise empty/not-set). Without this, a full envVars replace would wipe
# TS_AUTHKEY, TS_EPHEMERAL_AUTHKEY, TS_HOSTNAME, TS_TAGS, and TS_API_KEY every
# time the gateway is provisioned, knocking the app off the Tailscale network
# (TS_API_KEY specifically breaks the gateway's Tailscale cleanup logic, since
# that logic no-ops without it).
# (Fixes qwickapps/ci-workflows#22 and qwickapps/ci-workflows#131; resolution
# logic extracted to scripts/lib/resolve-ts-env-vars.sh and covered by
# scripts/tests/resolve-ts-env-vars.test.sh — qwickapps/ci-workflows#133.)
EXISTING_ENV=$(echo "$CURRENT_DEF_UPDATED" | jq -c '.envVars // []')
EXISTING_HEALTH_PATH=$(echo "$EXISTING_ENV" | jq -r '[.[] | select(.key == "HEALTH_CHECK_PATH") | .value][0] // ""')
HEALTH_CHECK_PATH="${HEALTH_CHECK_PATH:-${EXISTING_HEALTH_PATH:-$DEFAULT_HEALTH_CHECK_PATH}}"

ENV_VARS=$(jq -n \
  --arg targetApp "$TARGET_APP_URL" \
  --arg healthPath "$HEALTH_CHECK_PATH" \
  '[{key: "TARGET_APP", value: $targetApp}, {key: "HEALTH_CHECK_PATH", value: $healthPath}]')

# STABLE_APP is QwickWay's explicit fallback backend. Keep it distinct from
# TARGET_APP so the gateway preserves primary/live preference while retaining
# the stable slot for failover. The deploy-app reusable workflow supplies this
# only when a stable route is configured, so omit the variable otherwise.
if [ -n "$STABLE_APP_URL" ]; then
  ENV_VARS=$(echo "$ENV_VARS" | jq --arg stableApp "$STABLE_APP_URL" \
    '. + [{key: "STABLE_APP", value: $stableApp}]')
fi

ENV_VARS=$(resolve_ts_env_vars "$CURRENT_DEF_UPDATED" "$ENV_VARS" "$TS_AUTHKEY" "$TS_HOSTNAME" "$TS_TAGS" "$TS_API_KEY" "$TS_EPHEMERAL_AUTHKEY")
# Every other key already on the gateway (retry, timeout, maintenance settings,
# STABLE_APP, ...) is kept: this script only overrides the keys it sets above.
ENV_VARS=$(jq -n --argjson old "$EXISTING_ENV" --argjson new "$ENV_VARS" \
  '($new | map(.key)) as $set | ($old | map(select(.key as $k | $set | index($k) | not))) + $new')
EFFECTIVE_TS_HOSTNAME=$(echo "$ENV_VARS" | jq -r '.[] | select(.key == "TS_HOSTNAME") | .value // ""' | head -1)
EFFECTIVE_TS_API_KEY=$(echo "$ENV_VARS" | jq -r '.[] | select(.key == "TS_API_KEY") | .value // ""' | head -1)

MERGED=$(echo "$CURRENT_DEF_UPDATED" | jq \
  --argjson envVars "$ENV_VARS" \
  --argjson port 80 \
  '.envVars = $envVars | .containerHttpPort = $port | .instanceCount = 1 | .forceSsl = true | .websocketSupport = true')

echo "  TARGET_APP=$TARGET_APP_URL"
echo "  HEALTH_CHECK_PATH=$HEALTH_CHECK_PATH"
if [ -n "$STABLE_APP_URL" ]; then
  echo "  STABLE_APP=$STABLE_APP_URL"
fi
echo "  Container port: 80"
echo "  Tailscale hostname: ${EFFECTIVE_TS_HOSTNAME:-<unset>}"

CURRENT_NORMALIZED=$(echo "$CURRENT_DEF_UPDATED" | jq -S '.envVars = ((.envVars // []) | sort_by(.key))')
MERGED_NORMALIZED=$(echo "$MERGED" | jq -S '.envVars = ((.envVars // []) | sort_by(.key))')
if [ "$CURRENT_NORMALIZED" = "$MERGED_NORMALIZED" ]; then
  echo "  App definition already matches desired state; skipping restart-inducing update"
else
  # An update re-applies the image CapRover has recorded. A pin made only on the Docker service is lost.
  if [ -n "$CURRENT_IMAGE" ] && [[ "$CURRENT_IMAGE" != *@sha256:* ]]; then
    echo "::warning::gateway $GATEWAY_APP_NAME: CapRover records $CURRENT_IMAGE, not a digest. This update re-pulls that tag."
  fi
  tailscale_reap_hostname_family "$EFFECTIVE_TS_API_KEY" "${EFFECTIVE_TS_HOSTNAME:-$GATEWAY_APP_NAME}" "${TS_TAILNET:-${TAILSCALE_TAILNET:--}}"

  UPDATE_RESPONSE=$(caprover_api_call "Update app definition (env + SSL + websocket)" \
    curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/apps/appDefinitions/update" \
    -H "Content-Type: application/json" \
    -H "x-captain-auth: $TOKEN" \
    -d "$MERGED")

  UPDATE_STATUS=$(echo "$UPDATE_RESPONSE" | jq -r '.status')

  if [ "$UPDATE_STATUS" = "100" ] || [ "$UPDATE_STATUS" = "1000" ]; then
    echo "  Gateway app definition updated"
  else
    echo "  Warning: Update response: $(echo "$UPDATE_RESPONSE" | jq -r '.description')"
  fi
fi

# Step 9: Configure custom domain and SSL (only for new apps)
# Existing apps keep their existing domain configuration.
if [ "$APP_ALREADY_EXISTS" = "false" ] && [ -n "$DOMAIN" ]; then
  echo ""
  echo "Configuring custom domain: $DOMAIN..."

  DOMAIN_RESPONSE=$(curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/apps/appDefinitions/customdomain" \
    -H "Content-Type: application/json" \
    -H "x-captain-auth: $TOKEN" \
    -d "$(jq -n --arg app "$GATEWAY_APP_NAME" --arg dom "$DOMAIN" '{appName: $app, customDomain: $dom}')")

  DOMAIN_STATUS=$(echo "$DOMAIN_RESPONSE" | jq -r '.status')
  if [ "$DOMAIN_STATUS" = "100" ]; then
    echo "  Domain added"
  elif [ "$DOMAIN_STATUS" = "1902" ]; then
    echo "  Domain already attached"
  else
    echo "  Warning: $(echo "$DOMAIN_RESPONSE" | jq -r '.description')"
  fi

  echo ""
  echo "Enabling SSL for $DOMAIN..."
  SSL_RESPONSE=$(curl -s -k -X POST "$ROUTE_CAPROVER_URL/api/v2/user/apps/appDefinitions/enablecustomdomainssl" \
    -H "Content-Type: application/json" \
    -H "x-captain-auth: $TOKEN" \
    -d "$(jq -n --arg app "$GATEWAY_APP_NAME" --arg dom "$DOMAIN" '{appName: $app, customDomain: $dom}')")

  SSL_STATUS=$(echo "$SSL_RESPONSE" | jq -r '.status')
  if [ "$SSL_STATUS" = "100" ]; then
    echo "  SSL enabled"
  else
    echo "  Warning: $(echo "$SSL_RESPONSE" | jq -r '.description')"
  fi
fi

# Step 8: Validate gateway health
# CapRover deploys are asynchronous and route DNS/container startup can take a
# few minutes. Allow a longer warmup window before deciding failure.
echo ""
echo "Validating gateway health..."

# Determine the gateway base URL. Use the custom domain if provided,
# otherwise derive the default CapRover subdomain URL.
if [ -n "$DOMAIN" ]; then
  GATEWAY_BASE_URL="https://$DOMAIN"
else
  # Strip trailing slash from ROUTE_CAPROVER_URL, then build subdomain URL.
  # CapRover uses captain.<root-domain> as its panel URL.
  # Apps are served at <app-name>.<root-domain>.
  CAPROVER_HOST=$(echo "$ROUTE_CAPROVER_URL" | sed 's|https://||' | sed 's|http://||' | sed 's|/||g')
  # Remove the "captain." prefix to get the root domain
  ROOT_DOMAIN=$(echo "$CAPROVER_HOST" | sed 's/^captain\.//')
  GATEWAY_BASE_URL="https://$GATEWAY_APP_NAME.$ROOT_DOMAIN"
fi

GATEWAY_HEALTH_URL="$GATEWAY_BASE_URL/gateway/health"
# Overridable via env (same convention as CAPROVER_API_MAX_RETRIES/
# CAPROVER_API_INITIAL_RETRY_DELAY in lib/caprover-api.sh) so tests can
# drive the retry loop without waiting the full production timeout.
MAX_WAIT="${GATEWAY_HEALTH_MAX_WAIT:-300}"
WAIT_INTERVAL="${GATEWAY_HEALTH_WAIT_INTERVAL:-5}"
ELAPSED=0
HEALTH_OK=false
LAST_REACHABLE_STATUS=""

echo "  Health URL: $GATEWAY_HEALTH_URL"
echo "  Waiting up to ${MAX_WAIT}s for container to start..."

while [ $ELAPSED -lt $MAX_WAIT ]; do
  # Follow redirects (-L) and accept any 2xx or 3xx as healthy.
  # QwickWay may redirect /gateway/health depending on its configuration.
  #
  # The `|| true` is load-bearing under `set -euo pipefail`: without it, a
  # non-zero curl exit (connection reset, HTTP/2 framing error, TLS hiccup,
  # etc.) on this command-substitution assignment kills the whole script
  # immediately, so the CURL_EXIT fallback below never runs and the
  # intended retry loop never gets a second attempt (observed live: fm run
  # 36736130865, curl exit 16 CURLE_HTTP2, zero retries).
  HTTP_STATUS=$(curl -s -L -o /dev/null -w "%{http_code}" --max-time 10 "$GATEWAY_HEALTH_URL" 2>/dev/null) || true
  CURL_EXIT=$?
  if [ $CURL_EXIT -ne 0 ]; then
    HTTP_STATUS="000"
  fi

  if [[ "$HTTP_STATUS" =~ ^[23] ]]; then
    HEALTH_OK=true
    break
  fi

  if [[ "$HTTP_STATUS" =~ ^[145] ]]; then
    LAST_REACHABLE_STATUS="$HTTP_STATUS"
  fi

  echo "  HTTP $HTTP_STATUS - waiting ${WAIT_INTERVAL}s (${ELAPSED}s elapsed)..."
  sleep $WAIT_INTERVAL
  ELAPSED=$((ELAPSED + WAIT_INTERVAL))
done

if [ "$HEALTH_OK" = "true" ]; then
  echo "  Gateway health check passed (HTTP $HTTP_STATUS)"
else
  echo "  Warning: Gateway health check did not return 2xx/3xx within ${MAX_WAIT}s"
  echo "  Last HTTP status: $HTTP_STATUS"
  echo "  The container may still be starting. Verify manually: curl -L $GATEWAY_HEALTH_URL"

  # If endpoint never became reachable (HTTP 000), treat as non-fatal to avoid
  # false negatives caused by transient DNS/routing propagation on fresh deploys.
  # If it is reachable but consistently unhealthy, fail.
  if [ -n "$LAST_REACHABLE_STATUS" ]; then
    echo "  Error: Gateway is reachable but unhealthy (last reachable status: $LAST_REACHABLE_STATUS)"
    exit 1
  fi
fi

echo ""
echo "========================================="
echo "QwickWay route setup complete"
echo "========================================="
echo "Gateway App:  $GATEWAY_APP_NAME"
echo "Target URL:   $TARGET_APP_URL"
echo "Gateway URL:  $GATEWAY_BASE_URL"
echo "Health Check: $GATEWAY_HEALTH_URL"
if [ -n "$DOMAIN" ]; then
  echo "Domain:       $DOMAIN"
fi
echo "========================================="
