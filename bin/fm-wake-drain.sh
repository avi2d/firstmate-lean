#!/usr/bin/env bash
# Present durable watcher wake records, retire rows no actor could ever consume,
# optionally acknowledge handled records,
# annotate every unread line for validated signal status keys, surface unread
# informational status lines, latest captain-facing statuses not covered by a
# newer branch outcome, OPEN DECISIONS, and user-call record divergence, then
# assert liveness.
#
# Keep sequence-bound row consumption independent from generation-bound episode
# retirement; docs/watcher-continuity.md owns the recovery contract.
# Every scratch file this script mints (.main-eligible-rows.tmp.*,
# .wake-rows.consume.*, .wake-queue.retire.*, .wake-queue.ack.*,
# .wake-queue.actor-view.*) is created and removed under the queue lock, so one
# found while taking that lock was left by a drain that died mid-write; each
# locked drain rotates such leftovers away before doing anything else.
# FM_STATUS_PRESENTATION_LOCK_TIMEOUT sets the positive whole-second wait for
# presentation-path locks (default 10); queue mutation locks remain blocking.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

DRAIN_TMP=
DRAIN_VIEW_TMP=
DRAIN_LOCK_HELD=false
RAW_ROWS=
RECOVERY_MARKER="$STATE/.watcher-down"
RECOVERY_MARKER_TOKEN=
RECOVERY_ACK_REQUIRED=false
RECOVERY_ACK_MOVED=false
ACK_THROUGH=
ACTION_MODE=
ACTION_PENDING=
ACTION_DONE=
ACTION_DELIVERY_LOCK=
ACK_GENERATION=
ACK_REMOVED=0
PRESENTED_MAX=0
ACK_FINGERPRINTS=
ACK_NOTICE_FINGERPRINTS=
PRESENTATION_LOCK_TIMEOUT=${FM_STATUS_PRESENTATION_LOCK_TIMEOUT:-10}
case "$PRESENTATION_LOCK_TIMEOUT" in ''|*[!0-9]*|0) PRESENTATION_LOCK_TIMEOUT=10 ;; esac

# --- per-actor consume (docs/watcher-continuity.md "Per-actor acknowledgement") --
# main (FM_SUPERVISION_ACTOR unset or "main", via fm-lease-lib.sh's fm_lease_actor
# - the same actor identity fm-send.sh/fm-control.sh/fm-teardown.sh already use)
# claims every row not already granted to branch, then drains and acks only
# that claimed set. branch (FM_SUPERVISION_ACTOR=branch, injected
# deterministically by the Pi branch extension's bash tool - never agent
# memory) drains and acks only the row set the extension granted to it.
# .pi/extensions/lib/fm-branch-dispatch.ts is the single owner of that
# eligibility classification (which signal/stale rows resolve to a known
# project, and the existing all-unread-rows-safe rule for a heartbeat); this
# script never reclassifies a row itself, it only consumes the extension's
# already-computed verdict. The extension writes the exact eligible sequence
# numbers to ELIGIBLE_ROWS_FILE under the queue lock, immediately before every
# branch prompt, so the file is always fresh for the one wake that prompt is about to
# handle (the branch drains and acks exactly once per prompt, serialized by
# its own branchChain, before the next wake can overwrite the file).
# A row whose sequence number is not in that file is left completely
# untouched by a branch-actor drain or ack, no matter its sequence number
# relative to what the branch presents or consumes - that per-row scoping,
# not a cutoff comparison, is what makes a mixed main-only + task-local queue
# safe to split: the branch's ack can never remove a row it was not granted,
# so it can never swallow a main-owned row still waiting for main.
ACTOR=$(fm_lease_actor) || exit 2
ELIGIBLE_ROWS_FILE="$STATE/.branch-eligible-rows"
ELIGIBLE_OWNER_FILE="$STATE/.branch-eligible-owner"
MAIN_ROWS_FILE="$STATE/.main-eligible-rows"

rows_file_valid() { fm_wake_grant_rows_valid "$1"; }

# rotate_scratch_locked: remove scratch a dead drain left behind (header).
rotate_scratch_locked() {
  local scratch
  for scratch in "$STATE"/.main-eligible-rows.tmp.* "$STATE"/.wake-rows.consume.* \
    "$STATE"/.wake-queue.retire.* "$STATE"/.wake-queue.ack.* "$STATE"/.wake-queue.actor-view.* \
    "$STATE"/.wake-action.tmp.*; do
    [ -e "$scratch" ] || [ -L "$scratch" ] || continue
    rm -f -- "$scratch"
  done
}

reclaim_stale_branch_grant_locked() {
  [ -e "$ELIGIBLE_ROWS_FILE" ] || [ -L "$ELIGIBLE_ROWS_FILE" ] || return 0
  if ! fm_wake_branch_grant_live "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE"; then
    rm -f -- "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE"
  fi
}

