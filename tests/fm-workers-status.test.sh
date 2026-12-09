#!/usr/bin/env bash
# workers-status: snapshot fields, compact rendering, remote rows, command wiring.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh"
STATUS="$ROOT/bin/fm-workers-status.sh"
EXT="$ROOT/.pi/extensions/fm-workers-status.ts"
TMP_ROOT=$(fm_test_tmproot fm-workers-status)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v column >/dev/null 2>&1 || { echo "skip: column not found"; exit 0; }

make_fakebin() {
  local fb
  fb=$(fm_fakebin "$1")
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-} ${2:-}" in
  'status --json')
    printf '%s\n' '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}'
    ;;
  'pane get')
    printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "${3:-}"
    ;;
  'pane read') printf 'all quiet\n> \n' ;;
  'pane process-info')
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_process_group_id":4194305,"foreground_processes":[{"pid":4194305,"name":"pi","argv0":"pi"}]}}}\n' "${4:-}" "$PPID"
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb/herdr"
  printf '%s\n' "$fb"
}

make_home() {
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects/alpha-worktree" "$home/config"
  printf '%s\n' "$home"
}

write_fixture() {
  local home=$1 now=${2:-1796816364}
  cat > "$home/data/backlog.md" <<EOF
## In flight
- [ ] local-live - Build the thing (repo: alpha) (kind: ship) (since 2026-12-09)
- [ ] local-paused - Wait on the user (repo: alpha) (kind: ship) (since 2026-12-09)
- [ ] remote-idle - Box work (repo: alpha) (kind: scout) (since 2026-12-09)

## Done
- [x] remote-done - Shipped it https://github.com/o/alpha/pull/12 (repo: alpha) (kind: ship) (merged 2026-12-09)
EOF
  fm_write_herdr_meta "$home/state/local-live.meta" "firstmate:w1:p-live" \
    "worktree=$home/projects/alpha-worktree" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=high" "spawn_gen=s$((now - 5400)).1.1" \
    "pr=https://github.com/o/alpha/pull/9"
  printf 'working [at=%s]: building the thing\n' "$now" > "$home/state/local-live.status"
  printf 'v1 gen=g1 seq=2 state=busy source=pi-ext event=agent-start ts=%s reset=0\n' "$now" > "$home/state/local-live.busy-state"
  fm_write_herdr_meta "$home/state/local-paused.meta" "firstmate:w1:p-paused" \
    "worktree=$home/projects/alpha-worktree" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=default" "spawn_gen=s$((now - 7200)).2.2"
  printf 'paused [at=%s]: waiting on the user\n' "$((now - 600))" > "$home/state/local-paused.status"
  printf 'v1 gen=g1 seq=2 state=idle source=pi-ext event=agent-settled ts=%s reset=0\n' "$now" > "$home/state/local-paused.busy-state"
  printf 'kind=scout\nharness=pi\nmodel=x/high\neffort=low\nspawn_gen=s%s.3.3\nmode=scout\nyolo=off\nproject=alpha\nworktree=/remote/wt\nremote_host=winbox\nremote_route=winbox\nremote_root=/remote/code\nremote_backend=herdr\nremote_target=fm-remote:p1\n' "$((now - 9000))" > "$home/state/remote-idle.meta"
  printf 'working [at=%s]: on the box\n' "$((now - 300))" > "$home/state/remote-idle.status"
  printf 'remote-idle\talive\tidle\tabc123\t-\t-\n' > "$home/state/.fleet-winbox"
  printf 'kind=ship\nharness=pi\nmodel=openai/gpt-5.2\neffort=high\nspawn_gen=s%s.4.4\nmode=ship\nyolo=off\nproject=alpha\nworktree=/remote/wt2\nremote_host=ServaRica\nremote_route=servsecond\nremote_root=/remote/code\nremote_backend=herdr\nremote_target=fm-remote:p2\npr=https://github.com/o/alpha/pull/12\n' "$((now - 12000))" > "$home/state/remote-done.meta"
  printf 'done [at=%s]: shipped\n' "$((now - 3600))" > "$home/state/remote-done.status"
}

