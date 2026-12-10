#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_HOME=${FM_HOME:?FM_HOME is required}

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-worker-name-lib.sh
. "$SCRIPT_DIR/fm-worker-name-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pane-hash-lib.sh
. "$SCRIPT_DIR/fm-pane-hash-lib.sh"
# shellcheck source=bin/fm-mac-load-lib.sh
. "$SCRIPT_DIR/fm-mac-load-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-project-origin-lib.sh
. "$SCRIPT_DIR/fm-project-origin-lib.sh"
# shellcheck source=bin/fm-projects-lib.sh
. "$SCRIPT_DIR/fm-projects-lib.sh"
# bin/fm-task-inbox-lib.sh creates $FM_HOME/state when sourced, so the two
# verbs that write steering records source it lazily only after the worker
# record they write beside is proven to exist.

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
validate_home() {
  [ -d "$TARGET_HOME" ] && [ ! -L "$TARGET_HOME" ] || die "execution home is unavailable or unsafe"
  [ -f "$TARGET_HOME/.fm-exec-home" ] && [ ! -L "$TARGET_HOME/.fm-exec-home" ] || die "home is not a seeded execution home"
}

execution_session() {
  local session=fm-remote
  if [ -e "$TARGET_HOME/config/herdr-session" ] || [ -L "$TARGET_HOME/config/herdr-session" ]; then
    [ -f "$TARGET_HOME/config/herdr-session" ] && [ ! -L "$TARGET_HOME/config/herdr-session" ] || die "unsafe execution home session"
    session=$(tr -d '[:space:]' < "$TARGET_HOME/config/herdr-session")
  fi
  case "$session" in ''|*[!A-Za-z0-9._-]*) die "invalid execution home session" ;; esac
  printf '%s\n' "$session"
}

endpoint() {
  local id=$1 session
  fm_backend_validate_task_endpoint "$TARGET_HOME/state/$id.meta" "$id" || die "invalid worker endpoint"
  if [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ]; then
    session=$(execution_session)
    case "$FM_BACKEND_VALIDATED_TARGET" in "$session":?*) ;; *) die "worker endpoint is outside the execution home session" ;; esac
  fi
}

worker_endpoint_require() {  # <id>; sets WORKER_BACKEND/WORKER_TARGET
  local id=$1
  case "$id" in ''|*[!A-Za-z0-9._-]*|*..*) die "invalid task id" ;; esac
  validate_home
  [ -f "$TARGET_HOME/state/$id.meta" ] && [ ! -L "$TARGET_HOME/state/$id.meta" ] || die "no worker $id in execution home"
  [ -z "$(fm_meta_get "$TARGET_HOME/state/$id.meta" remote_host)" ] && [ -z "$(fm_meta_get "$TARGET_HOME/state/$id.meta" remote_route)" ] \
    || die "worker $id is itself remotely placed; refusing a nested hop"
  endpoint "$id"
  WORKER_BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  WORKER_TARGET=$FM_BACKEND_VALIDATED_TARGET
}