# Retire rows no actor can ever consume. A claim, a presentation, and an
# acknowledgement all require the five appended fields and a numeric sequence,
# so a truncated or corrupted row is counted as queued while it can never be
# presented and can never be named by an --ack-through cutoff: left alone it
# wedges the queue for good. Main owns that repair - a branch grant can only
# name sequences that were structurally valid when it was published - and it
# runs under the queue lock, so no concurrent append is observed half-written.
# A repair that cannot be written (state/ full, unwritable, unreadable) is
# reported and never fatal: the usable rows are still presentable and
# acknowledgeable, and failing the whole drain would strand them too.
retire_unconsumable_rows_locked() {
  local retired unusable queued kept
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  if DRAIN_TMP=$(mktemp "$STATE/.wake-queue.retire.XXXXXX") \
    && chmod 0600 "$DRAIN_TMP" \
    && unusable=$(awk -F '\t' -v keep="$DRAIN_TMP" '
      NF >= 5 && $2 ~ /^[0-9]+$/ { print > keep; next }
      { shown++; if (shown <= 20) printf "wake drain:   %s\n", $0 }
      END { if (shown > 20) printf "wake drain:   ... %d further unusable row(s) not shown\n", shown - 20 }
    ' "$FM_WAKE_QUEUE"); then
    queued=$(awk 'END { print NR }' "$FM_WAKE_QUEUE")
    kept=$(awk 'END { print NR }' "$DRAIN_TMP")
    retired=$(( queued - kept ))
    if [ "$retired" -eq 0 ]; then
      rm -f -- "$DRAIN_TMP"
      DRAIN_TMP=
      return 0
    fi
    if _fm_atomic_replace "$DRAIN_TMP" "$FM_WAKE_QUEUE"; then
      DRAIN_TMP=
      printf 'wake drain: retired %s unusable queue row(s) that carried no sequence to present or acknowledge:\n%s\n' \
        "$retired" "$unusable" >&2
      return 0
    fi
  fi
  printf 'wake drain: unusable queue row(s) could not be retired (check that %s is readable and %s is writable); continuing with the rows that remain usable\n' \
    "$FM_WAKE_QUEUE" "$STATE" >&2
}

# One bounded line naming the rows a live branch grant is holding, so a main
# drain with nothing of its own never looks like a silently swallowed wake.
print_branch_held_notice() {
  local held seqs
  held=$(fm_wake_actor_pending_count branch "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE") || return 0
  [ "$held" -gt 0 ] || return 0
  seqs=$(fm_wake_grant_rows_valid "$ELIGIBLE_ROWS_FILE" \
    && awk 'NR <= 20 { printf "%s%s", (NR > 1 ? "," : ""), $1 } END { if (NR > 20) printf ",..." }' \
      "$ELIGIBLE_ROWS_FILE")
  printf 'WAKE ROWS HELD BY SUPERVISION BRANCH: %s queued row(s) (%s) are granted to the live supervision branch, which presents and acknowledges them.\n' \
    "$held" "${seqs:-unknown}"
}

write_rows_file_locked() { # <target> <source>
  local target=$1 source=$2
  if [ ! -s "$source" ]; then
    rm -f -- "$target" "$source"
    return
  fi
  chmod 0600 "$source" || return 1
  _fm_atomic_replace "$source" "$target"
}

# claim_main_rows_locked [<cutoff>]: claim every unreserved queued row for main,
# or with a cutoff only the unreserved rows at or below it. Rows main already
# owns stay owned either way.
claim_main_rows_locked() {
  DRAIN_TMP=$(mktemp "$STATE/.main-eligible-rows.tmp.XXXXXX") || return 1
  awk -F '\t' -v branch="$ELIGIBLE_ROWS_FILE" -v main="$MAIN_ROWS_FILE" -v cutoff="${1:-}" '
    BEGIN {
      while ((getline line < branch) > 0) reserved[line]=1
      while ((getline line < main) > 0) owned[line]=1
    }
    NF >= 5 && $2 ~ /^[0-9]+$/ {
      present[$2]=1
      if (!($2 in reserved) && (cutoff == "" || $2 + 0 <= cutoff + 0)) owned[$2]=1
    }
    END { for (seq in owned) if (seq in present) print seq }
  ' "$FM_WAKE_QUEUE" | LC_ALL=C sort -n > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$MAIN_ROWS_FILE" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

consume_actor_rows_locked() { # <rows-file> <cutoff>
  local rows=$1 cutoff=$2 pending=${3:-}
  if [ ! -e "$rows" ] && [ ! -L "$rows" ]; then
    return 0
  fi
  DRAIN_TMP=$(mktemp "$STATE/.wake-rows.consume.XXXXXX") || return 1
  FM_AWK_PENDING="$pending" awk -v cutoff="$cutoff" '
    BEGIN { n=split(ENVIRON["FM_AWK_PENDING"], list, "\n"); for(i=1;i<=n;i++) keep["s" list[i]]=1 }
    $1 ~ /^[0-9]+$/ && ($1 > cutoff || ("s" $1 in keep))
  ' "$rows" > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$rows" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

# A branch-actor drain or ack requires a snapshot to already exist and name at
# least one row. The extension always writes a non-empty snapshot before it
# ever prompts the branch (an empty eligible set means no prompt at all), and
# the branch's own ack removes the snapshot once it consumes every granted row.
# So a missing file with a live owner means this turn's grant was already
# consumed, and otherwise this ran outside that handoff - a wiring bug. Either
# way this must fail loudly rather than silently draining or acking nothing.
require_branch_eligible_rows() {
  rows_file_valid "$ELIGIBLE_ROWS_FILE" && return 0
  if [ ! -e "$ELIGIBLE_ROWS_FILE" ] && [ ! -L "$ELIGIBLE_ROWS_FILE" ] \
    && fm_wake_branch_owner_matches "$ELIGIBLE_OWNER_FILE"; then
    echo "wake drain: this branch's grant was already consumed by its acknowledgement; nothing is left to drain or acknowledge, so do not acknowledge again" >&2
  else
    echo "wake drain: no branch-eligible row snapshot at $ELIGIBLE_ROWS_FILE; refusing to guess what this actor may consume" >&2
  fi
  return 1
}

# The highest sequence this actor has already been presented: the branch's
# grant is exactly its current prompt's rows, and main's claim file is what its
# last drain printed. Read BEFORE an ack re-claims, so a row that arrived since
# presentation is never named as "the current wake" the caller may acknowledge
# unseen. 0 when nothing is on record.
presented_max_row() { # <rows-file>
  if rows_file_valid "$1" 2>/dev/null; then
    awk '$1 ~ /^[0-9]+$/ && $1 > max { max=$1 } END { print (max == "" ? 0 : max) }' "$1"
  else
    printf '0\n'
  fi
}


read_action_locked() {
  local row=$1 path recorded
  path=$(fm_wake_action_path "$2")
  ACTION_STATE=
  ACTION_KIND=
  ACTION_TASK=
  ACTION_DETAIL=
  if [ -e "$path" ] || [ -L "$path" ]; then
    [ -f "$path" ] && [ ! -L "$path" ] || return 1
    {
      IFS=$'\t' read -r ACTION_STATE ACTION_KIND ACTION_TASK ACTION_DETAIL && IFS= read -r recorded
    } < "$path" || return 1
    case "$ACTION_STATE" in observation|pending|reminded|done) ;; *) return 1 ;; esac
    if [ "$recorded" != "$row" ]; then
      [ "$ACTION_STATE" = observation ] || return 1
      rm -f -- "$path" || return 1
      ACTION_STATE=
      ACTION_KIND=
      ACTION_TASK=
      ACTION_DETAIL=
    fi
  fi
}

stale_observation_only() {
  local detail=${2#"stale: $1 ("}
  [ "$detail" != "$2" ] || return 1
  case "$detail" in
    *blocked-on-prompt:*) return 1 ;;
    'paused '*', awaiting external - '*'; confirm the wait '*|\
    'captain-held '*', awaiting the captain - verified hold transfer, rechecked on a long cadence not a wedge; '*|\
    'idle '*', possible wedge, escalation '[0-9]*|\
    'idle '*', rechecked on a long cadence not a wedge; '*) return 0 ;;
    *) return 1 ;;
  esac
}

classify_action_locked() {
  local kind=$1 key=$2 payload=$3 task line fingerprint file
  ACTION_KIND=
  ACTION_TASK=
  case "$kind:$key" in
    stale:*)
      if stale_observation_only "$key" "$payload"; then return 0; fi
      case "$key" in
        remote:*) task=${key#remote:} ;;
        *:*) task=$(window_to_task "$key" "$STATE") ;;
        *) task=$key ;;
      esac
      ACTION_KIND=endpoint
      ;;
    check:merged-*-https://*)
      task=${key#merged-}
      task=${task%-https://*}
      ACTION_KIND=terminal
      fm_lease_valid_id "$task" || return 1
      ACTION_TASK=$task
      return 0
      ;;
    check:inactive-outcome:*)
      fingerprint=${key#inactive-outcome:}
      case "$fingerprint" in ''|*[!A-Fa-f0-9]*) return 0 ;; esac
      task=-
      for file in "$STATE/terminal-outcomes/$fingerprint.pending" "$STATE/terminal-outcomes/$fingerprint.presented"; do
        [ -f "$file" ] && [ ! -L "$file" ] || continue
        task=$(sed -n 's/^task_id=//p' "$file")
        fm_lease_valid_id "$task" || return 1
        break
      done
      ACTION_KIND=terminal
      ACTION_TASK=$task
      return 0
      ;;
    signal:*.status)
      fm_wake_status_key_map "$key" || return 0
      task=${FM_WAKE_STATUS_KEY%.status}
      fm_lease_valid_id "$task" && [ -f "$STATE/$task.meta" ] || return 0
      line=$(status_current_line "$STATE/$task.status" "")
      case "$(status_line_verb "$line")" in
        done|failed) ACTION_KIND=terminal ;;
        blocked) ACTION_KIND=blocker ;;
        *) return 0 ;;
      esac
      fm_cap_line_var "$line" 160
      ACTION_DETAIL=$FM_LINE_CAP_LINE
      ;;
    *) return 0 ;;
  esac
  fm_lease_valid_id "$task" && [ -f "$STATE/$task.meta" ] || { ACTION_KIND=; return 0; }
  ACTION_TASK=$task
}

action_hint() {
  case "$1" in
    endpoint) printf 'Read bin/fm-crew-state.sh %s and inspect the recorded endpoint before recovering it.' "$2" ;;
    terminal) printf 'Verify the current result or forge state and the captain handoff. Backlog done is not proof of a report.' ;;
    blocker) printf 'Check the open decision and route the blocker before acknowledging.' ;;
    delivery) printf 'Check the steer result. Retry only if delivery is confirmed absent, or route the blocker.' ;;
  esac
}

actor_rows_through_locked() {
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  awk -F '\t' -v claims="$1" -v cutoff="${2:-}" '
    BEGIN { while ((getline line < claims) > 0) owned["s" line]=1 }
    NF >= 5 && ("s" $2 in owned) &&
      (cutoff == "" || length($2) < length(cutoff) || (length($2) == length(cutoff) && "s" $2 <= "s" cutoff))
  ' "$FM_WAKE_QUEUE"
}

