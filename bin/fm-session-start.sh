#!/usr/bin/env bash
# fm-session-start.sh [--reemit] [--source <source>] - print the session-start digest.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
COMPLETION_FILE="$STATE/.session-start-complete"
AGENTS_BASELINE_FILE="$STATE/.session-start-agents-baseline"
SESSION_START_PROGRESS_FILE="$STATE/.session-start-progress"
SESSION_START_PROGRESS_OWNER="$STATE/.session-start-progress-owner"

REEMIT=0
HEAVY_LIMIT_ONLY=0
SESSION_SOURCE=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --heavy-limit)
      HEAVY_LIMIT_ONLY=1
      shift
      ;;
    --reemit)
      REEMIT=1
      shift
      ;;
    --source)
      SESSION_SOURCE=${2:-}
      if [ "$#" -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*)
      SESSION_SOURCE=${1#--source=}
      shift
      ;;
    -h|--help)
      sed -n '2,/^set -u$/p' "$SCRIPT_DIR/fm-session-start.sh" | sed 's/^# \{0,1\}//; $d'
      exit 0
      ;;
    *)
      printf 'fm-session-start: unknown argument: %s\n' "$1" >&2
      printf 'usage: fm-session-start.sh [--reemit] [--source <source>]\n' >&2
      exit 2
      ;;
  esac
done