worker_send_stdin() {  # <id> [fire-and-forget|until-rung]; message on stdin
  local id=$1 delivery_mode=${2:-} message rec ring_rc=0 meta meta_lock
  case "$delivery_mode" in ''|fire-and-forget|until-rung) ;; *) die "invalid send delivery mode" ;; esac
  meta="$TARGET_HOME/state/$id.meta"
  worker_endpoint_require "$id"
  IFS= read -r -d '' message < /dev/stdin || :
  [[ $message == *[![:space:]]* ]] || die "remote steer message must be nonempty"
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$SCRIPT_DIR/fm-task-inbox-lib.sh"
  meta_lock=$(fm_meta_lock_path "$meta") || die "worker metadata lock path is invalid"
  fm_task_inbox_lock_acquire "$meta_lock" \
    || die "worker endpoint metadata could not be locked for final delivery validation"
  if ! endpoint "$id"; then
    fm_lock_release "$meta_lock"
    die "invalid worker endpoint"
  fi
  if ! rec=$(fm_task_inbox_write_idempotent "$TARGET_HOME/state" "$id" "$message" "$delivery_mode"); then
    fm_lock_release "$meta_lock"
    die "steering-inbox record could not be written under $TARGET_HOME/state/$id.inbox"
  fi
  fm_lock_release "$meta_lock"
  case "$rec" in
    */handled/*)
      printf 'notice: this steer was already delivered and acknowledged at %s; nothing re-rung\n' "$rec" >&2
      return 0
      ;;
  esac
  if [ "$delivery_mode" = until-rung ]; then
    fm_task_inbox_ring_until_rung "$WORKER_BACKEND" "$WORKER_TARGET" "$rec" "fm-$id" || ring_rc=$?
  else
    fm_task_inbox_ring "$WORKER_BACKEND" "$WORKER_TARGET" "$rec" "fm-$id" || ring_rc=$?
  fi
  case "$ring_rc" in
    1) printf 'notice: doorbell skipped (composer visibly holds pending text); the steer is durably recorded at %s\n' "$rec" >&2 ;;
    2) printf 'notice: doorbell did not reach %s; the steer is durably recorded at %s\n' "$WORKER_TARGET" "$rec" >&2 ;;
    3) printf 'notice: doorbell not typed because the agent in %s has exited; the steer is durably recorded at %s for recovery\n' "$WORKER_TARGET" "$rec" >&2 ;;
  esac
}

worker_resolve_stdin() {  # <id>; resolved status lines on stdin
  local id=$1 status line closes=() appended=0
  worker_endpoint_require "$id"
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  status="$TARGET_HOME/state/$id.status"
  [ ! -L "$status" ] || die "worker status log is a symlink"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *[[:cntrl:]]*) die "resolved line carries a control character" ;; esac
    [ "$(status_line_verb "$line")" = resolved ] && [ -n "$(_fm_decision_key "$line" '')" ] \
      || die "only keyed resolved lines may be appended"
    closes+=("$line")
  done
  [ "${#closes[@]}" -gt 0 ] || die "resolve-stdin requires at least one resolved line"
  for line in "${closes[@]}"; do
    if [ -f "$status" ] && grep -Fqx -- "$line" "$status"; then continue; fi
    printf '%s\n' "$line" >> "$status" || die "cannot append to worker status log"
    appended=$((appended + 1))
  done
  printf 'resolved appended=%s\n' "$appended"
}

worker_key() {  # <id> <key>
  worker_endpoint_require "$1"
  FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-send.sh" "$1" --key "$2"
}

worker_ring() {  # <id> [expected-label]; doorbell line on stdin; prints ring=<rc>
  local id=$1 label=${2:-} line ring_rc=0
  meta="$TARGET_HOME/state/$id.meta"
  worker_endpoint_require "$id"
  IFS= read -r -d '' line < /dev/stdin || :
  [[ $line == *[![:space:]]* ]] || die "ring doorbell line must be nonempty"
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$SCRIPT_DIR/fm-task-inbox-lib.sh"
  fm_task_inbox_ring_line "$WORKER_BACKEND" "$WORKER_TARGET" "$line" "$label" || ring_rc=$?
  printf 'ring=%s\n' "$ring_rc"
}

worker_ring_record() {
  local id=$1 record=$2 rec ring_rc=0
  worker_endpoint_require "$id"
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$SCRIPT_DIR/fm-task-inbox-lib.sh"
  fm_task_inbox_seq_of "$record" >/dev/null || die "invalid steering-inbox record name"
  rec="$(fm_task_inbox_dir "$TARGET_HOME/state" "$id")/$record"
  if [ -f "$rec" ] && [ "$(fm_task_inbox_delivery_mode "$rec")" = until-rung ]; then
    fm_task_inbox_ring_until_rung "$WORKER_BACKEND" "$WORKER_TARGET" "$rec" "fm-$id" || ring_rc=$?
  fi
  printf 'ring=%s\n' "$ring_rc"
}

worker_control_hop() {  # <id> <verb> [control args]
  local id=$1 verb=$2 session
  shift 2
  worker_endpoint_require "$id"
  if [ "$WORKER_BACKEND" = herdr ]; then
    session=$(execution_session)
    HERDR_SESSION="$session" FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-control.sh" "$id" "$verb" "$@"
  else
    FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-control.sh" "$id" "$verb" "$@"
  fi
  route "$id"
}

worker_teardown_result() {
  local id=$1 archive="$TARGET_HOME/state/status-archive" file endpoint result
  file="$archive/$id/result"
  [ ! -L "$archive" ] && [ ! -L "$archive/$id" ] && [ -f "$file" ] && [ ! -L "$file" ] || return 0
  endpoint=$(fm_meta_get "$file" endpoint)
  result=$(fm_meta_get "$file" result)
  case "$endpoint" in ''|*[[:space:][:cntrl:]]*) return 0 ;; esac
  case "$result" in accepted|failed|dropped|missing) printf 'task-result %s %s\n' "$endpoint" "$result" ;; esac
}

worker_teardown() {  # <id> [--force]
  local id=$1 force=${2:-} rc=0
  local -a args
  case "$id" in ''|*[!A-Za-z0-9._-]*|*..*) die "invalid task id" ;; esac
  validate_home
  if [ ! -e "$TARGET_HOME/state/$id.meta" ] && [ ! -L "$TARGET_HOME/state/$id.meta" ]; then
    printf 'teardown=absent\n'
    worker_teardown_result "$id"
    return 0
  fi
  worker_endpoint_require "$id"
  args=("$id")
  [ -z "$force" ] || args+=(--force)
  if [ "$WORKER_BACKEND" = herdr ]; then
    HERDR_SESSION="$(execution_session)" FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-teardown.sh" "${args[@]}" >&2 || rc=$?
  else
    FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-teardown.sh" "${args[@]}" >&2 || rc=$?
  fi
  case "$rc" in
    0|4)
      printf 'teardown=done rc=%s\n' "$rc"
      worker_teardown_result "$id"
      ;;
  esac
  return "$rc"
}

worker_crew_state() {
  worker_endpoint_require "$1"
  FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-worker-state.sh" "$@"
}

worker_fleet() {
  local meta id backend target harness tail busy hash agent_state oldest age inbox ci_inbox pending_ci
  validate_home
  [ -d "$TARGET_HOME/state" ] && [ ! -L "$TARGET_HOME/state" ] || return 0
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$SCRIPT_DIR/fm-task-inbox-lib.sh"
  for meta in "$TARGET_HOME/state/"*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=$(basename "$meta" .meta)
    case "$id" in ''|*[!A-Za-z0-9._-]*|*..*) continue ;; esac
    if ! fm_backend_validate_task_endpoint "$meta" "$id" 2>/dev/null; then
      printf '%s\tunknown\tunknown\t-\n' "$id"
      continue
    fi
    backend=$FM_BACKEND_VALIDATED_BACKEND
    target=$FM_BACKEND_VALIDATED_TARGET
    harness=$(fm_meta_get "$meta" harness)
    agent_state=$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)
    case "$agent_state" in alive|dead|missing|ambiguous|unreadable|unverified) ;; *) agent_state=unknown ;; esac
    if tail=$(fm_backend_capture "$backend" "$target" 40 "fm-$id" 2>/dev/null | head -c 65536); then
      [ "${PIPESTATUS[0]}" -eq 0 ] || tail=
    else
      tail=
    fi
    busy=$(fm_busy_classify_meta "$meta" "$id" "$TARGET_HOME/state" "$tail" 2>/dev/null || true)
    busy=${busy%% *}
    case "$busy" in busy|idle) ;; *) busy=unknown ;; esac
    if [ -n "$tail" ]; then
      hash=$(fm_pane_stale_hash "$backend" "$harness" "$target" "fm-$id" "$tail" 2>/dev/null || true)
      case "$hash" in ''|*[!0-9a-f]*) hash=- ;; esac
    else
      hash=-
    fi
    inbox=-
    if oldest=$(fm_task_inbox_oldest_unhandled "$TARGET_HOME/state" "$id" ordinary); then
      age=$(fm_path_age "$oldest")
      inbox="${oldest##*/}:$age"
    fi
    ci_inbox=-
    if pending_ci=$(fm_task_inbox_latest_until_rung "$TARGET_HOME/state" "$id"); then
      age=$(fm_path_age "$pending_ci")
      ci_inbox="${pending_ci##*/}:$age"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$agent_state" "$busy" "$hash" "$inbox" "$ci_inbox"
  done
}