prepare_actions_locked() {
  local rows=$1 canonical=$2 row epoch seq kind key payload shown=0 total=0
  ACTION_PENDING=
  ACTION_DONE=
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r epoch seq kind key payload <<< "$row"
    read_action_locked "$row" "$seq" || return 1
    if [ -z "$ACTION_STATE" ] && [[ $'\n'$canonical$'\n' == *$'\n'"$row"$'\n'* ]]; then
      classify_action_locked "$kind" "$key" "$payload" || return 1
      if [ -n "$ACTION_KIND" ]; then
        fm_wake_action_write_locked "$seq" pending "$ACTION_KIND" "$ACTION_TASK" "$row" "${ACTION_DETAIL:-$payload}" || return 1
        ACTION_STATE=pending
      fi
    fi
    case "$ACTION_STATE" in
      pending|reminded)
        ACTION_PENDING="$ACTION_PENDING$seq"$'\n'
        total=$((total + 1))
        if [ -n "$ACK_THROUGH" ] || [ "$shown" -ge 8 ]; then continue; fi
        if [ "$shown" -eq 0 ]; then printf 'ACTIONABLE WAKES (a receipt is required before acknowledgement):\n'; fi
        fm_cap_line_var "${ACTION_DETAIL:-$payload}" 160
        printf '  row %s %s %s: %s\n    %s\n' "$seq" "$ACTION_KIND" "$ACTION_TASK" "$FM_LINE_CAP_LINE" "$(action_hint "$ACTION_KIND" "$ACTION_TASK")"
        shown=$((shown + 1))
        ;;
      done) ACTION_DONE="$ACTION_DONE$seq"$'\n' ;;
    esac
  done <<< "$rows"
  if [ "$shown" -gt 0 ]; then
    [ "$total" -le "$shown" ] || printf '  %s more remain queued.\n' "$((total - shown))"
    printf 'Record proof with bin/fm-wake-drain.sh --disposition ROW --recovery-generation %s TYPE PROOF.\n' "${RECOVERY_MARKER_TOKEN##*:}"
    printf 'Use endpoint-reconciled, already-handled, or blocker-routed. A terminal receipt needs report:<what the captain was told> or branch:<captain outcome sequence>.\n'
    printf 'For a steer, use --deliver ROW --recovery-generation %s TASK [--resolve-key KEY] TEXT instead of calling fm-send.sh directly.\n' "${RECOVERY_MARKER_TOKEN##*:}"
  fi
}

verify_terminal_disposition_locked() {
  local row=$1 key payload seq outcome url
  IFS=$'\t' read -r _ _ _ key payload <<< "$row"
  case "$key" in merged-*-https://*) url="https://${key#*-https://}" ;; *) url= ;; esac
  case "$ACTION_PROOF" in
    branch:*)
      seq=${ACTION_PROOF#branch:}
      case "$seq" in ''|*[!0-9]*) return 1 ;; esac
      outcome=$("$SCRIPT_DIR/fm-branch-outcome.sh" lookup --seqs "$seq") || return 1
      printf '%s\n' "$outcome" | jq -e --arg task "$ACTION_TASK" --arg url "$url" --arg wake "$payload" '
        .task == $task and .wake == $wake and .verdict == "captain" and .terminal == true and .silent != true
        and (.summary | contains($url))
      ' >/dev/null
      ;;
    report:*)
      [ "$ACTOR" = main ] && [ "${#ACTION_PROOF}" -ge 31 ] && [[ $ACTION_PROOF == *"$url"* ]]
      ;;
    *) return 1 ;;
  esac
}

record_disposition_locked() {
  local row rows lock
  rows=$(actor_rows_through_locked "$ACTOR_ROWS_FILE" "$ACTION_SEQ") || return 1
  row=$(printf '%s\n' "$rows" | awk -F '\t' -v seq="$ACTION_SEQ" '"s" $2 == "s" seq') || return 1
  [ -n "$row" ] && [[ $row != *$'\n'* ]] || return 1
  fm_recovery_marker_snapshot "$RECOVERY_MARKER" || return 1
  [ "${FM_RECOVERY_MARKER_TOKEN##*:}" = "$ACK_GENERATION" ] || return 1
  read_action_locked "$row" "$ACTION_SEQ" || return 1
  [ "$ACTION_STATE" != observation ] || return 1
  if [ "$ACTION_STATE" = 'done' ]; then
    printf 'wake drain: row %s already has a receipt; no action repeated\n' "$ACTION_SEQ"
    return 0
  fi
  if [ "$ACTION_MODE" = deliver ]; then
    if [ -z "$ACTION_STATE" ]; then
      [ "$(printf '%s\n' "$row" | cut -f3)" = heartbeat ] || return 1
      fm_wake_action_write_locked "$ACTION_SEQ" pending delivery "$ACTION_TARGET" "$row" 'The heartbeat steer has not been confirmed.' || return 1
      ACTION_TASK=$ACTION_TARGET
      ACTION_KIND=delivery
    fi
    [ "$ACTION_TASK" = "$ACTION_TARGET" ] && [ "$ACTION_KIND" != terminal ] || return 1
    lock="$STATE/.wake-deliver.$ACTION_SEQ.lock"
    fm_lock_try_acquire "$lock" || return 1
    ACTION_DELIVERY_LOCK=$lock
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    DRAIN_LOCK_HELD=false
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-send.sh" "$ACTION_TARGET" "${ACTION_ARGS[@]}" || return "$?"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
    DRAIN_LOCK_HELD=true
    read_action_locked "$row" "$ACTION_SEQ" || return 1
    [ -n "$ACTION_STATE" ] || return 1
    ACTION_TYPE='action-delivered'
    ACTION_PROOF="fm-send confirmed delivery to $ACTION_TARGET"
  else
    [ -n "$ACTION_STATE" ] || return 1
    if [ "$ACTION_TYPE" = endpoint-reconciled ]; then
      [ "$ACTION_KIND" = endpoint ] || return 1
    elif [ "$ACTION_KIND" = terminal ]; then
      verify_terminal_disposition_locked "$row" || return 1
    fi
  fi
  fm_wake_action_write_locked "$ACTION_SEQ" 'done' "$ACTION_KIND" "$ACTION_TASK" "$row" "$ACTION_TYPE $ACTION_PROOF"
}

remind_action_locked() {
  local rows row epoch seq kind key payload
  rows=$(actor_rows_through_locked "$ACTOR_ROWS_FILE") || return 0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r epoch seq kind key payload <<< "$row"
    read_action_locked "$row" "$seq" || return 1
    if [ "$ACTION_MODE" = pending-action ] && [ -z "$ACTION_STATE" ]; then
      classify_action_locked "$kind" "$key" "$payload" || return 1
      if [ -n "$ACTION_KIND" ]; then printf '%s\n' "$seq"; return 0; fi
    fi
    case "$ACTION_STATE:$ACTION_MODE" in
      pending:pending-action|reminded:pending-action) printf '%s\n' "$seq"; return 0 ;;
      pending:remind) ;;
      *) continue ;;
    esac
    fm_cap_line_var "${ACTION_DETAIL:-$payload}" 160
    fm_wake_action_write_locked "$seq" reminded "$ACTION_KIND" "$ACTION_TASK" "$row" "$FM_LINE_CAP_LINE" || return 0
    printf 'Outstanding wake row %s (%s %s): %s\n%s\nRun bin/fm-wake-drain.sh for its receipt command.\n' \
      "$seq" "$ACTION_KIND" "$ACTION_TASK" "$FM_LINE_CAP_LINE" "$(action_hint "$ACTION_KIND" "$ACTION_TASK")"
    return 0
  done <<< "$rows"
}

# A bare exit 2 is silent to the caller, so each refusal names its cause.
refuse_usage() { printf 'wake drain: %s\n' "$1" >&2; exit 2; }

