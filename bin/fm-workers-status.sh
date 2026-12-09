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
NOW=${FM_SNAPSHOT_NOW_EPOCH:-$(date +%s)}

SNAPSHOT=$("$SCRIPT_DIR/fm-fleet-snapshot.sh" --json) || exit $?;

JQ_DEFS=$(cat <<'JQEOF'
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
  def proj_repo($t):
    ((if ($t.backlog.repo // "") != "" then $t.backlog.repo else ($t.project // "") end)
     | tostring | split("/") | last | ascii_downcase);
  def pull_short($u; $proj):
    if ($u | test("https?://[^/]+/[^/]+/[^/]+/pull/[0-9]+")) then
      (($u | capture("https?://[^/]+/(?<owner>[^/]+)/(?<repo>[^/]+)/pull/(?<n>[0-9]+)")) as $p
       | if ($p.repo | ascii_downcase) == $proj or $proj == "" then "#\($p.n)"
         else "\($p.repo)#\($p.n)" end)
    else trunc($u; 24) end;
  def short_all_pulls($s; $proj):
    if ($s | test("https?://[^\\s\"'<>)]+/pull/[0-9]+")) then
      (($s | capture("^(?<head>.*?)(?<u>https?://[^\\s\"'<>)]+/pull/[0-9]+)(?<tail>.*)$")) as $m
       | ($m.u | pull_short(.; $proj)) as $sh
       | (($m.head + $sh + $m.tail) | short_all_pulls(.; $proj)))
    else $s end;
  def status_text($t; $w):
    (verb($t)) as $v
    | ((($t.paths.status_log.last_event.note // "") | tostring | gsub("\\s+"; " ")) as $raw
       | (short_all_pulls($raw; proj_repo($t)))) as $n
       | if $n == "" then $v else trunc("\($v): \($n)"; $w) end;
  def model_text($t):
    ($t.worker.model // null) as $m
    | ($t.worker.effort // null) as $e
    | (if $m == null then "" else ($m | tostring | split("/") | last | split(":") | last
        | sub("-[Cc]ontributor$"; "") | sub("-[Cc]ontrib$"; "")) end) as $short
    | if $short == "" then "-"
      elif $e == null or $e == "" or $e == "default" then trunc($short; 16)
      elif (($short | length) + ($e | length) + 1) <= 24 then "\($short)/\($e)"
      else "\(trunc($short; 21 - ($e | length)))/\(trunc($e; 8))"
      end;
  def runner_text($t):
    if ($t.worker.runner // "local") == "local" then env.LOCAL_RUNNER
    else ((($t.worker.runner | tostring | ascii_downcase)
           | split("-")[0] | split(".")[0] | split("@")[0]) as $r
          | if $r == "" then ($t.worker.runner | tostring) else $r end) end;
  def stale($t):
    if ($t.remote // null) == null then ""
    elif (($t.remote_fleet.present // false) | not) then " (no cache)"
    elif ($t.remote_fleet.age_seconds // 0) > 300 then " (stale \(human_age($t.remote_fleet.age_seconds)))"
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
  def base_live($t): (live($t) | sub(" \\(.*\\)$"; ""));
  def gen_epoch($g):
    if ($g | type) != "string" then null
    else (try (($g | capture("^s(?<e>[0-9]+)") | .e | tonumber)) catch null) end;
  # A relaunched agent restarts its run clock while the task keeps its age,
  # so one AGE field cannot show both without hiding the relaunch.
  def age_text($t):
    (gen_epoch($t.first_spawn_gen) // gen_epoch($t.spawn_gen)) as $task_e
    | (if (($t.first_spawn_gen // null) | type) == "string"
          and ($t.first_spawn_gen != ($t.spawn_gen // null))
       then gen_epoch($t.spawn_gen) else null end) as $run_e
    | if $task_e == null then "-"
      else (human_age((env.NOW | tonumber) - $task_e)
            + (if $run_e != null and $run_e > $task_e and ($run_e - $task_e) > 60
                  and ((env.NOW | tonumber) - $run_e) >= 0
               then " ↻\(human_age((env.NOW | tonumber) - $run_e))" else "" end)) end;
  def title_text($t; $w):
    (((($t.backlog.title // "") | tostring | gsub("\\s+"; " ")) as $bt
       | if $bt != "" then $bt
         else ((($t.project // "") | tostring | split("/")) | last) end)) as $ti
    | trunc(dash($ti); $w);
  def row($t; $tw; $sw):
    [ $t.id,
      title_text($t; $tw),
      runner_text($t),
      age_text($t),
      model_text($t),
      status_text($t; $sw),
      live($t),
      (if (($t.pr.url // "") | tostring) == "" then "-"
       else pull_short(($t.pr.url | tostring); proj_repo($t)) end)
    ] | join("\t");
  def activity_age($t): ($t.paths.status_log.last_event.age_seconds // null);
JQEOF
)

JQ_MAIN=$(cat <<'JQEOF'
    ([.tasks[]
      | {id: .id,
         done: (if finished(.) then 1 else 0 end),
         age: (activity_age(.) // 999999999),
         line: row(.; $TW; $SW)}]
     | sort_by([.done, .age, .id])
     | map(.line)) as $lines
    | ([.tasks[] | select(finished(.))] | length) as $finished
    | ([.tasks[] | select((finished(.) | not))] | map(base_live(.))) as $bases
    | (["live", "idle", "down", "gone", "unknown"] | map(
         . as $b | ([$bases[] | select(. == $b)] | length) as $n
         | if $n > 0 then "\($n) \($b)" else empty end)) as $ordered
    | ([$bases[] | select(. != "live" and . != "idle" and . != "down"
                          and . != "gone" and . != "unknown")]
       | unique | sort) as $rest_names
    | (($ordered + ($rest_names | map(. as $b
         | ([$bases[] | select(. == $b)] | length) as $n | "\($n) \($b)")))) as $parts
    | ([.tasks[] | select(.hints.pending_decision or .hints.blocked_event)] | length) as $waiting
    | ((.tasks | length) - $finished) as $unfinished
    | (($parts
        + (if $finished > 0 then ["\($finished) finished"] else [] end)
        + (if $waiting > 0 then ["\($waiting) needs decision"] else [] end)
        + ["\($unfinished) of \(env.LIMIT)"]) | join(" · ")) as $total
    | {table: (if ($lines | length) == 0 then ["No workers."]
               else (["TASK\tTITLE\tRUNNER\tAGE\tMODEL\tSTATUS\tLIVE\tPR"] + $lines) end),
       footer: $total}
JQEOF
)

render_json() {
  printf '%s\n' "$SNAPSHOT" | LOCAL_RUNNER="$LOCAL_RUNNER" NOW="$NOW" LIMIT="$FM_WORKER_LIMIT" \
    jq --argjson TW "$1" --argjson SW "$2" -c "$JQ_DEFS$JQ_MAIN"
}

term_width() {
  local w=${COLUMNS:-}
  case "$w" in ''|*[!0-9]*) w=$(tput cols 2>/dev/null || printf '120') ;; esac
  case "$w" in ''|*[!0-9]*) w=120 ;; esac
  [ "$w" -gt 120 ] && w=120
  [ "$w" -lt 20 ] && w=20
  printf '%s' "$w"
}

max_width() {
  LC_ALL=C awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }'
}

TARGET=$(term_width)
TITLE_W=30
STATUS_W=40
RENDER=$(render_json "$TITLE_W" "$STATUS_W")
TABLE=$(printf '%s\n' "$RENDER" | jq -r '.table | join("\n")' | column -t -s "$(printf '\t')")
WIDTH=$(printf '%s\n' "$TABLE" | max_width)
while [ "$WIDTH" -gt "$TARGET" ] && { [ "$TITLE_W" -gt 12 ] || [ "$STATUS_W" -gt 16 ]; }; do
  if [ "$TITLE_W" -gt 12 ]; then TITLE_W=$((TITLE_W - 2)); else STATUS_W=$((STATUS_W - 2)); fi
  RENDER=$(render_json "$TITLE_W" "$STATUS_W")
  TABLE=$(printf '%s\n' "$RENDER" | jq -r '.table | join("\n")' | column -t -s "$(printf '\t')")
  WIDTH=$(printf '%s\n' "$TABLE" | max_width)
done
FOOTER=$(printf '%s\n' "$RENDER" | jq -r '.footer')

printf '%s\n\n%s\n' "$TABLE" "$FOOTER"