worker_done_gate() {  # <id> <done line>
  local id=$1 line=$2 meta state wt project kind mode
  [[ $line == *[![:space:]]* ]] || die "done line must be nonempty"
  worker_endpoint_require "$id"
  state="$TARGET_HOME/state"
  meta="$state/$id.meta"
  wt=$(fm_meta_get "$meta" worktree)
  project=$(fm_meta_get "$meta" project)
  kind=$(fm_meta_get "$meta" kind)
  mode=$(fm_meta_get "$meta" mode)
  if refusal=$(fm_dod_accept_ship_done "$kind" "$mode" "$wt" "$project" "$line" "$state" "$id" "$meta"); then
    printf 'ok\n'
  else
    [ -n "$refusal" ] || refusal='ship done gates did not pass'
    printf 'refused: %s\n' "$refusal"
    return 1
  fi
}

# Defers on every heavy-worker gate the host-local fm-spawn.sh applies, because
# a deferral met only at launch arrives after the parent published its record.
admit_heavy_gates() {  # <id>
  local id=$1 config loadavg
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  config=$(fm_project_capacity_config_dir "$TARGET_HOME" "$TARGET_HOME/config") || die "the root home that declares host limits cannot be resolved"
  if fm_mac_load_gate_active; then
    fm_mac_load_config "$config" || die "host load declaration is unreadable ($FM_MAC_LOAD_ERROR)"
    fm_mac_heavy_count "$TARGET_HOME/state" "$id" || die "host task records cannot all be read to count heavy workers ($FM_MAC_LOAD_ERROR)"
    if [ "$FM_MAC_HEAVY_COUNT" -ge "$FM_MAC_HEAVY_LIMIT" ]; then
      printf 'defer: host already runs %s heavy worker(s) at its limit %s (%s)\n' "$FM_MAC_HEAVY_COUNT" "$FM_MAC_HEAVY_LIMIT" "$FM_MAC_HEAVY_IDS"
      return "$FM_MAC_LOAD_DEFER_EXIT"
    fi
  fi
  if fm_linux_load_gate_active "$config"; then
    fm_linux_load_config "$config" || die "host load declaration is unreadable ($FM_LINUX_LOAD_ERROR)"
    loadavg=$(fm_mac_loadavg_5min) || die "host five-minute load average cannot be read; refusing a heavy start rather than guessing it"
    if fm_linux_load_high "$loadavg"; then
      printf 'defer: host five-minute load average is %s (limit %s)\n' "$loadavg" "$FM_LINUX_LOAD_LIMIT"
      return "$FM_LINUX_LOAD_DEFER_EXIT"
    fi
    fm_linux_heavy_count "$TARGET_HOME/state" "$id" "$config" || die "host task records cannot all be read to count heavy workers ($FM_LINUX_LOAD_ERROR)"
    if [ "$FM_LINUX_HEAVY_COUNT" -ge "$FM_LINUX_HEAVY_LIMIT" ]; then
      printf 'defer: host already runs %s heavy worker(s) at its limit %s (%s)\n' "$FM_LINUX_HEAVY_COUNT" "$FM_LINUX_HEAVY_LIMIT" "$FM_LINUX_HEAVY_IDS"
      return "$FM_LINUX_LOAD_DEFER_EXIT"
    fi
  fi
}

