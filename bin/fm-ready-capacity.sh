#!/usr/bin/env bash
# Usage: fm-ready-capacity.sh [--disposition]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-mac-load-lib.sh
. "$SCRIPT_DIR/fm-mac-load-lib.sh"
# shellcheck source=bin/fm-worker-limit-lib.sh
. "$SCRIPT_DIR/fm-worker-limit-lib.sh"

disposition=false
case "${1:-}" in
  '') ;;
  --disposition) disposition=true ;;
  -h|--help)
    printf '%s\n' 'Usage: fm-ready-capacity.sh [--disposition]' \
      'Default: list ready IDs admitted by local capacity or routed to execution-host checks.' \
      'Only work at or above config/auto-dispatch-priority (default p1) is listed. Lower work waits for the user.' \
      '--disposition: show one handoff or blocker for the ready queue without starting work.' \
      'Exit 2 means the ready queue could not be read.'
    exit 0 ;;
  *) printf 'Usage: fm-ready-capacity.sh [--disposition]\n' >&2; exit 2 ;;
esac

unreadable() {
  printf 'fm-ready-capacity: %s\n' "$*" >&2
  exit 2
}

read_ready() {
  local ready_out
  ready_out=$("$SCRIPT_DIR/fm-tasks-axi.sh" ready "$@" 2>/dev/null) || return 2
  printf '%s\n' "$ready_out" | LC_ALL=C awk '
    /^ready\[[0-9]+\]\{/ {
      header = $0
      sub(/^ready\[[0-9]+\]\{/, "", header)
      sub(/\}:[[:space:]]*$/, "", header)
      n = split(header, cols, ",")
      for (i = 1; i <= n; i++) {
        if (cols[i] == "id") id_col = i
        else if (cols[i] == "repo") repo_col = i
      }
      if (id_col == "" || repo_col == "") exit 1
      rows = 1
      next
    }
    rows && /^[[:space:]]/ {
      sub(/^[[:space:]]+/, "")
      m = split($0, fields, ",")
      if (m >= id_col && m >= repo_col) print fields[id_col] "\t" fields[repo_col]
      next
    }
    { rows = 0 }
  '
}

capacity_detail=
local_capacity_checked=false
local_capacity_blocker=

machine_admits() {
  CAPACITY_CONFIG=$(fm_project_capacity_config_dir "$FM_HOME" "$CONFIG") || return 1
  if fm_mac_load_gate_active; then
    fm_mac_load_config "$CAPACITY_CONFIG" || return 1
    LOADAVG=$(fm_mac_loadavg_5min) || return 1
    if fm_mac_load_high "$LOADAVG"; then
      capacity_detail="host load gate is full (load $LOADAVG)"
      return 1
    fi
    fm_mac_heavy_count "$STATE" "" || return 1
    if [ "$FM_MAC_HEAVY_COUNT" -ge "$FM_MAC_HEAVY_LIMIT" ]; then
      capacity_detail="host worker limit is full ($FM_MAC_HEAVY_COUNT/$FM_MAC_HEAVY_LIMIT)"
      return 1
    fi
  fi
  if fm_linux_load_gate_active "$CAPACITY_CONFIG"; then
    fm_linux_load_config "$CAPACITY_CONFIG" || return 1
    LOADAVG=$(fm_mac_loadavg_5min) || return 1
    if fm_linux_load_high "$LOADAVG"; then
      capacity_detail="host load gate is full (load $LOADAVG)"
      return 1
    fi
    fm_linux_heavy_count "$STATE" "" "$CAPACITY_CONFIG" || return 1
    if [ "$FM_LINUX_HEAVY_COUNT" -ge "$FM_LINUX_HEAVY_LIMIT" ]; then
      capacity_detail="host worker limit is full ($FM_LINUX_HEAVY_COUNT/$FM_LINUX_HEAVY_LIMIT)"
      return 1
    fi
  fi
}

local_host_admits() {
  if [ "$local_capacity_checked" = false ]; then
    local_capacity_checked=true
    if ! machine_admits; then
      local_capacity_blocker=${capacity_detail:-cannot verify local host capacity}
    fi
  fi
  capacity_detail=$local_capacity_blocker
  [ -z "$capacity_detail" ]
}

repo_admits() {
  local name=$1 dir='' lock candidate holder project
  fm_project_capacity_lookup "$CAPACITY_CONFIG" "$name" || return 1
  [ -n "$FM_PROJECT_CAPACITY" ] || return 0
  candidate="$PROJECTS/$name"
  [ ! -d "$candidate" ] || dir=$candidate
  if [ -z "$dir" ]; then
    for holder in "$STATE"/*.meta; do
      [ -f "$holder" ] && [ ! -L "$holder" ] || continue
      project=$(fm_meta_get "$holder" project)
      [ -n "$project" ] && [ "${project##*/}" = "$name" ] && [ -d "$project" ] || continue
      dir=$project
      break
    done
  fi
  [ -n "$dir" ] || return 0
  lock=$(fm_treehouse_project_lock_path "$dir") || return 1
  fm_project_capacity_occupants "$lock" "$dir" "$STATE" "" || return 1
  if [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$FM_PROJECT_CAPACITY" ]; then
    capacity_detail="project $name is full ($FM_PROJECT_CAPACITY_OCCUPANTS/$FM_PROJECT_CAPACITY)"
    return 1
  fi
}

dispatch_handoff() {
  if [ "${FM_SUPERVISION_ACTOR:-main}" = branch ]; then
    printf 'READY QUEUE: %s: %s. Main owns guarded dispatch on the existing ready-capacity wake.\n' "$1" "$2"
    return
  fi
  printf 'READY QUEUE: %s: %s. Check authorization, date gates, and any existing run before normal guarded dispatch. If it cannot start, record the exact reason. On auth refusal, report the required login without switching backends. Do not open a new approval request for an existing wait.\n' "$1" "$2"
}

[ "$disposition" = false ] || [ -d "$DATA" ] || exit 0
ready_ids=$(read_ready --auto-dispatch) || unreadable "the ready queue could not be read"
if [ -z "$ready_ids" ]; then
  if [ "$disposition" = true ]; then
    below_threshold=$(read_ready) || unreadable "the ready queue could not be read"
    IFS=$'\t' read -r id _ <<< "$below_threshold"
    if [ -n "$id" ]; then
      printf 'READY QUEUE: %s: waits-for-user. Its priority is below the automatic dispatch threshold. Leave it queued until the user says to start it.\n' "$id"
      exit 0
    fi
    unprioritized=$(read_ready --missing-priority) || unreadable "queued work without priority could not be read"
    IFS=$'\t' read -r id _ <<< "$unprioritized"
    if [ -n "$id" ]; then
      printf 'READY QUEUE: %s: no-priority. Leave it queued until it has a priority (0-4).\n' "$id"
    fi
  fi
  exit 0
fi

worker_limit_rc=0
fm_worker_limit_admits "$CONFIG" "$STATE" "" || worker_limit_rc=$?
case "$worker_limit_rc" in
  0) supervised="supervised workers $FM_WORKER_LIVE_COUNT/$FM_WORKER_LIMIT" ;;
  "$FM_WORKER_LIMIT_DEFER_EXIT")
    if [ "$disposition" = true ]; then
      IFS=$'\t' read -r id _ <<< "$ready_ids"
      printf 'READY QUEUE: %s: capacity-full: this home supervises %s/%s live workers (%s). Leave it queued.\n' \
        "$id" "$FM_WORKER_LIVE_COUNT" "$FM_WORKER_LIMIT" "$FM_WORKER_LIVE_IDS"
    fi
    exit 0
    ;;
  *)
    [ "$disposition" = false ] && exit 0
    IFS=$'\t' read -r id _ <<< "$ready_ids"
    printf 'READY QUEUE: %s: cannot verify the supervised worker limit (%s). Leave it queued.\n' "$id" "$FM_WORKER_LIMIT_ERROR"
    exit 0
    ;;
