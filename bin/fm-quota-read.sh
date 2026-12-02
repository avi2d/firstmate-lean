#!/usr/bin/env bash
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-subquo-lib.sh
. "$SCRIPT_DIR/fm-subquo-lib.sh"
# shellcheck source=bin/fm-quota-assessment-lib.sh
. "$SCRIPT_DIR/fm-quota-assessment-lib.sh"

case "${1:-}" in
  '') fm_subquo_snapshot ;;
  -h|--help) printf '%s\n' 'Usage: fm-quota-read.sh [--reset-epoch <provider> [<account-label>]]' ;;
  --reset-epoch)
    provider=${2:-} lane=${3:-}
    [[ "$provider" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || exit 2
    saved=$(fm_subquo_lookup "$(fm_subquo_snapshot)" "$provider" "$lane") || exit 1
    reason=$(jq -r '.unavailable // empty' <<< "$saved")
    if [ -n "$reason" ]; then
      printf '%s: %s\n' "$provider" "$reason" >&2
      exit 1
    fi
    jq -er "$(fm_quota_assessment_jq)"'
      [.windows[] | select(.scope == "all" and .percentRemaining == 0) | .resetsAt | quota_reset_epoch]
      | select(length > 0 and all(.[]; . != null and . > now)) | max
    ' <<< "$saved"
    ;;
  *) exit 2 ;;
esac