worker_admit() {  # <id> <project>
  local id=$1 project=$2 config room_config holders limit loadavg state meta kind pname sib
  local -a states
  case "$id" in ''|*[!A-Za-z0-9._-]*|*..*) die "invalid task id" ;; esac
  case "$project" in ''|.|-*|*[!A-Za-z0-9._-]*|*..*) die "invalid project name" ;; esac
  validate_home
  config="$TARGET_HOME/config"
  if fm_project_capacity_lookup "$config" "$project"; then
    limit=$FM_PROJECT_CAPACITY
  else
    [ -z "${FM_PROJECT_CAPACITY_ERROR:-}" ] || die "host capacity declaration is unreadable ($FM_PROJECT_CAPACITY_ERROR)"
    limit=
  fi
  states=("$TARGET_HOME/state")
  if ! fm_linux_sibling_homes "$config"; then
    die "host sibling declaration is unreadable ($FM_LINUX_SIBLING_ERROR)"
  fi
  for sib in ${FM_LINUX_SIBLINGS[@]+"${FM_LINUX_SIBLINGS[@]}"}; do
    states+=("$sib/state")
  done
  holders=0
  for state in "${states[@]}"; do
    [ -d "$state" ] || [ ! -e "$state" ] || die "host sibling state is unavailable: $state"
    [ -d "$state" ] || continue
    for meta in "$state/"*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      [ "$meta" != "$state/$id.meta" ] || continue
      kind=$(fm_meta_get "$meta" kind 2>/dev/null || true)
      [ -z "$(fm_meta_get "$meta" pr 2>/dev/null || true)" ] || continue
      pname=$(fm_meta_get "$meta" project 2>/dev/null || true)
      pname=${pname##*/}
      [ "$pname" = "$project" ] || continue
      holders=$((holders + 1))
    done
  done
  if [ -n "$limit" ] && [ "$holders" -ge "$limit" ]; then
    printf 'defer: host already holds %s %s worker(s) at its declared limit %s\n' "$holders" "$project" "$limit"
    return "$FM_PROJECT_CAPACITY_DEFER_EXIT"
  fi
  if ! fm_mac_load_config "$config"; then
    die "host load declaration is unreadable ($FM_MAC_LOAD_ERROR)"
  fi
  if ! loadavg=$(fm_mac_loadavg_5min); then
    die "host five-minute load average cannot be read; refusing a heavy start rather than guessing it"
  fi
  if fm_mac_load_high "$loadavg"; then
    printf 'defer: host five-minute load average is %s (limit %s)\n' "$loadavg" "$FM_MAC_LOAD_LIMIT"
    return "$FM_MAC_LOAD_DEFER_EXIT"
  fi
  admit_heavy_gates "$id" || return $?
  room_config=$(fm_project_capacity_config_dir "$TARGET_HOME" "$config") || die "the root home that declares host limits cannot be resolved"
  fm_host_room "$TARGET_HOME/state" "$id" "$room_config" || die "host room cannot be read ($FM_HOST_ROOM_ERROR)"
  printf 'admit project=%s holders=%s load=%s load_limit=%s heavy_free=%s heavy_limit=%s\n' "$project" "${holders}${limit:+/$limit}" "$loadavg" "$FM_HOST_ROOM_LOAD_LIMIT" "$FM_HOST_ROOM_FREE" "$FM_HOST_ROOM_HEAVY_LIMIT"
}

worker_ensure_project() {  # <project> <mode>; origin line (empty when unknown) then registry line on stdin
  local project=$1 mode=$2 origin registry_line dest stage existing registry
  case "$project" in ''|.|-*|*[!A-Za-z0-9._-]*|*..*) die "invalid project name" ;; esac
  case "$mode" in no-mistakes|direct-PR) ;; *) die "project $project has unsupported remote mode: $mode" ;; esac
  validate_home
  IFS= read -r origin || die "ensure-project requires the project origin on stdin"
  IFS= read -r registry_line || die "ensure-project requires the project registry line on stdin"
  [ -z "$origin" ] || fm_project_origin_safe "$origin" || die "project $project origin is not an accepted clone URL: $origin"
  case "$registry_line" in "- $project "*|'{'*) ;; *) die "project $project registry record is malformed" ;; esac
  [ ! -L "$TARGET_HOME/projects" ] && [ ! -L "$TARGET_HOME/data" ] || die "unsafe execution home directory"
  dest="$TARGET_HOME/projects/$project"
  if [ -e "$dest" ] || [ -L "$dest" ]; then
    [ -d "$dest" ] && [ ! -L "$dest" ] && [ -d "$dest/.git" ] || die "project destination exists but is not a safe clone: $dest"
    existing=$(git -C "$dest" remote get-url origin 2>/dev/null || true)
    [ -z "$origin" ] || fm_origin_same "$existing" "$origin" || die "project $project origin differs from the requested route"
    printf 'project=%s clone=present\n' "$project"
  else
    [ -n "$origin" ] || die "project $project has no clone in the execution home and no origin to clone it from; give its local clone an origin remote or seed it with bin/fm-remote-home-seed.sh --exec $project=<origin-url>"
    mkdir -p "$TARGET_HOME/projects" || die "cannot create the execution home projects directory"
    stage=$(mktemp -d "$TARGET_HOME/projects/.clone-$project.XXXXXX") || die "cannot create clone staging directory"
    if ! git clone --no-local --quiet -- "$origin" "$stage/clone"; then
      rm -rf -- "$stage"
      die "could not clone project $project on the remote host"
    fi
    if [ "$mode" = no-mistakes ]; then
      if ! command -v no-mistakes >/dev/null 2>&1 || ! (cd "$stage/clone" && no-mistakes init >/dev/null && no-mistakes doctor >/dev/null); then
        rm -rf -- "$stage"
        die "no-mistakes initialization failed for project $project"
      fi
    fi
    if [ -e "$dest" ] || [ -L "$dest" ] || ! mv -- "$stage/clone" "$dest"; then
      rm -rf -- "$stage"
      [ -d "$dest/.git" ] || die "cannot install the project clone"
    else
      rm -rf -- "$stage"
    fi
    printf 'project=%s clone=created\n' "$project"
  fi
  registry=$(fm_projects_file "$TARGET_HOME/data")
  mkdir -p "$TARGET_HOME/data" || die "cannot create the execution home data directory"
  case "$registry" in
    *.json)
      case "$registry_line" in
        '{'*) rec=$registry_line ;;
        *)
          rec_tmp="$TARGET_HOME/state/ensure-record.tmp.$$"
          printf '%s\n' "$registry_line" > "$rec_tmp" \
            || die "cannot record the project in the execution home registry"
          rec=$(fm_projects_record_json "$rec_tmp" "$project")
          rc=$?
          rm -f -- "$rec_tmp"
          [ "$rc" -eq 0 ] || die "project $project registry line is malformed"
          ;;
      esac
      fm_projects_receive_record "$TARGET_HOME/data" "$project" "$rec" \
        || die "cannot record the project in the execution home registry"
      ;;
    *)
      [ ! -L "$registry" ] || die "execution home project registry is a symlink"
      if ! fm_projects_lookup "$registry" "$project" >/dev/null 2>&1; then
        printf '%s\n' "$registry_line" >> "$registry" || die "cannot record the project in the execution home registry"
      fi
      ;;
  esac
}

