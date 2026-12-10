#!/usr/bin/env bash
# fm-remote-worker-poll-lib.sh - the watcher's per-poll remote-worker sweep.

# Sourced by bin/fm-watch.sh, never executed. Defines functions only; the
# sourcing watcher provides STATE, SCRIPT_DIR, POLL, and every helper the
# functions call.

# Print the fleet cache path for <route>, refreshing it with one bounded
# batched probe per FM_REMOTE_FLEET_CACHE_SECS. A failed probe leaves the
# previous cache untouched and fails, so a transport blip never reads as an
# empty fleet (an empty fleet would misreport every worker on the host
# missing).
remote_worker_fleet() {  # <route>
  local route=$1 safe cache age
  [ -n "$route" ] || return 1
  FM_REMOTE_FLEET_BUDGET=${FM_REMOTE_FLEET_BUDGET:-60}
  case "$FM_REMOTE_FLEET_BUDGET" in ''|*[!0-9]*|0)
    echo "watcher: FM_REMOTE_FLEET_BUDGET must be a positive integer: $FM_REMOTE_FLEET_BUDGET" >&2; return 1 ;;
  esac
  FM_REMOTE_FLEET_CACHE_SECS=${FM_REMOTE_FLEET_CACHE_SECS:-${POLL:-30}}
  case "$FM_REMOTE_FLEET_CACHE_SECS" in ''|*[!0-9]*)
    echo "watcher: FM_REMOTE_FLEET_CACHE_SECS must be a non-negative integer: $FM_REMOTE_FLEET_CACHE_SECS" >&2; return 1 ;;
  esac
  safe=$(printf '%s' "$route" | tr -c 'A-Za-z0-9_.-' '_')
  [ -n "$safe" ] || return 1
  cache="$STATE/.fleet-$safe"
  if [ -f "$cache" ]; then
    age=$(age_of "$cache") || age=0
    case "$age" in ''|*[!0-9]*) age=0 ;; esac
    if [ "$age" -lt "$FM_REMOTE_FLEET_CACHE_SECS" ]; then printf '%s' "$cache"; return 0; fi
  fi
  if ! fm_run_timed "$FM_REMOTE_FLEET_BUDGET" "$SCRIPT_DIR/fm-on.sh" "$route" \
    fm-remote-worker-control.sh fleet < /dev/null > "$cache.tmp" 2>/dev/null; then
    rm -f -- "$cache.tmp"
    return 1
  fi
  mv -f -- "$cache.tmp" "$cache" || return 1
  printf '%s' "$cache"
}

# Free-space floor for an execution home, from the optional local
# config/remote-disk-low file. Sets REMOTE_DISK_MIN_PCT and REMOTE_DISK_MIN_GB
# (defaults 10 and 20); a malformed file refuses loudly with no wake rather
# than guessing the operator's floor.
remote_worker_disk_limits() {
  local file line key value seen_pct=0 seen_gb=0
  REMOTE_DISK_MIN_PCT=10
  REMOTE_DISK_MIN_GB=20
  file="${FM_HOME}/config/remote-disk-low"
  [ -e "$file" ] || return 0
  if [ ! -f "$file" ] || [ -L "$file" ]; then
    echo "watcher: remote disk config is unavailable or unsafe: $file" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    line=${line%%\#*}
    key=${line%%[[:space:]]*}
    value=${line#"$key"}
    value=${value#"${value%%[![:space:]]*}"}
    value=${value%"${value##*[![:space:]]}"}
    case "$key" in
      min-free-pct)
        [ "$seen_pct" -eq 0 ] || { echo "watcher: remote disk config repeats min-free-pct: $file" >&2; return 1; }
        seen_pct=1
        case "$value" in ''|*[!0-9]*|??????????*) echo "watcher: remote disk config needs a 0-100 number for min-free-pct: $file" >&2; return 1 ;; esac
        [ "$value" -le 100 ] || { echo "watcher: remote disk config needs a 0-100 number for min-free-pct: $file" >&2; return 1; }
        REMOTE_DISK_MIN_PCT=$value
        ;;
      min-free-gb)
        [ "$seen_gb" -eq 0 ] || { echo "watcher: remote disk config repeats min-free-gb: $file" >&2; return 1; }
        seen_gb=1
        case "$value" in ''|*[!0-9]*|??????????*) echo "watcher: remote disk config needs a non-negative number for min-free-gb: $file" >&2; return 1 ;; esac
        REMOTE_DISK_MIN_GB=$value
        ;;
      *) echo "watcher: unknown remote disk config key '$key': $file" >&2; return 1 ;;
    esac
  done < "$file"
}

