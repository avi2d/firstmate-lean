#!/usr/bin/env bash
# Usage: fm-tasks-axi.sh [<command> [args...]]
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-project-tiers-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-project-tiers-lib.sh"
# shellcheck source=bin/fm-project-owner-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-project-owner-lib.sh"
# shellcheck source=bin/fm-auto-dispatch-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-auto-dispatch-lib.sh"

usage() {
  cat <<'EOF'
Usage: fm-tasks-axi.sh [<command> [args...]]
       fm-tasks-axi.sh <command> --help
       fm-tasks-axi.sh add "<title>" --mint --prefix <project> [flags]
       fm-tasks-axi.sh add <project>-<number> "<title>" [flags]

Use --repo instead of --prefix to name the project when minting.
An explicit new ID must match the next free <project>-<number> ID.
create is an alias for add. Use fm-spawn.sh to dispatch queued work.
done (alias close) refuses a task whose state/<id>.meta still exists: the task
is in flight and its PR may be open. bin/fm-teardown.sh closes the row once
the work has landed.

This command addresses the current home's backlog and refuses --file.
Relative --to and --*-file values are resolved against the caller's
directory. --report is stored verbatim.
show (including view) and list decode stored hold reasons.
ready lists dispatchable queued work with priority 0-4.
ready --missing-priority lists dependency-cleared work that needs a priority.
ready --auto-dispatch lists only work at or above the priority this home
starts without the user's word: config/auto-dispatch-priority, default p1.
Use update <id> --priority none to clear priority on the Backlog.md backend.
update <id> --note <text> appends the text to the body as a new paragraph and
keeps the rest of the body; --body and --body-file replace the whole body, and
--note cannot be combined with them.

Data directory: FM_DATA_OVERRIDE, else $FM_HOME/data, else code-root data/.
EOF
}

fail() {
  printf 'fm-tasks-axi: %s\n' "$*" >&2
  exit 2
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CALLER_DIR=$(pwd)

absolute_from_caller() {  # <path-value>
  case "$1" in
    ''|-|/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

ARGS=()
path_value_next=0
for arg in "$@"; do
  if [ "$path_value_next" = 1 ]; then
    ARGS+=("$(absolute_from_caller "$arg")")
    path_value_next=0
    continue
  fi
  case "$arg" in
    --file|--file=*)
      fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
      ;;
    --start)
      case "${1:-}" in
        add|create)
          fail "add --start would place a row In flight with no dispatch record; add it Queued and let bin/fm-spawn.sh start it"
          ;;
      esac
      ARGS+=("$arg")
      ;;
    --to|--*-file)
      ARGS+=("$arg")
      path_value_next=1
      ;;
    --to=*|--*-file=*)
      ARGS+=("${arg%%=*}=$(absolute_from_caller "${arg#*=}")")
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
done

# update <id> --note <text> appends a paragraph to the body; the underlying update
# only has --body, which replaces the whole body.
note_update() {  # <update args...>
  local verb=$1 id=${2:-} arg note='' note_set=0 note_next=0
  local -a rest=()
  shift
  [ -n "$id" ] || fail "update needs a task id before --note"
  shift
  for arg in "$@"; do
    if [ "$note_next" = 1 ]; then
      note=$arg
      note_next=0
      continue
    fi
    case "$arg" in
      --note) note_set=1; note_next=1 ;;
      --note=*) note_set=1; note=${arg#--note=} ;;
      --body|--body=*|--body-file|--body-file=*|--archive-body)
        fail "--note appends to the body and cannot be combined with $arg; pass --body-file to replace the body"
        ;;
      *) rest+=("$arg") ;;
    esac
  done
  [ "$note_next" = 0 ] || fail "--note needs a value"
  [ "$note_set" = 1 ] || return 0
  if [ "${#rest[@]}" -gt 0 ]; then
    bash "$SCRIPT_DIR/fm-tasks-axi.sh" "$verb" "$id" "${rest[@]}" || exit $?
  fi
  FM_BACKLOG_TRANSITION_ERROR=
  fm_backlog_append_note "$DATA" "$id" "$note" || fail "${FM_BACKLOG_TRANSITION_ERROR:-could not append the note to $id}"
  printf 'ok: updated %s (note)\n' "$id"
  exit 0
}

case "${1:-}" in
  update|edit)
    for arg in "$@"; do
      case "$arg" in
        --note|--note=*) note_update ${ARGS[@]+"${ARGS[@]}"} ;;
      esac
    done
    ;;
  done|close)
    case "${2:-}" in
      ''|-*) ;;
      *)
        if [ -e "$STATE/$2.meta" ]; then
          fail "$2 still has a task record in $STATE, so it is in flight and its PR may be open; bin/fm-teardown.sh closes the row once the work has landed"
        fi
        ;;
    esac
    ;;
esac

# Every project an add names: its --repo and --prefix values, and the project
# part of an explicit <project>-<number> ID.
add_projects() {  # <add args...>
  local arg value_next=0 positional_seen=0 mint=0
  for arg in "$@"; do
    [ "$arg" = --mint ] && mint=1
  done
  for arg in "$@"; do
    if [ "$value_next" != 0 ]; then
      [ "$value_next" = project ] && printf '%s\n' "$arg"
      value_next=0
      continue
    fi
    case "$arg" in
      --repo=* | --prefix=*) printf '%s\n' "${arg#*=}" ;;
      --repo | --prefix) value_next=project ;;
      --mint | --queue | --json | -h | --help) ;;
      --*=*) ;;
      --*) value_next=skip ;;
      *)
        if [ "$mint" = 0 ] && [ "$positional_seen" = 0 ]; then
          case "$arg" in
            *-[0-9]*) printf '%s\n' "${arg%-*}" ;;
          esac
        fi
        positional_seen=1
        ;;
    esac
  done
}