route() {
  local id=$1 meta="$TARGET_HOME/state/$1.meta" key value
  validate_home
  endpoint "$id"
  printf 'schema=fm-remote-worker-control.v1\nbackend=%s\ntarget=%s\n' "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET"
  for key in kind harness model effort claude_account worktree project herdr_session; do
    value=$(fm_meta_get "$meta" "$key")
    [ -z "$value" ] || printf '%s=%s\n' "$key" "$value"
  done
}

# One liveness plus endpoint block per task id, blank-line separated. A task
# whose own endpoint fails validation reports state=unknown instead of
# refusing the rest of the batch.
worker_states() {
  local id meta key value backend target block_state scan
  validate_home
  [ "$#" -ge 1 ] || die "states requires at least one task id"
  for id in "$@"; do
    case "$id" in ''|*[!A-Za-z0-9._-]*|*..*)
      printf 'id=%s\nstate=unknown\n\n' "$id"
      continue ;;
    esac
    meta="$TARGET_HOME/state/$id.meta"
    if [ ! -e "$meta" ] && [ ! -L "$meta" ]; then
      printf 'id=%s\nstate=missing\n\n' "$id"
      continue
    fi
    scan=$( ( endpoint "$id" 2>/dev/null ) && printf 'backend=%s\ntarget=%s\n' "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET" ) || scan=
    backend=$(printf '%s\n' "$scan" | sed -n 's/^backend=//p')
    target=$(printf '%s\n' "$scan" | sed -n 's/^target=//p')
    if [ -z "$backend" ] || [ -z "$target" ]; then
      printf 'id=%s\nstate=unknown\n\n' "$id"
      continue
    fi
    block_state=$(fm_backend_agent_state "$backend" "$target" 2>/dev/null || true)
    [ -n "$block_state" ] || block_state=unknown
    printf 'id=%s\nstate=%s\nbackend=%s\ntarget=%s\n' "$id" "$block_state" "$backend" "$target"
    for key in kind harness worktree project herdr_session; do
      value=$(fm_meta_get "$meta" "$key")
      [ -z "$value" ] || printf '%s=%s\n' "$key" "$value"
    done
    printf '\n'
  done
}

# Read-only liveness of the execution home's Herdr session. After a host
# reboot the session is gone while the task records survive, so the
# supervisor asks here instead of inferring it from one task's pane.
# Prints session=<name> and exists=<yes|no|unknown>; unknown is never proof.
worker_session() {
  local session sessions
  validate_home
  session=$(execution_session)
  printf 'session=%s\n' "$session"
  if ! command -v herdr >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    printf 'exists=unknown\n'
    return 0
  fi
  if ! sessions=$(herdr session list --json 2>/dev/null); then
    printf 'exists=unknown\n'
    return 0
  fi
  if printf '%s' "$sessions" | jq -e --arg want "$session" \
    '.sessions[]? | select(.name == $want and .running == true)' >/dev/null 2>&1; then
    printf 'exists=yes\n'
  else
    printf 'exists=no\n'
  fi
}

# Read-only free space on the filesystem holding the execution home, so the
# supervisor can warn before a full disk kills the host's workers.
# Prints mount=<path>, free_mb=<1024-byte MB>, and free_pct=<percent free>.
worker_disk() {
  local line avail cap mount
  validate_home
  line=$(df -Pk "$TARGET_HOME" 2>/dev/null | awk 'NR==2') || die "disk space cannot be read for the execution home"
  [ -n "$line" ] || die "disk space cannot be read for the execution home"
  avail=$(printf '%s' "$line" | awk '{print $4}')
  cap=$(printf '%s' "$line" | awk '{print $5}')
  mount=$(printf '%s' "$line" | awk '{$1=$2=$3=$4=$5=""; sub(/^ +/, ""); print}')
  case "$avail" in ''|*[!0-9]*) die "disk space cannot be read for the execution home" ;; esac
  case "$cap" in *%) cap=${cap%\%} ;; *) die "disk space cannot be read for the execution home" ;; esac
  case "$cap" in ''|*[!0-9]*) die "disk space cannot be read for the execution home" ;; esac
  [ -n "$mount" ] || die "disk space cannot be read for the execution home"
  printf 'mount=%s\nfree_mb=%s\nfree_pct=%s\n' "$mount" "$((avail / 1024))" "$((100 - cap))"
}

# Mutates nothing, so the parent asks before it publishes a task record.
claude_account_check() {  # <harness> <model|-> <account>
  local harness=$1 model=$2 account=$3
  validate_home
  [ "$model" != - ] || model=
  fm_claude_account_select "$harness" "$TARGET_HOME/config" "$model" "$account" >/dev/null || exit 1
  printf 'claude_account=%s\n' "$account"
}

fill_task_sections() {  # <scaffold> <intent-file> <spec-file>
  awk -v intent="$2" -v spec="$3" '
    $0 == "{TASK}" { while ((getline line < intent) > 0) print line; close(intent); next }
    $0 == "{ORCHESTRATOR_SPEC}" || $0 == "{FIRSTMATE_SPEC}" { while ((getline line < spec) > 0) print line; close(spec); next }
    { print }
  ' "$1"
}