test_snapshot_worker_fields() {
  local home fakebin out
  home=$(make_home fields)
  write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 "$SNAPSHOT" --json)
  printf '%s' "$out" | jq -e '
    .tasks[] | select(.id == "local-live")
    | .worker.model == "openai/gpt-5.2"
      and .worker.effort == "high"
      and .worker.spawned_at_epoch == 1796810964
      and .worker.runner == "local"
      and .worker.activity == "busy"
  ' >/dev/null || fail "local worker fields wrong: $out"
  printf '%s' "$out" | jq -e '
    .tasks[] | select(.id == "remote-idle")
    | .worker.runner == "winbox"
      and .worker.activity == "idle"
      and .worker.activity_source == "fleet-cache"
      and .remote.route == "winbox"
      and .remote_fleet.present == true
      and .remote_fleet.agent == "alive"
      and .remote_fleet.activity == "idle"
  ' >/dev/null || fail "remote worker fleet-cache fields wrong: $out"
  printf '%s' "$out" | jq -e '
    .tasks[] | select(.id == "remote-done")
    | .remote_fleet.present == false
      and .worker.activity == "unknown"
  ' >/dev/null || fail "uncached remote row must degrade to present:false: $out"
  pass "snapshot carries model, effort, spawn epoch, runner, and fleet-cache rows"
}

test_rendering() {
  local home fakebin out order
  home=$(make_home render)
  write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  assert_contains "$out" "local-live" "rendering lists the local worker"
  assert_contains "$out" "remote-idle" "rendering lists the remote worker"
  assert_contains "$out" "winbox" "remote row names its runner"
  assert_contains "$out" "Mac" "local row names the local runner"
  assert_contains "$out" "gpt-5.2/high" "model and effort render together"
  assert_contains "$out" "#9" "PR link renders as a short ref"
  assert_contains "$out" "1 live · 2 idle · 1 finished · 3 of 8" "total counts each live state once against the limit"
  order=$(printf '%s\n' "$out" | grep -o '^local-live\|^remote-idle\|^local-paused\|^remote-done' | tr '\n' ' ')
  [ "$order" = "local-live remote-idle local-paused remote-done " ] \
    || fail "newest activity first, live before finished, got: $order in: $out"
  printf '%s\n' "$out" | grep -q 'remote-idle.*idle' \
    || fail "remote idle worker reads idle, not live: $out"
  printf '%s\n' "$out" | grep -q 'local-live.*live' \
    || fail "busy local worker reads live: $out"
  printf '%s\n' "$out" | grep -q 'remote-done.*awaiting PR merge' \
    || fail "done worker with a PR reads awaiting PR merge: $out"
  pass "workers-status renders one row per worker, live first, with a total"
}

test_footer_does_not_widen_task_column() {
  local home fakebin out title_col
  home=$(make_home narrow-task)
  write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  title_col=$(printf '%s\n' "$out" | sed -n '1p' | awk '{ print index($0, "TITLE") }')
  [ "$title_col" -gt 0 ] && [ "$title_col" -lt 20 ] \
    || fail "footer widens the task column: TITLE starts at column $title_col: $out"
  pass "footer stays out of the column layout"
}

