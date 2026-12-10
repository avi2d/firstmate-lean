#!/usr/bin/env bash
# fm-session-resume.sh [--source <source>] - short resume after a compaction.
# Prints only what can change across a compaction and never reprints the digest.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
COMPLETION_FILE="$STATE/.session-start-complete"
AGENTS_BASELINE_FILE="$STATE/.session-start-agents-baseline"

SESSION_SOURCE=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --source)
      SESSION_SOURCE=${2:-}
      if [ $# -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*) SESSION_SOURCE=${1#--source=}; shift ;;
    -h|--help)
      printf '%s\n' 'Usage: fm-session-resume.sh [--source <source>]'
      exit 0
      ;;
    *) shift ;;
  esac
done

if [ -n "${FM_TASK_ID:-}${FM_TASK_INBOX:-}" ]; then
  printf 'fm-session-resume: a task worker attempted supervisor resume; resume the worker brief in its recorded worktree\n' >&2
  exit 1
fi

# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"

hash_resume_file_sha256() {
  local file=$1 digest
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    digest=$(shasum -a 256 "$file" 2>/dev/null | awk 'length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit } END { if (!found) exit 1 }') \
      && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$file" 2>/dev/null | awk 'length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit } END { if (!found) exit 1 }') \
      && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  return 1
}

SESSION_SOURCE=${SESSION_SOURCE:-compact}
if ! fm_session_lock_owned_by_self "$STATE" 2>/dev/null; then
  exec "$SCRIPT_DIR/fm-session-start.sh" --source "${SESSION_SOURCE:-compact}"
fi

LOCK_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
COMPLETION_PID=$(cat "$COMPLETION_FILE" 2>/dev/null || true)
if [ -z "$LOCK_PID" ] || [ "$LOCK_PID" != "$COMPLETION_PID" ]; then
  exec "$SCRIPT_DIR/fm-session-start.sh" --source "${SESSION_SOURCE:-compact}"
fi

PRIMARY_HARNESS=$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null || printf unknown)

printf 'SESSION RESUME (AFTER COMPACT) - %s\n' "$FM_HOME"
printf 'This session already took the helm and compaction only summarized context.\n'
printf 'The digest is not reprinted. Do not rerun bin/fm-session-start.sh.\n'
printf 'Lock verified: harness pid %s still owns the fleet lock.\n' "$LOCK_PID"

REFRESHED=0
if [ -f "$AGENTS_BASELINE_FILE" ] && [ ! -L "$AGENTS_BASELINE_FILE" ]; then
  BASELINE_PID=$(sed -n '1p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  BASELINE_HASH=$(sed -n '2p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  CURRENT_HASH=$(hash_resume_file_sha256 "$FM_ROOT/AGENTS.md" 2>/dev/null || true)
  if [ -n "$CURRENT_HASH" ] && { [ "$BASELINE_PID" != "$LOCK_PID" ] || [ "$BASELINE_HASH" != "$CURRENT_HASH" ]; }; then
    case "$PRIMARY_HARNESS:$SESSION_SOURCE" in
      pi:compact|pi-signed:compact)
        printf '\nCURRENT AGENTS.md - INSTRUCTION REFRESH\n'
        printf 'The complete on-disk AGENTS.md below supersedes the instruction copy this session started with.\n\n'
        cat "$FM_ROOT/AGENTS.md" 2>/dev/null || printf '(AGENTS.md unreadable)\n'
        REFRESHED=1
        ;;
    esac
  fi
fi
if [ "$REFRESHED" -eq 0 ]; then
  printf 'Instructions unchanged since startup.\n'
fi

QUEUE_COUNT=0
if [ -f "$STATE/.wake-queue" ] && [ ! -L "$STATE/.wake-queue" ]; then
  QUEUE_COUNT=$(grep -c . "$STATE/.wake-queue" 2>/dev/null || printf '0')
  case "$QUEUE_COUNT" in ''|*[!0-9]*) QUEUE_COUNT=0 ;; esac
fi
printf 'Wake queue: %s record(s) queued. Drain as turn work with bin/fm-wake-drain.sh before acknowledgement.\n' "$QUEUE_COUNT"
printf 'Skipped as stable across compaction: bootstrap sweeps, fleet-state bulk, network checks, context file bodies.\n'
printf 'Next: follow the supervision instructions already in context to arm, drain, and acknowledge.\n'
exit 0