case "${1:-}" in
  '') ;;
  --ack-through)
    ACK_THROUGH=${2:-}
    case "$ACK_THROUGH" in ''|*[!0-9]*) echo "wake drain: invalid acknowledgement sequence" >&2; exit 2 ;; esac
    [ "${3:-}" = --recovery-generation ] \
      || { echo "wake drain: acknowledgement requires its recovery generation" >&2; exit 2; }
    ACK_GENERATION=${4:-}
    case "$ACK_GENERATION" in ''|*[!A-Za-z0-9._-]*) echo "wake drain: invalid recovery generation" >&2; exit 2 ;; esac
    [ "$#" -eq 4 ] || { echo "wake drain: unexpected acknowledgement arguments" >&2; exit 2; }
    ;;
  --disposition|--deliver)
    ACTION_MODE=${1#--}
    ACTION_SEQ=${2:-}
    ACK_GENERATION=${4:-}
    case "$ACTION_SEQ:$ACK_GENERATION" in *[!A-Za-z0-9._:-]*) refuse_usage "row and generation may contain only letters, digits, '.', '_', ':' and '-'" ;; esac
    case "$ACTION_SEQ" in ''|*[!0-9]*) refuse_usage "row must be a wake sequence number, not '$ACTION_SEQ'" ;; esac
    [ "${3:-}" = --recovery-generation ] && [ -n "$ACK_GENERATION" ] || refuse_usage "a receipt needs --recovery-generation GEN after the row, as the drain printed it"
    if [ "$ACTION_MODE" = deliver ]; then
      [ "$#" -ge 6 ] || refuse_usage "usage: fm-wake-drain.sh --deliver ROW --recovery-generation GEN TASK [--resolve-key KEY] TEXT"
      ACTION_TARGET=$5
      fm_lease_valid_id "$ACTION_TARGET" && [ -f "$STATE/$ACTION_TARGET.meta" ] || refuse_usage "no task '$ACTION_TARGET' to deliver to"
      ACTION_ARGS=("${@:6}")
    else
      [ "$#" -eq 6 ] || refuse_usage "usage: fm-wake-drain.sh --disposition ROW --recovery-generation GEN endpoint-reconciled|already-handled|blocker-routed PROOF"
      ACTION_TYPE=$5
      ACTION_PROOF=$6
      case "$ACTION_TYPE" in endpoint-reconciled|already-handled|blocker-routed) ;; *) refuse_usage "unknown disposition '$ACTION_TYPE'; accepted types are endpoint-reconciled, already-handled and blocker-routed. A terminal row is already-handled with report:<what the captain was told> or branch:<captain outcome sequence>" ;; esac
      case "$ACTION_PROOF" in *$'\n'*|*$'\t'*|*$'\r'*) refuse_usage "proof must be one line with no tab or carriage return" ;; esac
      [[ $ACTION_PROOF == *[![:space:]]* ]] && [ "${#ACTION_PROOF}" -le 512 ] || refuse_usage "proof must be 1 to 512 characters and not blank"
    fi
    ;;
  --claim-timeout)
    [ "$#" -eq 1 ] && [ "$ACTOR" = main ] || refuse_usage "--claim-timeout is for the main actor and takes no other arguments"
    ACTION_MODE=claim-timeout
    ;;
  --remind|--pending-action)
    [ "$#" -eq 1 ] || refuse_usage "$1 takes no other arguments"
    case "$1:$ACTOR" in --remind:main|--pending-action:branch) ;; *) refuse_usage "$1 is not available to the $ACTOR actor" ;; esac
    ACTION_MODE=${1#--}
    ;;
  *) echo "usage: fm-wake-drain.sh [--ack-through SEQ --recovery-generation GEN | --disposition SEQ --recovery-generation GEN TYPE PROOF | --deliver SEQ --recovery-generation GEN TASK [--resolve-key KEY] TEXT]" >&2; exit 2 ;;
esac

if [ "$ACTION_MODE" != pending-action ]; then
  [ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1
fi

# Defense in depth for the supervision chain: this script runs at the top of
# every wake-handling and recovery turn, so assert supervision health here too. A
# lapsed supervision chain then surfaces on a plain drain-and-handle turn, not
# only when a guarded supervision script (fm-peek/fm-send/...) happens to run.
# Reuse fm-guard.sh's model-aware alarm and FM_GUARD_GRACE instead of duplicating
# its supervision verdict. Under Claude's between-turns auto-arm model, a normal
# fire leaves a recent beacon well inside grace and stays silent mid-turn. Under
# the Pi extension model, a fresh beacon also stays silent during a genuinely
# unheld-lock hand-off only while the live session proves extension ownership.
# Persistent-watcher models still require the live identity-matched watcher.
# Never let a guard hiccup change the drain's exit status.
assert_watcher_liveness() {
  FM_GUARD_QUEUE_PRESENTED=1 "$SCRIPT_DIR/fm-guard.sh" || true
}

# Mark presentation-stage inactive terminal outcomes only after the handling
# turn has completed and before this acknowledgement consumes its queue rows.
# The helper ignores non-presentation and legacy keys, so this is a narrow
# receipt path rather than a second interpretation of general check wakes.
inactive_outcome_fingerprints() { # <sequence> <key-prefix> <rows>
  local cutoff=$1 prefix=$2 rows=$3 epoch seq kind key payload
  while IFS=$(printf '\t') read -r epoch seq kind key payload; do
    [ "$kind" = check ] || continue
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    [ "$seq" -le "$cutoff" ] || continue
    case $'\n'$rows$'\n' in *$'\n'"$seq"$'\n'*) ;; *) continue ;; esac
    case "$key" in
      "$prefix"*) printf '%s\n' "${key#"$prefix"}" ;;
    esac
  done < "$FM_WAKE_QUEUE"
}

acknowledge_inactive_outcomes() { # <mode> <newline-separated-fingerprints>
  local mode=$1 fingerprints=$2 fingerprint
  while IFS= read -r fingerprint; do
    [ -n "$fingerprint" ] || continue
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" "$mode" "$fingerprint" || return 1
  done <<< "$fingerprints"
}