if [ "$HEAVY_LIMIT_ONLY" -eq 1 ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-project-capacity-lib.sh
  . "$SCRIPT_DIR/fm-project-capacity-lib.sh"
  # shellcheck source=bin/fm-mac-load-lib.sh
  . "$SCRIPT_DIR/fm-mac-load-lib.sh"
  capacity_config=$(fm_project_capacity_config_dir "$FM_HOME" "$CONFIG") || exit 1
  if ! fm_mac_load_config "$capacity_config"; then
    printf 'heavy worker limit unavailable: %s\n' "$FM_MAC_LOAD_ERROR" >&2
    exit 1
  fi
  printf 'heavy worker limit: %s\n' "$FM_MAC_HEAVY_LIMIT"
  exit 0
fi

# Renamed instance state (data/person.md, config/worker-*) migrates once here so
# every session reads the new names; old names are read only by that
# migration and by new-first fallbacks at each reader.
"$SCRIPT_DIR/fm-update.sh" --migrate-only >/dev/null 2>&1 || true

if [ -n "${FM_TASK_ID:-}${FM_TASK_INBOX:-}" ]; then
  message='worker role mismatch: a task worker attempted supervisor startup; resume the worker brief in its recorded worktree'
  printf 'fm-session-start: %s\n' "$message" >&2
  task_id=${FM_TASK_ID:-}
  task_inbox=${FM_TASK_INBOX:-}
  case "$task_id" in ''|*[!A-Za-z0-9._-]*|*..*) exit 1 ;; esac
  case "$task_inbox" in /*/"$task_id.inbox") ;; *) exit 1 ;; esac
  task_state=${task_inbox%/*}
  task_meta="$task_state/$task_id.meta"
  task_status="$task_state/$task_id.status"
  if [ -f "$task_meta" ] && [ ! -L "$task_meta" ] &&
     grep -qxE 'kind=(ship|scout)' "$task_meta" &&
     [ ! -L "$task_status" ] && { [ ! -e "$task_status" ] || [ -f "$task_status" ]; }; then
    # shellcheck source=bin/fm-classify-lib.sh
    . "$SCRIPT_DIR/fm-classify-lib.sh"
    if ! status_open_decisions "$task_status" | grep -q "^worker-role-mismatch"$'\t'; then
      epoch=$(date +%s)
      recheck=$(perl -MPOSIX=strftime -e 'print strftime("%Y-%m-%dT%H:%MZ", gmtime($ARGV[0] + 600))' -- "$epoch")
      task_config=${FM_CONFIG_OVERRIDE:-${task_state%/*}/config}
      if printf 'blocked [at=%s] [key=worker-role-mismatch]: %s | owner=firstmate | recheck=%s\n' \
        "$epoch" "$message" "$recheck" >> "$task_status" && [ -e "$task_config/fleet-ledger" ]; then
        "$SCRIPT_DIR/fm-fleet-ledger.sh" appended "$task_config" "$task_status" >/dev/null 2>&1 || true
      fi
    fi
  fi
  exit 1
fi

# --- 0. runtime bound ---------------------------------------------------------
# The ordered stage list is the contract behind the truncation banner: the child
# names the stage it is entering, and the parent reports every stage at or after
# that one as never emitted. Keep it in the exact order the digest prints.
SESSION_START_STAGES='lock role bootstrap wake-queue supervision-instructions read-once fleet-state network-checks context next-step'

SESSION_START_PREV_STAGE=

# The stage the digest finished before the current one, for resume on rerun.
# A rerun under the same lock owner skips bootstrap's mutating sweeps when
# this record says they already ran; every read stage re-runs because its
# output is cheap, bounded, or durable (the wake queue re-prints until
# acknowledged). Read-only and re-emit runs never record: they run no sweeps.
session_start_progress_record() {  # <completed-stage>
  local lock_pid owner
  [ -n "${SESSION_START_PROGRESS_FILE:-}" ] || return 0
  lock_pid=$(cat "$STATE/.lock" 2>/dev/null || true)
  owner=$(cat "$SESSION_START_PROGRESS_OWNER" 2>/dev/null || true)
  if [ -n "$lock_pid" ] && [ -z "$owner" ]; then
    printf '%s\n' "$lock_pid" > "$SESSION_START_PROGRESS_OWNER" 2>/dev/null || true
  elif [ -n "$lock_pid" ] && [ -n "$owner" ] && [ "$lock_pid" != "$owner" ]; then
    : > "$SESSION_START_PROGRESS_FILE" 2>/dev/null || true
    printf '%s\n' "$lock_pid" > "$SESSION_START_PROGRESS_OWNER" 2>/dev/null || true
  fi
  printf '%s\n' "$1" >> "$SESSION_START_PROGRESS_FILE" 2>/dev/null || true
}

stage() {  # <stage-name>: breadcrumb for the parent's truncation banner
  if [ -n "${FM_TIMING_LOG:-}" ]; then
    fm_timing_record digest "$timed_stage" "$stage_started"
    timed_stage=$1
    stage_started=$(fm_timing_now_ms)
  fi
  if [ -n "${FM_SESSION_START_STAGE_FILE:-}" ]; then
    printf '%s\n' "$1" > "$FM_SESSION_START_STAGE_FILE" 2>/dev/null || true
  fi
  if [ -n "${SESSION_START_PREV_STAGE:-}" ] && [ "${READ_ONLY:-1}" -eq 0 ] 2>/dev/null && [ "${REEMIT:-0}" -eq 0 ]; then
    session_start_progress_record "$SESSION_START_PREV_STAGE"
  fi
  SESSION_START_PREV_STAGE=$1
}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

if [ -z "${FM_SESSION_START_STAGE_FILE:-}" ]; then
  # Leave the parent time to emit the banner before Pi ends its 90s tool call.
  DEFAULT_START_BUDGET=65
  # Pi caps one tool call at 90 s whatever the caller asks for, so a budget
  # above that cap never fires: Pi ends the call first and the banner is lost.
  PI_TOOL_CALL_CAP=90
  SESSION_START_BUDGET=${FM_SESSION_START_TIMEOUT:-$DEFAULT_START_BUDGET}
  # A non-positive or non-numeric budget is not a budget (`timeout 0` disables
  # the deadline outright), so an unusable value falls back to the default
  # rather than silently removing the bound.
  case "$SESSION_START_BUDGET" in ''|*[!0-9]*) SESSION_START_BUDGET=$DEFAULT_START_BUDGET ;; esac
  [ "$SESSION_START_BUDGET" -gt 0 ] 2>/dev/null || SESSION_START_BUDGET=$DEFAULT_START_BUDGET
  SESSION_START_BUDGET_CLAMPED=0
  # Only under Pi: other harnesses keep the caller's budget.
  if [ "${PI_CODING_AGENT:-}" = "true" ] && [ "$SESSION_START_BUDGET" -gt "$PI_TOOL_CALL_CAP" ] 2>/dev/null; then
    SESSION_START_BUDGET=$DEFAULT_START_BUDGET
    SESSION_START_BUDGET_CLAMPED=1
  fi
  SESSION_START_STAGE_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-session-start-stage.XXXXXX" 2>/dev/null) || SESSION_START_STAGE_FILE=
  if [ -z "$SESSION_START_STAGE_FILE" ]; then
    # Without a breadcrumb the bound still holds; only the banner's precision
    # is lost, so the child still runs bounded.
    SESSION_START_STAGE_FILE=/dev/null
  fi
  if [ "$SESSION_START_BUDGET_CLAMPED" -eq 1 ]; then
    printf 'NOTE: FM_SESSION_START_TIMEOUT=%s exceeds the Pi 90 s tool-call cap; using %ss instead so the truncation banner still fits inside the call. Do not wait inside a tool call; end the turn and let the next wake resume the work.\n' "${FM_SESSION_START_TIMEOUT:-}" "$SESSION_START_BUDGET"
  fi
  if [ "$REEMIT" -eq 1 ]; then
    if [ -n "$SESSION_SOURCE" ]; then
      fm_run_timed "$SESSION_START_BUDGET" \
        env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
        "$SCRIPT_DIR/fm-session-start.sh" --reemit --source "$SESSION_SOURCE"
    else
      fm_run_timed "$SESSION_START_BUDGET" \
        env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
        "$SCRIPT_DIR/fm-session-start.sh" --reemit
    fi
  elif [ -n "$SESSION_SOURCE" ]; then
    fm_run_timed "$SESSION_START_BUDGET" \
      env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
      "$SCRIPT_DIR/fm-session-start.sh" --source "$SESSION_SOURCE"
  else
    fm_run_timed "$SESSION_START_BUDGET" \
      env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
      "$SCRIPT_DIR/fm-session-start.sh"
  fi
  SESSION_START_RC=$?
  # ANY nonzero child exit is a truncation: the banner contract promises that
  # a stage that cannot print is named. Exit 124 is the bound firing; any
  # other status means the child died or was killed mid-stage, which truncates
  # silently when unbanned - the parent must banner it, never exit 0 around it.
  if [ "$SESSION_START_RC" -ne 0 ]; then
    SESSION_START_LAST_STAGE=$(cat "$SESSION_START_STAGE_FILE" 2>/dev/null) || SESSION_START_LAST_STAGE=
    [ -n "$SESSION_START_LAST_STAGE" ] || SESSION_START_LAST_STAGE=unknown
    SESSION_START_PENDING=$(
      printf '%s\n' "$SESSION_START_STAGES" | tr ' ' '\n' |
        awk -v from="$SESSION_START_LAST_STAGE" '$0 == from {seen = 1} seen' | tr '\n' ' '
    )
    [ -n "${SESSION_START_PENDING# }" ] || SESSION_START_PENDING='(unknown - the digest may be incomplete anywhere)'
    BAR='●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    printf '\n%s\n' "$BAR"
    if [ "$SESSION_START_RC" -eq 124 ]; then
      printf '●  STARTUP TRUNCATED - SESSION START HIT ITS %ss RUNTIME BOUND\n' "$SESSION_START_BUDGET"
    else
      printf '●  STARTUP TRUNCATED - SESSION START DIED UNEXPECTEDLY (exit %s, not its runtime bound)\n' "$SESSION_START_RC"
    fi
    printf '●  It stopped during the "%s" stage, so everything above is COMPLETE\n' "$SESSION_START_LAST_STAGE"
    printf '●  only up to that point.\n'
    printf '●  RECONCILE these stages before acting on anything they would have shown:\n'
    printf '●    %s\n' "${SESSION_START_PENDING% }"
    printf '●  Rerun bin/fm-session-start.sh now to finish taking the helm: the rerun\n'
    printf '●  resumes completed stages instead of repeating their mutating work.\n'
    if [ "$SESSION_START_RC" -eq 124 ]; then
      printf '●  If it truncates again, keep FM_SESSION_START_TIMEOUT at or below the Pi 90 s\n'
      printf '●  tool-call cap (the default leaves headroom for this banner) and report the\n'
      printf '●  slow stage - a stage that cannot finish inside the bound is a system\n'
      printf '●  problem, not a reporting detail. Do not sleep or poll inside a tool call;\n'
      printf '●  end the turn and let the next wake resume the work.\n'
    else
      printf '●  again, report the exit status and the stage - raising the runtime bound\n'
      printf '●  cannot help a digest that died, and a stage that dies is a system problem.\n'
      printf '●  Do not sleep or poll inside a tool call; end the turn and let the next\n'
      printf '●  wake resume the work.\n'
    fi
    printf '%s\n' "$BAR"
  fi
  rm -f "$SESSION_START_STAGE_FILE" 2>/dev/null || true
  exit 0
fi

if [ -n "${FM_TIMING_LOG:-}" ]; then
  . "${SCRIPT_DIR%/bin}/bin/fm-timing-lib.sh"
  fm_timing_epoch_ensure
  timed_stage=setup
  stage_started=$(fm_timing_now_ms)
fi

PRIMARY_HARNESS=$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null || printf unknown)

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-trace-context-lib.sh
. "$SCRIPT_DIR/fm-trace-context-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"
# shellcheck source=bin/fm-project-tiers-lib.sh
. "$SCRIPT_DIR/fm-project-tiers-lib.sh"
# shellcheck source=bin/fm-project-owner-lib.sh
. "$SCRIPT_DIR/fm-project-owner-lib.sh"
# shellcheck source=bin/fm-worker-limit-lib.sh
. "$SCRIPT_DIR/fm-worker-limit-lib.sh"
. "${SCRIPT_DIR%/bin}/bin/fm-backlog-transition-lib.sh"
. "${SCRIPT_DIR%/bin}/bin/fm-remote-registry-lib.sh"
# shellcheck source=bin/fm-startup-memory-budget-lib.sh
. "$SCRIPT_DIR/fm-startup-memory-budget-lib.sh"
# shellcheck source=bin/fm-projects-lib.sh
. "$SCRIPT_DIR/fm-projects-lib.sh"

startup_memory_full_files_sentence() {
  local file out=
  for file in "${FM_STARTUP_MEMORY_FILES[@]}"; do
    case "$file" in data/projects.json) continue ;; esac
    if [ -z "$out" ]; then
      out=$file
    else
      out="$out, $file"
    fi
  done
  case "$out" in *,*) out="${out%, *}, and ${out##*, }" ;; esac
  printf '%s\n' "$out"
}

# One compact line per registered project from the effective registry,
# rendered through bin/fm-projects-lib.sh rather than new parsing. A legacy
# data/projects.md home prints its heads in full; a missing registry prints
# ABSENT, which the read-once contract names as the re-read condition.
print_projects_registry_compact() {
  local reg=${1:?usage: print_projects_registry_compact <data-dir>}
  local name names parsed posture mode yolo rest_forge rest_pr branch own repo hosts_csv tokens
  reg=$(fm_projects_file "$reg")
  if [ "$REEMIT" -eq 1 ]; then
    print_context_manifest_line "$reg"
    return
  fi
  case "$reg" in
    *.json) ;;
    *)
      if [ -f "$reg" ]; then
        if [ -s "$reg" ]; then
          cat "$reg"
        else
          printf '(present, empty)\n'
        fi
      else
        printf 'ABSENT\n'
      fi
      return ;;
  esac
  if [ ! -e "$reg" ] && [ ! -L "$reg" ]; then
    printf 'ABSENT\n'
    return
  fi
  if ! names=$(fm_projects_names "$reg" 2>&1); then
    printf 'registry unreadable: %s\n' "$names"
    return
  fi
  if [ -z "$names" ]; then
    printf '(present, empty)\n'
    return
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if ! parsed=$(fm_projects_lookup "$reg" "$name" 2>&1); then
      printf -- '- %s [registry entry does not resolve: %s]\n' "$name" "$parsed"
      continue
    fi
    posture=; own=no; repo=; hosts_csv=
    while IFS=' ' read -r kind rest; do
      case "$kind" in
        posture) posture=$rest ;;
        own) own=$rest ;;
        repo) repo=$rest ;;
        hosts) hosts_csv=$rest ;;
      esac
    done <<EOF
$parsed
EOF
    read -r mode yolo rest_forge rest_pr branch <<EOF
$posture
EOF
    tokens=$mode
    [ "$yolo" = on ] && tokens="$tokens +yolo"
    [ "$own" = yes ] && tokens="$tokens +own"
    case "$branch" in fm/|"") ;; *) tokens="$tokens branch=$branch" ;; esac
    case "${rest_forge:-none}" in none) ;; *) tokens="$tokens $rest_forge" ;; esac
    case "${rest_pr:-auto}" in auto) ;; *) tokens="$tokens $rest_pr" ;; esac
    [ -n "$hosts_csv" ] && tokens="$tokens host=$hosts_csv"
    if [ -z "$repo" ]; then
      printf -- '- %s [%s]\n' "$name" "$tokens"
    else
      printf -- '- %s [%s] - %s\n' "$name" "$tokens" "$repo"
    fi
  done <<EOF
$names
EOF
}

# One tasks-axi compatibility verdict per session start. The probe costs three
# tasks-axi subprocesses and this digest needs the same answer twice - here for
# the backlog listing and again inside the fm-bootstrap.sh child, which reports
# an incompatible build as OUTDATED. Computing it once and handing it, with the
# reason behind it, to that child collapses six subprocesses to three; the reason
# travels too so the child's OUTDATED requirement text names a missing capability
# without running the child's own `--help` probes over again. fm-tasks-axi-lib.sh
# owns both reuse layers and the one-hop consumption rule that keeps them out of
# any agent's environment.
if fm_tasks_axi_compatible; then TASKS_AXI_COMPATIBLE=1; else TASKS_AXI_COMPATIBLE=0; fi
TASKS_AXI_CHECK_REASON=$(fm_tasks_axi_check_reason)

QUEUED_LIMIT=${FM_SESSION_START_QUEUED_LIMIT:-10}
case "$QUEUED_LIMIT" in ''|*[!0-9]*|0) QUEUED_LIMIT=10 ;; esac
# One per-task endpoint read may never outlive this bound: a hung backend CLI
# becomes that task's endpoint: error line instead of the digest's whole
# runtime budget.
ENDPOINT_TIMEOUT=${FM_SESSION_START_ENDPOINT_TIMEOUT:-10}
case "$ENDPOINT_TIMEOUT" in ''|*[!0-9]*) ENDPOINT_TIMEOUT=10 ;; esac
[ "$ENDPOINT_TIMEOUT" -gt 0 ] 2>/dev/null || ENDPOINT_TIMEOUT=10
REMOTE_TIMEOUT=${FM_SESSION_START_REMOTE_TIMEOUT:-20}
case "$REMOTE_TIMEOUT" in ''|*[!0-9]*) REMOTE_TIMEOUT=20 ;; esac
[ "$REMOTE_TIMEOUT" -gt 0 ] 2>/dev/null || REMOTE_TIMEOUT=20
BACKLOG_FIELDS=blocked_by,hold_kind,hold_reason

RULE='================================================================================'
SUBRULE='--------------------------------------------------------------------------------'

section() { printf '\n%s\n%s\n%s\n' "$RULE" "$1" "$RULE"; }
subsection() { printf '\n%s\n%s\n' "$1" "$SUBRULE"; }

print_context_manifest_line() {
  local path=$1 bytes digest
  if [ ! -f "$path" ]; then
    printf 'ABSENT\n'
    return
  fi
  if [ ! -s "$path" ]; then
    printf '(present, empty)\n'
    return
  fi
  bytes=$(wc -c < "$path" 2>/dev/null | tr -d ' ' || true)
  digest=$(hash_file_sha256 "$path" 2>/dev/null || true)
  printf 'present, %s bytes%s (body omitted on context re-emit; read the file when this turn needs its content)\n' \
    "${bytes:-unknown}" "${digest:+, $digest}"
}
# print_file_or_absent <path> <label>: full contents under a labeled
# subsection, or an explicit ABSENT marker. Absence is semantically
# meaningful for every one of these files (captain.md absent = firstmate
# repo built-in defaults, registry absent = rebuild from clones, etc. -
# AGENTS.md section 3) and must never be confused with an empty-but-present
# file, so the two cases print differently.
print_file_or_absent() {
  local path=$1 label=$2
  subsection "$label"
  if [ "$REEMIT" -eq 1 ]; then
    print_context_manifest_line "$path"
    return
  fi
  if [ -f "$path" ]; then
    if [ -s "$path" ]; then
      cat "$path"
    else
      printf '(present, empty)\n'
    fi
  else
    printf 'ABSENT\n'
  fi
}

print_backlog_pointer() {
  printf 'Full task bodies remain available on demand: bin/fm-tasks-axi.sh show <id> --full when compatible tasks-axi is available, or data/backlog.md.\n'
}

# A queued title line whose own text already marks it held or blocked. The
# manual renderer has no task model, so this is the only signal it gets, and it
# is the one tasks-axi's markdown backend writes: "(hold: ...)", "(hold-kind:
# ...)", and "blocked-by: ...". Bracket expressions rather than backslashes,
# because awk's -v applies escape processing before the regex is ever compiled.
MANUAL_KEEP_RE='[(]hold|blocked-by:'

print_backlog_manual_compact() {
  local path=$1 reason=$2
  if [ "$REEMIT" -eq 1 ]; then
    printf 'context re-emit backlog summary (%s; done rows omitted; held and blocked title lines counted, not listed; other queued bounded to %s; indented task bodies omitted)\n' \
      "$reason" "$QUEUED_LIMIT"
  else
    printf 'compact backlog listing (%s; done rows omitted; every in-flight, held, and blocked title line kept; other queued bounded to %s; indented task bodies omitted)\n' \
      "$reason" "$QUEUED_LIMIT"
  fi
  awk -v max="$QUEUED_LIMIT" -v keep_re="$MANUAL_KEEP_RE" -v list_gated="$((1 - REEMIT))" '
    function state_for_heading(line, heading) {
      heading = line
      sub(/^##[[:space:]]+/, "", heading)
      sub(/[[:space:]]+$/, "", heading)
      if (heading == "In flight") return "in_flight"
      if (heading == "Queued") return "queued"
      if (heading == "Done") return "done"
      return ""
    }
    /^##[[:space:]]+/ {
      state = state_for_heading($0)
      # The Done heading is recognized so its items are skipped, never printed.
      if (state != "" && state != "done") print $0
      next
    }
    state == "in_flight" && /^[-*][[:space:]]+/ {
      in_flight++
      if ($0 ~ keep_re) in_flight_gated++
      if (list_gated || $0 !~ keep_re) print $0
      next
    }
    state == "done" && /^[-*][[:space:]]+/ { done_total++; next }
    state == "queued" && /^[-*][[:space:]]+/ {
      queued_total++
      if ($0 ~ keep_re) { gated++; if (list_gated) print $0; next }
      if (plain_shown < max) { plain_shown++; print $0 }
      next
    }
    END {
      plain_total = queued_total - gated
      if (in_flight + queued_total + done_total == 0) {
        print "(no backlog item title lines found)"
      } else {
        if (list_gated) {
          printf "(shown %d in-flight, %d held or blocked queued, %d of %d other queued title line(s); %d done row(s) omitted)\n", \
            in_flight, gated, plain_shown, plain_total, done_total
        } else {
          printf "(counts: %d in-flight, %d of them held or blocked and not listed; %d held or blocked queued, not listed; shown %d of %d other queued title line(s); %d done row(s) omitted)\n", \
            in_flight, in_flight_gated, gated, plain_shown, plain_total, done_total
        }
        if (plain_total > plain_shown) {
          printf "(%d more queued - raise FM_SESSION_START_QUEUED_LIMIT or read data/backlog.md for the rest)\n", plain_total - plain_shown
        }
      }
    }
  ' "$path" | fm_hold_reason_decode_stream markdown
}

# tasks-axi closes every listing with its own help block. This section composes
# four listings, so keeping them would repeat the same pointers four times, once
# per group, each carrying this home's full backlog path. The section prints one
# equivalent pointer of its own (print_backlog_pointer), so the per-group help
# blocks stop at their `help[` header instead.
strip_axi_help() {
  awk '/^help\[/ { exit } { print }'
}

# Rows are the indented lines under a tasks-axi <name>[N]{...} header. Every
# other line passes through, and whatever is cut is disclosed exactly.
print_listing_bounded() {  # <listing> <noun> <rest-command>
  printf '%s\n' "$1" | awk -v max="$QUEUED_LIMIT" -v noun="$2" -v rest="$3" '
    function note() {
      if (!noted && total > shown)
        printf "(shown %d of %d %s; %d more - %s)\n", shown, total, noun, total - shown, rest
      noted = 1
    }
    /^help\[/ { exit }
    /^count: / { next }
    /^[a-z_]+\[[0-9]+\]/ { rows = 1; print; next }
    rows && /^[[:space:]]/ {
      total++
      if (shown < max) { print; shown++ }
      next
    }
    { if (rows) note(); rows = 0; print }
    END { note() }
  '
}

print_ready_queued_bounded() {
  print_listing_bounded "$1" "ready queued item(s)" "bin/fm-tasks-axi.sh ready"
}

# The work-under-way lines name every task with a worker record, so only an
# in-flight row with no state/<id>.meta needs listing here.
print_in_flight_without_meta() {  # <in-flight listing>
  local row id
  while IFS= read -r row; do
    case "$row" in [[:space:]]*) ;; *) continue ;; esac
    id=${row#"${row%%[![:space:]]*}"}
    id=${id%%,*}
    [ -f "$STATE/$id.meta" ] || printf '%s\n' "$row"
  done < <(printf '%s\n' "$1" | strip_axi_help)
}

# tasks-axi listing header: count: <n>
listing_count() {
  printf '%s\n' "$1" | sed -n 's/^count: //p' | head -n 1
}

# <in-flight listing with --fields held>: the rows whose trailing held field is no.
print_in_flight_not_held() {
  printf '%s\n' "$1" | strip_axi_help | awk '/^[[:space:]]/ && /,no$/ { sub(/,no$/, ""); print }'
}

print_backlog_reemit_groups() {
  local in_flight=$1 held=$2 blocked=$3 backend=$4 open_rows
  open_rows=$(print_in_flight_not_held "$in_flight")
  printf 'context re-emit backlog summary (%s; done rows omitted; held and blocked rows counted, not listed; ready queued bounded to %s; task bodies omitted)\n' \
    "$backend" "$QUEUED_LIMIT"
  printf 'counts: in flight %s, held %s (in-flight items included), blocked queued %s; list them with bin/fm-tasks-axi.sh list --state held, or --state queued --blocked\n' \
    "$(listing_count "$in_flight")" "$(listing_count "$held")" "$(listing_count "$blocked")"
  printf '\nin flight, not held {id,state,kind,repo,title}:\n'
  if [ -n "$open_rows" ]; then
    printf '%s\n' "$open_rows"
  else
    printf '(none)\n'
  fi
}

print_backlog_summary_groups() {
  local in_flight=$1 held=$2 blocked=$3 backend=$5 unlisted
  printf 'backlog summary (%s; done rows omitted; held rows in full; blocked and ready queued bounded to %s; task bodies omitted)\n' \
    "$backend" "$QUEUED_LIMIT"
  printf 'counts: in flight %s, held %s (in-flight items included), blocked queued %s, ready queued %s\n' \
    "$(listing_count "$in_flight")" "$(listing_count "$held")" "$(listing_count "$blocked")" "$(listing_count "$4")"
  if [ "$(listing_count "$held")" != 0 ]; then
    printf '\nheld (waiting on the person or a date):\n'
    printf '%s\n' "$held" | fm_hold_reason_decode_stream | strip_axi_help | sed '/^count: /d'
  fi
  unlisted=$(print_in_flight_without_meta "$in_flight" | fm_hold_reason_decode_stream)
  if [ -n "$unlisted" ]; then
    printf '\nin flight with no state/*.meta record:\n%s\n' "$unlisted"
  fi
  if [ "$(listing_count "$blocked")" != 0 ]; then
    printf '\nblocked queued:\n'
    print_listing_bounded "$(printf '%s\n' "$blocked" | fm_hold_reason_decode_stream)" \
      "blocked queued item(s)" "bin/fm-tasks-axi.sh list --state queued --blocked"
  fi
}

backlog_digest_query() {
  local path=$1
  shift
  if [ "$1" = ready ]; then
    shift
    fm_tasks_axi_ready_with_priority "$@" --file "$path"
  else
    tasks-axi "$@" --file "$path"
  fi
}

# An unreadable ownership record is reported by the other-homes block, so the
# listing here passes through unfiltered rather than vanishing.
ready_owned_by_this_home() {
  if fm_project_owners_read 2>/dev/null && fm_project_owners_foreign "$FM_HOME" && [ -n "$FM_PROJECT_OWNERS_FOREIGN" ]; then
    fm_project_owners_filter_ready
  else
    cat
  fi
}

# One line per other home and the projects it owns, from the machine's
# ownership record; nothing when the record is absent or names only this home.
print_other_homes() {
  local entry home names homes=$'
' line
  if ! fm_project_owners_read; then
    subsection "Other Firstmate instances"
    printf 'ownership record unreadable: %s - spawn and backlog add refuse every project until it is fixed
' "$FM_PROJECT_OWNERS_ERROR"
    return 0
  fi
  fm_project_owners_foreign "$FM_HOME"
  [ -n "$FM_PROJECT_OWNERS_FOREIGN" ] || return 0
  subsection "Other Firstmate instances ($FM_PROJECT_OWNERS_FILE; hand their work over with bin/fm-handoff.sh, never spawn or file it here)"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    home=${entry#*$'\034'}
    case "$homes" in *$'\n'"$home"$'\n'*) continue ;; esac
    homes="$homes$home"$'\n'
    names=
    while IFS= read -r line; do
      [ -n "$line" ] && [ "${line#*$'\034'}" = "$home" ] || continue
      names="${names:+$names, }${line%%$'\034'*}"
    done <<EOF
$FM_PROJECT_OWNERS_FOREIGN
EOF
    printf '%s: %s\n' "$home" "$names"
  done <<EOF
$FM_PROJECT_OWNERS_FOREIGN
EOF
}

print_host_order_refusals() {
  local refusals
  refusals=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$SCRIPT_DIR/fm-host-order.sh" audit 2>&1) && return 0
  subsection "Machine order refusals (config/host-order; fm-spawn.sh refuses each project named here until its line is fixed)"
  printf '%s\n' "${refusals:-machine order check failed without output}"
}

load_backlog_groups() {
  local path=$1 in_flight_fields=$2 groups
  if [ -z "$path" ]; then
    fm_project_owners_read || { err=$FM_PROJECT_OWNERS_ERROR; return 1; }
    groups=$(python3 "$SCRIPT_DIR/fm-backlog-md/locked.py" "$DATA" .fm-backlog-md.lock \
      "$SCRIPT_DIR/fm-backlog-md/startup.cjs" digest "$in_flight_fields" "$BACKLOG_FIELDS" 2>&1) || { err=$groups; return 1; }
    if ! in_flight=$(jq -er .inFlight <<< "$groups") || ! held=$(jq -er .held <<< "$groups") ||
      ! blocked=$(jq -er .blocked <<< "$groups") || ! ready=$(jq -er .ready <<< "$groups"); then
      err='could not decode the Backlog.md digest'
      return 1
    fi
    fm_project_owners_foreign "$FM_HOME"
    if [ -n "$FM_PROJECT_OWNERS_FOREIGN" ]; then
      ready=$(printf '%s\n' "$ready" | fm_project_owners_filter_ready) || { err='could not filter ready work by home'; return 1; }
    fi
    return 0
  fi
  in_flight=$(backlog_digest_query "$path" list --state in_flight --fields "$in_flight_fields" 2>&1) || { err=$in_flight; return 1; }
  held=$(backlog_digest_query "$path" list --state held --fields "$BACKLOG_FIELDS" 2>&1) || { err=$held; return 1; }
  blocked=$(backlog_digest_query "$path" list --state queued --blocked --fields "$BACKLOG_FIELDS" 2>&1) || { err=$blocked; return 1; }
  ready=$(backlog_digest_query "$path" ready 2>&1) || { err=$ready; return 1; }
}

print_backlog_backend_compact() {
  local path=$1 backend=tasks-axi in_flight_fields=$BACKLOG_FIELDS in_flight held blocked ready drafts err
  [ -n "$path" ] || backend=Backlog.md
  [ "$REEMIT" -eq 0 ] || in_flight_fields=held
  if load_backlog_groups "$path" "$in_flight_fields"; then
    if [ "$REEMIT" -eq 1 ]; then
      print_backlog_reemit_groups "$in_flight" "$held" "$blocked" "$backend"
    else
      print_backlog_summary_groups "$in_flight" "$held" "$blocked" "$ready" "$backend"
    fi
    printf '\nready queued (dispatchable now):\n'
    if [ -n "$path" ]; then
      if fm_project_tiers_read "$CONFIG" 2>&1 && [ -n "$FM_PROJECT_TIERS" ]; then
        printf '(higher project tier first, per %s)\n' "$FM_PROJECT_TIERS_FILE"
        ready=$(printf '%s\n' "$ready" | fm_project_tiers_order_ready)
      fi
      print_ready_queued_bounded "$(printf '%s\n' "$ready" | ready_owned_by_this_home)"
    else
      print_ready_queued_bounded "$(printf '%s\n' "$ready" | sed '/^drafts\[/,$d')"
      drafts=$(printf '%s\n' "$ready" | strip_axi_help | sed -n '/^drafts\[/,$p')
      if [ -n "$drafts" ]; then
        printf '\ndrafts (not dispatchable):\n'
        print_listing_bounded "$drafts" "draft item(s)" "bin/fm-tasks-axi.sh list --state draft"
      fi
    fi
    return 0
  fi
  if [ -n "$path" ]; then
    printf 'tasks-axi compact listing failed; falling back to title-line rendering.\n'
    printf '%s\n' "$err"
    print_backlog_manual_compact "$path" "fallback"
  else
    printf 'Backlog.md compact listing failed.\n%s\n' "$err"
  fi
}

print_backlog_compact() {
  local path=$1 label=$2
  if [ "$(fm_backlog_backend_value "$CONFIG")" = backlog-md ]; then
    subsection "data/backlog (Backlog.md)"
    print_backlog_backend_compact ""
    printf 'Use bin/fm-tasks-axi.sh show <id> --full for task bodies, or the Backlog.md board for drafts.\n'
    return
  fi
  subsection "$label"
  if [ -f "$path" ]; then
    if [ -s "$path" ]; then
      if fm_tasks_axi_backend_available "$CONFIG"; then
        print_backlog_backend_compact "$path"
      elif fm_backlog_backend_manual "$CONFIG"; then
        print_backlog_manual_compact "$path" "manual backend"
      else
        print_backlog_manual_compact "$path" "tasks-axi unavailable or incompatible"
      fi
      print_backlog_pointer
    else
      printf '(present, empty)\n'
    fi
  else
    printf 'ABSENT\n'
  fi
}

last_status_line() {  # <status-file>
  awk 'NF { line = $0 } END { print line }' "$1" 2>/dev/null
}

# <id> [<kind> <mode>]: <last status line>, the whole line capped.
print_meta_reemit_line() {
  local meta=$1 id=$2 kind mode last
  kind=$(fm_meta_get "$meta" kind)
  mode=$(fm_meta_get "$meta" mode)
  last=$(last_status_line "$STATE/$id.status")
  fm_cap_line "$id [${kind:-unknown kind}${mode:+ $mode}]: ${last:-(no status yet)}"
}

# Only the status part is capped, so the endpoint verdict always survives.
print_meta_line() {  # <meta> <id> <endpoint-verdict>
  local meta=$1 id=$2 kind mode last
  kind=$(fm_meta_get "$meta" kind)
  mode=$(fm_meta_get "$meta" mode)
  last=$(last_status_line "$STATE/$id.status")
  fm_cap_line_var "${last:-(no status yet)}"
  printf '%s [%s] %s - latest: %s\n' "$id" "${kind:-unknown kind}${mode:+ $mode}" "$3" "$FM_LINE_CAP_LINE"
}

# fm_session_start_endpoint_read <backend> <target> [expected-label]: ONE
# bounded, crash-isolated endpoint-liveness read. The read runs in its own
# bash under fm_run_timed's bound instead of in this digest process, because
# a per-task backend liveness read that dies mid-read would otherwise take
# every later stage with it. Isolation turns any death, hang, or nonzero
# surprise in one task's read into that task's own endpoint line - never a
# silently missing rest of digest. The inner bash re-sources fm-backend.sh
# per read; that cost is a few milliseconds per task and buys the isolation.
fm_session_start_endpoint_read() {  # <backend> <target> [expected-label]
  local backend=$1 target=$2 label=${3:-}
  # shellcheck disable=SC2016  # Positional parameters expand inside the child bash, not here.
  fm_run_timed "$ENDPOINT_TIMEOUT" bash -c '
    . "$1"
    fm_backend_target_exists "$2" "$3" "$4"
  ' _ "$SCRIPT_DIR/fm-backend.sh" "$backend" "$target" "$label"
}

hash_file_sha256() {
  local file=$1 digest
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    digest=$(shasum -a 256 "$file" 2>/dev/null | awk '
      length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit }
      END { if (!found) exit 1 }
    ') && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$file" 2>/dev/null | awk '
      length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit }
      END { if (!found) exit 1 }
    ') && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  return 1
}

# The baseline describes instructions this true session started with, not the
# most recently emitted instructions. It is intentionally immutable for this
# lock owner: every later stale-context rebuild needs the current file again.
write_agents_baseline() {  # <lock-pid> <agents-hash>
  local lock_pid=$1 agents_hash=$2 tmp
  [ -n "$lock_pid" ] && [ -n "$agents_hash" ] || return 1
  tmp=$(mktemp "$STATE/.session-start-agents-baseline.XXXXXX" 2>/dev/null) || return 1
  if printf '%s\n%s\n' "$lock_pid" "$agents_hash" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$AGENTS_BASELINE_FILE" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

agents_baseline_drifted() {  # <rebuilding-session-pid>
  local lock_pid=$1 baseline_pid baseline_hash current_hash
  [ -f "$AGENTS_BASELINE_FILE" ] && [ ! -L "$AGENTS_BASELINE_FILE" ] || return 0
  baseline_pid=$(sed -n '1p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  baseline_hash=$(sed -n '2p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  current_hash=$(hash_file_sha256 "$FM_ROOT/AGENTS.md" 2>/dev/null || true)
  [ -n "$current_hash" ] || return 0
  [ "$baseline_pid" = "$lock_pid" ] && [ "$baseline_hash" = "$current_hash" ] && return 1
  return 0
}

# Only run-tier source pairs with both a stale native instruction cache and a
# working Firstmate delivery path arrive here.
agents_refresh_required() {  # <rebuilding-session-pid>
  local lock_pid=$1
  case "$PRIMARY_HARNESS:$SESSION_SOURCE" in
    pi:compact|pi-signed:compact) ;;
    *) return 1 ;;
  esac
  agents_baseline_drifted "$lock_pid"
}

print_agents_refresh_if_required() {  # <rebuilding-session-pid>
  local lock_pid=$1
  agents_refresh_required "$lock_pid" || return 0
  section "CURRENT AGENTS.md - INSTRUCTION REFRESH"
  if [ -f "$FM_ROOT/AGENTS.md" ]; then
    cat <<'EOF'
The complete on-disk AGENTS.md below supersedes the instruction copy this session
started with. Apply it as the current Firstmate instruction contract.

EOF
    cat "$FM_ROOT/AGENTS.md"
  else
    printf 'The original AGENTS.md baseline no longer matches, but the current file is absent.\n'
  fi
}

AGENTS_START_HASH=
if [ "$REEMIT" -eq 0 ] && [ "$SESSION_SOURCE" = startup ]; then
  AGENTS_START_HASH=$(hash_file_sha256 "$FM_ROOT/AGENTS.md" 2>/dev/null || true)
fi

if [ "$REEMIT" -eq 1 ]; then
  # First in the output on purpose: a harness that spills a large hook output
  # can only deliver a short head inline, and
  # CONTEXT prints last, so this cue is the part that must survive the spill.
  printf 'RE-EMIT CUE: if this output ends with "Output too large ... Full output saved to <path>",\n'
  printf 'read that whole file now, before acting. The CONTEXT section below is a manifest (path, size,\n'
  printf 'hash), not full bodies: read a file under %s only when this turn needs its content.\n' "$DATA"
  section "SESSION START (CONTEXT RE-EMIT) - $FM_HOME"
  printf 'This session already took the helm at its own startup and has only lost its\n'
  printf 'context. Lock ownership is re-verified and the durable records below are\n'
  printf 'reprinted, but the sweeps startup already reconciled - project clone refresh,\n'
  printf 'retry, X-mode artifact writes, and stale Herdr child cleanup - are NOT repeated.\n'
  printf 'Queued wakes ARE still drained: they arrived after startup and are this turn work.\n'
else
  section "SESSION START - $FM_HOME"
fi
# --- 1. lock -----------------------------------------------------------
stage lock
subsection "LOCK"
# The lock wait is bounded well inside one Pi tool call: a lock a live session
# still holds at the bound ends this stage read-only instead of consuming the
# whole digest budget, and the next wake resumes the work. Stays below the
# digest budget so the banner keeps its headroom.
SESSION_START_LOCK_TIMEOUT=${FM_SESSION_START_LOCK_TIMEOUT:-20}
case "$SESSION_START_LOCK_TIMEOUT" in ''|*[!0-9]*) SESSION_START_LOCK_TIMEOUT=20 ;; esac
[ "$SESSION_START_LOCK_TIMEOUT" -gt 0 ] 2>/dev/null || SESSION_START_LOCK_TIMEOUT=20
[ "$SESSION_START_LOCK_TIMEOUT" -le 60 ] 2>/dev/null || SESSION_START_LOCK_TIMEOUT=20
LOCK_OUT=$(fm_run_timed "$SESSION_START_LOCK_TIMEOUT" "$SCRIPT_DIR/fm-lock.sh" 2>&1)
LOCK_RC=$?
if [ "$LOCK_RC" -eq 124 ]; then
  LOCK_OUT="lock wait exceeded its ${SESSION_START_LOCK_TIMEOUT}s bound without acquiring the fleet lock; rerun bin/fm-session-start.sh to resume - do not sleep or poll inside a tool call, end the turn and let the next wake resume the work"
fi
printf '%s\n' "$LOCK_OUT"
READ_ONLY=0
if [ "$LOCK_RC" -ne 0 ]; then
  READ_ONLY=1
  BAR='●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
  {
    printf '%s\n' "$BAR"
    printf '●  READ-ONLY SESSION - FLEET LOCK OWNERSHIP WAS NOT VERIFIED\n'
    printf '●  %s\n' "$LOCK_OUT"
    printf '●  Skipping every mutating step: stale Herdr child cleanup,\n'
    printf '●  project clone refresh,\n'
    printf '●  X-mode artifacts, fleet sync, and wake-queue drain. Detect-only bootstrap\n'
    printf '●  diagnostics and the rest of this read-only-safe digest still ran below.\n'
    printf '●  Operate read-only until this resolves - do not spawn, steer, merge, or\n'
    printf '●  otherwise mutate fleet state from this session.\n'
    printf '%s\n' "$BAR"
  }
fi
# A rerun under the same lock owner resumes: when the progress record says the
# truncated run already finished bootstrap's mutating sweeps, this run takes
# the detect-only path below instead of repeating them. A new lock owner finds
# no matching record and runs the full sweeps.
SESSION_START_RESUMED=0
if [ "$READ_ONLY" -eq 0 ] && [ "$REEMIT" -eq 0 ]; then
  SESSION_START_LOCK_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
  SESSION_START_PROGRESS_OWNER_PID=$(cat "$SESSION_START_PROGRESS_OWNER" 2>/dev/null || true)
  if [ -n "$SESSION_START_LOCK_PID" ] && [ "$SESSION_START_LOCK_PID" = "$SESSION_START_PROGRESS_OWNER_PID" ] \
    && grep -qx 'bootstrap' "$SESSION_START_PROGRESS_FILE" 2>/dev/null; then
    SESSION_START_RESUMED=1
  fi
fi
REBUILDING_SESSION_PID=$(fm_harness_ancestry_pid 2>/dev/null || true)
print_agents_refresh_if_required "$REBUILDING_SESSION_PID"

# --- 1b. home role -------------------------------------------------------
# This home's firstmate-repository role: user/operator unless an explicit
# local or receipt-proven inherited grant says otherwise (bin/fm-role-lib.sh).
# Purely local resolution - no network, no gh call.
stage role
subsection "HOME ROLE"
FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-role.sh" report 2>/dev/null \
  || printf 'fm-role: unknown (bin/fm-role.sh report failed)\n'

if [ "$READ_ONLY" -eq 0 ]; then
  if [ "$REEMIT" -eq 0 ]; then
    rm -f "$COMPLETION_FILE" 2>/dev/null || true
  fi
  fm_trace_context_session_start "$CONFIG" "$STATE/.trace-context-effective"
  # Every network call and the potentially slow inactive-outcome startup scan
  # are launched HERE, detached and bounded, so they run concurrently with the
  # whole digest below instead of in front of it. Step 7 harvests whatever has
  # finished, without ever waiting.
  # --reemit passes --locked 0 for the same reason it runs bootstrap detect-only:
  # this process already ran the mutating sweeps at its own startup, so only the
  # read-only GitHub-auth probe is owed. A read-only session starts nothing at
  # all: it holds no mutation authority for the sweeps, and it must not spawn,
  # steer, or merge anyway, so it has no action left for an auth verdict to gate.
  NETWORK_STAGE_LOCKED=1
  [ "$REEMIT" -eq 0 ] || NETWORK_STAGE_LOCKED=0
  "$SCRIPT_DIR/fm-startup-network.sh" start \
    --locked "$NETWORK_STAGE_LOCKED" --harvest-pid $$ >/dev/null 2>&1 || true
fi

# --- 2. bootstrap --------------------------------------------------------
# FM_BOOTSTRAP_NETWORK=skip on every path: bootstrap's own network half is what
# the deferred stage above is running right now, and running it twice would both
# re-block this digest and race the worker's sweeps against themselves.
stage bootstrap
subsection "BOOTSTRAP"
if [ "$READ_ONLY" -eq 1 ]; then
  BOOT_OUT=$(FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" \
    FM_TASKS_AXI_CHECK_REASON="$TASKS_AXI_CHECK_REASON" "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1)
elif [ "$REEMIT" -eq 1 ] || [ "${SESSION_START_RESUMED:-0}" -eq 1 ]; then
  if [ "${SESSION_START_RESUMED:-0}" -eq 1 ]; then
    printf 'SESSION START RESUMED: bootstrap mutating sweeps already complete in the truncated run; running detect-only checks.\n'
  fi
  BOOT_OUT=$(FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_LOCKED=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" \
    FM_TASKS_AXI_CHECK_REASON="$TASKS_AXI_CHECK_REASON" "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1)
else
  BOOT_OUT=$(
    "$SCRIPT_DIR/fm-herdr-session-cleanup.sh" 2>&1 || true
    FM_BOOTSTRAP_NETWORK=skip FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" \
      FM_TASKS_AXI_CHECK_REASON="$TASKS_AXI_CHECK_REASON" \
      "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1
  )
fi
if [ -n "$BOOT_OUT" ]; then
  printf '%s\n' "$BOOT_OUT"
else
  printf '(silent - all good)\n'
fi

# --- 3. wake-drain ---------------------------------------------------------
# The inactive-outcome startup scan runs in the deferred worker launched above,
# where its potentially slow current-state reads cannot block this digest. It
# publishes findings through the same durable queue drained here; the watcher's
# separate 900-second cadence remains unchanged.
# Presented records are this turn's first work queue and remain durable until
# post-handling acknowledgement. The drain's separate OPEN DECISIONS section
# remains actionable even when that queue is empty (AGENTS.md sections 3 and 8).
# The drain also runs fm-guard.sh internally on the locked path, so the
# tangle/watcher-liveness alarms land right here too, ahead of the bulk digest
# below. The read-only path never touches the queue because it lacks mutation
# authority, and another session may be actively handling it. It still runs
# fm-guard.sh directly with non-mutating advisory text, so the same alarms
# surface without repair commands.
stage wake-queue
subsection "WAKE QUEUE"
WAKE_QUEUE_OVERDUE=$(fm_wake_queue_overdue_line "$(fm_watcher_stale_grace)")
[ -z "$WAKE_QUEUE_OVERDUE" ] || printf '%s\n' "$WAKE_QUEUE_OVERDUE"
if [ "$READ_ONLY" -eq 1 ]; then
  QLEN=0
  [ -s "$STATE/.wake-queue" ] && QLEN=$(grep -c . "$STATE/.wake-queue" 2>/dev/null || printf '0')
  printf 'skipped (read-only session) - %s record(s) remain queued because this session lacks verified fleet-lock ownership.\n' "$QLEN"
  GUARD_OUT=$(FM_GUARD_READ_ONLY=1 "$SCRIPT_DIR/fm-guard.sh" 2>&1)
  [ -n "$GUARD_OUT" ] && printf '%s\n' "$GUARD_OUT"
else
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-branch-outcome.sh" seed-tail >/dev/null 2>&1 || true
  # Pi supervision-branch recovery, locked path only: clear leases whose
  # supervising session died, and surface outcomes the branch stored durably
  # that never reached main (docs/pi-supervision-branch.md). Gated to the
  # pi/pi-signed primary so a non-Pi home runs neither step - homes on any
  # other harness stay entirely untouched (person-decided criterion).
  if [ "$PRIMARY_HARNESS" = pi ] || [ "$PRIMARY_HARNESS" = pi-signed ]; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-lease.sh" sweep 2>/dev/null || true
    BRANCH_REPLAY_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
      "$SCRIPT_DIR/fm-branch-outcome.sh" startup-replay 2>&1) || BRANCH_REPLAY_OUT=
    if [ -n "$BRANCH_REPLAY_OUT" ]; then
      printf '%s\n' "$BRANCH_REPLAY_OUT"
    fi
  fi
  DRAIN_OUT=$(FM_WAKE_DRAIN_SKIP_PROMISE_REVIEW=1 "$SCRIPT_DIR/fm-wake-drain.sh" 2>&1)
  DRAIN_RC=$?
  if [ "$DRAIN_RC" -ne 0 ]; then
    printf 'WAKE DRAIN INCOMPLETE: run bin/fm-wake-drain.sh before acknowledging any wake.\n'
  fi
  if [ -n "$DRAIN_OUT" ]; then
    while IFS= read -r drain_line; do
      if [[ $drain_line =~ ^[0-9]+$'\t'[0-9]+$'\t' ]]; then
        fm_cap_line_var "$drain_line"
        printf '%s\n' "$FM_LINE_CAP_LINE"
      else
        printf '%s\n' "$drain_line"
      fi
    done <<EOF
$DRAIN_OUT
EOF
  else
    printf '(no queued wakes)\n'
  fi
fi

# --- 4. supervision operating instructions ----------------------------------
stage supervision-instructions

if [ "$PRIMARY_HARNESS" = pi ] || [ "$PRIMARY_HARNESS" = pi-signed ]; then
  PI_EXT="$FM_ROOT/.pi/extensions/fm-primary-pi-watch.ts"
  PI_TURNEND_EXT="$FM_ROOT/.pi/extensions/fm-primary-turnend-guard.ts"
  PI_WATCH_MARKER="$STATE/.pi-watch-extension-loaded"
  PI_TURNEND_MARKER="$STATE/.pi-turnend-extension-loaded"
  PI_LOCK="$STATE/.lock"
  PI_RESTART_COMMAND=$PRIMARY_HARNESS
  [ "$PRIMARY_HARNESS" != pi ] || PI_RESTART_COMMAND='plain pi'
  PI_WATCH_VERSION=$(fm_pi_extension_version "$PI_EXT" || printf '')
  PI_TURNEND_VERSION=$(fm_pi_extension_version "$PI_TURNEND_EXT" || printf '')
  if ! fm_pi_extension_loaded "$PI_WATCH_MARKER" "$PI_WATCH_VERSION" "$PI_LOCK" active \
    || ! fm_pi_extension_loaded "$PI_TURNEND_MARKER" "$PI_TURNEND_VERSION" "$PI_LOCK"; then
    printf 'PI_WATCH_EXTENSION: not loaded - approve Pi project trust once per clone, then restart %s so %s and %s auto-load for turn-end guard and background wake coverage; use -e %s -e %s only if project hooks are not trusted\n' "$PI_RESTART_COMMAND" "$PI_TURNEND_EXT" "$PI_EXT" "$PI_TURNEND_EXT" "$PI_EXT"
  fi
fi
"$SCRIPT_DIR/fm-supervision-instructions.sh" \
  --harness "$PRIMARY_HARNESS" \
  --read-only "$READ_ONLY"

# --- 5. read-once contract -------------------------------------------------
# Ahead of the two digests it governs, not after them: a truncated tail is
# exactly what drops a closing reminder, and this contract is what stops the
# next turn from re-reading everything the digest just printed. Because it now
# arrives BEFORE its subject, it also names the one condition that voids it -
# a stage that never ran, which the truncation banner names by stage.
stage read-once
section "READ-ONCE CONTRACT"
printf 'Below is a summary of data/backlog.md, one line per state/*.meta task with\n'
printf 'its latest state/*.status line, the project registry (data/projects.json) as one\n'
printf 'line per project, and %s in full.\n' "$(startup_memory_full_files_sentence)"
cat <<'EOF'
Do NOT re-read any of them after reading this digest, and do NOT bulk-read
data/backlog.md, state/*.meta, or state/*.status.

Read one source only when:
  - this digest flagged it ABSENT or it looked corrupt,
  - one task's worktree, branch, or harness is needed (state/<id>.meta), or its
    older status lines are (state/<id>.status),
  - a full task body or an omitted row is needed (bin/fm-tasks-axi.sh show <id>
    --full, or the command printed with the omission),
  - NETWORK CHECKS reported IN PROGRESS and this turn needs the verdict
    (bin/fm-startup-network.sh report),
  - or a STARTUP TRUNCATED banner or a re-emit read cue says a stage never
    printed.
EOF

if [ "$REEMIT" -eq 1 ]; then
  cat <<'EOF'

On this context re-emit CONTEXT is a manifest (path, byte size, hash) rather
than full bodies, the backlog shows counts, the in-flight rows that are not
held, and the bounded ready and Backlog.md draft lists, but not held or
blocked rows. Work under way skips the endpoint check.
EOF
fi

# Every remote read in a session start shares one deadline: one route's reads
# queue behind one another in its execution home's job lane, so per-read bounds
# would add up across the rows.
remote_unanswered() {
  printf 'the remote probe did not answer within %ss; the digest continued past it' "$REMOTE_TIMEOUT"
}
remote_read() {  # <route> <fm-command> [args...]: fm-on.sh bounded by what is left of the shared deadline
  local left=$((REMOTE_DEADLINE - SECONDS))
  [ "$left" -gt 0 ] || return 124
  fm_run_timed "$left" "$SCRIPT_DIR/fm-on.sh" "$@"
}

remote_batch_field() {  # <batch> <id> <field>: the field value in the id block, or empty
  printf '%s\n' "$1" | awk -v want="id=$2" -v prefix="$3=" '
    $0 == want { hit = 1; next }
    hit && $0 == "" { exit }
    hit && index($0, prefix) == 1 { print substr($0, length(prefix) + 1); exit }
  '
}

fm_session_start_remote_verdict() {  # <meta> <id> <window> <route> <state> <route-info>: the endpoint line, recovering a pending launch
  local meta=$1 id=$2 window=$3 route=$4 state=$5 info=$6 target gen endpoint
  local remote_target remote_session remote_worktree remote_project remote_kind remote_harness expected_session lock tmp line
  endpoint="endpoint: launch unconfirmed (route=$route window=$window)"
  target=$(fm_meta_get "$meta" remote_target)
  if [ "$target" != pending ]; then
    case "$state" in
      alive) endpoint="endpoint: alive (backend=remote window=$window)" ;;
      dead|missing) endpoint="endpoint: dead (backend=remote window=$window)" ;;
      *) endpoint="endpoint: unknown (backend=remote window=$window)" ;;
    esac
    printf '%s\n' "$endpoint"
    return 0
  fi
  gen=$(fm_meta_get "$meta" spawn_gen)
  [ "$state" = alive ] && [ -n "$gen" ] && [ "$(fm_meta_get "$meta" remote_backend)" = herdr ] || { printf '%s\n' "$endpoint"; return 0; }
  [ "$(fm_remote_registry_field "$DATA/remote-homes.md" "$route" root)" = "$(fm_meta_get "$meta" remote_root)" ] || { printf '%s\n' "$endpoint"; return 0; }
  [ "$(printf '%s\n' "$info" | sed -n 's/^backend=//p')" = herdr ] || { printf '%s\n' "$endpoint"; return 0; }
  remote_target=$(printf '%s\n' "$info" | sed -n 's/^target=//p')
  remote_session=$(printf '%s\n' "$info" | sed -n 's/^herdr_session=//p')
  remote_worktree=$(printf '%s\n' "$info" | sed -n 's/^worktree=//p')
  remote_project=$(printf '%s\n' "$info" | sed -n 's/^project=//p')
  remote_kind=$(printf '%s\n' "$info" | sed -n 's/^kind=//p')
  remote_harness=$(printf '%s\n' "$info" | sed -n 's/^harness=//p')
  expected_session=$(fm_remote_registry_field "$DATA/remote-homes.md" "$route" session) || { printf '%s\n' "$endpoint"; return 0; }
  [ "$remote_session" = "$expected_session" ] && [ "$remote_kind" = "$(fm_meta_get "$meta" kind)" ] &&
    [ "$remote_harness" = "$(fm_meta_get "$meta" harness)" ] &&
    [ "$remote_project" = "$(fm_meta_get "$meta" project)" ] || { printf '%s\n' "$endpoint"; return 0; }
  case "$remote_target" in "$remote_session":?*) ;; *) printf '%s\n' "$endpoint"; return 0 ;; esac
  case "$remote_worktree" in /*) ;; *) printf '%s\n' "$endpoint"; return 0 ;; esac
  endpoint="endpoint: alive (backend=remote window=$window)"
  lock=$(fm_meta_lock_path "$meta") || { printf '%s\n' "$endpoint"; return 0; }
  fm_lock_try_acquire "$lock" || { printf '%s\n' "$endpoint"; return 0; }
  if [ "$(fm_meta_get "$meta" spawn_gen)" != "$gen" ] || [ "$(fm_meta_get "$meta" remote_target)" != pending ] ||
    [ "$(fm_meta_get "$meta" remote_route)" != "$route" ]; then
    fm_lock_release "$lock"
    printf '%s\n' "$endpoint"
    return 0
  fi
  tmp=$(mktemp "$STATE/.$id.remote-recovery.XXXXXX") || { fm_lock_release "$lock"; printf '%s\n' "$endpoint"; return 0; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in worktree=*|project=*|remote_target=*|remote_herdr_session=*|remote_pending_reason=*) ;; *) printf '%s\n' "$line" >> "$tmp" ;; esac
  done < "$meta"
  printf 'worktree=%s\nproject=%s\nremote_target=%s\nremote_herdr_session=%s\n' "$remote_worktree" "$remote_project" "$remote_target" "$remote_session" >> "$tmp"
  if ! fm_backend_validate_task_endpoint "$tmp" "$id" || ! fm_backlog_atomic_transition publish "$tmp" "$meta" "task record" "$STATE"; then
    rm -f "$tmp"
  fi
  fm_lock_release "$lock"
  printf '%s\n' "$endpoint"
}

remote_task_unanswered() {  # <meta> <id> <window>: the no-answer line for a task whose route never answered
  if [ "$(fm_meta_get "$1" remote_target)" != pending ]; then
    printf 'endpoint: unknown (backend=remote window=%s - %s)\n' "$3" "$(remote_unanswered)"
  else
    printf 'endpoint: launch unconfirmed (route=%s window=%s - %s)\n' "$(fm_meta_get "$1" remote_route)" "$3" "$(remote_unanswered)"
  fi
}
remote_task_endpoint_for_row() {  # <meta> <id> <window>: the endpoint line from the route batch; fails when the route never answered
  local meta=$1 id=$2 window=$3 route batch state target info
  route=$(fm_meta_get "$meta" remote_route)
  if [ "$READ_ONLY" -eq 0 ] && [ -n "$route" ]; then
    batch=$(remote_probe_result "route-tasks:$route") || return 1
    state=$(remote_batch_field "$batch" "$id" state)
    target=$(fm_meta_get "$meta" remote_target)
    case "$state" in
      '') ;;
      __timeout__)
        if [ "$target" != pending ]; then
          printf 'endpoint: unknown (backend=remote window=%s - %s)\n' "$window" "$(remote_unanswered)"
        else
          printf 'endpoint: launch unconfirmed (route=%s window=%s - %s)\n' "$route" "$window" "$(remote_unanswered)"
        fi
        return 0 ;;
      __error__) ;;
      *)
        info=$(printf '%s\n' "$batch" | awk -v want="id=$id" '
          $0 == want { hit = 1; next }
          hit && $0 == "" { exit }
          hit { print }
        ')
        fm_session_start_remote_verdict "$meta" "$id" "$window" "$route" "$state" "$info"
        return 0 ;;
    esac
    if [ "$target" != pending ]; then
      printf 'endpoint: unknown (backend=remote window=%s)\n' "$window"
    else
      printf 'endpoint: launch unconfirmed (route=%s window=%s)\n' "$route" "$window"
    fi
    return 0
  fi
  printf 'endpoint: launch unconfirmed (route=%s window=%s)\n' "$route" "$window"
}

# Stays under sshd's default MaxStartups of 10 unauthenticated connections.
REMOTE_PROBE_CONCURRENCY=6
# A probe's reads end by the deadline; the grace covers its local work after them.
REMOTE_PROBE_GRACE=3
REMOTE_DEADLINE=0
REMOTE_PROBE_DIR=
REMOTE_PROBE_KEYS=()
REMOTE_ROUTE_IDS=()
REMOTE_ROUTE_TASK_IDS=()
REMOTE_PROBE_PIDS=()
REMOTE_PROBE_LAUNCHED=0

remote_probe_add_capacity() {  # <route>
  REMOTE_PROBE_KEYS[${#REMOTE_PROBE_KEYS[@]}]="capacity:$1"
}
remote_route_task_ids() {  # <route>: the space-joined task ids registered for the route
  local route=$1 n
  for ((n = 0; n < ${#REMOTE_ROUTE_IDS[@]}; n++)); do
    if [ "${REMOTE_ROUTE_IDS[n]}" = "$route" ]; then
      printf '%s' "${REMOTE_ROUTE_TASK_IDS[n]}"
      return 0
    fi
  done
  return 1
}
remote_probe_add_task() {  # <meta> <id> <window>
  local n route
  route=$(fm_meta_get "$1" remote_route)
  [ "$READ_ONLY" -eq 0 ] && [ -n "$route" ] || return 0
  for ((n = 0; n < ${#REMOTE_ROUTE_IDS[@]}; n++)); do
    if [ "${REMOTE_ROUTE_IDS[n]}" = "$route" ]; then
      REMOTE_ROUTE_TASK_IDS[n]="${REMOTE_ROUTE_TASK_IDS[n]} $2"
      return 0
    fi
  done
  n=${#REMOTE_ROUTE_IDS[@]}
  REMOTE_PROBE_KEYS[${#REMOTE_PROBE_KEYS[@]}]="route-tasks:$route"
  REMOTE_ROUTE_IDS[n]=$route
  REMOTE_ROUTE_TASK_IDS[n]=$2
}
remote_probe_run() {  # <index>
  local key=${REMOTE_PROBE_KEYS[$1]}
  case "$key" in
    capacity:*) remote_capacity_probe "${key#capacity:}" ;;
    route-tasks:*) remote_route_batch_probe "${key#route-tasks:}" ;;
  esac
}
remote_probe_launch_next() {
  local n=$REMOTE_PROBE_LAUNCHED
  [ "$n" -lt "${#REMOTE_PROBE_KEYS[@]}" ] || return 1
  remote_probe_run "$n" > "$REMOTE_PROBE_DIR/$n" 2>/dev/null < /dev/null &
  REMOTE_PROBE_PIDS[n]=$!
  REMOTE_PROBE_LAUNCHED=$((n + 1))
}
remote_probe_fill() {
  local n running=0
  for ((n=0; n<REMOTE_PROBE_LAUNCHED; n++)); do
    ! kill -0 "${REMOTE_PROBE_PIDS[n]}" 2>/dev/null || running=$((running + 1))
  done
  while [ "$running" -lt "$REMOTE_PROBE_CONCURRENCY" ] && remote_probe_launch_next; do
    running=$((running + 1))
  done
}
remote_probes_start() {
  [ "${#REMOTE_PROBE_KEYS[@]}" -gt 0 ] || return 0
  REMOTE_PROBE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-startup-probes.XXXXXXXX") || return 0
  trap 'rm -rf -- "$REMOTE_PROBE_DIR"' EXIT
  REMOTE_DEADLINE=$((SECONDS + REMOTE_TIMEOUT))
  remote_probe_fill
}
remote_probe_result() {  # <key>: fails when the probe outlived the deadline plus grace or printed nothing
  local key=$1 n pid
  [ -n "$REMOTE_PROBE_DIR" ] || return 1
  for ((n=0; n<${#REMOTE_PROBE_KEYS[@]}; n++)); do
    [ "${REMOTE_PROBE_KEYS[n]}" != "$key" ] || break
  done
  [ "$n" -lt "${#REMOTE_PROBE_KEYS[@]}" ] || return 1
  while [ "$n" -ge "$REMOTE_PROBE_LAUNCHED" ]; do remote_probe_launch_next || return 1; done
  pid=${REMOTE_PROBE_PIDS[n]}
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$SECONDS" -ge "$((REMOTE_DEADLINE + REMOTE_PROBE_GRACE))" ]; then
      kill -TERM "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 1
    fi
    remote_probe_fill
    sleep 0.1
  done
  wait "$pid" 2>/dev/null || true
  [ -s "$REMOTE_PROBE_DIR/$n" ] || return 1
  cat "$REMOTE_PROBE_DIR/$n"
}

remote_capacity_probe() {  # <route>
  local route=$1 capacity_out read_rc=0
  capacity_out=$(remote_read "$route" fm-session-start.sh --heavy-limit 2>&1) || read_rc=$?
  if [ "$read_rc" -eq 0 ]; then
    printf '%s: %s\n' "$route" "$capacity_out"
  elif fm_timed_out "$read_rc"; then
    printf '%s: heavy worker limit unavailable (%s)\n' "$route" "$(remote_unanswered)"
  else
    printf '%s: heavy worker limit unavailable\n' "$route"
  fi
}
remote_route_batch_fallback() {  # <route> <id...>: per-task reads when the batch verb is missing
  local route=$1 id st info rc
  shift
  for id in "$@"; do
    rc=0
    st=$(remote_read "$route" fm-remote-worker-control.sh state "$id" 2>/dev/null) || rc=$?
    if [ "$rc" -eq 0 ]; then
      printf 'id=%s\nstate=%s\n' "$id" "$st"
      if [ "$st" = alive ]; then
        info=$(remote_read "$route" fm-remote-worker-control.sh route "$id" 2>/dev/null) || info=
        [ -z "$info" ] || printf '%s\n' "$info" | sed -n '/^schema=/d; /^backend=/p; /^target=/p; /^kind=/p; /^harness=/p; /^worktree=/p; /^project=/p; /^herdr_session=/p'
      fi
      printf '\n'
    elif fm_timed_out "$rc"; then
      printf 'id=%s\nstate=__timeout__\n\n' "$id"
    else
      printf 'id=%s\nstate=__error__\n\n' "$id"
    fi
  done
}
remote_route_batch_probe() {  # <route>: one states hop for every task on the route
  local route=$1 ids batch_out rc=0
  ids=$(remote_route_task_ids "$route") || return 0
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  batch_out=$(remote_read "$route" fm-remote-worker-control.sh states $ids 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$batch_out"
  elif fm_timed_out "$rc"; then
    return 0
  else
    # shellcheck disable=SC2086
    remote_route_batch_fallback "$route" $ids
  fi
}

# --- 6. fleet-state digest ---------------------------------------------
# Before CONTEXT: a harness cuts an oversized digest from the tail, and live
# fleet identity is what that cut must never take.
stage fleet-state
section "FLEET STATE"
REMOTE_ROUTES_READABLE=0
if [ "$READ_ONLY" -eq 0 ] && [ -f "$DATA/remote-homes.md" ] && [ ! -L "$DATA/remote-homes.md" ]; then
  REMOTE_ROUTES_READABLE=1
  while IFS= read -r route_line || [ -n "$route_line" ]; do
    case "$route_line" in '- '*) ;; *) continue ;; esac
    ! fm_remote_registry_parse_line "$route_line" || remote_probe_add_capacity "$FM_REMOTE_REGISTRY_ID"
  done < "$DATA/remote-homes.md"
fi
META_FILES=()
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  META_FILES[${#META_FILES[@]}]=$meta
  [ "$REEMIT" -eq 0 ] && [ -n "$(fm_meta_get "$meta" remote_host)" ] || continue
  remote_probe_add_task "$meta" "$(basename "$meta" .meta)" "$(fm_meta_get "$meta" window)"
done
remote_probes_start
if ! overdue_promises=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-promise.sh" list --overdue 2>&1); then
  subsection "OVERDUE PROMISES AND OWNER ANSWERS"
  printf 'review unavailable: %s\n' "$overdue_promises"
elif [ -n "$overdue_promises" ]; then
  subsection "OVERDUE PROMISES AND OWNER ANSWERS"
  printf '%s\n' "$overdue_promises"
fi
subsection "Machine worker limits"
if fm_worker_limit_config "$CONFIG" && fm_worker_live_count "$STATE" ""; then
  printf 'supervised by this home: %s/%s live workers across all runners\n' "$FM_WORKER_LIVE_COUNT" "$FM_WORKER_LIMIT"
else
  printf 'supervised by this home: worker limit unavailable: %s\n' "$FM_WORKER_LIMIT_ERROR"
fi
if capacity_out=$("$SCRIPT_DIR/fm-session-start.sh" --heavy-limit 2>&1); then
  printf 'local: %s\n' "$capacity_out"
else
  printf 'local: %s\n' "${capacity_out:-heavy worker limit unavailable}"
fi
if [ "$REMOTE_ROUTES_READABLE" -eq 1 ]; then
  while IFS= read -r route_line || [ -n "$route_line" ]; do
    case "$route_line" in '- '*) ;; *) continue ;; esac
    if ! fm_remote_registry_parse_line "$route_line"; then
      printf 'remote: invalid execution-home route\n'
      continue
    fi
    remote_probe_result "capacity:$FM_REMOTE_REGISTRY_ID" ||
      printf '%s: heavy worker limit unavailable (%s)\n' "$FM_REMOTE_REGISTRY_ID" "$(remote_unanswered)"
  done < "$DATA/remote-homes.md"
fi
print_other_homes
if [ "$READ_ONLY" -eq 0 ] && [ "$REEMIT" -eq 0 ]; then
  BOARD_SYNC_OUT=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-backlog-projects-sync.sh" 2>&1) || true
  if [ -n "$BOARD_SYNC_OUT" ]; then
    subsection "Backlog.md board projects"
    printf '%s\n' "$BOARD_SYNC_OUT"
  fi
fi
print_host_order_refusals
print_backlog_compact "$DATA/backlog.md" "data/backlog.md"

subsection "Work under way (state/*.meta; one line per task with its latest status line, an event rather than current state)"
META_FOUND=0
for meta in ${META_FILES[@]+"${META_FILES[@]}"}; do
  META_FOUND=1
  id=$(basename "$meta" .meta)
  if [ "$REEMIT" -eq 1 ]; then
    print_meta_reemit_line "$meta" "$id"
    continue
  fi
  window=$(fm_meta_get "$meta" window)
  target=$(fm_backend_target_of_meta "$meta")
  if [ -n "$(fm_meta_get "$meta" remote_host)" ]; then
    endpoint=$(remote_task_endpoint_for_row "$meta" "$id" "$window") ||
      endpoint=$(remote_task_unanswered "$meta" "$id" "$window")
    print_meta_line "$meta" "$id" "$endpoint"
    continue
  fi
  if [ -n "$window" ]; then
    backend=$(fm_backend_of_meta "$meta")
    endpoint_rc=0
    fm_session_start_endpoint_read "$backend" "${target:-$window}" "fm-$id" || endpoint_rc=$?
    # Only the timeout owner's own statuses mean the read itself failed: 124 is
    # the bound firing and >=128 is a signal death. Every other nonzero status
    # is the probe's own verdict that the endpoint is gone.
    if [ "$endpoint_rc" -eq 0 ]; then
      endpoint="endpoint: alive (backend=$backend window=$window)"
    elif [ "$endpoint_rc" -eq 124 ] || [ "$endpoint_rc" -ge 128 ]; then
      endpoint="endpoint: error (backend=$backend window=$window - the endpoint read died or hit its ${ENDPOINT_TIMEOUT}s bound; the digest continued past it)"
    else
      endpoint="endpoint: dead (backend=$backend window=$window)"
    fi
  else
    endpoint='endpoint: unknown (no window recorded)'
  fi
  print_meta_line "$meta" "$id" "$endpoint"
done
[ "$META_FOUND" -eq 1 ] || printf '(none)\n'

subsection "Finished workspaces still open"
FINISHED_WORKSPACES=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
  FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-finished-cleanup.sh" list 2>&1) || FINISHED_WORKSPACES="finished workspace scan failed: $FINISHED_WORKSPACES"
[ -n "$FINISHED_WORKSPACES" ] && printf '%s\n' "$FINISHED_WORKSPACES" || printf '(none)\n'

subsection "Orphan status logs (state/*.status without matching .meta)"
ORPHAN_STATUS_FOUND=0
for status in "$STATE"/*.status; do
  [ -f "$status" ] || continue
  id=$(basename "$status" .status)
  [ -f "$STATE/$id.meta" ] && continue
  ORPHAN_STATUS_FOUND=1
  fm_cap_line_var "$(last_status_line "$status")"
  printf '%s (%s) - latest: %s\n' "$id" "$status" "$FM_LINE_CAP_LINE"
done
[ "$ORPHAN_STATUS_FOUND" -eq 1 ] || printf '(none)\n'


# --- 7. network checks ------------------------------------------------------
# Deliberately here and not later: these lines are actionable (a stuck clone or
# broken GitHub auth), and the section
# after this one is the curated memory a truncated tail is meant to take first.
# Deliberately here and not earlier: this is the last point in the digest, so the
# worker started at step 1 has had the whole composition above to finish in. It
# is a NON-BLOCKING read either way - whatever the worker has published by now is
# printed, and whatever it has not is named as not yet confirmed.
stage network-checks
section "NETWORK CHECKS"
if [ "$READ_ONLY" -eq 1 ]; then
  printf 'skipped (read-only session) - GitHub authentication, project clone refresh,\n'
  printf 'and inactive terminal-outcome reconciliation.\n'
  printf 'They need the fleet lock, and this session must not spawn, steer, or merge, so it\n'
  printf 'has no action they would gate. The session holding the lock runs them.\n'
else
  "$SCRIPT_DIR/fm-startup-network.sh" harvest --pid $$ 2>&1 || true
fi

# --- 8. context digest -----------------------------------------------------
# Last of the bulk sections: curated memory is stable session to session and
# recoverable with one read, so it is the cheapest thing for a tail cut to take.
stage context
section "CONTEXT"
for STARTUP_MEMORY_FILE in "${FM_STARTUP_MEMORY_FILES[@]}"; do
  case "$STARTUP_MEMORY_FILE" in
    data/projects.json)
      subsection "$STARTUP_MEMORY_FILE"
      print_projects_registry_compact "$DATA"
      continue ;;
    data/*) STARTUP_MEMORY_LABEL=$STARTUP_MEMORY_FILE ;;
    *) STARTUP_MEMORY_LABEL="$STARTUP_MEMORY_FILE (shared)" ;;
  esac
  print_file_or_absent \
    "$(fm_startup_memory_file_path "$STARTUP_MEMORY_FILE" "$FM_ROOT" "$DATA")" "$STARTUP_MEMORY_LABEL"
done
if CAPTAIN_CHECK_OUT=$("$SCRIPT_DIR/fm-person-check.sh" --captain "$DATA/person.md" 2>&1); then
  :
else
  CAPTAIN_CHECK_RC=$?
  if [ "$CAPTAIN_CHECK_RC" -eq 1 ]; then
    subsection "Person rules check"
    printf '%s\n' "$CAPTAIN_CHECK_OUT"
  fi
fi
if LEARNINGS_CHECK_OUT=$("$SCRIPT_DIR/fm-learnings-check.sh" --learnings "$DATA/learnings.md" 2>&1); then
  :
else
  LEARNINGS_CHECK_RC=$?
  if [ "$LEARNINGS_CHECK_RC" -eq 1 ]; then
    subsection "Learnings check"
    printf '%s\n' "$LEARNINGS_CHECK_OUT"
  fi
fi

# --- 9. closing reminder -----------------------------------------------
stage next-step
section "NEXT STEP"
if [ "$READ_ONLY" -eq 1 ]; then
  cat <<'EOF'
This session did not acquire the fleet lock. Stay read-only: do not arm,
drain, spawn, steer, merge, or repair fleet state from here. Only a session
with verified fleet-lock ownership may perform mutable follow-up.

EOF
else
cat <<EOF
Follow the supervision operating instructions block above for harness '$PRIMARY_HARNESS'.
This script never starts supervision itself.

EOF
fi
cat <<'EOF'
The digest above is complete for this session start. The READ-ONCE CONTRACT
section near the top of it governs what may still be read from disk.
EOF

if [ "$READ_ONLY" -eq 0 ] && [ "$REEMIT" -eq 0 ]; then
  COMPLETION_RECORDED=0
  COMPLETION_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
  fm_session_pid_valid "$COMPLETION_PID" || COMPLETION_PID=
  COMPLETION_TMP=$(mktemp "$STATE/.session-start-complete.XXXXXX" 2>/dev/null || true)
  if [ -n "$COMPLETION_PID" ] && [ -n "$COMPLETION_TMP" ] \
    && printf '%s\n' "$COMPLETION_PID" > "$COMPLETION_TMP" 2>/dev/null \
    && mv -f "$COMPLETION_TMP" "$COMPLETION_FILE" 2>/dev/null; then
    COMPLETION_RECORDED=1
  else
    [ -z "$COMPLETION_TMP" ] || rm -f "$COMPLETION_TMP" 2>/dev/null || true
    printf '\nSESSION_START_COMPLETION: not recorded - the next clear or compact will run a full startup.\n'
  fi
  if [ "$SESSION_SOURCE" = startup ] && [ "$COMPLETION_RECORDED" -eq 1 ] && [ -n "$AGENTS_START_HASH" ]; then
    if ! write_agents_baseline "$COMPLETION_PID" "$AGENTS_START_HASH"; then
      printf '\nSESSION_START_AGENTS_BASELINE: not recorded - a later supported rebuild will re-emit AGENTS.md.\n'
    fi
  fi
  rm -f "$SESSION_START_PROGRESS_FILE" "$SESSION_START_PROGRESS_OWNER" 2>/dev/null || true
fi

if [ -n "${FM_TIMING_LOG:-}" ]; then
  fm_timing_record digest "$timed_stage" "$stage_started"
fi
exit 0