test_title_shows_name_not_remote_path() {
  local home fakebin out line
  home=$(make_home path-title)
  fm_write_herdr_meta "$home/state/path-task.meta" "firstmate:w1:p-path" \
    "worktree=/remote/wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=/remote/code/beta" "yolo=off" "model=openai/gpt-5.2" "effort=high" \
    "spawn_gen=s1796812764.1.1" \
    "remote_host=winbox" "remote_route=winbox" "remote_root=/remote/code" \
    "remote_backend=herdr" "remote_target=fm-remote:p1"
  printf 'working [at=1796816364]: building\n' > "$home/state/path-task.status"
  printf 'path-task\talive\tbusy\tabc\t-\t-\n' > "$home/state/.fleet-winbox"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  line=$(printf '%s\n' "$out" | grep '^path-task' || true)
  assert_contains "$line" "beta" "title falls back to the project name"
  assert_not_contains "$out" "/remote/code" "title shows a remote folder path"
  pass "title shows the project name, never a path"
}

test_pr_shows_short_ref() {
  local home fakebin out same cross
  home=$(make_home short-pr)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] same-repo - Same repo work (repo: alpha) (kind: ship) (since 2026-12-09)
- [ ] cross-repo - Cross repo work (repo: alpha) (kind: ship) (since 2026-12-09)
EOF
  fm_write_herdr_meta "$home/state/same-repo.meta" "firstmate:w1:p-same" \
    "worktree=$home/projects/alpha-wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=default" \
    "spawn_gen=s1796812764.1.1" "pr=https://github.com/o/alpha/pull/9"
  printf 'working: building\n' > "$home/state/same-repo.status"
  fm_write_herdr_meta "$home/state/cross-repo.meta" "firstmate:w1:p-cross" \
    "worktree=$home/projects/alpha-wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=default" \
    "spawn_gen=s1796812764.2.2" "pr=https://github.com/o/beta/pull/12"
  printf 'working: building\n' > "$home/state/cross-repo.status"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  same=$(printf '%s\n' "$out" | grep '^same-repo' || true)
  cross=$(printf '%s\n' "$out" | grep '^cross-repo' || true)
  assert_contains "$same" "#9" "same-repo PR shortens to its number"
  assert_contains "$cross" "beta#12" "foreign-repo PR names its repo"
  assert_not_contains "$out" "https://" "PR column shows the full URL"
  pass "PR shows a short ref, naming the repo only when foreign"
}

test_status_shortens_pr_urls() {
  local home fakebin out line
  home=$(make_home short-status)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] note-task - Note work (repo: alpha) (kind: ship) (since 2026-12-09)
EOF
  fm_write_herdr_meta "$home/state/note-task.meta" "firstmate:w1:p-note" \
    "worktree=$home/projects/alpha-wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=default" \
    "spawn_gen=s1796812764.1.1" "pr=https://github.com/o/alpha/pull/9"
  printf 'paused: PR https://github.com/o/alpha/pull/9 needs a look\n' > "$home/state/note-task.status"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  line=$(printf '%s\n' "$out" | grep '^note-task' || true)
  assert_contains "$line" "paused" "status keeps its verb"
  assert_contains "$line" "#9" "status shortens the PR url already in PR"
  assert_not_contains "$out" "https://" "status repeats a url already in PR"
  pass "status keeps the verb and shortens urls like PR does"
}

test_model_drops_provider_and_role_suffix() {
  local home fakebin out line
  home=$(make_home short-model)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] model-task - Model work (repo: alpha) (kind: ship) (since 2026-12-09)
EOF
  fm_write_herdr_meta "$home/state/model-task.meta" "firstmate:w1:p-model" \
    "worktree=$home/projects/alpha-wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=opencode/muse-spark-1.3-contributor" "effort=high" \
    "spawn_gen=s1796812764.1.1"
  printf 'working: building\n' > "$home/state/model-task.status"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  line=$(printf '%s\n' "$out" | grep '^model-task' || true)
  assert_contains "$line" "muse-spark-1.3/high" "model fits without provider or role suffix"
  assert_not_contains "$line" "contributor" "model keeps the contributor suffix"
  pass "model drops the provider and the contributor suffix"
}

