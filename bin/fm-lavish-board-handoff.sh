#!/usr/bin/env bash
# Open and arm a board page a sandboxed worker declared but never opened.
# Usage (supervising machine): fm-lavish-board-handoff.sh [--local-copy] <board.html> --for <task-id>
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
export FM_HOME

fail() {
  printf 'fm-lavish-board-handoff: %s\n' "$*" >&2
  exit 1
}

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
  exit 2
}

BOARD=
LOCAL_COPY=0
TASK=
want_value=
for arg in "$@"; do
  if [ -n "$want_value" ]; then
    case "$arg" in
      --*) fail "--$want_value requires a value" ;;
    esac
    TASK=$arg
    want_value=
    continue
  fi
  case "$arg" in
    -h|--help) usage ;;
    --local-copy) LOCAL_COPY=1 ;;
    --for) want_value=for ;;
    --for=*) TASK=${arg#--for=} ;;
    --*) fail "unknown flag '$arg'" ;;
    *) [ -z "$BOARD" ] || fail "takes exactly one board page"; BOARD=$arg ;;
  esac
done
[ -n "$want_value" ] && fail "--$want_value requires a value"
[ -n "$BOARD" ] || fail "takes a board page: fm-lavish-board-handoff.sh <board.html> --for <task-id>"
[ -n "$TASK" ] || fail "takes a task id: fm-lavish-board-handoff.sh <board.html> --for <task-id>"
if [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ] || [ -e "$FM_HOME/.fm-exec-home" ]; then
  fail "run fm-lavish-board-handoff.sh on the supervising machine without fm-on.sh"
fi

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-remote-registry-lib.sh
. "$SCRIPT_DIR/fm-remote-registry-lib.sh"
fm_pr_task_id_valid "$TASK" || fail "invalid task id: $TASK"
META="${FM_STATE_OVERRIDE:-$FM_HOME/state}/$TASK.meta"
[ ! -L "$META" ] || fail "unsafe task metadata: $META"
if [ "$(fm_meta_get "$META" window)" = "remote:$TASK" ] && [ "$LOCAL_COPY" -eq 0 ]; then
  fm_backend_validate_task_endpoint "$META" "$TASK" || fail "invalid remote task endpoint: $TASK"
  ROUTE=$(fm_meta_get "$META" remote_route)
  DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
  fm_remote_registry_line_for_id "$DATA/remote-homes.md" "$ROUTE" || fail "no unique route: $ROUTE"
  [ "$FM_REMOTE_REGISTRY_HOST" = "$(fm_meta_get "$META" remote_host)" ] \
    && [ "$FM_REMOTE_REGISTRY_ROOT" = "$(fm_meta_get "$META" remote_root)" ] || fail "task route changed: $ROUTE"
  REL="data/$TASK"
  case "$BOARD" in
    "$FM_REMOTE_REGISTRY_HOME/$REL/"*) PAGE=${BOARD#"$FM_REMOTE_REGISTRY_HOME/$REL/"} ;;
    "$REL/"*) PAGE=${BOARD#"$REL/"} ;;
    *) PAGE=$BOARD ;;
  esac
  case "$PAGE" in
    .*|*/*|*[[:cntrl:]]*) fail "supply an HTML file directly inside $FM_REMOTE_REGISTRY_HOME/$REL" ;;
    *.html) ;;
    *) fail "remote board must be an HTML file: $BOARD" ;;
  esac
  DEST="$DATA/$TASK/lavish-handoff"
  for dir in "$DATA" "$DATA/$TASK" "$DEST"; do
    [ ! -L "$dir" ] || fail "unsafe board directory: $dir"
    [ -d "$dir" ] || mkdir -m 700 "$dir" || fail "cannot create board directory: $dir"
  done
  BOARD="$DEST/$PAGE"
  [ ! -L "$BOARD" ] || fail "unsafe local board path: $BOARD"
  [ ! -e "$BOARD" ] || [ -f "$BOARD" ] || fail "unsafe local board path: $BOARD"
  TMP=$(mktemp "$DEST/.board.XXXXXX") || fail "cannot stage the board"
  trap 'rm -f -- "$TMP"' EXIT
  "$SCRIPT_DIR/fm-on.sh" "$ROUTE" fm-remote-file.sh get "$REL/$PAGE" 1048576 > "$TMP" || {
    printf 'Could not read %s on route %s. Restricted routes do not permit HTML reads.\n' "$REL/$PAGE" "$ROUTE" >&2
    printf 'Supply a local copy at %s, then run: fm-lavish-board-handoff.sh --local-copy %q --for %q\n' "$BOARD" "$BOARD" "$TASK" >&2
    exit 1
  }
  grep -q 'queuePrompt' "$TMP" || fail "remote board carries no queuePrompt: $REL/$PAGE"
  mv -f -- "$TMP" "$BOARD" || fail "cannot install the local board copy"
  trap - EXIT
fi
[ -f "$BOARD" ] || fail "board page is not a file: $BOARD"

# A page without queuePrompt can never deliver an answer.
grep -q 'queuePrompt' "$BOARD" \
  || fail "board page carries no queuePrompt: $BOARD"

command -v lavish-axi >/dev/null 2>&1 \
  || fail "lavish-axi is not installed"

lavish-axi "$BOARD" \
  || fail "cannot open the board page: $BOARD"

SOURCE_ID=$("$SCRIPT_DIR/fm-procevent-lavish.sh" source-id "$BOARD") \
  || fail "cannot derive the board source id: $BOARD"

"$SCRIPT_DIR/fm-captain-hold.sh" bind "$SOURCE_ID" \
  || fail "cannot bind the board source: $SOURCE_ID"

"$SCRIPT_DIR/fm-procevent-lavish.sh" arm "$BOARD" --for "$TASK" \
  || fail "cannot arm the board for task: $TASK"

printf 'handoff: %s %s\n' "$SOURCE_ID" "$TASK"