# Edge-triggered disappearance of one execution home's Herdr session. After a
# host reboot the session is gone while the task records survive, so the
# supervisor wakes once naming the host, the session, and the live tasks to
# relaunch through the existing fm-control relaunch path. Finished or closed
# tasks (a recorded PR, or a status log ending done or failed) are teardown
# cases and never join the list. An unreadable probe stays silent.
remote_worker_session_check() {  # <route> <host>
  local route=$1 host=$2 info session exists safe marker prev candidates meta id last verb reason
  [ -n "$route" ] && [ -n "$host" ] || return 0
  FM_REMOTE_SESSION_BUDGET=${FM_REMOTE_SESSION_BUDGET:-60}
  case "$FM_REMOTE_SESSION_BUDGET" in ''|*[!0-9]*|0)
    echo "watcher: FM_REMOTE_SESSION_BUDGET must be a positive integer: $FM_REMOTE_SESSION_BUDGET" >&2; return 1 ;;
  esac
  info=$(fm_run_timed "$FM_REMOTE_SESSION_BUDGET" "$SCRIPT_DIR/fm-on.sh" "$route" \
    fm-remote-worker-control.sh session < /dev/null 2>/dev/null) || return 0
  session=$(printf '%s\n' "$info" | sed -n 's/^session=//p')
  exists=$(printf '%s\n' "$info" | sed -n 's/^exists=//p')
  [ -n "$session" ] || return 0
  safe=$(printf '%s' "$route" | tr -c 'A-Za-z0-9_.-' '_')
  [ -n "$safe" ] || return 0
  marker="$STATE/.remote-session-$safe"
  if [ "$exists" != no ]; then
    rm -f -- "$marker"
    return 0
  fi
  candidates=
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    [ "$(grep '^remote_route=' "$meta" 2>/dev/null | cut -d= -f2- || true)" = "$route" ] || continue
    id=${meta##*/}; id=${id%.meta}
    grep -q '^pr=' "$meta" 2>/dev/null && continue
    if [ -f "$STATE/$id.status" ] && [ ! -L "$STATE/$id.status" ]; then
      last=$(tail -n 1 "$STATE/$id.status" 2>/dev/null || true)
      verb=${last%%\[*}
      verb=${verb%%:*}
      verb=${verb#"${verb%%[![:space:]]*}"}
      verb=${verb%"${verb##*[![:space:]]}"}
      case "$verb" in done|failed) continue ;; esac
    fi
    candidates="${candidates:+$candidates }$id"
  done
  prev=$(cat "$marker" 2>/dev/null || true)
  [ "$prev" = "$candidates" ] && return 0
  printf '%s' "$candidates" > "$marker" || return 0
  [ -n "$candidates" ] || return 0
  reason="check: remote-session:$route (host $host: Herdr session '$session' is gone, likely after a reboot, while live tasks still record a remote_target in it; relaunch each one into its recorded worktree with bin/fm-control.sh <id> relaunch --note <why>, and close finished or landed work through ordinary teardown instead; live: $candidates)"
  fm_wake_append check "remote-session:$route" "$reason" || exit 1
  wake "$reason"
}

# Edge-triggered disk pressure on one execution home: a single check wake
# naming the host, mount, and free space while the floor from
# remote_worker_disk_limits is crossed, so the orchestrator frees space
# before the host fails. Recovery clears the marker and re-arms the wake.
remote_worker_disk_check() {  # <route> <host>
  local route=$1 host=$2 info mount free_mb free_pct safe marker reason
  [ -n "$route" ] && [ -n "$host" ] || return 0
  FM_REMOTE_DISK_BUDGET=${FM_REMOTE_DISK_BUDGET:-60}
  case "$FM_REMOTE_DISK_BUDGET" in ''|*[!0-9]*|0)
    echo "watcher: FM_REMOTE_DISK_BUDGET must be a positive integer: $FM_REMOTE_DISK_BUDGET" >&2; return 1 ;;
  esac
  remote_worker_disk_limits || return 0
  info=$(fm_run_timed "$FM_REMOTE_DISK_BUDGET" "$SCRIPT_DIR/fm-on.sh" "$route" \
    fm-remote-worker-control.sh disk < /dev/null 2>/dev/null) || return 0
  mount=$(printf '%s\n' "$info" | sed -n 's/^mount=//p')
  free_mb=$(printf '%s\n' "$info" | sed -n 's/^free_mb=//p')
  free_pct=$(printf '%s\n' "$info" | sed -n 's/^free_pct=//p')
  [ -n "$mount" ] || return 0
  case "$free_mb" in ''|*[!0-9]*) return 0 ;; esac
  case "$free_pct" in ''|*[!0-9]*) return 0 ;; esac
  safe=$(printf '%s' "$route" | tr -c 'A-Za-z0-9_.-' '_')
  [ -n "$safe" ] || return 0
  marker="$STATE/.remote-disk-$safe"
  if [ "$free_pct" -ge "$REMOTE_DISK_MIN_PCT" ] && [ "$free_mb" -ge "$((REMOTE_DISK_MIN_GB * 1024))" ]; then
    rm -f -- "$marker"
    return 0
  fi
  [ -e "$marker" ] && return 0
  : > "$marker" || return 0
  reason="check: remote-disk:$route (host $host: only ${free_mb} MB (${free_pct}% free) left on $mount, below the ${REMOTE_DISK_MIN_PCT}%/${REMOTE_DISK_MIN_GB} GB floor; free space before the host fails)"
  fm_wake_append check "remote-disk:$route" "$reason" || exit 1
  wake "$reason"
}

