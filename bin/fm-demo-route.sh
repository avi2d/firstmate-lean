#!/usr/bin/env bash
# Usage: fm-demo-route.sh <task-id>
set -euo pipefail
export LC_ALL=C

usage() {
  printf '%s\n' 'Usage: fm-demo-route.sh <task-id>' \
    'Register the latest demo handoff on the worker machine and print its URL.' \
    'Use the task record in FM_HOME (defaults to this Firstmate checkout).'
}

die() { printf 'fm-demo-route: %s\n' "$1" >&2; exit 1; }

if [ "$#" -eq 1 ] && [ "$1" = --help ]; then usage; exit 0; fi
if [ "$#" -ne 1 ]; then usage >&2; exit 2; fi
task=$1
case "$task" in ''|[!A-Za-z0-9_]*|*[!A-Za-z0-9._-]*|*..*) die 'invalid task id' ;; esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
home=${FM_HOME:-${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/bin}}}
state=${FM_STATE_OVERRIDE:-$home/state}

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

meta="$state/$task.meta"
[ -f "$meta" ] && [ ! -L "$meta" ] || die "no regular task record for $task"
route=$(fm_meta_get "$meta" remote_route)
host=$(fm_meta_get "$meta" remote_host)
window=$(fm_meta_get "$meta" window)
if [[ -n "$route$host" || "$window" == remote:* ]]; then
  [ -n "$route" ] || die "task $task has no execution-home route"
  [ ! -e "$home/.fm-exec-home" ] || die "refusing a nested execution-home route for $task"
  FM_HOME="$home" exec "$SCRIPT_DIR/fm-on.sh" "$route" fm-demo-route.sh "$task"
fi

status="$state/$task.status"
[ -f "$status" ] && [ ! -L "$status" ] || die "no regular status log for $task"
handoff=$(awk '/^working( \[[^]]*\])?: demo([[:blank:]]|$)/ { latest = $0 } END { print latest }' "$status")
[ -n "$handoff" ] || die "no demo handoff for $task"

format='^working \[at=[0-9]+\]: demo name=([a-z][a-z0-9-]{0,39}) port=([1-9][0-9]{0,4}) pid=([1-9][0-9]{0,8}) path=(/([A-Za-z0-9._~/-]|%[A-Fa-f0-9]{2})*)$'
[[ "$handoff" =~ $format ]] || die "invalid demo handoff for $task; use the status form in the worker brief"
name=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]} pid=${BASH_REMATCH[3]} path=${BASH_REMATCH[4]}
[ "$port" -le 65535 ] || die "demo port for $task is outside 1-65535"
command -v local-apps >/dev/null 2>&1 || die 'local-apps is missing on the worker machine'
kill -0 "$pid" 2>/dev/null || die "demo process $pid for $task is not accessible on the worker machine"

base="http://$name.localhost:8090"
registered=$(local-apps register "$name" --port "$port" --pid "$pid" 2>&1) ||
  die "local-apps register failed: $registered"

# local-apps can exit zero after warning that the route failed to start.
if [[ "$registered" == *$'\n'* || "$registered" != "registered $name on "*" port $port: $base/" ]]; then
  die "local-apps did not confirm $base/: $registered"
fi
printf '%s%s\n' "$base" "$path"