worker_stage_inputs() (  # <id>; tar archive of inputs/ on stdin
  local id=$1 temp task_data name
  case "$id" in ''|.|-*|*[!A-Za-z0-9._-]*|*..*) die "invalid task id" ;; esac
  validate_home
  task_data="$TARGET_HOME/data/$id"
  [ ! -L "$TARGET_HOME/data" ] && [ ! -L "$task_data" ] || die "unsafe task data directory"
  temp=$(mktemp -d "${TMPDIR:-/tmp}/fm-remote-inputs.XXXXXX") || die "cannot create staging scratch"
  trap 'rm -rf -- "$temp"' EXIT
  head -c 1048577 > "$temp/archive"
  [ "$(wc -c < "$temp/archive")" -le 1048576 ] || die "inputs archive exceeds size limit"
  tar -tf "$temp/archive" > "$temp/names" || die "inputs archive is unreadable"
  [ -s "$temp/names" ] || die "inputs archive is empty"
  while IFS= read -r name; do
    case "$name" in inputs|inputs/*) ;; *) die "inputs archive holds a path outside inputs/: $name" ;; esac
    case "/$name/" in */../*) die "inputs archive holds a path traversal: $name" ;; esac
  done < "$temp/names"
  mkdir "$temp/stage"
  tar -xf "$temp/archive" -C "$temp/stage" || die "inputs archive cannot be extracted"
  [ "$(find "$temp/stage" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ] && [ -d "$temp/stage/inputs" ] && [ ! -L "$temp/stage/inputs" ] || die "inputs archive must hold only inputs/"
  [ -z "$(find "$temp/stage" ! -type f ! -type d -print -quit)" ] || die "inputs archive holds a link or special file"
  chmod -R u+rwX,go-rwx "$temp/stage/inputs"
  mkdir -p "$task_data" || die "cannot create task data directory"
  if [ -e "$task_data/inputs" ] || [ -L "$task_data/inputs" ]; then mv -- "$task_data/inputs" "$temp/previous" || die "cannot replace the staged inputs"; fi
  mv -- "$temp/stage/inputs" "$task_data/inputs" || die "cannot install the staged inputs"
  printf 'inputs=staged\n'
)

worker_update_brief() (  # <id>; replacement brief on stdin
  local id=$1 temp task_data mode_new mode_old
  worker_endpoint_require "$id"
  task_data="$TARGET_HOME/data/$id"
  [ ! -L "$TARGET_HOME/data" ] && [ ! -L "$task_data" ] || die "unsafe task data directory"
  [ -f "$task_data/brief.md" ] && [ ! -L "$task_data/brief.md" ] && [ -f "$task_data/brief.scaffold" ] && [ ! -L "$task_data/brief.scaffold" ] \
    || die "worker $id has no host brief that can take an update"
  temp=$(mktemp -d "${TMPDIR:-/tmp}/fm-remote-brief.XXXXXX") || die "cannot create update scratch"
  trap 'rm -rf -- "$temp"' EXIT
  head -c 1048577 > "$temp/input"
  [ "$(wc -c < "$temp/input")" -le 1048576 ] || die "brief exceeds size limit"
  fm_brief_task_content_valid "$temp/input" || die "brief task sections are invalid"
  fm_brief_task_placeholders_present "$temp/input" && die "brief contains unfilled task placeholders"
  mode_new=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$temp/input" | head -n 1)
  mode_old=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$task_data/brief.md" | head -n 1)
  [ "$mode_new" = "$mode_old" ] || die "a brief update cannot change the delivery mode"
  fm_brief_task_intent_body "$temp/input" > "$temp/intent"
  fm_brief_task_spec_body "$temp/input" > "$temp/spec"
  [ -s "$temp/intent" ] && [ -s "$temp/spec" ] || die "both task sections are required"
  fill_task_sections "$task_data/brief.scaffold" "$temp/intent" "$temp/spec" > "$task_data/.brief.md.update" || die "cannot render the updated brief"
  mv -- "$task_data/.brief.md.update" "$task_data/brief.md" || die "cannot publish the updated brief"
  printf 'brief=updated\n'
)

remote_launch_finish() {
  local rc=$1 temp=$2 task_data=$3 meta=$4 journal=$5 spawn_attempted=$6 data_existed=$7 marker=$8
  shift 8
  if [ "$rc" -gt 0 ] && [ "$rc" -lt 124 ] &&
    { [ "$spawn_attempted" = 0 ] || [ "$rc" -eq 75 ] || [ -f "$temp/prelaunch-failure" ]; } &&
    [ ! -e "$meta" ] && [ ! -L "$meta" ] && [ ! -e "$journal" ] && [ ! -L "$journal" ] &&
    [ -n "$marker" ] && [ -f "$task_data/launch-marker" ] && [ ! -L "$task_data/launch-marker" ] &&
    [ "$(cat "$task_data/launch-marker")" = "$marker" ]; then
    if rm -f -- "$task_data/brief.md" "$task_data/brief.scaffold" "$task_data/launch-brief.md" "$task_data/launch-marker" "$@"; then
      [ "$data_existed" = 1 ] || rmdir -- "$task_data" 2>/dev/null || true
      printf 'launch=rolled-back\n'
      [ "$rc" -eq 75 ] || rc=76
    else
      printf 'error: could not remove files from the failed launch\n' >&2
      rc=1
    fi
  elif [ "$rc" -eq 75 ]; then
    rc=1
  fi
  rm -rf -- "$temp"
  exit "$rc"
}

launch() (
  local id=$1 project=$2 kind=$3 mode=$4 yolo=$5 prefix=$6 base=$7 harness=$8 model=$9
  shift 9
  local effort=$1 backend=$2 account=${3:-} temp session out rc first_error contract token forge=none shape='' pr=auto data_existed=0
  local worker_name task_data meta journal path project_clone spawn_attempted=0 dispatch_file='' marker=''
  local -a brief_args spawn_args contract_fields
  validate_home
  case "$id" in ''|.|-*|*[!A-Za-z0-9._-]*|*..*) die "invalid task or project id" ;; esac
  case "$project" in ''|.|-*|*[!A-Za-z0-9._-]*|*..*) die "invalid task or project id" ;; esac
  task_data="$TARGET_HOME/data/$id"
  meta="$TARGET_HOME/state/$id.meta"
  journal="$TARGET_HOME/state/$id.herdr-presentation"
  [ ! -L "$TARGET_HOME/data" ] && [ ! -L "$task_data" ] || die "unsafe task data directory"
  [ ! -e "$task_data/brief.md" ] && [ ! -L "$task_data/brief.md" ] || die "task brief already exists"
  if [ -f "$TARGET_HOME/config/worker-dispatch.json" ]; then dispatch_file="$task_data/dispatch-resolution.json"; fi
  for path in "$meta" "$journal" "$task_data/launch-brief.md" ${dispatch_file:+"$dispatch_file"}; do
    [ ! -e "$path" ] && [ ! -L "$path" ] || die "task already has launch state: $path"
  done
  [ ! -e "$task_data" ] || data_existed=1
  case "$backend" in herdr|rex) ;; *) die "unsupported remote backend" ;; esac
  case "$kind:$mode:$yolo" in scout:-:-|ship:no-mistakes:on|ship:no-mistakes:off|ship:direct-PR:on|ship:direct-PR:off|ship:local-only:on|ship:local-only:off) ;; *) die "invalid task delivery contract" ;; esac
  temp=$(mktemp -d "${TMPDIR:-/tmp}/fm-remote-worker.XXXXXX") || die "cannot create launch scratch"
  trap 'remote_launch_finish "$?" "$temp" "$task_data" "$meta" "$journal" "$spawn_attempted" "$data_existed" "$marker" ${dispatch_file:+"$dispatch_file"}' EXIT
  project_clone="$TARGET_HOME/projects/$project"
  [ -d "$project_clone" ] && [ ! -L "$project_clone" ] || die "project is unavailable in execution home"
  head -c 1048577 > "$temp/input"
  [ "$(wc -c < "$temp/input")" -le 1048576 ] || die "brief exceeds size limit"
  worker_name=$(fm_worker_name_from_brief "$id" "$temp/input") || die "brief worker name is invalid"
  fm_brief_require_herdr_lab "$temp/input" || return 1
  fm_brief_task_content_valid "$temp/input" || die "brief task sections are invalid"
  fm_brief_task_placeholders_present "$temp/input" && die "brief contains unfilled task placeholders"
  fm_brief_task_intent_body "$temp/input" > "$temp/intent"
  fm_brief_task_spec_body "$temp/input" > "$temp/spec"
  [ -s "$temp/intent" ] && [ -s "$temp/spec" ] || die "both task sections are required"
  brief_args=("$id" "$project")
  spawn_args=("$id" "$project_clone" --local)
  if [ "$kind" = scout ]; then
    brief_args+=(--scout)
    spawn_args+=(--scout)
  else
    contract=$(grep '^Delivery contract: mode=' "$temp/input" || true)
    case "$contract" in *$'\n'*|'') die "brief delivery contract is missing or ambiguous" ;; esac
    read -r -a contract_fields <<< "$contract"
    [ "${contract_fields[2]:-}" = "mode=$mode" ] || die "brief delivery mode does not match launch"
    for token in "${contract_fields[@]:3}"; do
      case "$token" in forge=*) forge=${token#forge=} ;; shape=*) shape=${token#shape=} ;; pr=*) pr=${token#pr=} ;; *) die "unsupported brief delivery field" ;; esac
    done
    brief_args+=(--mode "$mode" --branch-prefix "$prefix" --forge "$forge" --pr "$pr")
    [ -z "$shape" ] || brief_args+=(--shape "$shape")
    spawn_args+=(--mode "$mode" --yolo "$yolo" --branch-prefix "$prefix")
  fi
  if fm_brief_has_herdr_lab "$temp/input"; then brief_args+=(--herdr-lab); fi
  if [ "$base" != - ]; then brief_args+=(--base-branch "$base"); spawn_args+=(--base-branch "$base"); fi
  spawn_args+=(--harness "$harness" --backend "$backend" --dispatch-override 'selected by the parent home')
  [ "$model" = - ] || spawn_args+=(--model "$model")
  [ "$effort" = - ] || spawn_args+=(--effort "$effort")
  [ -z "$account" ] || spawn_args+=(--claude-account "$account")
  mkdir -p "$task_data" || die "cannot create task data directory"
  marker=${temp##*/}
  if ! (set -C; printf '%s\n' "$marker" > "$task_data/launch-marker") 2>/dev/null; then
    marker=
    die "task launch marker already exists"
  fi
  if [ -e "$task_data/brief.md" ] || [ -L "$task_data/brief.md" ]; then
    marker=
    die "task brief already exists"
  fi
  FM_HOME="$TARGET_HOME" FM_ROOT_OVERRIDE="${SCRIPT_DIR%/bin}" FM_BRIEF_HERDR_ROOT="${SCRIPT_DIR%/bin}" \
    FM_BRIEF_PROJECT_CLONE="$project_clone" FM_BRIEF_WORKER_NAME="$worker_name" \
    "$SCRIPT_DIR/fm-brief.sh" "${brief_args[@]}" >&2 || die "host-local scaffold failed"
  cp -- "$task_data/brief.md" "$task_data/brief.scaffold"
  fill_task_sections "$task_data/brief.scaffold" "$temp/intent" "$temp/spec" > "$temp/brief"
  mv "$temp/brief" "$task_data/brief.md"
  if [ -n "$dispatch_file" ]; then
    FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-dispatch-resolve.sh" "$task_data/brief.md" --project "$project" >/dev/null || die "host-local dispatch resolution failed"
  fi
  session=$(execution_session)
  rc=0
  spawn_attempted=1
  out=$(FM_HOME="$TARGET_HOME" HERDR_SESSION="$session" FM_REMOTE_SPAWN_PRELAUNCH_RECEIPT="$temp/prelaunch-failure" \
    "$SCRIPT_DIR/fm-spawn.sh" "${spawn_args[@]}" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" >&2
    if [ "$rc" -ne 75 ]; then
      first_error=$(printf '%s\n' "$out" | awk '/^error:/ { print; exit }')
      printf 'error: host-local worker launch failed%s\n' "${first_error:+: $first_error}" >&2
    fi
    exit "$rc"
  fi
  route "$id"
)

