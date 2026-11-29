#!/usr/bin/env bash
# Usage: bin/fm-turnend-guard.sh
# Exits 0 to let the turn end, or 2 with a watcher repair or actionable wake reminder on stderr.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
GRACE=${FM_GUARD_GRACE:-300}
WATCH="$SCRIPT_DIR/fm-watch.sh"

if [ "$#" -gt 0 ]; then
  echo "usage: $(basename "$0")" >&2
  exit 2
fi

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"

fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

fm_supervision_status "$STATE" "$GRACE"
if [ "$FM_SUP_NEEDED" = false ] || fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
  [ -s "$FM_WAKE_QUEUE" ] || exit 0
  outstanding=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-wake-drain.sh" --remind)
  [ -n "$outstanding" ] || exit 0
  printf '%s\n' "$outstanding" >&2
  exit 2
fi

reason=$("$SCRIPT_DIR/fm-supervision-instructions.sh" --repair-line 2>/dev/null \
  || printf '%s\n' 'tasks in flight, no live watcher - repair missing watcher supervision according to the session-start operating block before ending the turn')
rule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
{
  printf '●%s\n' "$rule"
  printf '●  TURN WOULD END BLIND - SUPERVISION IS OFF\n'
  if [ "$FM_SUP_IN_FLIGHT" -gt 0 ]; then
    printf '●  %s task(s) in flight, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_IN_FLIGHT" "$FM_SUP_BEACON_DESC"
  elif [ "$FM_SUP_SOURCES" -gt 0 ]; then
    printf '●  %s process-event source(s) registered, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_SOURCES" "$FM_SUP_BEACON_DESC"
  elif [ "$FM_SUP_CHECKS" -gt 0 ]; then
    printf '●  %s registered check(s), but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_CHECKS" "$FM_SUP_BEACON_DESC"
  else
    printf '●  Supervision is required, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_BEACON_DESC"
  fi
  printf '●  %s\n' "$reason"
  printf '●%s\n' "$rule"
} >&2
exit 2
