#!/usr/bin/env bash
set -u

if [ "${1:-}" = --help ]; then
  printf '%s\n' 'Usage: fm-merge-pretool-check.sh --command <cmd> [<config-dir> <state-dir> <cwd>]'
  exit 0
fi
case "${1:-}:$#" in
  --command:2 | --command:5 | --worker-command:6) ;;
  *)
    printf '%s\n' 'error: expected --command <cmd> [<config-dir> <state-dir> <cwd>]' >&2
    exit 2
    ;;
esac

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 2
# shellcheck source=bin/fm-merge-denied-owners-lib.sh
. "$SCRIPT_DIR/fm-merge-denied-owners-lib.sh"
home=${FM_HOME:-${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/bin}}}
config=${3:-${FM_CONFIG_OVERRIDE:-$home/config}}
if [ "$1" = --worker-command ]; then
  owners=${FM_MERGE_POLICY_OWNERS:-}
  context=("$config" "" "$4" "$5" "$6")
else
  owners=$(fm_merge_denied_owners "$config") || exit 2
  context=("$config" "${4:-${FM_STATE_OVERRIDE:-$home/state}}" "${5:-$PWD}" "" "")
fi
[ -n "$owners" ] || exit 0

for runtime in node bun; do
  if command -v "$runtime" >/dev/null 2>&1; then
    status=0
    FM_MERGE_POLICY_OWNERS="$owners" FM_MERGE_POLICY_DRAFT_BASE="${FM_MERGE_POLICY_DRAFT_BASE:-}" \
      "$runtime" "$SCRIPT_DIR/fm-merge-command-policy.mjs" "${context[@]}" "$2" || status=$?
    case "$status" in 0|2) exit "$status" ;; esac
    break
  fi
done
printf 'Firstmate merge policy: command could not be checked against %s/merge-denied-owners; refusing execution.\n' "$config" >&2
exit 2