# Edge-triggered endpoint-death surfacing for one remote worker. The host's
# own dead/missing verdict is positive evidence the endpoint is gone - unlike
# unknown, which never is - so its first appearance wakes firstmate once, and
# while it persists the marker holds the silence. Transport failure never
# reaches here: the caller continues without touching the marker.
remote_worker_note_agent() {  # <id> <host> <agent>
  local id=$1 host=$2 agent=$3 marker prev reason
  marker="$STATE/.remote-agent-$id"
  prev=$(cat "$marker" 2>/dev/null || true)
  [ "$agent" = "$prev" ] || printf '%s' "$agent" > "$marker"
  [ "$agent" = "$prev" ] && return 0
  case "$agent" in
    dead|missing)
      reason="stale: remote:$id (remote endpoint $agent on $host: the host reports the endpoint is gone - drive recovery on that host, or relaunch the worker through fm-control)"
      fm_wake_append stale "remote:$id" "$reason" || exit 1
      wake "$reason"
      ;;
  esac
  return 0
}

remote_worker_rering() {
  local id=$1 host=$2 route=$3 now=$4 inbox=$5 until_rung=${6:-0} record age ringf escf rings last doorbell ring_out reason
  if [ "$until_rung" -eq 1 ]; then
    ringf="$STATE/.remote-ci-ring-$id"
    escf="$STATE/.remote-ci-ring-escalated-$id"
  else
    ringf="$STATE/.remote-ring-$id"
    escf="$STATE/.remote-ring-escalated-$id"
  fi
  case "$inbox" in
    -) rm -f -- "$ringf" "$escf"; return 0 ;;
    *.msg:*) ;;
    *) return 0 ;;
  esac
  record=${inbox%:*}
  age=${inbox##*:}
  fm_task_inbox_seq_of "$record" >/dev/null || return 0
  case "$age" in ''|*[!0-9]*) return 0 ;; esac
  FM_REMOTE_RING_GRACE=${FM_REMOTE_RING_GRACE:-90}
  case "$FM_REMOTE_RING_GRACE" in ''|*[!0-9]*|0)
    echo "watcher: FM_REMOTE_RING_GRACE must be a positive integer: $FM_REMOTE_RING_GRACE" >&2; return 1 ;;
  esac
  [ "$age" -ge "$FM_REMOTE_RING_GRACE" ] || return 0
  ! grep -Fxq -- "$record" "$escf" 2>/dev/null || return 0
  FM_REMOTE_RING_MAX=${FM_REMOTE_RING_MAX:-3}
  case "$FM_REMOTE_RING_MAX" in ''|*[!0-9]*|0)
    echo "watcher: FM_REMOTE_RING_MAX must be a positive integer: $FM_REMOTE_RING_MAX" >&2; return 1 ;;
  esac
  rings=0
  last=0
  if [ "$(sed -n 's/^record=//p' "$ringf" 2>/dev/null | head -1)" = "$record" ]; then
    rings=$(sed -n 's/^rings=//p' "$ringf" 2>/dev/null | head -1)
    case "$rings" in ''|*[!0-9]*) rings=0 ;; esac
    last=$(sed -n 's/^last=//p' "$ringf" 2>/dev/null | head -1)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
  fi
  [ "$((now - last))" -ge "$FM_REMOTE_RING_GRACE" ] || return 0
  FM_REMOTE_RING_BUDGET=${FM_REMOTE_RING_BUDGET:-60}
  case "$FM_REMOTE_RING_BUDGET" in ''|*[!0-9]*|0)
    echo "watcher: FM_REMOTE_RING_BUDGET must be a positive integer: $FM_REMOTE_RING_BUDGET" >&2; return 1 ;;
  esac
  if [ "$until_rung" -eq 1 ]; then
    ring_out=$(fm_run_timed "$FM_REMOTE_RING_BUDGET" "$SCRIPT_DIR/fm-on.sh" "$route" \
      fm-remote-worker-control.sh ring-record "$id" "$record" 2>/dev/null) || return 0
    if [ "$ring_out" = ring=0 ]; then
      rm -f -- "$ringf"
      return 0
    fi
  else
    doorbell=$(fm_task_inbox_doorbell_for "$id.inbox") || return 0
    ring_out=$(printf '%s' "$doorbell" | fm_run_timed "$FM_REMOTE_RING_BUDGET" "$SCRIPT_DIR/fm-on.sh" --stdin "$route" \
      fm-remote-worker-control.sh ring "$id" "fm-$id" 2>/dev/null) || return 0
  fi
  case "$ring_out" in
    ring=0|ring=1|ring=2)
      rings=$((rings + 1))
      printf 'record=%s\nrings=%s\nlast=%s\n' "$record" "$rings" "$now" > "$ringf" || return 1
      ;;
    ring=3) remote_worker_note_agent "$id" "$host" dead; return 0 ;;
    *) return 0 ;;
  esac
  [ "$rings" -ge "$FM_REMOTE_RING_MAX" ] || return 0
  reason="stale: remote:$id (unread firstmate instruction: $rings doorbell delivery attempts to the worker on $host without acknowledgement; inspect the worker)"
  fm_wake_append stale "remote:$id" "$reason" || exit 1
  if [ "$until_rung" -eq 1 ]; then
    printf '%s\n' "$record" >> "$escf" || exit 1
  else
    printf '%s\n' "$record" > "$escf" || exit 1
  fi
  wake "$reason"
}

