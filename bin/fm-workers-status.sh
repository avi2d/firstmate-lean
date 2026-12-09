#!/usr/bin/env bash
# fm-workers-status.sh - one compact row per worker, from fm-fleet-snapshot.sh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-worker-limit-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-worker-limit-lib.sh"

usage() {
  cat <<'EOF'
usage: fm-workers-status.sh [--json]

Render one compact row per worker from fm-fleet-snapshot.sh.
Remote rows reuse the watcher's local fleet cache through the snapshot,
so no per-worker ssh happens here.
Use --json to print the underlying snapshot.
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --json) "$SCRIPT_DIR/fm-fleet-snapshot.sh" --json; exit $? ;;
  "") ;;
  *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "fm-workers-status: jq not found" >&2; exit 1; }
command -v column >/dev/null 2>&1 || { echo "fm-workers-status: column not found" >&2; exit 1; }

fm_worker_limit_config "$CONFIG" 2>/dev/null || FM_WORKER_LIMIT=$FM_WORKER_LIMIT_DEFAULT
case "$FM_WORKER_LIMIT" in ''|*[!0-9]*) FM_WORKER_LIMIT=$FM_WORKER_LIMIT_DEFAULT ;; esac

LOCAL_RUNNER=${FM_WORKERS_STATUS_LOCAL_RUNNER:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)}
[ -n "$LOCAL_RUNNER" ] || LOCAL_RUNNER=local
NOW=$(date +%s)

SNAPSHOT=$("$SCRIPT_DIR/fm-fleet-snapshot.sh" --json) || exit $?

printf '%s\n' "$SNAPSHOT" | LOCAL_RUNNER="$LOCAL_RUNNER" NOW="$NOW" LIMIT="$FM_WORKER_LIMIT" jq -r '
  def dash($v): if $v == null or $v == "" then "-" else $v end;
  def trunc($v; $n): if ($v | length) <= $n then $v else ($v[:($n - 1)] + "…") end;
  def human_age($s):
    if $s == null or $s < 0 then "-"
    elif $s < 60 then "\($s)s"
    elif $s < 3600 then "\($s / 60 | floor)m"
    elif $s < 86400 then "\(($s / 3600 | floor))h\((($s % 3600) / 60 | floor))m"
    else "\(($s / 86400 | floor))d\(((($s % 86400)) / 3600 | floor))h"
    end;
  def verb($t):
    ($t.paths.status_log.last_event.state // "") as $v
    | if $v != "" then $v else $t.current_state.state // "unknown" end;
  def finished($t): (verb($t)) as $v | $v == "done" or $v == "failed";
  def status_text($t):
    (verb($t)) as $v
    | (($t.paths.status_log.last_event.note // "") | gsub("\\s+"; " ")) as $note
    | if $note == "" then $v else "\($v): \(trunc($note; 42))" end;
  def model_text($t):
    ($t.worker.model // null) as $m
    | ($t.worker.effort // null) as $e
    | (if $m == null then null elif ($m | contains("/")) then ($m | split("/") | last) else $m end) as $short
    | if $short == null then "-"
      elif $e == null or $e == "" or $e == "default" then trunc($short; 16)
      elif (($short | length) + ($e | length) + 1) <= 24 then "\($short)/\($e)"
      else "\(trunc($short; 21 - ($e | length)))/\(trunc($e; 8))"
      end;
  def runner_text($t):
    if ($t.worker.runner // "local") == "local" then env.LOCAL_RUNNER else $t.worker.runner end;
  def stale($t):
    if ($t.remote // null) == null then ""
    elif (($t.remote_fleet.present // false) | not) then " (no cache)"
    elif ($t.remote_fleet.age_seconds // 0) > 300 then " (cache \(human_age($t.remote_fleet.age_seconds)) old)"
    else "" end;
  def live($t):
    if finished($t) then (if $t.pr.url == null then verb($t) else "awaiting PR merge" end)
    elif ($t.remote // null) != null then
      ($t.remote_fleet.agent // "unknown") as $a
      | ($t.worker.activity // "unknown") as $act
      | if $a == "alive" then (if $act == "idle" then "idle" else "live" end) + stale($t)
        elif $a == "dead" or $a == "missing" then "down" + stale($t)
        else "unknown" + stale($t) end
    else
      ($t.worker.activity // "unknown") as $act
      | if $act == "busy" then "live"
        elif $act == "idle" then "idle"
        elif ($t.endpoint.status // "unknown") == "absent" then "gone"
        else $t.current_state.state // "unknown" end
    end;
  def age_text($t):
    if ($t.worker.spawned_at_epoch // null) == null then "-"
    else human_age((env.NOW | tonumber) - $t.worker.spawned_at_epoch) end;
  def row($t):
    [ $t.id,
      trunc(dash($t.backlog.title // $t.project); 30),
      runner_text($t),
      age_text($t),
      model_text($t),
      status_text($t),
      live($t),
      dash($t.pr.url)
    ] | join("\t");
  def activity_age($t): ($t.paths.status_log.last_event.age_seconds // null);
  ([.tasks[]
    | {id: .id,
       done: (if finished(.) then 1 else 0 end),
       age: (activity_age(.) // 999999999),
       line: row(.)}]
   | sort_by([.done, .age, .id])
   | map(.line)) as $lines
  | ([.tasks[] | select(finished(.))] | length) as $finished
  | ([.tasks[] | select((verb(.) == "paused") and (finished(.) | not))] | length) as $paused
  | ([.tasks[] | select(.hints.pending_decision or .hints.blocked_event)] | length) as $waiting
  | ((.tasks | length) - $finished) as $live
  | ("TASK\tTITLE\tRUNNER\tAGE\tMODEL\tSTATUS\tLIVE\tPR") as $header
  | (if ($lines | length) == 0 then "No workers."
     else ($header + "\n" + ($lines | join("\n"))) end) as $table
  | ("\($live) live · \($finished) finished · \($paused) paused"
     + (if $waiting > 0 then " · \($waiting) needs-decision" else "" end)
     + " (limit \(env.LIMIT))") as $total
  | "\($table)\n\n\($total)"
' | column -t -s "$(printf '\t')"