test_runner_shows_machine_name() {
  local home fakebin out line
  home=$(make_home machine-runner)
  fm_write_herdr_meta "$home/state/box-task.meta" "firstmate:w1:p-box" \
    "worktree=/remote/wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=beta" "yolo=off" "model=openai/gpt-5.2" "effort=default" \
    "spawn_gen=s1796812764.1.1" \
    "remote_host=ServaRica-fmwork" "remote_route=servsecond" "remote_root=/remote/code" \
    "remote_backend=herdr" "remote_target=fm-remote:p1"
  printf 'working [at=1796816364]: building\n' > "$home/state/box-task.status"
  printf 'box-task\talive\tbusy\tabc\t-\t-\n' > "$home/state/.fleet-servsecond"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  line=$(printf '%s\n' "$out" | grep '^box-task' || true)
  assert_contains "$line" "servarica" "runner names the machine"
  assert_not_contains "$line" "ServaRica-fmwork" "runner shows the ssh account alias"
  pass "runner shows the machine name, not the ssh account alias"
}

test_footer_counts_live_buckets() {
  local home fakebin out footer
  home=$(make_home live-buckets)
  write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  footer=$(printf '%s\n' "$out" | tail -1)
  [ "$footer" = "1 live · 2 idle · 1 finished · 3 of 8" ] \
    || fail "live count includes down workers: got '$footer' in: $out"
  pass "footer counts each live state once"
}

test_narrow_terminal_keeps_one_line_rows() {
  local home fakebin out bad line
  home=$(make_home narrow-term)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] narrow-task - A deliberately overlong backlog title that must shrink on narrow terminals (repo: alpha) (kind: ship) (since 2026-12-09)
EOF
  fm_write_herdr_meta "$home/state/narrow-task.meta" "firstmate:w1:p-narrow" \
    "worktree=$home/projects/alpha-wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=default" \
    "spawn_gen=s1796812764.1.1"
  printf 'working: a deliberately overlong status note that must shrink on narrow terminals instead of wrapping\n' > "$home/state/narrow-task.status"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac COLUMNS=100 "$STATUS")
  bad=$(printf '%s\n' "$out" | LC_ALL=C awk '{ if (length($0) > 100) print }' | wc -l)
  [ "$bad" = 0 ] || fail "row wraps past the terminal width: $out"
  line=$(printf '%s\n' "$out" | grep '^narrow-task' || true)
  [ -n "$line" ] || fail "narrowing dropped the worker row: $out"
  pass "narrow terminals shrink title and status, never the row"
}

test_age_shows_worker_run_time() {
  local home fakebin out relaunched normal
  home=$(make_home relaunch-age)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] relaunched-task - Relaunched work (repo: alpha) (kind: ship) (since 2026-12-09)
- [ ] normal-task - Fresh work (repo: alpha) (kind: ship) (since 2026-12-09)
EOF
  fm_write_herdr_meta "$home/state/relaunched-task.meta" "firstmate:w1:p-relaunch" \
    "worktree=$home/projects/alpha-wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=default" \
    "first_spawn_gen=s1796807304.1.1" "spawn_gen=s1796815104.1.2"
  printf 'working: building\n' > "$home/state/relaunched-task.status"
  fm_write_herdr_meta "$home/state/normal-task.meta" "firstmate:w1:p-normal" \
    "worktree=$home/projects/alpha-wt" "harness=pi" "kind=ship" "mode=ship" \
    "project=alpha" "yolo=off" "model=openai/gpt-5.2" "effort=default" \
    "spawn_gen=s1796812764.2.1"
  printf 'working: building\n' > "$home/state/normal-task.status"
  fakebin=$(make_fakebin "$home")
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1796816364 FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  relaunched=$(printf '%s\n' "$out" | grep '^relaunched-task' || true)
  normal=$(printf '%s\n' "$out" | grep '^normal-task' || true)
  assert_contains "$relaunched" "21m" "age shows the relaunched worker run time"
  assert_not_contains "$relaunched" "2h31m" "age shows no task age"
  assert_not_contains "$relaunched" "↻" "age shows no relaunch mark"
  assert_contains "$normal" "1h0m" "age shows the worker run time"
  assert_not_contains "$normal" "↻" "age shows no relaunch mark without a relaunch"
  pass "age shows the worker run time"
}