case "${1:-}" in
  capabilities)
    case "$#:${2:-}" in 1:|2:worker-name) ;; *) die "unsupported capability" ;; esac
    validate_home
    printf '%s\n' 'fm-remote-worker-control.v2'
    ;;
  route)
    [ "$#" -eq 2 ] || die "route requires a task id"
    route "$2"
    ;;
  states)
    worker_states "${@:2}"
    ;;
  state)
    [ "$#" -eq 2 ] || die "state requires a task id"
    validate_home
    case "$2" in ''|*[!A-Za-z0-9._-]*|*..*) die "invalid task id" ;; esac
    if [ ! -e "$TARGET_HOME/state/$2.meta" ] && [ ! -L "$TARGET_HOME/state/$2.meta" ]; then printf 'missing\n'; exit 0; fi
    endpoint "$2"
    fm_backend_agent_state "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET"
    printf '\n'
    ;;
  capture)
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || die "capture requires a task id and optional line count"
    validate_home
    lines=${3:-20}
    case "$lines" in ''|*[!0-9]*|0) die "invalid capture line count" ;; esac
    [ "$lines" -le 100 ] || die "capture line count exceeds 100"
    endpoint "$2"
    fm_backend_capture "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET" "$lines" "fm-$2" | head -c 65536
    ;;
  launch)
    [ "$#" -eq 12 ] || [ "$#" -eq 13 ] || die "launch requires task, project, delivery and runtime arguments"
    shift
    launch "$@"
    ;;
  claude-account-check)
    [ "$#" -eq 4 ] || die "claude-account-check requires a harness, model and account"
    claude_account_check "$2" "$3" "$4"
    ;;
  ci-repository)
    [ "$#" -eq 2 ] || die "ci-repository requires a task id"
    worker_endpoint_require "$2"
    # shellcheck source=bin/fm-classify-lib.sh
    . "$SCRIPT_DIR/fm-classify-lib.sh"
    wait_ci_repository "$TARGET_HOME/state/$2.meta"
    ;;
  stage-inputs)
    [ "$#" -eq 2 ] || die "stage-inputs requires a task id"
    worker_stage_inputs "$2"
    ;;
  update-brief)
    [ "$#" -eq 2 ] || die "update-brief requires a task id"
    worker_update_brief "$2"
    ;;
  send-stdin)
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || die "send-stdin requires a task id and optional delivery mode"
    worker_send_stdin "$2" "${3:-}"
    ;;
  resolve-stdin)
    [ "$#" -eq 2 ] || die "resolve-stdin requires a task id"
    worker_resolve_stdin "$2"
    ;;
  key)
    [ "$#" -eq 3 ] || die "key requires a task id and key"
    worker_key "$2" "$3"
    ;;
  ring)
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || die "ring requires a task id and optional label"
    worker_ring "$2" "${3:-}"
    ;;
  ring-record)
    [ "$#" -eq 3 ] || die "ring-record requires a task id and record name"
    worker_ring_record "$2" "$3"
    ;;
  interrupt|exit)
    [ "$#" -eq 2 ] || die "$1 requires a task id"
    worker_control_hop "$2" "$1"
    ;;
  relaunch)
    [ "$#" -ge 2 ] || die "relaunch requires a task id"
    worker_control_hop "$2" relaunch "${@:3}"
    ;;
  spawn-relaunch)
    [ "$#" -ge 2 ] || die "spawn-relaunch requires a task id"
    id=$2
    worker_endpoint_require "$id"
    session=$(execution_session)
    HERDR_SESSION="$session" FM_HOME="$TARGET_HOME" "$SCRIPT_DIR/fm-spawn.sh" "$id" --relaunch "${@:3}" >&2
    route "$id"
    ;;
  teardown)
    [ "$#" -eq 2 ] || { [ "$#" -eq 3 ] && [ "$3" = --force ]; } || die "teardown requires a task id and optional --force"
    worker_teardown "$2" "${3:-}"
    ;;
  crew-state)
    [ "$#" -eq 2 ] || { [ "$#" -eq 3 ] && [[ "$3" == --after-steer=* ]]; } \
      || die "crew-state requires a task id and accepts --after-steer=<epoch>"
    worker_crew_state "${@:2}"
    ;;
  fleet)
    [ "$#" -eq 1 ] || die "fleet takes no arguments"
    worker_fleet
    ;;
  session)
    [ "$#" -eq 1 ] || die "session takes no arguments"
    worker_session
    ;;
  disk)
    [ "$#" -eq 1 ] || die "disk takes no arguments"
    worker_disk
    ;;
  done-gate)
    [ "$#" -eq 3 ] || die "done-gate requires a task id and done line"
    worker_done_gate "$2" "$3"
    ;;
  ensure-project)
    [ "$#" -eq 3 ] || die "ensure-project requires a project and mode"
    worker_ensure_project "$2" "$3"
    ;;
  admit)
    [ "$#" -eq 3 ] || die "admit requires a task id and project"
    worker_admit "$2" "$3"
    ;;
  *) die "unknown remote worker command" ;;
esac