if [[ ${1:-} = add || ${1:-} = create ]]; then
  while IFS= read -r add_project; do
    [ -n "$add_project" ] && [ "$add_project" != - ] || continue
    fm_project_owner_check "backlog add" "$add_project" "$FM_HOME" || exit 2
  done <<EOF
$(add_projects ${ARGS[@]+"${ARGS[@]:1}"})
EOF
fi

ready_owned_filter() {
  if [ "$OWNERS_FILTER" = 1 ]; then
    fm_project_owners_filter_ready
  else
    cat
  fi
}

AUTO_DISPATCH=0
if [ "${1:-}" = ready ]; then
  ready_command_args=()
  for arg in "${ARGS[@]}"; do
    if [ "$arg" = --auto-dispatch ]; then
      AUTO_DISPATCH=1
    else
      ready_command_args+=("$arg")
    fi
  done
  ARGS=("${ready_command_args[@]}")
  if [ "$AUTO_DISPATCH" = 1 ] && ! fm_auto_dispatch_read "$CONFIG"; then
    fail "fix or remove $FM_AUTO_DISPATCH_FILE to list work for automatic dispatch"
  fi
fi

auto_dispatch_filter() {
  if [ "$AUTO_DISPATCH" = 1 ]; then
    fm_auto_dispatch_filter_ready "$AUTO_DISPATCH_QUEUED"
  else
    cat
  fi
}

OWNERS_FILTER=0
if [ "${1:-}" = ready ]; then
  if ! fm_project_owners_read; then
    fail "fix or remove $FM_PROJECT_OWNERS_FILE to list ready work ($FM_PROJECT_OWNERS_ERROR)"
  fi
  fm_project_owners_foreign "$FM_HOME"
  [ -z "$FM_PROJECT_OWNERS_FOREIGN" ] || OWNERS_FILTER=1
fi

FM_PROJECT_TIERS=
if [ "$(fm_backlog_backend_value "$CONFIG")" = backlog-md ]; then
  command -v python3 >/dev/null 2>&1 || fail "Backlog.md requires python3 for its write lock"
  command -v node >/dev/null 2>&1 || fail "Backlog.md requires node"
  BACKLOG=(python3 "$SCRIPT_DIR/fm-backlog-md/locked.py" "$DATA" .fm-backlog-md.lock "$SCRIPT_DIR/fm-backlog-md/cli.cjs")
else
  if [ "${1:-}" = ready ] && ! fm_project_tiers_read "$CONFIG"; then
    fail "fix or remove $FM_PROJECT_TIERS_FILE to list ready work"
  fi
  command -v tasks-axi >/dev/null 2>&1 || fail "tasks-axi is not on PATH; run bin/fm-bootstrap.sh for the install command"
  FM_BACKLOG_TRANSITION_ERROR=
  if ! fm_backlog_tasks_axi_addressing "$DATA"; then
    fail "${FM_BACKLOG_TRANSITION_ERROR:-data directory cannot be resolved: $DATA}"
  fi

  if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
    if [ -L "$FM_BACKLOG_AXI_FILE" ]; then
      fail "$FM_BACKLOG_AXI_FILE is a symlink; a tasks-axi write would replace it with a regular file and fork the backlog - make it this home's real file"
    fi
    export TASKS_AXI_FILE="$FM_BACKLOG_AXI_FILE"
  else
    unset TASKS_AXI_FILE
  fi

  if [[ ${1:-} = add || ${1:-} = create ]]; then
    command -v python3 >/dev/null 2>&1 || fail "add requires python3 for its ID allocation lock"
    command -v node >/dev/null 2>&1 || fail "add requires node"
    DATA=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
    cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"
    exec python3 "$SCRIPT_DIR/fm-backlog-md/locked.py" "$DATA" .fm-tasks-axi-add.lock \
      "$SCRIPT_DIR/fm-backlog-md/tasks-axi-add.cjs" "${ARGS[@]:1}"
  fi
  cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"
  BACKLOG=(tasks-axi)
fi
case "${1:-}" in
  show|view|list)
    set -o pipefail
    "${BACKLOG[@]}" ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
    exit $?
    ;;
  ready)
    set -o pipefail
    AUTO_DISPATCH_QUEUED=
    if [ "$AUTO_DISPATCH" = 1 ]; then
      AUTO_DISPATCH_QUEUED=$("${BACKLOG[@]}" list --state queued --fields priority) \
        || fail "queued priorities could not be read for automatic dispatch"
    fi
    if [ "${BACKLOG[0]}" = tasks-axi ]; then
      ready_filter='set'
      ready_args=()
      for arg in "${ARGS[@]:1}"; do
        if [ "$arg" = --missing-priority ]; then
          ready_filter=missing
        else
          ready_args+=("$arg")
        fi
      done
      if [ -n "$FM_PROJECT_TIERS" ]; then
        fm_tasks_axi_ready_by_priority "$ready_filter" ${ready_args[@]+"${ready_args[@]}"} | fm_project_tiers_order_ready | auto_dispatch_filter | ready_owned_filter
      else
        fm_tasks_axi_ready_by_priority "$ready_filter" ${ready_args[@]+"${ready_args[@]}"} | auto_dispatch_filter | ready_owned_filter
      fi
      exit $?
    fi
    "${BACKLOG[@]}" ${ARGS[@]+"${ARGS[@]}"} | auto_dispatch_filter | ready_owned_filter
    exit $?
    ;;
esac
exec "${BACKLOG[@]}" ${ARGS[@]+"${ARGS[@]}"}