BRANCH_OUTCOME_INDEX_VERSION=fm-branch-outcome-index-v1
BRANCH_OUTCOME_INDEX_MAX_BYTES=512
BRANCH_OUTCOME_INDEX_STATE=ok
BRANCH_OUTCOME_INDEX_ENDPOINT=
BRANCH_OUTCOME_INDEX_IDENT=
STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
outcome_index_ready_ok() { # <ready-path>
  local seq
  [ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ] || return 1
  seq=$(LC_ALL=C command cat "$1" 2>/dev/null) || return 1
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

load_branch_outcome_index() { # <task>
  local task=$1 path data version seq endpoint ident extra size
  BRANCH_OUTCOME_INDEX_STATE=ok
  BRANCH_OUTCOME_INDEX_ENDPOINT=
  BRANCH_OUTCOME_INDEX_IDENT=
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  path="$STATE/.$task.branch-outcome-index"
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ ! -f "$path" ] || [ ! -r "$path" ] || [ -L "$path" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  size=$(_fm_status_file_size "$path") || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  if [ "$size" -gt "$BRANCH_OUTCOME_INDEX_MAX_BYTES" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  data=$(LC_ALL=C command cat "$path" 2>/dev/null) \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  case "$data" in *$'\n'*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  IFS=$(printf '\t') read -r version seq endpoint ident extra <<EOF
$data
EOF
  if [ "$version" != "$BRANCH_OUTCOME_INDEX_VERSION" ] || [ -n "$extra" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  case "$seq:$endpoint" in *[!0-9:]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  [ -n "$seq" ] && [ -n "$endpoint" ] && [ -n "$ident" ] \
    && [ "${#seq}" -le 16 ] && [ "${#endpoint}" -le 16 ] \
    && [ "$seq" -le 9007199254740991 ] && [ "$endpoint" -le 9007199254740991 ] \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  BRANCH_OUTCOME_INDEX_ENDPOINT=$endpoint
  BRANCH_OUTCOME_INDEX_IDENT=$ident
}

print_status_outcome_backstop_section() {  # <task-and-endpoint-snapshot>
  local snapshot=$1 task endpoint ident event event_endpoint line verb key receipt store lock ready
  local output='' used=0 shown=0 omitted=0 bytes item_bytes=220 global_bytes=4000 rc=0
  [ "$ACTOR" = main ] || return 0

  store="$STATE/branch-outcomes.jsonl"
  lock="$STATE/.branch-outcomes.lock"
  if [ -e "$store" ] || [ -L "$store" ]; then
    if [ ! -f "$store" ] || [ ! -r "$store" ] || [ -L "$store" ]; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history could not be read safely; repair it before relying on drain recovery.\n'
      return 0
    fi
    if ! fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history is busy; retry on the next drain.\n'
      return 0
    fi
    ready="$STATE/.branch-outcome-index-ready"
    if ! outcome_index_ready_ok "$ready"; then
      if ! "$SCRIPT_DIR/fm-branch-outcome.sh" processed-init --held-lock >/dev/null 2>&1 \
        || ! outcome_index_ready_ok "$ready"; then
        fm_lock_release "$lock"
        printf 'STATUS OUTCOME BACKSTOP SKIPPED: bounded outcome indexes could not be rebuilt because the outcome store is unsafe; repair it before relying on drain recovery.\n'
        return 0
      fi
    fi
  fi

  STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    receipt=$(status_outcome_backstop_cursor_offset "$STATE/$task.status") || { rc=1; break; }
    [ "$receipt" -lt "$endpoint" ] || continue
    status_snapshot_latest_event "$STATE/$task.status" "$endpoint" "$ident" || continue
    event=$FM_STATUS_SNAPSHOT_EVENT_LINE
    event_endpoint=$FM_STATUS_SNAPSHOT_EVENT_ENDPOINT
    [ "$receipt" -lt "$event_endpoint" ] || continue
    status_is_captain_relevant "$event" || continue
    verb=$(status_line_verb "$event")
    case "$verb" in
      needs-decision|blocked)
        key=$(_fm_decision_key "$event") || key=
        # Parseable decisions belong exclusively to the durable fold. That
        # includes reserved-key transitions the fold rejects; resurfacing one
        # here would let a foreign writer bypass the namespace guard. A line
        # with malformed key syntax has no fold representation, so the
        # captain-facing backstop remains its only safe presentation path.
        [ -z "$key" ] || continue
        ;;
    esac
    load_branch_outcome_index "$task"
    if [ "$BRANCH_OUTCOME_INDEX_STATE" != ok ]; then
      rc=2
      break
    fi
    if [ -n "$BRANCH_OUTCOME_INDEX_ENDPOINT" ] \
      && [ "$BRANCH_OUTCOME_INDEX_IDENT" = "$ident" ] \
      && [ "$BRANCH_OUTCOME_INDEX_ENDPOINT" -ge "$event_endpoint" ]; then
      continue
    fi

    line="$task $event"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED="$STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED$task$(printf '\t')$event_endpoint
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$snapshot
EOF

  if [ -e "$store" ] || [ -L "$store" ]; then fm_lock_release "$lock"; fi
  if [ "$rc" -eq 1 ]; then return 1; fi
  if [ "$rc" -eq 2 ]; then
    printf 'STATUS OUTCOME BACKSTOP SKIPPED: a bounded task outcome index could not be read safely; repair it before relying on drain recovery.\n'
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
    return 0
  fi
  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'STATUS OUTCOME BACKSTOP (newest captain-facing task event has no covering branch outcome):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'STATUS OUTCOME BACKSTOP: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
}

FOLLOWUP_CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
FOLLOWUP_DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
FOLLOWUP_SEP=$'\037'
FOLLOWUP_PARENTS=
FOLLOWUP_GATE=0
FOLLOWUP_TRACKED=0
FOLLOWUP_REPO=
FOLLOWUP_GATE_ERROR=
FOLLOWUP_OUTCOME=
FOLLOWUP_LOG=
FOLLOWUP_LOG_PENDING=
FOLLOWUP_LOG_ERRORS=

# Gate <task> as a follow-up parent, reading its backlog row at most once per
# drain. The tasks-axi compatibility memo and this cache live in the calling
# shell, so neither may be reached through a command substitution.
followup_parent() {  # <task>
  local task=$1 sep=$FOLLOWUP_SEP nl=$'\n' cached gate tracked repo error kind
  while IFS=$sep read -r cached gate tracked repo error; do
    [ "$cached" = "$task" ] || continue
    FOLLOWUP_GATE=$gate FOLLOWUP_TRACKED=$tracked FOLLOWUP_REPO=$repo FOLLOWUP_GATE_ERROR=$error
    return 0
  done <<EOF
$FOLLOWUP_PARENTS
EOF
  gate=0
  kind=$(sed -n 's/^kind=//p' "$STATE/$task.meta" 2>/dev/null | head -n 1)
  fm_backlog_item_gate "$FOLLOWUP_CONFIG" "$FOLLOWUP_DATA" "$task" "$kind" || gate=$?
  FOLLOWUP_GATE=$gate
  FOLLOWUP_TRACKED=$FM_BACKLOG_ITEM_TRACKED
  FOLLOWUP_REPO=${FM_BACKLOG_ROW_REPO//[$nl$sep]/ }
  FOLLOWUP_GATE_ERROR=${FM_BACKLOG_ITEM_ERROR//[$nl$sep]/ }
  FOLLOWUP_PARENTS="$FOLLOWUP_PARENTS$task$sep$FOLLOWUP_GATE$sep$FOLLOWUP_TRACKED$sep$FOLLOWUP_REPO$sep$FOLLOWUP_GATE_ERROR
"
}

# Files a worker's followup: line as a backlog item linked to its task and sets
# FOLLOWUP_OUTCOME to the text to append to the line. A created item queues its
# parent-log message for followup_log_flush and sets FOLLOWUP_LOG_PENDING. A
# home whose backlog does not own the task files nothing.
file_followup() {  # <task> <status-line>
  local task=$1 line=$2 project nl=$'\n'
  FOLLOWUP_OUTCOME=
  FOLLOWUP_LOG_PENDING=
  followup_parent "$task"
  if [ "$FOLLOWUP_GATE" -ne 0 ]; then
    FOLLOWUP_OUTCOME=" -> NOT filed: $FOLLOWUP_GATE_ERROR; file it with bin/fm-tasks-axi.sh add"
    return 0
  fi
  [ "$FOLLOWUP_TRACKED" = 1 ] || return 0
  project=$(sed -n 's/^project=//p' "$STATE/$task.meta" 2>/dev/null | head -n 1)
  if ! fm_backlog_file_followup "$FOLLOWUP_CONFIG" "$FOLLOWUP_DATA" "$task" "$line" "$project" "$FOLLOWUP_REPO"; then
    FOLLOWUP_OUTCOME=" -> NOT filed as ${FM_BACKLOG_FOLLOWUP_ID:-a backlog item}: $FM_BACKLOG_TRANSITION_ERROR; file it with bin/fm-tasks-axi.sh add"
  elif [ "$FM_BACKLOG_FOLLOWUP_CREATED" = 1 ]; then
    FOLLOWUP_OUTCOME=" -> filed backlog item $FM_BACKLOG_FOLLOWUP_ID"
    FOLLOWUP_LOG="$FOLLOWUP_LOG$task$FOLLOWUP_SEP${FM_BACKLOG_FOLLOWUP_MESSAGE//$nl/ }
"
    FOLLOWUP_LOG_PENDING=$task
  else
    FOLLOWUP_OUTCOME=" -> already filed as $FM_BACKLOG_FOLLOWUP_ID"
  fi
}

# Log every queued follow-up on its parent with one locked rewrite per parent,
# recording each parent whose log failed in FOLLOWUP_LOG_ERRORS.
followup_log_flush() {
  local sep=$FOLLOWUP_SEP nl=$'\n' parent rest logged message
  local -a messages
  FOLLOWUP_LOG_ERRORS=
  [ -n "$FOLLOWUP_LOG" ] || return 0
  while IFS=$sep read -r parent rest; do
    [ -n "$parent" ] || continue
    messages=()
    while IFS=$sep read -r logged message; do
      [ "$logged" != "$parent" ] || messages+=("$message")
    done <<EOF
$FOLLOWUP_LOG
EOF
    [ "${#messages[@]}" -gt 0 ] || continue
    fm_backlog_append_message "$FOLLOWUP_DATA" "$parent" worker "${messages[@]}" </dev/null \
      || FOLLOWUP_LOG_ERRORS="$FOLLOWUP_LOG_ERRORS$parent$sep${FM_BACKLOG_TRANSITION_ERROR//$nl/ }
"
  done <<EOF
$FOLLOWUP_PARENTS
EOF
  FOLLOWUP_LOG=
}

followup_log_error() {  # <task>; prints why its follow-ups were not logged
  local sep=$FOLLOWUP_SEP parent error
  while IFS=$sep read -r parent error; do
    [ "$parent" != "$1" ] || { printf '%s' "$error"; return 0; }
  done <<EOF
$FOLLOWUP_LOG_ERRORS
EOF
}

# Print still-unread informational status lines (note: answers and reserved-key
# resolutions) that the OPEN DECISIONS fold never carries. Uses the same
# cursor-backed unread span as the annotation path, and runs on every drain -
# including the empty-queue fast path - so a buried answer cannot be swallowed
# when the fold later advances the cursor. Prints nothing when nothing is
# unread, which is the common case.
print_unread_status_section() {
  local snapshot=${1:-} unread task line error shown=0
  local -a lines=() pending=()

  if [ -n "$snapshot" ]; then
    unread=$(scan_unread_surface_snapshot "$STATE" "$snapshot") || return 1
  else
    unread=$(scan_unread_surface_lines "$STATE") || return 1
  fi
  [ -n "$unread" ] || return 0

  while IFS=$(printf '\t') read -r task line; do
    [ -n "$task" ] || continue
    [ -n "$line" ] || continue
    FOLLOWUP_LOG_PENDING=
    if [ "$(status_line_verb "$line")" = followup ]; then
      file_followup "$task" "$line" </dev/null
      line="$line$FOLLOWUP_OUTCOME"
    fi
    lines+=("$task $line")
    pending+=("$FOLLOWUP_LOG_PENDING")
  done <<EOF
$unread
EOF
  followup_log_flush

  while [ "$shown" -lt "${#lines[@]}" ]; do
    line=${lines[shown]}
    if [ -n "${pending[shown]}" ]; then
      error=$(followup_log_error "${pending[shown]}")
      [ -z "$error" ] || line="$line (not logged on ${pending[shown]}: $error)"
    fi
    if [ "$shown" -eq 0 ]; then
      printf 'UNREAD STATUS (new since last drain, not re-printed after this presentation):\n' || return 1
    fi
    printf '%s\n' "$line" || return 1
    shown=$((shown + 1))
  done
}

# Print the consolidated OPEN DECISIONS section: every still-open
# needs-decision/blocked, fleet-wide, folded from the durable status logs by
# fm-classify-lib.sh's status_open_decisions fold (via its cursor-backed
# scan_open_decisions_incremental wrapper) rather than from the annotations
# above, so a decision buried under later unrelated appends cannot be silently
# missed. Informational `note:` lines and reserved-key resolutions are not
# decisions; print_unread_status_section owns their one-shot surface. Runs on
# every drain - including the empty-queue fast path - because the decision can
# still be open even when nothing new is queued for
# its task this turn. The incremental wrapper bounds this scan's cost to bytes
# appended to each task's status log since the LAST drain, not that log's whole
# lifetime, while still never dropping an old buried decision (see
# fm-classify-lib.sh's "incremental (cursor-backed) open-decisions fold").
# Bounded and silent: prints nothing when no decision is open, which is the
# common case.
print_open_decisions_section() {
  local snapshot=${1:-} open task key verb note line item_bytes=220 global_bytes=4000
  local output='' used=0 shown=0 omitted=0 bytes

  if [ -n "$snapshot" ]; then
    open=$(scan_open_decisions_snapshot "$STATE" "$snapshot") || return 1
  else
    open=$(scan_open_decisions_incremental "$STATE") || return 1
  fi
  [ -n "$open" ] || return 0

  while IFS=$(printf '\t') read -r task key verb note; do
    [ -n "$task" ] || continue
    status_captain_wait_internal_decision "$STATE" "$task" "$key" && continue
    # State the folded key on EVERY entry, "default" included. This section's
    # own hint asks the operator to pass that key to fm-send, and the note is
    # unedited worker prose that may itself carry a "[key=...]" token the key
    # grammar reads as prose rather than a stated key. Suppressing the key for
    # "default" left exactly one bracket token visible on such a line - the one
    # that is NOT the key - so the listing read as naming a key it had not
    # folded, and the advised command then refused. An entry must always carry
    # the token that closes it.
    line="$task [key=$key] $verb: $note"
    # The shared cut counts the item's own characters; the trailing newline this
    # section's global budget also pays for is this caller's, so the per-item
    # allowance passed down is one short of the cap.
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$open
EOF

  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'OPEN DECISIONS (folded from every status log, not just the latest line):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'OPEN DECISIONS: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
  printf "OPEN DECISIONS: close one by answering it: bin/fm-send.sh <task> --resolve-key <key> '<answer>', where <key> is the [key=...] printed before the verb\n" || return 1
}

# Print the RECORD DIVERGENCE section: every captain call whose two records
# contradict each other - the status log says a key was resolved outright while
# the task held for the captain is still open. Nothing here closes anything; the
# section exists because posting the resolution alone reads as complete on the
# status side, so the durable record can keep saying the captain owes an answer
# with no warning at all. bin/fm-captain-hold.sh's `diverged` owns which pairs
# count and why; this prints what it reports.
#
# Bounded and silent like OPEN DECISIONS above: nothing prints when the two
# records agree, which is the common case. If tasks-axi is unavailable, the
# guard cannot read the structured record and stays silent. A guard failure
# never changes the drain's exit status - a supervision turn must still present
# its wakes when the backlog tool is having a bad day.
print_record_divergence_section() {
  local diverged task origin key title line shown=0 omitted=0 bound
  local output='' used=0 bytes item_bytes=220 global_bytes=2000

  # Apply bin/fm-timeout-lib.sh's bound contract, defaulting a bad override.
  bound=${FM_DIVERGENCE_TIMEOUT:-20}
  case "$bound" in ''|*[!0-9]*|0) bound=20 ;; esac

  # Bounded, because this runs at the top of every supervision turn: a backlog
  # tool having a bad day must cost the drain a few seconds at worst, never the
  # presentation of the wakes it exists to deliver.
  diverged=$(fm_run_timed "$bound" "$SCRIPT_DIR/fm-captain-hold.sh" diverged 2>/dev/null) || return 0
  [ -n "$diverged" ] || return 0

  while IFS=$(printf '\t') read -r task origin key title; do
    [ -n "$task" ] || continue
    line="$task [key=$key] reads resolved in $origin's status log but is still held for the captain"
    [ -z "$title" ] || line="$line: $title"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$diverged
EOF

  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'RECORD DIVERGENCE (answered in the status log, still held in the backlog - nothing was closed automatically):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'RECORD DIVERGENCE: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
  # Both directions, deliberately. The status resolution is not proof the
  # captain ruled: a call can dissolve, or turn out to have been a question of
  # fact. Reconcile with what actually happened - never by closing on the
  # strength of this line.
  printf 'RECORD DIVERGENCE: reconcile each one - record the captain'"'"'s own words with bin/fm-captain-hold.sh answer <task> --decision-file <path>, or re-open the status decision when that resolution was not the captain'"'"'s word.\n' || return 1
}

print_worker_wait_divergence() {
  local receipt task marker identity written=0
  for receipt in "$STATE"/*.captain-wait; do
    [ -f "$receipt" ] && [ ! -L "$receipt" ] || continue
    task=${receipt##*/}
    task=${task%.captain-wait}
    status_captain_wait_load "$STATE" "$task" 0 identity || continue
    [ "$FM_CAPTAIN_WAIT_KIND" = unmatched ] || continue
    marker="$receipt.reported"
    [ ! -L "$marker" ] || continue
    [ "$(cat "$marker" 2>/dev/null)" != "$identity" ] || continue
    printf 'RECORD DIVERGENCE: %s has a captain hold and an unlinked worker wait; verify the worker key before binding the hold.\n' "$task" || return 1
    printf '%s\n' "$identity" > "$marker" || return 1
    written=$((written + 1))
    [ "$written" -lt 8 ] || break
  done
}

print_status_sections() {
  local snapshot=${1:-} fully_presented=${2:-} acknowledged prepared
  if [ -z "$snapshot" ]; then snapshot=$(status_presentation_snapshot "$STATE") || return 1; fi
  [ -n "$snapshot" ] || return 0
  acknowledged=$(status_acknowledge_presented_snapshot "$STATE" "$snapshot" "$fully_presented") || return 1
  prepared=$(mktemp "$STATE/.status-presentation.prepared.XXXXXX") || return 1
  if ! {
    print_unread_status_section "$snapshot" \
      && print_status_outcome_backstop_section "$snapshot" \
      && print_open_decisions_section "$snapshot" \
      && print_record_divergence_section
  } > "$prepared"; then
    rm -f -- "$prepared"
    return 1
  fi
  # Prepare every section before presentation, but do not commit its receipt
  # until the prepared bytes reach stdout. If the consumer closes or fails,
  # leave the receipt behind so the next drain can recover the presentation.
  if ! command cat "$prepared"; then
    rm -f -- "$prepared"
    return 1
  fi
  if ! status_commit_presentation_snapshot "$STATE" "$acknowledged"; then
    rm -f -- "$prepared"
    return 1
  fi
  rm -f -- "$prepared"
  print_worker_wait_divergence
}

print_status_presentation() {  # [<deduped-raw-rows>]
  local rows=${1:-} lock="$STATE/.status-presentation-lock" snapshot annotation_manifest fully_presented='' rc=0
  local lock_rc holder_pid
  if fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
    :
  else
    lock_rc=$?
    if [ "$lock_rc" -eq 124 ]; then
      holder_pid=${FM_LOCK_HELD_PID:-unknown}
      printf 'STATUS PRESENTATION SKIPPED: lock remains held by live pid %s after %ss; retry on the next drain.\n' \
        "$holder_pid" "$PRESENTATION_LOCK_TIMEOUT"
    else
      printf 'wake drain: status presentation lock could not be acquired safely\n' >&2
    fi
    return 1
  fi
  snapshot=$(status_presentation_snapshot "$STATE") || {
    printf 'STATUS PRESENTATION INCOMPLETE: status snapshot could not be read.\n'
    rc=1
  }
  if [ "$rc" -eq 0 ] && [ -n "$rows" ]; then
    fm_wake_print_annotations "$rows" "$snapshot" || rc=1
    if [ "$rc" -eq 0 ]; then
      annotation_manifest=$(fm_wake_annotation_manifest "$rows") || rc=1
      fully_presented=$(printf '%s\n' "$annotation_manifest" | awk -F '\t' '$2 == "direct" { sub(/\.status$/, "", $1); print $1 }') || rc=1
    fi
  fi
  if [ "$rc" -eq 0 ] && [ -n "$snapshot" ]; then print_status_sections "$snapshot" "$fully_presented" || rc=1; fi
  fm_lock_release "$lock"
  return "$rc"
}

# shellcheck disable=SC2317,SC2329 # Invoked by trap handlers below.
cleanup() {
  local status=$?
  [ -z "$DRAIN_TMP" ] || rm -f -- "$DRAIN_TMP" 2>/dev/null || true
  [ -z "$DRAIN_VIEW_TMP" ] || rm -f -- "$DRAIN_VIEW_TMP" 2>/dev/null || true
  [ -z "$ACTION_DELIVERY_LOCK" ] || fm_lock_release "$ACTION_DELIVERY_LOCK"
  if [ "$DRAIN_LOCK_HELD" = true ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  fi
  exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$ACTION_MODE" = claim-timeout ]; then
  fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$PRESENTATION_LOCK_TIMEOUT" || exit 1
  DRAIN_LOCK_HELD=true
  reclaim_stale_branch_grant_locked || exit 1
  if [ -s "$FM_WAKE_QUEUE" ]; then
    claim_main_rows_locked || exit 1
    if [ -s "$MAIN_ROWS_FILE" ]; then
      printf 'main\n'
      exit 0
    fi
    if ! rows_file_valid "$ELIGIBLE_ROWS_FILE"; then
      exit 1
    fi
  fi
  printf 'branch-or-consumed\n'
  exit 0
fi

if [ "$ACTION_MODE" = remind ] || [ "$ACTION_MODE" = pending-action ]; then
  if [ "$ACTOR" = main ]; then
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || exit 0
    ACTOR_ROWS_FILE=$MAIN_ROWS_FILE
  else
    fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$PRESENTATION_LOCK_TIMEOUT" || exit 1
    ACTOR_ROWS_FILE=$ELIGIBLE_ROWS_FILE
  fi
  DRAIN_LOCK_HELD=true
  remind_action_locked
  exit "$?"
elif [ -n "$ACK_THROUGH" ] || [ -n "$ACTION_MODE" ]; then
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
elif fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$PRESENTATION_LOCK_TIMEOUT"; then
  :
else
  lock_rc=$?
  if [ "$lock_rc" -eq 124 ]; then
    printf 'WAKE DRAIN SKIPPED: queue lock remains held by live pid %s after %ss; retry on the next drain.\n' \
      "${FM_LOCK_HELD_PID:-unknown}" "$PRESENTATION_LOCK_TIMEOUT"
    exit 0
  fi
  printf 'wake drain: queue lock could not be acquired safely\n' >&2
  exit 1
fi
DRAIN_LOCK_HELD=true
rotate_scratch_locked
reclaim_stale_branch_grant_locked || exit 1
[ "$ACTOR" != main ] || retire_unconsumable_rows_locked
[ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1

if [ "$ACTOR" = branch ]; then
  ACTOR_ROWS_FILE=$ELIGIBLE_ROWS_FILE
else
  ACTOR_ROWS_FILE=$MAIN_ROWS_FILE
fi
if [ -n "$ACTION_MODE" ]; then
  record_disposition_locked && exit 0
  echo "wake drain: no receipt recorded for row $ACTION_SEQ; use the current drain and resolve any delivery error before retrying" >&2
  exit 1
fi

if [ -n "$ACK_THROUGH" ]; then
  if [ "$ACTOR" = branch ]; then
    PRESENTED_MAX=$(presented_max_row "$ELIGIBLE_ROWS_FILE") || exit 1
  else
    PRESENTED_MAX=$(presented_max_row "$MAIN_ROWS_FILE") || exit 1
  fi
  if [ "$ACTOR" = main ]; then
    # Preserve main's original whole-cutoff acknowledgement contract: a direct
    # or replayed main ack still owns every unreserved row through its cutoff,
    # so claim those again under the queue lock and none is stranded merely
    # because it was not present during the earlier drain. A row above the
    # cutoff arrived after presentation and was never shown to main, so it
    # stays unowned for whichever actor presents it next; claiming it here
    # would hand every later wake back to main. A live branch
    # grant remains excluded by claim_main_rows_locked.
    claim_main_rows_locked "$ACK_THROUGH" || exit 1
  fi
  ack_rows=$(actor_rows_through_locked "$ACTOR_ROWS_FILE" "$ACK_THROUGH") || exit 1
  canonical=$(fm_wake_print_deduped <(printf '%s\n' "$ack_rows")) || exit 1
  prepare_actions_locked "$ack_rows" "$canonical" || exit 1
  ack_sequences=$(printf '%s\n' "$ack_rows" | FM_AWK_PENDING="$ACTION_PENDING" awk -F '\t' '
    BEGIN { n=split(ENVIRON["FM_AWK_PENDING"], open, "\n"); for (i=1; i<=n; i++) keep["s" open[i]]=1 }
    NF >= 5 && !("s" $2 in keep) { print $2 }
  ') || exit 1
  ACK_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_THROUGH" 'inactive-outcome:' "$ack_sequences") || exit 1
  ACK_NOTICE_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_THROUGH" 'inactive-reconcile:' "$ack_sequences") || exit 1
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  if ! acknowledge_inactive_outcomes acknowledge "$ACK_FINGERPRINTS" \
    || ! acknowledge_inactive_outcomes acknowledge-notice "$ACK_NOTICE_FINGERPRINTS"; then
    echo "wake drain: inactive outcome receipt could not be recorded safely" >&2
    exit 1
  fi
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
  DRAIN_LOCK_HELD=true
  [ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1
  DRAIN_TMP=$(mktemp "$STATE/.wake-queue.ack.XXXXXX") || exit 1
  chmod 0600 "$DRAIN_TMP" || exit 1
  FM_AWK_ACCEPTED="$ack_sequences" awk -F '\t' -v seqs="$ACTOR_ROWS_FILE" '
    BEGIN {
      while ((getline line < seqs) > 0) owned["s" line]=1
      n=split(ENVIRON["FM_AWK_ACCEPTED"], list, "\n"); for (i=1; i<=n; i++) ack["s" list[i]]=1
    }
    NF < 5 || $2 !~ /^[0-9]+$/ || !("s" $2 in owned) || !("s" $2 in ack)
  ' "$FM_WAKE_QUEUE" > "$DRAIN_TMP" || exit 1
  HANDOFF_ACK=
  if [ "$ACTOR" = main ] && [ -f "$STATE/.supervision-handoff-pending" ]; then
    HANDOFF_TOKEN=$(cat "$STATE/.supervision-handoff-pending") || exit 1
    if awk -F '\t' -v key="supervision-handoff:$HANDOFF_TOKEN" '$3 == "check" && $4 == key { found=1 } END { exit !found }' "$FM_WAKE_QUEUE" \
      && ! awk -F '\t' -v key="supervision-handoff:$HANDOFF_TOKEN" '$3 == "check" && $4 == key { found=1 } END { exit !found }' "$DRAIN_TMP"; then
      HANDOFF_ACK=$HANDOFF_TOKEN
    fi
  fi
  ACK_REMOVED=$(( $(awk 'END { print NR }' "$FM_WAKE_QUEUE") - $(awk 'END { print NR }' "$DRAIN_TMP") ))
  if [ ! -s "$DRAIN_TMP" ]; then
    fm_recovery_marker_ack "$RECOVERY_MARKER" "$ACK_GENERATION"
    RECOVERY_ACK_STATUS=$?
    case "$RECOVERY_ACK_STATUS" in
      0) ;;
      3) RECOVERY_ACK_MOVED=true ;;
      *)
        echo "wake drain: recovery episode could not be retired safely; re-run bin/fm-wake-drain.sh and use the new WAKE_ACK_REQUIRED command" >&2
        exit 1
        ;;
    esac
  else
    fm_recovery_marker_snapshot "$RECOVERY_MARKER" || exit 1
    RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
    if [ "${RECOVERY_MARKER_TOKEN##*:}" != "$ACK_GENERATION" ]; then
      RECOVERY_ACK_MOVED=true
    fi
  fi
  if ! _fm_atomic_replace "$DRAIN_TMP" "$FM_WAKE_QUEUE"; then
    echo "wake drain: acknowledged wakes could not be consumed safely" >&2
    exit 1
  fi
  DRAIN_TMP=
  if [ -n "$HANDOFF_ACK" ] && [ "$(cat "$STATE/.supervision-handoff-pending" 2>/dev/null)" = "$HANDOFF_ACK" ]; then
    rm -f "$STATE/.supervision-handoff-pending" || exit 1
  fi
  consume_actor_rows_locked "$ACTOR_ROWS_FILE" "$ACK_THROUGH" "$ACTION_PENDING" || exit 1
  while IFS= read -r seq; do
    [ -n "$seq" ] || continue
    action_file=$(fm_wake_action_path "$seq")
    if [ -f "$action_file" ] &&
      ! awk -F '\t' -v seq="$seq" '"s" $2 == "s" seq { found=1 } END { exit !found }' "$FM_WAKE_QUEUE"; then
      rm -f -- "$action_file"
    fi
  done <<< "$ack_sequences"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  if [ -n "$ACTION_PENDING" ]; then
    printf 'wake drain: acknowledged %s wake row(s); outstanding rows still need receipts: %s\n' \
      "$ACK_REMOVED" "${ACTION_PENDING//$'\n'/ }" >&2
    exit 1
  fi
  if [ "$ACK_REMOVED" -eq 0 ] && [ "$PRESENTED_MAX" -gt "$ACK_THROUGH" ]; then
    # Nothing at or below the cutoff was this actor's to consume, while a
    # presented row above it is still waiting: the caller acknowledged an
    # earlier wake, not the one it is handling. Say so, and name the exact
    # command for the current wake, so the remedy is never "drain again" (which
    # re-presents the same row and invites the same stale acknowledgement).
    # The generation is the marker's current one; only a retired marker cannot
    # be named because the next drain opens a fresh generation for it.
    case "$RECOVERY_MARKER_TOKEN" in
      pending:*|announced:*)
        printf 'wake drain: nothing was acknowledged through %s (none of your presented wake rows is at or below it); the current wake is row %s: run bin/fm-wake-drain.sh --ack-through %s --recovery-generation %s after handling it\n' \
          "$ACK_THROUGH" "$PRESENTED_MAX" "$PRESENTED_MAX" "${RECOVERY_MARKER_TOKEN##*:}" >&2
        ;;
      *)
        printf 'wake drain: nothing was acknowledged through %s (none of your presented wake rows is at or below it); the current wake is row %s: re-run bin/fm-wake-drain.sh and use the WAKE_ACK_REQUIRED command it prints\n' \
          "$ACK_THROUGH" "$PRESENTED_MAX" >&2
        ;;
    esac
  elif [ "$RECOVERY_ACK_MOVED" = true ]; then
    printf 'wake drain: acknowledged wakes through %s (%s row(s) consumed), but a newer recovery episode is pending; re-run bin/fm-wake-drain.sh and use the new WAKE_ACK_REQUIRED command\n' \
      "$ACK_THROUGH" "$ACK_REMOVED" >&2
  fi
  exit 0
fi

if [ ! -s "$FM_WAKE_QUEUE" ]; then
  : > "$FM_WAKE_QUEUE"
  fm_recovery_marker_snapshot "$RECOVERY_MARKER" || true
  RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  case "$RECOVERY_MARKER_TOKEN" in
    pending:downtime:*|announced:downtime:*)
      fm_recovery_marker_begin_handling "$RECOVERY_MARKER" || {
        echo "wake drain: decision recovery could not begin handling safely" >&2
        exit 1
      }
      RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
      RECOVERY_ACK_REQUIRED=true
      ;;
    pending:handling:*|announced:handling:*) RECOVERY_ACK_REQUIRED=true ;;
  esac
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  (print_status_presentation) || true
  if [ "$RECOVERY_ACK_REQUIRED" = true ]; then
    printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through 0 --recovery-generation %s\n' "${RECOVERY_MARKER_TOKEN##*:}" >&2
  fi
  assert_watcher_liveness
  exit 0