test_empty_fleet() {
  local home out
  home=$(make_home empty)
  out=$(FM_HOME="$home" FM_WORKERS_STATUS_LOCAL_RUNNER=Mac "$STATUS")
  assert_contains "$out" "No workers." "empty fleet says no workers"
  assert_contains "$out" "0 of 8" "empty total still names the limit"
  pass "empty fleet renders the zero total"
}

test_command_wiring() {
  command -v bun >/dev/null 2>&1 || { echo "skip: bun not found for command wiring test"; return 0; }
  local home fakebin proj driver
  home=$(make_home cmdfix)
  write_fixture "$home"
  fakebin=$(make_fakebin "$home")
  proj=$TMP_ROOT/cmdproj
  mkdir -p "$proj/.pi/extensions" "$proj/node_modules/@earendil-works"
  cp "$EXT" "$proj/.pi/extensions/fm-workers-status.ts"
  pi_cli=$(readlink -f "$(command -v pi)" 2>/dev/null || true)
  pi_pkg=$(cd "$(dirname "$pi_cli")/../.." 2>/dev/null && pwd -P || true)
  [ -f "$pi_pkg/package.json" ] || { echo "skip: installed pi-coding-agent package not found"; return 0; }
  [ -d "$pi_pkg/node_modules/@earendil-works/pi-tui" ] || { echo "skip: bundled pi-tui not found"; return 0; }
  ln -sfn "$pi_pkg" "$proj/node_modules/@earendil-works/pi-coding-agent"
  ln -sfn "$pi_pkg/node_modules/@earendil-works/pi-tui" "$proj/node_modules/@earendil-works/pi-tui"
  ln -sfn "$ROOT/bin" "$proj/bin"
  driver=$TMP_ROOT/cmd-driver.ts
  cat > "$driver" <<'TS'
const ext = (await import(process.env.CMD_EXT!)).default as (pi: unknown) => void;
const sent: Array<{ customType: string; content: unknown; display: boolean }> = [];
const seen: string[] = [];
const pi = {
  registerMessageRenderer(_t: string, _r: unknown) {},
  registerCommand(name: string, opts: { handler: (a: string, c: unknown) => Promise<void> }) {
    seen.push(name);
    (pi as Record<string, unknown>).handler = opts.handler;
  },
  sendMessage(m: { customType: string; content: unknown; display: boolean }) { sent.push(m); },
};
(ext as (pi: unknown) => void)(pi);
if (!seen.includes("workers-status")) { console.error("command not registered"); process.exit(1); }
await (pi as unknown as { handler: (a: string, c: unknown) => Promise<void> }).handler("", {});
const body = String(sent[0]?.content ?? "");
for (const id of ["local-live", "remote-idle", "remote-done", "of 8"]) {
  if (!body.includes(id)) { console.error(`missing ${id} in: ${body}`); process.exit(1); }
}
console.log("command wired");
TS
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_WORKERS_STATUS_LOCAL_RUNNER=Mac \
    CMD_EXT="$proj/.pi/extensions/fm-workers-status.ts" bun "$driver" >/dev/null \
    || fail "workers-status command did not render the fixture fleet"
  pass "workers-status command renders the fixture fleet"
}

fm_test_run test_snapshot_worker_fields test_rendering test_footer_does_not_widen_task_column test_title_shows_name_not_remote_path test_pr_shows_short_ref test_status_shortens_pr_urls test_model_drops_provider_and_role_suffix test_runner_shows_machine_name test_footer_counts_live_buckets test_narrow_terminal_keeps_one_line_rows test_age_shows_worker_run_time test_empty_fleet test_command_wiring
