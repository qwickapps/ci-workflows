#!/usr/bin/env bash
# Fail-closed allowlist check for CapRover app names on oci-main.
#
# Policy format is documented in policy/oci-main-apps.txt. Keep this parser
# deliberately small and strict: malformed or missing policy must refuse an
# app registration rather than turn a typo into a new workload on oci-main.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY_FILE="${OCI_MAIN_APP_POLICY:-$SCRIPT_DIR/../policy/oci-main-apps.txt}"

usage() {
  echo "usage: $0 <app-name>" >&2
  exit 2
}

[ "$#" -eq 1 ] || usage
app_name="$1"

if [[ ! "$app_name" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
  echo "ERROR: invalid oci-main CapRover app name '$app_name'" >&2
  exit 1
fi

# These names are always unsafe, even if a malformed future policy attempted
# to add one. They are the historical source of per-environment build slots
# and persistent-route strays.
case "$app_name" in
  *-uat-build|*-live-build|*-stable-build|*-uat-dev|*-live-dev|*-stable-dev|*-stable-p|*-build)
    echo "ERROR: CapRover app '$app_name' is a forbidden oci-main slot; add an approved canonical slot to $POLICY_FILE instead" >&2
    exit 1
    ;;
esac

if [ ! -r "$POLICY_FILE" ]; then
  echo "ERROR: oci-main app allowlist is missing or unreadable: $POLICY_FILE" >&2
  exit 1
fi

found=false
line_number=0
while IFS= read -r line || [ -n "$line" ]; do
  line_number=$((line_number + 1))
  line="${line%%#*}"
  # shellcheck disable=SC2086 # intentional field splitting for the strict two-column format
  set -- $line
  case "$#" in
    0) continue ;;
    2) product="$1"; slot="$2" ;;
    *)
      echo "ERROR: malformed oci-main app allowlist at $POLICY_FILE:$line_number (expected '<product> <slot>')" >&2
      exit 1
      ;;
  esac

  if [[ ! "$product" =~ ^[a-z0-9][a-z0-9-]*$ ]] || [[ ! "$slot" =~ ^(bare|[a-z0-9][a-z0-9-]*)$ ]]; then
    echo "ERROR: malformed oci-main app allowlist at $POLICY_FILE:$line_number" >&2
    exit 1
  fi

  if [ "$slot" = "bare" ]; then
    candidate="$product"
  else
    candidate="${product}-${slot}"
  fi

  if [ "$candidate" = "$app_name" ]; then
    found=true
  fi
done < "$POLICY_FILE"

if [ "$found" != true ]; then
  echo "ERROR: CapRover app '$app_name' is not allowlisted for oci-main; add it to policy/oci-main-apps.txt through the recorded SOP exception/approval path" >&2
  exit 1
fi

echo "ALLOW: oci-main CapRover app '$app_name'"
