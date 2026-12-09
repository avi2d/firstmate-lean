#!/usr/bin/env bash
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-remote-registry-lib.sh
. "$SCRIPT_DIR/fm-remote-registry-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-remote-sync-lib.sh
. "$SCRIPT_DIR/fm-remote-sync-lib.sh"

usage() {
  cat >&2 <<'EOF'
usage: fm-remote-sync.sh <task-id>

Copy a remote worker's inputs and current brief text to its execution home.
data/<task-id>/inputs/ (one archive of at most 1 MiB) lands in the same
directory on the host. The host brief's Captain's intent and Firstmate spec
become this home's current text, and a path under data/<task-id>/ in that
text is rewritten to the host's own data directory. A path elsewhere under
this machine's home is reported: the host cannot read it, so copy the file
into data/<task-id>/inputs/ and name it from there. A running worker rereads
its brief only when steered, so send it a steer after syncing. fm-spawn.sh
runs this copy for every remote launch and relaunch.
EOF
  exit 2
}
[ "$#" -eq 1 ] && [ "$1" != --help ] && [ "$1" != -h ] || usage
ID=$1
case "$ID" in ''|.*|*[!A-Za-z0-9._-]*|*..*) echo "error: invalid task id: $ID" >&2; exit 1 ;; esac
META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "error: no task record for $ID in $STATE" >&2; exit 1; }
ROUTE=$(fm_meta_get "$META" remote_route)
[ -n "$ROUTE" ] || { echo "error: task $ID is not a remote worker" >&2; exit 1; }
[ -f "$DATA/$ID/brief.md" ] && [ ! -L "$DATA/$ID/brief.md" ] || { echo "error: task $ID has no brief at $DATA/$ID/brief.md" >&2; exit 1; }
HOST_HOME=$(fm_remote_registry_field "$DATA/remote-homes.md" "$ROUTE" home) || { echo "error: route $ROUTE is not registered" >&2; exit 1; }
fm_remote_sync_task "$ROUTE" "$ID" "$DATA/$ID" "$HOST_HOME" || { echo "error: could not copy $ID's inputs and brief to $ROUTE" >&2; exit 1; }
printf 'synced %s to %s\n' "$ID" "$ROUTE"