# One remote-worker sweep per poll: fleet agent-state edges plus doorbell
# re-rings for delivered-but-unacked steers, for every worker this home
# placed on another host. Unknown transport stays silent by design.
remote_worker_poll() {
  local meta id host route routes fleet line agent inbox ci_inbox now lock
  now=$(date +%s) || return 0
  routes=
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    host=$(grep '^remote_host=' "$meta" 2>/dev/null | cut -d= -f2- || true)
    [ -n "$host" ] || continue
    route=$(grep '^remote_route=' "$meta" 2>/dev/null | cut -d= -f2- || true)
    [ -n "$route" ] || continue
    case " $routes " in
      *" $route "*) ;;
      *) routes="$routes $route"
        remote_worker_session_check "$route" "$host" || true
        remote_worker_disk_check "$route" "$host" || true
        ;;
    esac
  done
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    host=$(grep '^remote_host=' "$meta" 2>/dev/null | cut -d= -f2- || true)
    [ -n "$host" ] || continue
    route=$(grep '^remote_route=' "$meta" 2>/dev/null | cut -d= -f2- || true)
    [ -n "$route" ] || continue
    id=${meta##*/}; id=${id%.meta}
    fleet=$(remote_worker_fleet "$route") || continue
    line=$(awk -F '	' -v id="$id" '$1 == id { line=$0 } END { if (line != "") print line }' "$fleet" 2>/dev/null || true)
    if [ -z "$line" ]; then agent=missing;
    else
      agent=$(printf '%s' "$line" | cut -f2)
      [ -n "$agent" ] || continue
    fi
    lock=$(fm_meta_lock_path "$meta") || continue
    fm_lock_try_acquire "$lock" || continue
    remote_worker_note_agent "$id" "$host" "$agent" || true
    case "$agent" in
      dead|missing) ;;
      *)
        inbox=$(printf '%s\n' "$line" | cut -s -f5)
        ci_inbox=$(printf '%s\n' "$line" | cut -s -f6)
        remote_worker_rering "$id" "$host" "$route" "$now" "$ci_inbox" 1 || true
        remote_worker_rering "$id" "$host" "$route" "$now" "$inbox" || true
        ;;
    esac
    fm_lock_release "$lock"
  done
}
