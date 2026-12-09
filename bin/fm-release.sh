#!/usr/bin/env bash
set -u

# fm-release.sh - release a finished ship worker agent and pane.
#
# A ship that reported done keeps its task record, status log, worktree,
# and merge watch until the PR lands. The agent and pane are done, so
# closing them frees the worker cap slot and the Herdr presentation.
#
# Usage: fm-release.sh <task-id>
#
# Prints released <id> on success, or already-released <id> when the pane
# was already gone. The record, status, worktree, and pr metadata are left
# untouched, so pr-check scan, pr-poll, and crew-state keep reading done
# until landing. When CI fails or review needs a change, relaunch with:
#   bin/fm-control.sh <task-id> relaunch --note <what changed>
#
# Refusals exit 1. Usage errors exit 2. The close is idempotent.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FM_HOME="${FM_HOME:-$ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG"

. "$ROOT/bin/fm-pr-lib.sh"
. "$ROOT/bin/fm-classify-lib.sh"
. "$ROOT/bin/fm-backend.sh"

[ "$#" -eq 1 ] || { printf "usage: %s <task-id>\n" "$0" >&2; exit 2; }
ID=$1
fm_pr_task_id_valid "$ID" || { printf "error: invalid task id %s\n" "$ID" >&2; exit 2; }

META="$STATE/$ID.meta"
STATUS="$STATE/$ID.status"
[ -f "$META" ] && [ ! -L "$META" ] || { printf "error: task %s has no durable record at %s\n" "$ID" "$META" >&2; exit 1; }

KIND=$(grep "^kind=" "$META" 2>/dev/null | tail -1 | cut -d= -f2-)
[ "$KIND" = ship ] || { printf "error: task %s records kind %s, not ship\n" "$ID" "${KIND:-none}" >&2; exit 1; }

[ -f "$STATUS" ] && [ ! -L "$STATUS" ] || { printf "error: task %s has no status log at %s\n" "$ID" "$STATUS" >&2; exit 1; }
VERB=""
status_line_verb "$(last_status_line "$STATUS")" VERB
[ "$VERB" = "done" ] || { printf "error: task %s has not reported done (last verb: %s)\n" "$ID" "${VERB:-none}" >&2; exit 1; }

REMOTE_HOST=$(grep "^remote_host=" "$META" 2>/dev/null | tail -1 | cut -d= -f2-)
if [ -n "$REMOTE_HOST" ]; then
  printf "error: task %s is a remote worker on %s; run the release on its execution home\n" "$ID" "$REMOTE_HOST" >&2
  exit 1
fi

fm_backend_validate_task_endpoint "$META" "$ID" || exit 1
BACKEND=$FM_BACKEND_VALIDATED_BACKEND
TARGET=$FM_BACKEND_VALIDATED_TARGET
[ "$BACKEND" = herdr ] || { printf "error: task %s runs on backend %s, which release does not support\n" "$ID" "$BACKEND" >&2; exit 1; }

fm_backend_source herdr || exit 1
if fm_backend_herdr_endpoint_confirmed_gone "$TARGET"; then
  printf "already-released %s (pane already gone; worktree and record kept)\n" "$ID"
  exit 0
fi

fm_backend_kill "$BACKEND" "$TARGET" || {
  printf "error: task %s pane at %s could not be closed; nothing changed\n" "$ID" "$TARGET" >&2
  exit 1
}
fm_backend_herdr_endpoint_confirmed_gone "$TARGET" || {
  printf "error: task %s pane at %s still reads present after close; nothing changed\n" "$ID" "$TARGET" >&2
  exit 1
}

printf "released %s (agent and pane closed; worktree, record, and merge watch kept)\n" "$ID"