fi

if [ "$ACTOR" = main ]; then
  if [ -e "$ELIGIBLE_ROWS_FILE" ] || [ -L "$ELIGIBLE_ROWS_FILE" ]; then
    require_branch_eligible_rows || exit 1
  fi
  claim_main_rows_locked || exit 1
  if [ ! -s "$MAIN_ROWS_FILE" ]; then
    # Every remaining row is reserved by the live branch grant, which presents
    # and acknowledges them itself. Say so rather than exiting silently: a
    # drain that prints nothing while the queue is visibly non-empty reads as a
    # lost wake, and leaves the caller with no idea who owns what is queued.
    print_branch_held_notice
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    DRAIN_LOCK_HELD=false
    (print_status_presentation) || true
    assert_watcher_liveness
    exit 0
  fi
fi

fm_recovery_marker_snapshot "$RECOVERY_MARKER" || true
RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
if [ -z "$RECOVERY_MARKER_TOKEN" ]; then
  if [ -e "$RECOVERY_MARKER" ] || [ -L "$RECOVERY_MARKER" ]; then
    echo "wake drain: durable wakes have invalid recovery state" >&2
    exit 1
  fi
  fm_recovery_marker_publish "$RECOVERY_MARKER" downtime || {
    echo "wake drain: legacy durable wakes could not be adopted safely" >&2
    exit 1
  }
