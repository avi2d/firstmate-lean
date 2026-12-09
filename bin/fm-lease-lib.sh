#!/usr/bin/env bash
# fm-lease-lib.sh - the per-task supervision lease contract (one owner).
#
# Sourced by bin/fm-send.sh, bin/fm-control.sh, bin/fm-teardown.sh,
# bin/fm-pr-merge.sh, bin/fm-merge-local.sh, bin/fm-spawn.sh, bin/fm-lock.sh,
# and bin/fm-lease.sh. Callers must have $STATE resolved before calling. No side
# effects on source. set -u / set -e safe.

# Distinct from usage errors (2), the gate refusal (3), and fm-send's
# unconfirmed submit (3): recognizable as "the other supervision actor holds
# this task right now - retry after the lease clears".
FM_LEASE_REFUSE_EXIT=6
FM_LEASE_TTL_DEFAULT=1800
FM_LEASE_LIB_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_LEASE_GUARD_LOCK=

fm_lease_lock_helpers() {
  command -v fm_lock_acquire_wait >/dev/null 2>&1 && return 0
  # fm-wake-lib.sh is a canonical lint root in its own right and is already
  # sourced directly by every caller of this lazy fallback; keep this an
  # analysis boundary so ShellCheck's external-source traversal does not
  # recursively duplicate that large graph for every lease-lib consumer.
  # shellcheck source=/dev/null
  . "$FM_LEASE_LIB_DIR/fm-wake-lib.sh"
}

# fm_lease_tagged_holder_live <value>: 0 iff <value> is a Windows-tagged
# session-lock identity whose holder is a live verified harness. Only a
# win:-shaped value reaches the session-lock library, so a POSIX home never
# loads it here and its lease verdicts stay byte for byte as before.
fm_lease_tagged_holder_live() {
  case "$1" in
    win:*) ;;
    *) return 1 ;;
  esac
  if ! command -v fm_harness_pid_alive >/dev/null 2>&1; then
    # Kept an analysis boundary for the same reason as fm-wake-lib.sh above.
    # shellcheck source=/dev/null
    . "$FM_LEASE_LIB_DIR/fm-session-lock-lib.sh"
  fi
  fm_session_pid_valid "$1" || return 1
  fm_harness_pid_alive "$1"
}

# fm_lease_actor: print the current actor after validating it. Returns 1 (with
# stderr) for an unknown FM_SUPERVISION_ACTOR value.
fm_lease_actor() {
  local actor=${FM_SUPERVISION_ACTOR:-main}
  case "$actor" in
    main|branch) printf '%s\n' "$actor" ;;
    *)
      echo "error: unknown FM_SUPERVISION_ACTOR '$actor' (expected main or branch)" >&2
      return 1
      ;;
  esac
}

# fm_lease_valid_id <id>: 0 iff the task/resource id is safe to embed in a
# state filename.
fm_lease_valid_id() {
  case "${1:-}" in
    '' | *[!A-Za-z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}

fm_lease_path() {
  printf '%s/.lease-%s\n' "$STATE" "$1"
}

# fm_lease_read <task>: read the lease into FM_LEASE_ACTOR/FM_LEASE_PID/
# FM_LEASE_EPOCH. Returns 1 when no lease file exists. A malformed lease
# (unreadable actor or pid) reads as actor "" so callers treat it as stale
# rather than blocking forever on a torn record.
fm_lease_read() {
  local file line
  file=$(fm_lease_path "$1")
  FM_LEASE_ACTOR=
  FM_LEASE_PID=
  FM_LEASE_EPOCH=
  [ -e "$file" ] || return 1
  IFS= read -r line < "$file" 2>/dev/null || line=
  FM_LEASE_ACTOR=$(printf '%s' "$line" | cut -f1)
  FM_LEASE_PID=$(printf '%s' "$line" | cut -f2)
  # shellcheck disable=SC2034 # Consumed by sourcing callers (bin/fm-lease.sh check).
  FM_LEASE_EPOCH=$(printf '%s' "$line" | cut -f3)
  case "$FM_LEASE_ACTOR" in
    main|branch) ;;
    *) FM_LEASE_ACTOR= ;;
  esac
  case "$FM_LEASE_PID" in
    win:*)
      case "${FM_LEASE_PID#win:}" in
        '' | *[!0-9]*) FM_LEASE_PID= ;;
      esac
      ;;
    '' | *[!0-9]*) FM_LEASE_PID= ;;
  esac
  return 0
}

# fm_lease_expired: 0 iff the lease last read by fm_lease_read was claimed
# more than FM_LEASE_TTL_SECONDS ago. A non-numeric epoch never expires.
fm_lease_expired() {
  local ttl=${FM_LEASE_TTL_SECONDS:-$FM_LEASE_TTL_DEFAULT} now
  case "$ttl" in '' | *[!0-9]*) ttl=$FM_LEASE_TTL_DEFAULT ;; esac
  case "$FM_LEASE_EPOCH" in '' | *[!0-9]*) return 1 ;; esac
  now=$(date +%s)
  [ $((now - FM_LEASE_EPOCH)) -gt "$ttl" ]
}

