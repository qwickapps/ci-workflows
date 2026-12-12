#!/usr/bin/env bash
# Sourceable, fail-closed validator for oci-main CapRover app names.
# Do not enable shell options here: this file is sourced by other scripts.

app_allowlist_check() {
  if [ "$#" -ne 1 ]; then
    echo "DENY: app_allowlist_check requires exactly one app name" >&2
    return 2
  fi

  local app_name="$1"
  local library_dir policy_file
  library_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  policy_file="${OCI_MAIN_APP_POLICY:-${APP_ALLOWLIST_POLICY:-$library_dir/../../policy/oci-main-apps.txt}}"

  if [[ ! "$app_name" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
    echo "DENY: invalid oci-main CapRover app name '$app_name'" >&2
    return 1
  fi

  # These historical build/dev variants are forbidden even if a policy entry
  # accidentally lists one.
  case "$app_name" in
    *-uat-build|*-live-build|*-stable-build|*-uat-dev|*-live-dev|*-stable-dev|*-stable-p|*-build)
      echo "DENY: CapRover app '$app_name' is an unconditionally forbidden oci-main slot" >&2
      return 1
      ;;
  esac

  if [ ! -f "$policy_file" ] || [ ! -r "$policy_file" ]; then
    echo "DENY: oci-main app allowlist is missing or unreadable: $policy_file" >&2
    return 1
  fi

  # Newline-delimited exact-match sets keep the library compatible with Bash
  # 3.2 (still shipped by macOS) while representing product|slot lookups.
  local allowed_slots=$'\n'
  local allowed_names=$'\n'
  local exceptions=$'\n'
  local line product slot candidate
  local line_number=0
  local -a fields=()

  while IFS= read -r line || [ -n "$line" ]; do
    line_number=$((line_number + 1))
    line="${line%%#*}"
    fields=()
    IFS=$' \t' read -r -a fields <<< "$line"
    [ "${#fields[@]}" -eq 0 ] && continue

    case "${fields[0]}:${#fields[@]}" in
      exception:2)
        candidate="${fields[1]}"
        if [[ ! "$candidate" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
          echo "DENY: malformed oci-main app allowlist at $policy_file:$line_number" >&2
          return 1
        fi
        exceptions+="${candidate}"$'\n'
        ;;
      slot:3)
        product="${fields[1]}"
        slot="${fields[2]}"
        if [[ ! "$product" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
          echo "DENY: malformed oci-main app allowlist at $policy_file:$line_number" >&2
          return 1
        fi
        case "$slot" in
          bare|dev|uat|live|stable) ;;
          *)
            echo "DENY: malformed oci-main app allowlist at $policy_file:$line_number" >&2
            return 1
            ;;
        esac
        allowed_slots+="${product}|${slot}"$'\n'
        candidate="$product"
        [ "$slot" = "bare" ] || candidate="${product}-${slot}"
        allowed_names+="${candidate}"$'\n'
        ;;
      *:2)
        # Backward-compatible parser for the original '<product> <slot>'
        # format. New policy entries should use the explicit 'slot' grammar.
        product="${fields[0]}"
        slot="${fields[1]}"
        if [[ ! "$product" =~ ^[a-z0-9][a-z0-9-]*$ ]] || [[ ! "$slot" =~ ^(bare|[a-z0-9][a-z0-9-]*)$ ]]; then
          echo "DENY: malformed oci-main app allowlist at $policy_file:$line_number" >&2
          return 1
        fi
        allowed_slots+="${product}|${slot}"$'\n'
        candidate="$product"
        [ "$slot" = "bare" ] || candidate="${product}-${slot}"
        allowed_names+="${candidate}"$'\n'
        ;;
      *)
        echo "DENY: malformed oci-main app allowlist at $policy_file:$line_number" >&2
        return 1
        ;;
    esac
  done < "$policy_file"

  # Exact legacy exceptions remain allowed, but never override the forbidden
  # patterns checked above.
  if [[ "$exceptions" == *$'\n'"$app_name"$'\n'* ]]; then
    return 0
  fi

  if [[ "$allowed_names" != *$'\n'"$app_name"$'\n'* ]]; then
    echo "DENY: CapRover app '$app_name' is not allowlisted for oci-main" >&2
    return 1
  fi

  # A bare product is valid only through an explicit 'bare' slot. That explicit
  # entry is also the sole override when the same product has a live slot.
  if [[ "$allowed_slots" == *$'\n'"$app_name|bare"$'\n'* ]]; then
    return 0
  fi

  # Non-bare candidates are exact product-slot names materialized while the
  # policy was parsed, so a listed slot is required and suffix guessing cannot
  # create an app name.
  return 0
}