elif [ "${RECOVERY_MARKER_TOKEN%%:*}" = acked ]; then
  fm_recovery_marker_publish "$RECOVERY_MARKER" downtime || {
    echo "wake drain: durable wakes could not enter a fresh recovery generation" >&2
    exit 1
  }
fi
fm_recovery_marker_begin_handling "$RECOVERY_MARKER" || {
  echo "wake drain: durable wakes could not begin handling safely" >&2
  exit 1
}
RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN

DRAIN_VIEW_TMP=$(mktemp "$STATE/.wake-queue.actor-view.XXXXXX") || exit 1
actor_rows_through_locked "$ACTOR_ROWS_FILE" > "$DRAIN_VIEW_TMP" || exit 1
RAW_ROWS=$(fm_wake_print_deduped "$DRAIN_VIEW_TMP") || exit "$?"
presented_rows=$(command cat "$DRAIN_VIEW_TMP") || exit 1
rm -f -- "$DRAIN_VIEW_TMP" || exit 1
DRAIN_VIEW_TMP=
presented_through=$(printf '%s\n' "$RAW_ROWS" | awk -F '\t' '$2 ~ /^[0-9]+$/ && $2 > max { max=$2 } END { print (max == "" ? 0 : max) }') || exit 1
prepare_actions_locked "$presented_rows" "$RAW_ROWS" || {
  echo "wake drain: actionable wake receipts could not be read or written safely" >&2
  exit 1
}
RAW_ROWS=$(printf '%s\n' "$RAW_ROWS" | FM_AWK_DONE="$ACTION_DONE" awk -F '\t' '
  BEGIN { n=split(ENVIRON["FM_AWK_DONE"], list, "\n"); for(i=1;i<=n;i++) settled["s" list[i]]=1 }
  !("s" $2 in settled)
') || exit 1
case "${FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT:-0}" in
  0) ;;
  ''|*[!0-9]*) ;;
  *) sleep "$FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT" ;;
