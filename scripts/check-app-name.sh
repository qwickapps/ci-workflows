#!/usr/bin/env bash
# Standalone CLI wrapper for the sourceable oci-main app allowlist validator.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/app-allowlist.sh
# shellcheck disable=SC1091 # sourced via an absolute path computed at runtime.
source "$SCRIPT_DIR/lib/app-allowlist.sh"

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <app-name>" >&2
  exit 2
fi

app_allowlist_check "$1"