# fm_lease_live <task>: 0 iff a well-formed lease exists, is not expired, its
# recorded pid is alive, and that pid IS the current session-lock holder. The
# calling context never enters the verdict.
fm_lease_live() {
  local lock_pid
  fm_lease_read "$1" || return 1
  [ -n "$FM_LEASE_ACTOR" ] || return 1
  [ -n "$FM_LEASE_PID" ] || return 1
  ! fm_lease_expired || return 1
  lock_pid=$(head -n 1 "$STATE/.lock" 2>/dev/null || true)
  # A Windows-tagged holder is outside this process table, so kill -0 cannot
  # see it; the lease is live while it is still the lock holder and that
  # holder is a live verified harness.
  case "$FM_LEASE_PID" in
    win:*)
      [ "$FM_LEASE_PID" = "$lock_pid" ] || return 1
      fm_lease_tagged_holder_live "$lock_pid"
      return
      ;;
  esac
  kill -0 "$FM_LEASE_PID" 2>/dev/null || return 1
  case "$lock_pid" in ''|0|1|*[!0-9]*) return 1 ;; esac
  [ "$FM_LEASE_PID" = "$lock_pid" ]
}

# fm_lease_rekey_holder <old-pid> <new-pid>: rewrite every lease recorded
# against <old-pid> to <new-pid>, keeping its actor and epoch. The caller holds
# the lease-command lock. Returns 1 when any matching lease could not be
# rewritten.
fm_lease_rekey_holder() {
  local old=$1 new=$2 lease task tmp rc=0
  for lease in "$STATE"/.lease-*; do
    [ -e "$lease" ] || continue
    case "$lease" in *.lock) continue ;; esac
    task=${lease##*/.lease-}
    fm_lease_valid_id "$task" || continue
    fm_lease_read "$task" || continue
    [ -n "$FM_LEASE_ACTOR" ] && [ "$FM_LEASE_PID" = "$old" ] || continue
    tmp=$(mktemp "$STATE/.fm-lease-tmp.XXXXXX" 2>/dev/null) || { rc=1; continue; }
    if ! { printf '%s\t%s\t%s\n' "$FM_LEASE_ACTOR" "$new" "$FM_LEASE_EPOCH" > "$tmp" && mv -f -- "$tmp" "$lease"; } 2>/dev/null; then
      rm -f -- "$tmp"
      rc=1
    fi
  done
  return "$rc"
}

# fm_lease_clear_stale <task>: remove the lease file when it exists but is not
# live. Silent; never touches a live lease.
fm_lease_clear_stale() {
  local file
  file=$(fm_lease_path "$1")
  [ -e "$file" ] || return 0
  fm_lease_live "$1" && return 0
  rm -f -- "$file"
}

# fm_lease_guard <task> <action-label>: refuse (exit FM_LEASE_REFUSE_EXIT) when
# a live lease held by the OTHER actor exists for <task>. Once engaged (the
# guard semantics above), a successful guard retains the command lock across
# the caller's mutation; the caller must invoke fm_lease_guard_release from its
# EXIT cleanup. This closes the check/use race with a concurrent claim.
fm_lease_guard() {
  local task=$1 action=$2 actor lock lease_actor
  fm_lease_valid_id "$task" || return 0
  actor=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
  case "${PI_CODING_AGENT:-}:${FM_SUPERVISION_ACTOR:-}" in
    true:*|*:main|*:branch) ;;
    *)
      [ -e "$(fm_lease_path "$task")" ] || return 0
      ;;
  esac
  fm_lease_lock_helpers
  lock="$STATE/.fm-lease-command.lock"
  # A caller with more than one guarded phase already excludes claims until
  # its shared cleanup; do not recursively acquire the non-reentrant lock.
  if [ "$FM_LEASE_GUARD_LOCK" != "$lock" ]; then
    fm_lock_acquire_wait "$lock"
    FM_LEASE_GUARD_LOCK=$lock
  fi
  if ! fm_lease_live "$task"; then
    fm_lease_clear_stale "$task" || { fm_lease_guard_release; return 1; }
    return 0
  fi
  lease_actor=$FM_LEASE_ACTOR
  if [ "$lease_actor" != "$actor" ]; then
    fm_lease_guard_release
    echo "error: $action refused - task '$task' is leased to the $lease_actor supervision actor (state/.lease-$task), which is handling that task right now; leave the lease alone (never remove or clear it) and retry after that actor releases it, which it does when its handling ends" >&2
    exit "$FM_LEASE_REFUSE_EXIT"
  fi
}

# Release the claim/guard serialization lock retained by fm_lease_guard.
# Idempotent so callers can use it unconditionally from existing EXIT cleanup.
fm_lease_guard_release() {
  local lock=$FM_LEASE_GUARD_LOCK
  [ -n "$lock" ] || return 0
  FM_LEASE_GUARD_LOCK=
  fm_lock_release "$lock"
}

fm_lease_forbid_branch() {
  local action=$1 actor
  actor=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
  [ "$actor" = branch ] || return 0
  echo "error: $action refused - the supervision branch never performs this action; report the outcome and leave it to main (role partition: docs/pi-supervision-branch.md)" >&2
  exit "$FM_LEASE_REFUSE_EXIT"
}