esac
if [ -n "$RAW_ROWS" ]; then
  printf '%s\n' "$RAW_ROWS" || exit "$?"
fi
fm_recovery_marker_snapshot "$RECOVERY_MARKER" || exit 1
RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
case "$RECOVERY_MARKER_TOKEN" in
  pending:*|announced:*|acked:*) ;;
  *) echo "wake drain: durable wakes have no recovery generation" >&2; exit 1 ;;
esac
fm_lock_release "$FM_WAKE_QUEUE_LOCK"
DRAIN_LOCK_HELD=false
printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through %s --recovery-generation %s\n' \
  "$presented_through" "${RECOVERY_MARKER_TOKEN##*:}" >&2

if [ "${FM_WAKE_DRAIN_SKIP_PROMISE_REVIEW:-0}" != 1 ] &&
  printf '%s\n' "$RAW_ROWS" | awk -F '\t' '$3 == "heartbeat" { found = 1 } END { exit !found }'; then
  if ! overdue_promises=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-promise.sh" list --overdue 2>&1); then
    printf 'OVERDUE PROMISES AND OWNER ANSWERS: review unavailable: %s\n' "$overdue_promises"
  elif [ -n "$overdue_promises" ]; then
    printf 'OVERDUE PROMISES AND OWNER ANSWERS:\n%s\n' "$overdue_promises"
  fi
fi
(print_status_presentation "$RAW_ROWS") || true
if [ "$ACTOR" = main ] &&
  printf '%s\n' "$RAW_ROWS" | awk -F '\t' '$3 == "heartbeat" || ($3 == "check" && $4 == "ready-capacity") { found = 1 } END { exit !found }'; then
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-ready-capacity.sh" --disposition || true
fi
assert_watcher_liveness
exit 0