esac

admitted_repos=
refused_repos=
while IFS=$'\t' read -r id repo; do
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) unreadable "invalid ready task id" ;; esac
  if [ -e "$STATE/$id.meta" ] || [ -L "$STATE/$id.meta" ] ||
    [ -e "$STATE/$id.backlog-close" ] || [ -L "$STATE/$id.backlog-close" ]; then
    if [ "$disposition" = true ]; then
      printf 'READY QUEUE: %s: existing-task-record. Check the recorded task or pending close. Do not start another worker or open a new approval request.\n' "$id"
      exit 0
    fi
    continue
  fi
  case "$admitted_repos" in *"|$repo|"*) printf '%s\n' "$id"; continue ;; esac
  case "$refused_repos" in *"|$repo|"*) continue ;; esac
  project=${repo##*/}
  [ -n "$project" ] && [ "$project" != '"'"-"'"' ] && [ "$project" != - ] || project=${id%-*}
  if ! route=$("$SCRIPT_DIR/fm-project-mode.sh" --placement "$project" 2>/dev/null); then
    if [ "$disposition" = true ]; then
      printf 'READY QUEUE: %s: route-unavailable. Check the registered execution host for %s.\n' "$id" "$project"
      exit 0
    fi
  elif [ -n "$route" ]; then
    if [ "$disposition" = true ]; then
      dispatch_handoff "$id" "route-preflight ($route), $supervised"
      exit 0
    fi
    admitted_repos="$admitted_repos|$repo|"
    printf '%s\n' "$id"
    continue
  elif local_host_admits && repo_admits "$project"; then
    if [ "$disposition" = true ]; then
      dispatch_handoff "$id" "queued-with-capacity, $supervised"
      exit 0
    fi
    admitted_repos="$admitted_repos|$repo|"
    printf '%s\n' "$id"
    continue
  elif [ "$disposition" = true ]; then
    printf 'READY QUEUE: %s: %s. Leave it queued.\n' "$id" "${capacity_detail:+capacity-full: }${capacity_detail:-cannot verify capacity for $project}"
    exit 0
  fi
  refused_repos="$refused_repos|$repo|"
done <<< "$ready_ids"
exit 0
