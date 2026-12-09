#!/usr/bin/env bash
# Behavior tests for bin/fm-tasks-axi.sh home addressing and bootstrap's
# shadow-backlog check, over the split layout where the operational home lives
# outside the code root that carries the tracked .tasks.toml.
#
# The fork these guard against: .tasks.toml names data/backlog.md relative to
# the caller's working directory, and tasks-axi writes by renaming a temp file
# over its target, so a bare tasks-axi run from the code root turns a code-root
# symlink into the home's backlog into a private regular copy. The suite proves
# that every write through bin/fm-tasks-axi.sh lands in $FM_HOME/data from the
# code root (including archiving and relative --body-file arguments),
# that the command refuses addressing it cannot keep correct, and that bootstrap
# reports any code-root copy that is not this home's own file while staying
# silent for a link into the home, an absent copy, and the single-home layout.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRAPPER="$ROOT/bin/fm-tasks-axi.sh"
BOOTSTRAP="$ROOT/bin/fm-bootstrap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tasks-axi)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# The developer shell may pin any of these; each case states its own layout.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE \
  FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

empty_backlog() {  # <path>
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1"
}

# A code root carrying the tracked .tasks.toml and an operational home beside
# it, with the code-root backlog linked into the home the way an operator
# would try to keep the two in sync.
make_split() {  # <name>; prints the case directory
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/code/data" "$dir/home/data" "$dir/home/state" "$dir/home/config"
  fm_test_tasks_toml "$dir/code/.tasks.toml"
  empty_backlog "$dir/home/data/backlog.md"
  ln -s "$dir/home/data/backlog.md" "$dir/code/data/backlog.md"
  printf '%s\n' "$dir"
}

# Run the wrapper from the code root, as firstmate does.
wrapper_from_code() {  # <case-dir> <tasks-axi args...>
  local dir=$1
  shift
  (cd "$dir/code" && FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/code" "$WRAPPER" "$@")
}

# Only the shadow-backlog lines matter here; the rest of a detect-only local
# bootstrap pass reports this host's toolchain, which is not under test, so it
# runs on the bare base PATH where every tool probe is a fast miss.
bootstrap_backlog_lines() {  # <code-root> [<home>]
  local code=$1 home=${2:-}
  if [ -n "$home" ]; then
    PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  else
    PATH="$BASE_PATH" FM_ROOT_OVERRIDE="$code" FM_BOOTSTRAP_DETECT_ONLY=1 \
      FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP" 2>&1 | grep '^BACKLOG_RECONCILE: code-root' || true
  fi
}

test_guard_reports_regular_code_root_backlog() {
  local dir out
  dir=$(make_split guard-regular)
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "a code-root link into this home must stay silent"

  rm "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_equals "" "$out" "an absent code-root backlog must stay silent"

  printf '## In flight\n\n## Queued\n\n- [ ] stray: written from the code root\n\n## Done\n' \
    > "$dir/code/data/backlog.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "BACKLOG_RECONCILE: code-root $dir/code/data/backlog.md is not this home's $dir/home/data/backlog.md" \
    "a regular code-root backlog beside a separate home was not reported"
  assert_not_contains "$out" "done-archive.md" "an absent code-root archive was reported"
  pass "bootstrap reports a regular code-root backlog and stays silent for a link into the home or no copy"
}

test_guard_reports_foreign_link_and_archive() {
  local dir out
  dir=$(make_split guard-foreign)
  empty_backlog "$dir/elsewhere.md"
  rm "$dir/code/data/backlog.md"
  ln -s "$dir/elsewhere.md" "$dir/code/data/backlog.md"
  printf '## Done\n' > "$dir/code/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
    "a code-root backlog linked outside this home was not reported"
  assert_contains "$out" "code-root $dir/code/data/done-archive.md is not this home's $dir/home/data/done-archive.md" \
    "a regular code-root archive beside a separate home was not reported"
  pass "bootstrap reports a code-root backlog linked elsewhere and a forked archive"
}

test_guard_silent_for_single_home() {
  local dir out
  dir="$TMP_ROOT/single-guard"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  printf '## Done\n' > "$dir/data/done-archive.md"
  out=$(bootstrap_backlog_lines "$dir")
  assert_equals "" "$out" "the single-home layout's own backlog was reported as a fork"
  out=$(bootstrap_backlog_lines "$dir" "$dir")
  assert_equals "" "$out" "FM_HOME naming the code root was reported as a fork"
  pass "bootstrap stays silent when the code root is the home"
}

# The end-to-end fork: a bare tasks-axi write from the code root. Whatever the
# installed tasks-axi does to the link, bootstrap must agree with the result:
# a replaced link is reported, a written-through link is not.
test_bare_tasks_axi_fork_is_detected() {
  local dir out
  dir=$(make_split bare-fork)
  (cd "$dir/code" && tasks-axi add bare-1 "written from the code root" >/dev/null 2>&1) \
    || fail "bare tasks-axi add failed in the code root"
  out=$(bootstrap_backlog_lines "$dir/code" "$dir/home")
  if [ -L "$dir/code/data/backlog.md" ]; then
    assert_grep "bare-1" "$dir/home/data/backlog.md" "a written-through link lost the row"
    assert_equals "" "$out" "a written-through link was reported as a fork"
    pass "bare tasks-axi wrote through the code-root link and bootstrap stayed silent"
  else
    assert_no_grep "bare-1" "$dir/home/data/backlog.md" "the replaced link still reached the home"
    assert_contains "$out" "code-root $dir/code/data/backlog.md is not this home's" \
      "bootstrap missed the fork a bare tasks-axi write left behind"
    pass "bare tasks-axi replaced the code-root link and bootstrap reported the fork"
  fi
}

test_wrapper_writes_through_to_home() {
  local dir i
  dir=$(make_split wrapper-home)
  for i in 1 2; do
    wrapper_from_code "$dir" add "ship-$i" "ship $i" >/dev/null || fail "add ship-$i failed"
    wrapper_from_code "$dir" start "ship-$i" >/dev/null || fail "start ship-$i failed"
    wrapper_from_code "$dir" "done" "ship-$i" >/dev/null || fail "done ship-$i failed"
  done
  wrapper_from_code "$dir" add call-1 "captain call" >/dev/null || fail "add call-1 failed"
  wrapper_from_code "$dir" hold call-1 --reason "awaiting the captain" --kind captain >/dev/null \
    || fail "hold call-1 failed"
  printf 'RELATIVE-BODY-MARKER\n' > "$dir/code/body.md"
  wrapper_from_code "$dir" update call-1 --body-file body.md >/dev/null \
    || fail "update with a caller-relative --body-file failed"
  wrapper_from_code "$dir" prune --keep 1 >/dev/null || fail "prune failed"

  [ -L "$dir/code/data/backlog.md" ] || fail "a wrapper write replaced the code-root link"
  [ "$dir/code/data/backlog.md" -ef "$dir/home/data/backlog.md" ] \
    || fail "the code-root link no longer names the home's backlog"
  assert_grep "call-1" "$dir/home/data/backlog.md" "the held row did not land in the home"
  assert_grep "RELATIVE-BODY-MARKER" "$dir/home/data/backlog.md" \
    "a caller-relative --body-file was not read from the caller's directory"
  assert_present "$dir/home/data/done-archive.md" "archiving did not reach the home"
  assert_grep "ship-1" "$dir/home/data/done-archive.md" "the oldest closed row was not archived in the home"
  assert_absent "$dir/code/data/done-archive.md" "archiving wrote a code-root archive"
  assert_equals "" "$(bootstrap_backlog_lines "$dir/code" "$dir/home")" \
    "bootstrap reported a fork after only wrapper writes"
  pass "fm-tasks-axi.sh writes, holds, archives, and reads relative body files through to the home from the code root"
}

test_wrapper_overrides_ambient_file() {
  local dir
  dir=$(make_split wrapper-ambient)
  empty_backlog "$dir/decoy.md"
  (cd "$dir/code" && TASKS_AXI_FILE="$dir/decoy.md" FM_HOME="$dir/home" "$WRAPPER" add amb-1 "ambient" >/dev/null) \
    || fail "add under an ambient TASKS_AXI_FILE failed"
  assert_grep "amb-1" "$dir/home/data/backlog.md" "an ambient TASKS_AXI_FILE diverted the write from the home"
  assert_no_grep "amb-1" "$dir/decoy.md" "an ambient TASKS_AXI_FILE received the write"
  wrapper_from_code "$dir" >/dev/null || fail "the no-command dashboard failed"
  pass "fm-tasks-axi.sh pins the home's backlog over an ambient TASKS_AXI_FILE and serves the dashboard"
}

test_wrapper_refusals() {
  local dir out rc before
  dir=$(make_split wrapper-refuse)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add r-1 "explicit" --file "$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file"
  assert_contains "$out" "drop --file" "--file refusal did not explain itself"
  out=$(wrapper_from_code "$dir" list --file="$dir/home/data/backlog.md" 2>&1)
  rc=$?
  expect_code 2 "$rc" "--file="

  mv "$dir/home/data/backlog.md" "$dir/home/real-backlog.md"
  ln -s "$dir/home/real-backlog.md" "$dir/home/data/backlog.md"
  out=$(wrapper_from_code "$dir" add r-2 "through a link" 2>&1)
  rc=$?
  expect_code 2 "$rc" "symlinked home backlog"
  assert_contains "$out" "is a symlink" "the symlinked home backlog refusal did not name the link"
  [ -L "$dir/home/data/backlog.md" ] || fail "a refused call still replaced the home link"
  assert_equals "$before" "$(cat "$dir/home/real-backlog.md")" "a refused call changed the backlog"

  out=$(cd "$dir/code" && FM_HOME="$dir/missing-home" "$WRAPPER" list 2>&1)
  rc=$?
  expect_code 2 "$rc" "missing data directory"
  pass "fm-tasks-axi.sh refuses caller --file, a symlinked home backlog, and an unresolvable home"
}

# Dispatch alone moves a row to In flight, because only bin/fm-spawn.sh
# creates the task record, status file, and inbox that go with it; a row
# hand-placed there through `add --start` would count as live work nobody runs.
test_wrapper_refuses_add_start() {
  local dir out rc before
  dir=$(make_split wrapper-add-start)
  before=$(cat "$dir/home/data/backlog.md")
  out=$(wrapper_from_code "$dir" add hs-1 "hand-started" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "add --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the add --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused add --start still wrote a row"
  out=$(wrapper_from_code "$dir" create hs-c "hand-started via alias" --start 2>&1)
  rc=$?
  expect_code 2 "$rc" "create --start"
  assert_contains "$out" "bin/fm-spawn.sh" "the create --start refusal did not name the dispatch path"
  assert_equals "$before" "$(cat "$dir/home/data/backlog.md")" "a refused create --start still wrote a row"
  wrapper_from_code "$dir" add hs-1 "queued" >/dev/null || fail "plain add was refused"
  assert_grep "hs-1" "$dir/home/data/backlog.md" "plain add did not write its row"
  wrapper_from_code "$dir" start hs-1 >/dev/null || fail "start <id> was refused"
  pass "fm-tasks-axi.sh refuses add --start while plain add and start <id> pass through"
}

test_wrapper_done_refuses_an_in_flight_task_whose_record_is_live() {
  local dir out rc
  dir=$(make_split done-live-record)
  wrapper_from_code "$dir" add lr-1 "in flight" >/dev/null || fail "add was refused"
  wrapper_from_code "$dir" start lr-1 >/dev/null || fail "start was refused"
  printf 'kind=ship\nmode=direct-PR\npr=https://github.com/example/repo/pull/7\n' > "$dir/home/state/lr-1.meta"
  for verb in "done" close; do
    out=$(wrapper_from_code "$dir" "$verb" lr-1 --pr https://github.com/example/repo/pull/7 2>&1)
    rc=$?
    expect_code 2 "$rc" "$verb on an in-flight task with a live record"
    assert_contains "$out" "bin/fm-teardown.sh" "the $verb refusal did not name the close path"
    assert_contains "$(wrapper_from_code "$dir" show lr-1)" "state: in_flight" "a refused $verb still moved the row"
  done
  rm "$dir/home/state/lr-1.meta"
  wrapper_from_code "$dir" "done" lr-1 >/dev/null || fail "done was refused after the task record was removed"
  assert_contains "$(wrapper_from_code "$dir" show lr-1)" "state: done" "done did not close the row once the record was gone"
  pass "fm-tasks-axi.sh done refuses a task whose record is live and closes it once the record is gone"
}

test_wrapper_single_home() {
  local dir
  dir="$TMP_ROOT/single-wrapper"
  mkdir -p "$dir/data"
  fm_test_tasks_toml "$dir/.tasks.toml"
  empty_backlog "$dir/data/backlog.md"
  (cd "$dir" && FM_ROOT_OVERRIDE="$dir" "$WRAPPER" add solo-1 "single home" >/dev/null) \
    || fail "add in the single-home layout failed"
  assert_grep "solo-1" "$dir/data/backlog.md" "the single-home layout lost its own backlog write"
  pass "fm-tasks-axi.sh keeps the single-home layout addressing its own code-root backlog"
}

# The captain's tier pick for this home's projects.
write_captain_tiers() {  # <config-dir>
  printf '%s\n' '# fleet speed tiers' 'website P0' 'ru-compliance P1' 'checks P1' \
    'tui-dash P2' 'orc P2' 'skills P2' 'dotfiles P2' 'firstmate P2' \
    'no-mistakes P2' 'pi-claude-bridge P2' 'home-vpn P2' \
    'career P3' 'learning P3' 'socials P3' 'decisions P3' 'clauth P3' \
    > "$1/project-tiers"
}

ready_ids() {  # reads tasks-axi ready output on stdin
  awk '/^ready\[/ { rows = 1; next } rows && /^[[:space:]]/ { sub(/^[[:space:]]+/, ""); sub(/,.*/, ""); print; next } { rows = 0 }' \
    | paste -sd' ' -
}

test_wrapper_ready_orders_by_project_tier() {
  local dir out status
  dir=$(make_split ready-tiers)
  wrapper_from_code "$dir" add career-1 "career" --repo career --priority 2 >/dev/null
  wrapper_from_code "$dir" add mystery-1 "untiered" --repo mystery --priority 2 >/dev/null
  wrapper_from_code "$dir" add tui-dash-1 "first tui" --repo tui-dash --priority 2 >/dev/null
  wrapper_from_code "$dir" add checks-1 "checks" --repo checks --priority 2 >/dev/null
  wrapper_from_code "$dir" add website-1 "website" --repo website --priority 2 >/dev/null
  wrapper_from_code "$dir" add tui-dash-2 "second tui" --repo tui-dash --priority 2 >/dev/null
  wrapper_from_code "$dir" add ru-compliance-1 "ru" --repo ru-compliance --priority 2 >/dev/null
  wrapper_from_code "$dir" add none-1 "no project" --priority 2 >/dev/null
  wrapper_from_code "$dir" add website-2 "project tier alone" --repo website >/dev/null

  out=$(wrapper_from_code "$dir" ready | ready_ids)
  assert_equals "career-1 mystery-1 tui-dash-1 checks-1 website-1 tui-dash-2 ru-compliance-1 none-1" "$out" \
    "with no tier file ready must keep tasks-axi's own order"

  write_captain_tiers "$dir/home/config"
  out=$(wrapper_from_code "$dir" ready | ready_ids)
  assert_equals "website-1 checks-1 ru-compliance-1 tui-dash-1 tui-dash-2 career-1 mystery-1 none-1" "$out" \
    "ready did not list P0, P1, P2, P3, then untiered work, in tasks-axi order within a tier"

  printf 'website P0\nskills p2\n' > "$dir/home/config/project-tiers"
  status=0
  out=$(wrapper_from_code "$dir" ready 2>&1) || status=$?
  expect_code 2 "$status" "ready ran over a malformed tier file"
  assert_contains "$out" "project tiers not applied: $dir/home/config/project-tiers line 2 is not '<project-name> P0|P1|P2|P3'" \
    "the malformed tier line was not named"
  assert_contains "$out" "fm-tasks-axi: fix or remove $dir/home/config/project-tiers to list ready work" \
    "the refusal did not say how to recover"
  assert_not_contains "$out" "website-1" "ready listed work in an order the tier file did not give"

  printf 'website P0\nwebsite P1\n' > "$dir/home/config/project-tiers"
  out=$(wrapper_from_code "$dir" ready 2>&1) || true
  assert_contains "$out" "line 2 names website a second time" "a project tiered twice was not refused"
  pass "fm-tasks-axi.sh ready lists higher project tiers first and refuses a malformed tier file"
}

# One ready item at each of priorities 0, 1, 2, and 4, queued in that order.
queue_one_per_priority() {  # <wrapper command...>
  "$@" add demo-1 "Priority zero" --repo demo --priority 0 >/dev/null || fail "could not queue priority zero"
  "$@" add demo-2 "Priority one" --repo demo --priority 1 >/dev/null || fail "could not queue priority one"
  "$@" add demo-3 "Priority two" --repo demo --priority 2 >/dev/null || fail "could not queue priority two"
  "$@" add demo-4 "Priority four" --repo demo --priority 4 >/dev/null || fail "could not queue priority four"
}

auto_dispatch_threshold_steps() {  # <config-dir> <wrapper command...>
  local config=$1 out status
  shift
  queue_one_per_priority "$@"
  out=$("$@" ready --auto-dispatch) || fail "$out"
  assert_equals "demo-1 demo-2" "$(printf '%s\n' "$out" | ready_ids)" \
    "automatic dispatch offered p2 or lower work with no threshold file"
  assert_contains "$out" 'ready[2]{' "the filtered table kept the unfiltered row count"
  assert_contains "$out" 'count: 2' "the filtered listing kept the unfiltered count"
  out=$("$@" ready) || fail "$out"
  assert_equals "demo-1 demo-2 demo-3 demo-4" "$(printf '%s\n' "$out" | ready_ids)" \
    "plain ready hid prioritized work below the automatic dispatch threshold"

  printf '%s\n' p0 > "$config/auto-dispatch-priority"
  out=$("$@" ready --auto-dispatch) || fail "$out"
  assert_equals "demo-1" "$(printf '%s\n' "$out" | ready_ids)" "a p0 threshold still offered p1 work"
  printf '%s\n' '# weekend backlog' 'P2' > "$config/auto-dispatch-priority"
  out=$("$@" ready --auto-dispatch) || fail "$out"
  assert_equals "demo-1 demo-2 demo-3" "$(printf '%s\n' "$out" | ready_ids)" \
    "a P2 threshold after a comment line did not offer p2 work or offered p4 work"

  printf '%s\n' p5 > "$config/auto-dispatch-priority"
  status=0
  out=$("$@" ready --auto-dispatch 2>&1) || status=$?
  expect_code 2 "$status" "ready --auto-dispatch guessed a threshold from p5"
  assert_contains "$out" "$config/auto-dispatch-priority must hold one of p0, p1, p2, p3, or p4" \
    "the bad threshold file was not named"
  assert_contains "$out" "fm-tasks-axi: fix or remove $config/auto-dispatch-priority to list work for automatic dispatch" \
    "the refusal did not say how to recover"
  assert_not_contains "$out" "demo-1" "ready --auto-dispatch listed work under a threshold it could not read"
}

test_auto_dispatch_never_offers_p2_by_default_on_backlog_md() {
  local home="$TMP_ROOT/backlog-md-auto-dispatch"
  make_backlog_md_home "$home"
  auto_dispatch_threshold_steps "$home/config" env FM_HOME="$home" bash "$WRAPPER"
  pass "Backlog.md ready --auto-dispatch lists only work at or above this home's threshold, p1 by default"
}

test_auto_dispatch_never_offers_p2_by_default_on_tasks_axi() {
  local dir
  dir=$(make_split auto-dispatch)
  auto_dispatch_threshold_steps "$dir/home/config" wrapper_from_code "$dir"
  pass "tasks-axi ready --auto-dispatch lists only work at or above this home's threshold, p1 by default"
}

make_backlog_md_home() {
  mkdir -p "$1/data/backlog/tasks" "$1/config" "$1/state"
  printf '%s\n' 'filesystem_only: true' 'statuses: [Queued, Waiting, In Flight, Done]' 'task_prefix: task' > "$1/data/backlog/config.yml"
  printf '%s\n' backlog-md > "$1/config/backlog-backend"
}

test_finished_scan_does_not_reload_the_board_for_each_captain_call() {
  local home="$TMP_ROOT/finished-scan" id out reads
  make_backlog_md_home "$home"
  for id in 'done' held; do
    mkdir -p "$home/data/$id"
    printf 'report\n' > "$home/data/$id/report.md"
    printf 'kind=scout\ndecisions_reviewed=1\ndecision_keys=call-%s\n' "$id" > "$home/state/$id.meta"
  done
  write_backlog_md_ticket "$home/data/backlog/tasks/task-call-done.md" call-done Done
  printf '%s\n' '<!-- SECTION:DESCRIPTION:BEGIN -->' 'Resolution recorded by fm-captain-hold.' \
    'Captain decision: proceed' 'Captain hold origin: done' '<!-- SECTION:DESCRIPTION:END -->' \
    >> "$home/data/backlog/tasks/task-call-done.md"
  printf '%s\n' '---' 'id: call-held' 'title: Open call' 'status: Waiting' \
    'labels: ["waiting-on:captain"]' '---' > "$home/data/backlog/tasks/task-call-held.md"
  install_ticket_read_counter "$home"
  : > "$home/reads"
  out=$(FM_HOME="$home" NODE_OPTIONS="--require=\"$home/count.cjs\"" \
    COUNT_TICKET="$home/data/backlog/tasks/task-call-done.md" COUNT_LOG="$home/reads" \
    "$ROOT/bin/fm-finished-cleanup.sh" list) || fail "finished workspace scan failed"
  assert_equals 'finished workspace open: done' "$out" "the scan must list only the answered call's scout"
  reads=$(awk 'END {print NR}' "$home/reads")
  assert_equals 1 "$reads" "one finished workspace scan should read the ticket once"
  pass "finished workspace scan reads the board once across answered and open calls"
}

install_ticket_read_counter() {
  cat > "$1/count.cjs" <<'JS'
const fs = require('node:fs');
const read = fs.readFileSync;
fs.readFileSync = function(file, ...args) {
  if (file === process.env.COUNT_TICKET) fs.appendFileSync(process.env.COUNT_LOG, 'read\n');
  return read.call(this, file, ...args);
};
JS
}

test_bootstrap_does_not_reread_the_archive_for_healthy_workers() {
  local home="$TMP_ROOT/bootstrap-reads" id out ticket
  make_backlog_md_home "$home"
  mkdir -p "$home/data/backlog/archive/tasks"
  ticket="$home/data/backlog/archive/tasks/task-old.md"
  write_backlog_md_ticket "$ticket" old Done
  for id in first second; do
    write_backlog_md_ticket "$home/data/backlog/tasks/task-$id.md" "$id" "In Flight"
    printf 'kind=ship\n' > "$home/state/$id.meta"
  done
  install_ticket_read_counter "$home"
  : > "$home/reads"
  out=$(FM_HOME="$home" FM_BOOTSTRAP_NETWORK=skip NODE_OPTIONS="--require=\"$home/count.cjs\"" \
    COUNT_TICKET="$ticket" COUNT_LOG="$home/reads" "$BOOTSTRAP") || fail "$out"
  assert_not_contains "$out" 'BACKLOG_RECONCILE:' "healthy workers need no repair"
  assert_equals 1 "$(awk 'END {print NR}' "$home/reads")" "one board scan should cover both workers"
  write_backlog_md_ticket "$home/data/backlog/tasks/task-first.md" first Queued
  out=$(FM_HOME="$home" FM_BOOTSTRAP_NETWORK=skip "$BOOTSTRAP") || fail "$out"
  assert_contains "$out" 'marked first in flight' "bootstrap missed a queued worker"
  assert_contains "$(FM_HOME="$home" "$WRAPPER" show first)" 'state: in_flight' "repair did not reach the board"
  pass "bootstrap reads a healthy board once and repairs a queued worker"
}

test_board_reads_do_not_exclude_readers_or_share_a_writer_lock() {
  local home="$TMP_ROOT/read-locks" op
  make_backlog_md_home "$home"
  write_backlog_md_ticket "$home/data/backlog/tasks/task-one.md" one Queued
  cat > "$home/probe.cjs" <<'JS'
const { spawnSync } = require('node:child_process');
if (process.argv[1].endsWith('/cli.cjs')) {
  const probe = spawnSync('python3', ['-c', [
    'import fcntl,sys',
    'with open(sys.argv[1], "r") as f:',
    ' try: fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)',
    ' except BlockingIOError: sys.exit(3)',
  ].join('\n'), process.argv[2] + '/.fm-backlog-md.lock']);
  if (probe.status !== Number(process.env.EXPECT_PROBE)) process.exit(10);
}
JS
  for op in show view list ready hold; do
    case "$op" in
      show|view) set -- "$op" one ;;
      hold) set -- hold one --reason pending ;;
      *) set -- "$op" ;;
    esac
    local expected=0
    [ "$op" != hold ] || expected=3
    FM_HOME="$home" NODE_OPTIONS="--require=\"$home/probe.cjs\"" EXPECT_PROBE=$expected \
      "$WRAPPER" "$@" >/dev/null || fail "$op did not hold the expected board lock"
  done
  pass "board reads can overlap without admitting another reader during a write"
}

make_priority_board() {
  local bin=$1 home=$2
  make_backlog_md_home "$home"
  FM_HOME="$home" "$bin/fm-tasks-axi.sh" add demo-1 "Priority zero" --repo demo --priority 0 >/dev/null || fail "could not add priority zero"
  FM_HOME="$home" "$bin/fm-tasks-axi.sh" add demo-2 "No priority" --repo demo >/dev/null || fail "could not add an item without priority"
}

test_ready_does_not_include_an_item_without_priority() {
  local bin=$1 home=$2 out
  make_priority_board "$bin" "$home"
  out=$(FM_HOME="$home" "$bin/fm-tasks-axi.sh" ready) || fail "$out"
  assert_not_contains "$out" 'demo-2,queued' "ready included an item without priority"
  assert_equals "demo-1" "$(printf '%s\n' "$out" | ready_ids)" "ready dropped priority zero"
  assert_contains "$out" 'ready[1]{' "ready did not update the table count"
  FM_HOME="$home" "$bin/fm-tasks-axi.sh" update demo-2 --priority 4 >/dev/null || fail "could not assign priority"
  out=$(FM_HOME="$home" "$bin/fm-tasks-axi.sh" ready) || fail "$out"
  assert_equals "demo-1 demo-2" "$(printf '%s\n' "$out" | ready_ids)" "ready did not immediately include the newly prioritized item"
  pass "ready excludes missing priorities and immediately includes newly prioritized items in priority order"
}

test_ready_capacity_does_not_count_an_item_without_priority() {
  local bin=$1 home=$2 out
  make_priority_board "$bin" "$home"
  out=$(FM_HOME="$home" "$bin/fm-ready-capacity.sh") || fail "$out"
  assert_not_contains "$out" 'demo-2' "ready-capacity counted an item without priority"
  assert_equals "demo-1" "$out" "ready-capacity dropped priority zero despite having room"
  FM_HOME="$home" "$bin/fm-tasks-axi.sh" update demo-2 --priority 1 >/dev/null || fail "could not assign priority"
  out=$(FM_HOME="$home" "$bin/fm-ready-capacity.sh") || fail "$out"
  assert_equals $'demo-1\ndemo-2' "$out" "ready-capacity did not immediately count the newly prioritized item"
  pass "ready-capacity excludes missing priorities even when there is room"
}

test_update_none_does_not_leave_priority_in_place() {
  local bin=$1 home=$2 out
  make_priority_board "$bin" "$home"
  out=$(FM_HOME="$home" "$bin/fm-tasks-axi.sh" update demo-1 --priority none --json) || fail "$out"
  assert_equals "null" "$(printf '%s\n' "$out" | jq -r '.task.priority')" "update none left the old priority in place"
  out=$(FM_HOME="$home" "$bin/fm-tasks-axi.sh" show demo-1) || fail "$out"
  assert_contains "$out" '  priority: "-"' "clearing priority did not persist"
  assert_contains "$out" '  state: queued' "clearing priority moved the item"
  out=$(FM_HOME="$home" "$bin/fm-tasks-axi.sh" ready) || fail "$out"
  assert_equals "" "$(printf '%s\n' "$out" | ready_ids)" "a cleared item remained dispatchable"
  out=$(FM_HOME="$home" "$bin/fm-tasks-axi.sh" update demo-1 --priority none --json) || fail "$out"
  assert_equals "true" "$(printf '%s\n' "$out" | jq -r '.already')" "clearing again was not a no-op"
  FM_HOME="$home" "$bin/fm-tasks-axi.sh" update demo-1 --priority 0 >/dev/null || fail "could not restore priority zero"
  out=$(FM_HOME="$home" "$bin/fm-tasks-axi.sh" ready) || fail "$out"
  assert_equals "demo-1" "$(printf '%s\n' "$out" | ready_ids)" "a cleared item was not ready after restoring priority"
  pass "update --priority none removes the saved priority without moving the item"
}

run_priority_board_twins() {
  local mutant="$TMP_ROOT/priority-mutant" cli lib name reason out rc
  cp -R "$ROOT/bin" "$mutant" || fail "could not copy the priority mutant"
  cli="$mutant/fm-backlog-md/cli.cjs"
  sed -e 's/(task.priority === null) === missingPriority/!missingPriority/' -e '/^    delete fields.priority;$/d' "$cli" > "$cli.mutant"
  mv "$cli.mutant" "$cli"
  lib="$mutant/fm-auto-dispatch-lib.sh"
  sed -e 's/if ((id(/if (!(id(/' -e 's/in priority) && priority/in priority) || priority/' "$lib" > "$lib.mutant"
  ! cmp -s "$lib" "$lib.mutant" || fail "the priority mutant no longer lets unprioritized rows past the threshold"
  mv "$lib.mutant" "$lib"
  for name in ready ready_capacity update_none; do
    case "$name" in
      ready) name=test_ready_does_not_include_an_item_without_priority; reason="ready included an item without priority" ;;
      ready_capacity) name=test_ready_capacity_does_not_count_an_item_without_priority; reason="ready-capacity counted an item without priority" ;;
      update_none) name=test_update_none_does_not_leave_priority_in_place; reason="update none left the old priority in place" ;;
    esac
    rc=0
    out=$("$name" "$mutant" "$TMP_ROOT/bad-$name" 2>&1) || rc=$?
    expect_code 1 "$rc" "negative control for $name: $out"
    assert_contains "$out" "not ok - $reason" "negative control failed for the wrong reason"
    pass "negative control caught: $reason"
    "$name" "$ROOT/bin" "$TMP_ROOT/good-$name"
  done
}

write_backlog_md_ticket() {
  printf '%s\n' '---' "id: $2" 'title: Fixture ticket' "status: $3" '---' '' > "$1"
}

test_numbered_ticket_does_not_ship_on_legacy_slug_or_number_only() {
  local home="$TMP_ROOT/named-branch" project="$TMP_ROOT/naming-repo" wt="$TMP_ROOT/naming-copy"
  local id=example-site-2 legacy=blog-page-work branch out
  make_backlog_md_home "$home"
  printf '%s\n' '---' "id: $id" 'title: "Example-site: Blog reading page updates"' \
    'status: Queued' 'labels:' "  - old:$legacy" '---' > "$home/data/backlog/tasks/task-old-filename.md"
  out=$(FM_HOME="$home" bash "$WRAPPER" show "$id") || fail "$out"
  assert_contains "$out" "  id: $id" "numbered ID did not find the ticket by front matter"
  out=$(FM_HOME="$home" bash "$WRAPPER" show "$legacy") && fail "the old label resolved as a task ID"
  assert_contains "$out" 'code: NOT_FOUND' "old label did not return not found"

  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" example-site --mode local-only --branch-prefix work/ >/dev/null \
    || fail "could not scaffold the numbered task"
  branch=$(sed -n 's/^Ship branch: //p' "$home/data/$id/brief.md")
  [ "$branch" = work/example-site-2-blog-reading-page ] || fail "wrong ship branch: $branch"
  fm_git_init_commit "$project" || fail "could not initialize disposable repository"
  git -C "$project" worktree add -q --detach "$wt" HEAD || fail "could not create disposable worktree"
  git -C "$wt" checkout -qb "$branch" -- || fail "could not check out the brief's branch"
  [ "$(git -C "$wt" branch --show-current)" = "$branch" ] || fail "worktree did not switch to the brief's branch"
  grep -qF "old:$legacy" "$home/data/backlog/tasks/task-old-filename.md" || fail "old label was removed"
  pass "the numbered ticket names the ship branch without changing backlog identity"
}

test_backlog_md_mint_counts_drafts_and_archive_without_reusing_ids() {
  local home="$TMP_ROOT/backlog-md-numbering" out rc=0
  make_backlog_md_home "$home"
  mkdir -p "$home/data/backlog/archive/tasks" "$home/data/backlog/drafts"
  write_backlog_md_ticket "$home/data/backlog/tasks/task-other.md" reels-studio-site-99 Queued
  write_backlog_md_ticket "$home/data/backlog/tasks/task-current.md" reels-studio-20 'In Flight'
  write_backlog_md_ticket "$home/data/backlog/archive/tasks/task-closed.md" reels-studio-32 Done

  out=$(FM_HOME="$home" bash "$WRAPPER" add "First numbered task" --mint --prefix reels-studio) || fail "$out"
  printf '%s\n' "$out" | grep -Fxq '  id: reels-studio-33' || fail "an archived number was reused: $out"
  write_backlog_md_ticket "$home/data/backlog/drafts/draft-reserved.md" reels-studio-34 Draft

  out=$(FM_HOME="$home" bash "$WRAPPER" create "Second numbered task" --mint --repo=reels-studio) || fail "$out"
  printf '%s\n' "$out" | grep -Fxq '  id: reels-studio-35' || fail "a number reserved by a draft was reused: $out"
  out=$(FM_HOME="$home" bash "$WRAPPER" add reels-studio-descriptive "Should not be added" --repo reels-studio 2>&1) || rc=$?
  expect_code 2 "$rc" "explicit descriptive ID"
  assert_contains "$out" "reels-studio-36" "the refused ID did not name the next number"
  out=$(FM_HOME="$home" bash "$WRAPPER" list) || fail "$out"
  assert_not_contains "$out" "reels-studio-descriptive" "a refused add still wrote a ticket"
  pass "Backlog.md counts active, draft, and archived IDs, and refuses an explicit slug"
}

test_wrapper_does_not_reuse_numbers_from_the_configured_markdown_archive() {
  local dir out rc=0
  dir=$(make_split wrapper-numbering)
  printf '%s\n' 'backend = "markdown"' '[markdown]' 'archive = "data/historical.md"' > "$dir/home/.tasks.toml"
  printf '%s\n' '## In flight' '' '- **workflows-15** - Older in-flight row' '' '## Queued' '' '## Done' \
    > "$dir/home/data/backlog.md"
  printf '\n%s\n' '## Archived 2026-11-20' '- [x] workflows-12 - Archived row' > "$dir/home/data/historical.md"

  out=$(wrapper_from_code "$dir" add 'First' --mint --prefix workflows) || fail "$out"
  printf '%s\n' "$out" | grep -Fxq '  id: workflows-16' || fail "the older in-flight syntax did not reserve its ID: $out"
  printf '%s\n' '- [x] workflows-23 - Another archived row' >> "$dir/home/data/historical.md"
  out=$(wrapper_from_code "$dir" create workflows-17 'Gap below archived maximum' --repo workflows 2>&1) || rc=$?
  expect_code 2 "$rc" "explicit number below the archived maximum"
  assert_contains "$out" "workflows-24" "the configured archive did not reserve its IDs"
  out=$(wrapper_from_code "$dir" add workflows-24 'Explicit next task' --repo workflows) || fail "$out"
  printf '%s\n' "$out" | grep -Fxq '  id: workflows-24' || fail "the exact next ID was refused: $out"
  pass "the markdown wrapper counts in-flight work and honors the configured archive"
}

backlog_md_lifecycle_steps() {  # <home>, with FM_HOME naming the same home
  local home=$1 out
  . "$ROOT/bin/fm-tasks-axi-lib.sh"
  . "$ROOT/bin/fm-backlog-transition-lib.sh"
  printf '%s\n' 'spawn_gen=s1.1.1' > "$home/state/transition-task.meta"
  fm_backlog_transition_applies "$home/config" "$home/data" ship || exit 1
  fm_backlog_atomic_transition dispatch "$home/state/transition-task.meta" "$home/data" transition-task "$home/state" || exit 1
  out=$(bash "$WRAPPER" list --state in_flight) || exit 1
  printf '%s\n' "$out" | grep -q 'transition-task,in_flight,' || exit 1
  bash "$ROOT/bin/fm-captain-hold.sh" hold transition-task --reason "Decision needed" >/dev/null || exit 1
  fm_backlog_retain "$home/data" transition-task || exit 1
  out=$(bash "$WRAPPER" show transition-task) || exit 1
  printf '%s\n' "$out" | grep -q '^  state: queued$' || exit 1
  printf '%s\n' "$out" | grep -q '^  held: yes$' || exit 1
  printf '%s\n' approved > "$home/decision"
  bash "$ROOT/bin/fm-captain-hold.sh" answer transition-task --decision-file "$home/decision" --release >/dev/null || exit 1
  fm_backlog_atomic_transition dispatch "$home/state/transition-task.meta" "$home/data" transition-task "$home/state" || exit 1
  : > "$home/state/transition-task.backlog-close"
  fm_backlog_atomic_transition close "$home/state/transition-task.meta" "$home/state/transition-task.backlog-close" "$home/data" transition-task "$home/state" || exit 1
  out=$(bash "$WRAPPER" show transition-task) || exit 1
  printf '%s\n' "$out" | grep -q '^  state: done$' || exit 1
}

missing_perl_append_refusal() {  # <home>, with PATH holding only the shims
  hash -r
  if fm_backlog_append_message "$1/data" demo-1 firstmate "Must not be appended"; then
    exit 1
  fi
  assert_contains "$FM_BACKLOG_TRANSITION_ERROR" "perl is required" "missing perl was reported as contention"
}

message_log_lock_steps() {  # <home>, with FM_HOME naming the same home
  local home=$1 out first second
  . "$ROOT/bin/fm-tasks-axi-lib.sh"
  . "$ROOT/bin/fm-backlog-transition-lib.sh"
  bash "$WRAPPER" add demo-1 "Log the steer" --repo demo >/dev/null || exit 1
  exec 8>>"$home/data/.fm-backlog-messages.lock"
  perl -MFcntl=:flock -e 'open(my $lock, ">>&=", 8) or exit 1; flock($lock, LOCK_EX) or exit 1' || exit 1
  if FM_BACKLOG_MESSAGE_LOCK_SECS=0 fm_backlog_append_message "$home/data" demo-1 firstmate "Must not be appended"; then
    exit 1
  fi
  assert_contains "$FM_BACKLOG_TRANSITION_ERROR" "stayed busy" "a held lock was not reported as contention"
  exec 8>&-
  ( PATH="$home/shims" missing_perl_append_refusal "$home" ) || exit 1
  fm_backlog_append_message "$home/data" demo-1 firstmate "First steer" &
  first=$!
  fm_backlog_append_message "$home/data" demo-1 firstmate "Second steer" &
  second=$!
  wait "$first" || exit 1
  wait "$second" || exit 1
  out=$(bash "$WRAPPER" show demo-1 --full) || exit 1
  assert_contains "$out" "First steer" "first concurrent append was lost"
  assert_contains "$out" "Second steer" "second concurrent append was lost"
  assert_not_contains "$out" "Must not be appended" "a refused append changed the body"
}

test_message_log_preserves_both_appends_without_the_flock_command() {
  local home="$TMP_ROOT/message-lock"
  mkdir -p "$home/data" "$home/config" "$home/shims"
  empty_backlog "$home/data/backlog.md"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '#!/bin/sh\nexit 127\n' > "$home/shims/flock"
  chmod +x "$home/shims/flock"
  ( FM_HOME="$home" PATH="$home/shims:$PATH" message_log_lock_steps "$home" ) \
    || fail "portable message log lock did not serialize writes"
  pass "the backlog keeps both concurrent steers without the flock command"
}

backlog_md_drafts_steps() {  # <home>, with FM_HOME naming the same home
  local home=$1 out
  printf 'other P0\ndemo P3\n' > "$home/config/project-tiers"
  bash "$WRAPPER" add other-1 "Lower priority" --repo other --priority 2 >/dev/null || exit 1
  bash "$WRAPPER" add demo-6 "First urgent" --repo demo --priority 0 >/dev/null || exit 1
  bash "$WRAPPER" add demo-7 "Second urgent" --repo demo --priority 0 >/dev/null || exit 1
  mv "$home/data/backlog/tasks/task-demo-7 - ticket.md" "$home/data/backlog/tasks/task-a.md"
  out=$(bash "$WRAPPER" list) || exit 1
  assert_contains "$out" "demo-4,draft," "list hid a draft"
  out=$(bash "$WRAPPER" list --state draft) || exit 1
  assert_contains "$out" "demo-4,draft," "the draft filter hid a draft"
  assert_not_contains "$out" "other-1,queued," "the draft filter listed a queued task"
  out=$(bash "$WRAPPER" ready) || exit 1
  assert_contains "$out" "drafts[2]{id,state,kind,repo,title}:" "ready hid both drafts"
  assert_equals "demo-6 demo-7 other-1" "$(printf '%s\n' "$out" | ready_ids)" \
    "ready used filename, project tier, or ordinal ahead of task priority, or included a draft"
  if bash "$WRAPPER" start demo-4 >/dev/null; then exit 1; fi
  out=$(FM_SESSION_START_QUEUED_LIMIT=1 bash "$ROOT/bin/fm-session-start.sh" --reemit) || exit 1
  assert_equals "demo-6" "$(printf '%s\n' "$out" | ready_ids)" "the digest bounded ready before sorting it"
  assert_contains "$out" "demo-4,draft," "the digest hid every draft"
  assert_contains "$out" "(shown 1 of 2 draft item(s); 1 more - bin/fm-tasks-axi.sh list --state draft)" \
    "the digest did not disclose omitted drafts"
  assert_not_contains "$out" "demo-5,draft," "the digest did not bound drafts separately"
}

test_backlog_md_keeps_drafts_visible_without_making_them_dispatchable() {
  local home="$TMP_ROOT/backlog-md-ready"
  make_backlog_md_home "$home"
  mkdir -p "$home/data/backlog/drafts"
  write_backlog_md_ticket "$home/data/backlog/drafts/demo-4.md" demo-4 Draft
  write_backlog_md_ticket "$home/data/backlog/drafts/demo-5.md" demo-5 Draft
  ( FM_HOME="$home" backlog_md_drafts_steps "$home" ) \
    || fail "Backlog.md list, ready, and session-start disagree about drafts or priority"
  pass "list, ready, and startup show drafts separately from dispatchable work"
}

test_backlog_md_lifecycle_preserves_a_running_slug_id() {
  local home="$TMP_ROOT/backlog-md-lifecycle"
  make_backlog_md_home "$home"
  write_backlog_md_ticket "$home/data/backlog/tasks/task-existing.md" transition-task Queued
  ( FM_HOME="$home" backlog_md_lifecycle_steps "$home" ) || fail "Backlog.md lifecycle did not retain and complete the task"
  pass "Backlog.md lifecycle retains a held task as queued and completes it"
}

numbered_followup_replay_steps() {  # <home>, with FM_HOME naming the same home
  local home=$1 out line
  . "$ROOT/bin/fm-classify-lib.sh"
  . "$ROOT/bin/fm-tasks-axi-lib.sh"
  . "$ROOT/bin/fm-backlog-transition-lib.sh"
  bash "$WRAPPER" add workflows-1 "Parent task" --repo workflows >/dev/null || exit 1
  bash "$WRAPPER" start workflows-1 >/dev/null || exit 1
  line='followup [at=1795194318]: Correct the stale queue notes'
  fm_backlog_file_followup "$home/config" "$home/data" workflows-1 "$line" || exit 1
  [ "$FM_BACKLOG_FOLLOWUP_ID $FM_BACKLOG_FOLLOWUP_CREATED" = "workflows-2 1" ] || exit 1
  [ "$FM_BACKLOG_FOLLOWUP_MESSAGE" = "follow-up filed as workflows-2: Correct the stale queue notes" ] || exit 1
  bash "$WRAPPER" "done" workflows-2 --keep 0 >/dev/null || exit 1
  fm_backlog_file_followup "$home/config" "$home/data" workflows-1 "$line" || exit 1
  [ "$FM_BACKLOG_FOLLOWUP_ID $FM_BACKLOG_FOLLOWUP_CREATED" = "workflows-2 0" ] || exit 1
  out=$(bash "$WRAPPER" add "Separate task" --mint --prefix workflows) || exit 1
  printf '%s\n' "$out" | grep -Fxq '  id: workflows-3' || exit 1
}

test_numbered_followup_replay_does_not_allocate_another_id_after_archiving() {
  local store=$1 home="$TMP_ROOT/followup-$1"
  if [ "$store" = backlog-md ]; then
    make_backlog_md_home "$home"
  else
    mkdir -p "$home/data" "$home/config"
    empty_backlog "$home/data/backlog.md"
  fi
  ( FM_HOME="$home" numbered_followup_replay_steps "$home" ) || fail "$store allocated an incorrect follow-up ID or duplicated an archived follow-up"
  pass "$store files a numbered follow-up once even after it is archived"
}

update_note_steps() {  # <home>, with FM_HOME naming the same home
  local out
  bash "$WRAPPER" add demo-1 "Noted task" --repo demo --body "Original body line" >/dev/null || exit 1
  bash "$WRAPPER" update demo-1 --note "First note" >/dev/null || exit 1
  bash "$WRAPPER" update demo-1 --note "Second note" --priority 2 >/dev/null || exit 1
  out=$(bash "$WRAPPER" show demo-1 --full) || exit 1
  assert_contains "$out" "Original body line" "update --note replaced the body instead of appending"
  assert_contains "$out" "First note" "update --note dropped the first note"
  assert_contains "$out" "Second note" "update --note dropped the second note"
  assert_contains "$out" "  priority: 2" "update --note ignored the field flag given with it"
  case $out in
    *"Original body line"*"First note"*"Second note"*) ;;
    *) fail "update --note did not append in order" ;;
  esac
  if out=$(bash "$WRAPPER" update demo-1 --note "Lost" --body-file /dev/null 2>&1); then
    fail "update --note with --body-file was accepted"
  fi
  assert_contains "$out" "cannot be combined" "the refusal did not name the conflict"
  if out=$(bash "$WRAPPER" update demo-1 --note "" 2>&1); then
    fail "update --note with an empty value was accepted"
  fi
  out=$(bash "$WRAPPER" show demo-1 --full) || exit 1
  assert_not_contains "$out" "Lost" "a refused --note changed the body"
}

test_update_note_appends_to_the_body_instead_of_replacing_it() {
  local store=$1 home="$TMP_ROOT/update-note-$1" help
  if [ "$store" = backlog-md ]; then
    make_backlog_md_home "$home"
  else
    mkdir -p "$home/data" "$home/config"
    empty_backlog "$home/data/backlog.md"
  fi
  ( FM_HOME="$home" update_note_steps ) || fail "$store update --note did not keep the body"
  help=$("$WRAPPER" --help)
  assert_contains "$help" "update <id> --note <text>" "the usage text does not document update --note"
  pass "$store update --note appends to the body and keeps what was there"
}

# A configured non-markdown adapter stands in for the real one: a JSON store
# behind the tasks-axi list/show/add surface, with list cutting each body the
# way tasks-axi does (500 characters, then a line naming the full length).
make_adapter_home() {  # <name> <seed-js>; prints the case directory
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/bin" "$dir/home/data" "$dir/home/config"
  cat > "$dir/bin/tasks-axi" <<'JS'
#!/usr/bin/env node
'use strict';
const fs = require('node:fs');
const store = process.env.FAKE_AXI_STORE;
const args = process.argv.slice(2);
fs.appendFileSync(process.env.FAKE_AXI_LOG, args[0] + '\n');
const tasks = JSON.parse(fs.readFileSync(store, 'utf8'));
const toon = value => /^$|^\s|\s$|[,":\\\n]|^(true|false|null|-?\d)/.test(value) ? JSON.stringify(value) : value;
const listed = task => task.body.length <= 500 ? task.body
  : task.body.slice(0, 500) + '\n... (truncated, ' + task.body.length + ' chars total - use show ' + task.id + ' --full to see complete text)';
const flag = name => args.find(arg => arg.startsWith('--' + name + '='))?.slice(name.length + 3);
if (args[0] === 'list' && args[1] === '--fields' && args[2] === 'body') {
  console.log('count: ' + tasks.length);
  if (tasks.length) console.log('tasks[' + tasks.length + ']{id,state,kind,repo,title,body}:');
  for (const task of tasks) console.log('  ' + [task.id, 'queued', 'task', task.repo, toon(task.title), toon(listed(task))].join(','));
} else if (args[0] === 'show' && args[2] === '--full') {
  const task = tasks.find(candidate => candidate.id === args[1]);
  console.log(['task:', '  id: ' + task.id, '  title: ' + toon(task.title), '  state: queued', '  body: ' + toon(task.body)].join('\n'));
} else if (args[0] === 'add') {
  tasks.push({ id: args[1], title: flag('title'), repo: flag('repo'), body: flag('body') ?? '' });
  fs.writeFileSync(store, JSON.stringify(tasks));
  console.log(JSON.stringify({ ok: true, action: 'add', task: { id: args[1] } }));
} else {
  console.error('fake adapter: unsupported ' + args.join(' '));
  process.exit(2);
}
JS
  chmod +x "$dir/bin/tasks-axi"
  node -e "require('fs').writeFileSync(process.argv[1], JSON.stringify((() => { $2 })()))" "$dir/store.json" \
    || fail "cannot seed the adapter store for $1"
  : > "$dir/calls.log"
  printf '%s\n' "$dir"
}

adapter_followup() {  # <case-dir> <key>; prints the add result
  local dir=$1
  PATH="$dir/bin:$PATH" TASKS_AXI_BACKEND=fakeadapter FAKE_AXI_STORE="$dir/store.json" \
    FAKE_AXI_LOG="$dir/calls.log" FM_HOME="$dir/home" \
    bash "$WRAPPER" add "Follow-up $2" --mint --repo proj --json --followup-key "$2" \
    --body "Follow-up reported by the worker on proj-1."
}

adapter_calls() {  # <case-dir> <verb>
  grep -cx "$2" "$1/calls.log" || true
}

adapter_rows() {  # <case-dir>
  node -e "console.log(JSON.parse(require('fs').readFileSync(process.argv[1], 'utf8')).length)" "$1/store.json"
}

test_adapter_followups_over_157_tasks_do_not_read_each_task() {
  local dir key out id start elapsed
  local -a ids=()
  dir=$(make_adapter_home adapter-157 '
    const tasks = [];
    for (let n = 1; n <= 157; n++) tasks.push({ id: "proj-" + n, title: "Task " + n, repo: "proj", body: "Notes for task " + n + "." });
    tasks[39].body = "Follow-up reported by the worker on proj-1.\n\nFollow-up key: proj-1-fu-filed";
    return tasks;')
  start=$(date +%s)
  for key in proj-1-fu-0001 proj-1-fu-0002 proj-1-fu-0003 proj-1-fu-0004; do
    out=$(adapter_followup "$dir" "$key") || fail "adapter follow-up $key failed: $out"
    id=$(printf '%s\n' "$out" | jq -er 'select(.already != true) | .task.id') \
      || fail "adapter follow-up $key was not filed as new: $out"
    ids+=("$id")
  done
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -lt 90 ] || fail "four adapter follow-ups over 157 tasks took ${elapsed}s"
  assert_equals "proj-158 proj-159 proj-160 proj-161" "${ids[*]}" "the four follow-ups did not get the next free IDs"
  out=$(node -e 'const tasks = require(process.argv[1]); console.log(tasks.find(task => task.id === "proj-159").body)' "$dir/store.json")
  assert_contains "$out" "Follow-up id: proj-1-fu-0002" "the new follow-up marker used the legacy secret-like label"
  assert_not_contains "$out" "Follow-up key:" "the new follow-up retained the legacy label"
  assert_equals 4 "$(adapter_calls "$dir" list)" "each follow-up add should list the backlog once"
  assert_equals 0 "$(adapter_calls "$dir" show)" "a follow-up add read tasks one at a time"

  out=$(adapter_followup "$dir" proj-1-fu-0002) || fail "the repeated follow-up failed: $out"
  assert_equals "true proj-159" "$(printf '%s\n' "$out" | jq -r '"\(.already) \(.task.id)"')" \
    "a repeated follow-up key was not matched to its row"
  out=$(adapter_followup "$dir" proj-1-fu-filed) || fail "the pre-filed follow-up failed: $out"
  assert_equals "true proj-40" "$(printf '%s\n' "$out" | jq -r '"\(.already) \(.task.id)"')" \
    "a follow-up already in the backlog was not matched to its row"
  assert_equals 161 "$(adapter_rows "$dir")" "a repeated follow-up key filed another row"
  assert_equals 4 "$(adapter_calls "$dir" add)" "a repeated follow-up key reached the adapter's add"
  pass "four adapter follow-ups over 157 tasks list the backlog once each, and repeated keys file nothing"
}

test_adapter_followup_marker_past_the_list_cut_is_not_refiled() {
  local dir out
  dir=$(make_adapter_home adapter-cut '
    const long = Array.from({ length: 60 }, (_, n) => "context line " + n).join("\n");
    return [
      { id: "proj-1", title: "Parent, with \"quotes\": here", repo: "proj", body: long + "\n\nFollow-up key: proj-1-fu-late" },
      { id: "proj-2", title: "Mention only", repo: "proj", body: "see Follow-up key: proj-1-fu-inline here" },
      { id: "proj-3", title: "true", repo: "proj", body: "intro\n\nFollow-up key: proj-1-fu-early\n\n" + long },
    ];')
  out=$(adapter_followup "$dir" proj-1-fu-late) || fail "the late-marker follow-up failed: $out"
  assert_equals "true proj-1" "$(printf '%s\n' "$out" | jq -r '"\(.already) \(.task.id)"')" \
    "a marker past the list cut was missed and the follow-up filed again"
  : > "$dir/calls.log"
  out=$(adapter_followup "$dir" proj-1-fu-early) || fail "the early-marker follow-up failed: $out"
  assert_equals "true proj-3" "$(printf '%s\n' "$out" | jq -r '"\(.already) \(.task.id)"')" \
    "a marker before the list cut was not matched"
  assert_equals 1 "$(adapter_calls "$dir" show)" "only the earlier cut row should be read in full"
  out=$(adapter_followup "$dir" proj-1-fu-inline) || fail "the inline-mention follow-up failed: $out"
  assert_equals "false proj-4" "$(printf '%s\n' "$out" | jq -r '"\(.already // false) \(.task.id)"')" \
    "a key mentioned inside a line was treated as a follow-up marker"
  pass "an adapter follow-up marker past the list cut is found, and a mention inside a line is not"
}


if [ "${FM_TEST_BACKLOG_MESSAGE_LOCK_ONLY:-0}" = 1 ]; then
  [ "$HAVE_TASKS_AXI" = 1 ] || fail "the message lock test requires tasks-axi"
  test_message_log_preserves_both_appends_without_the_flock_command
  exit 0
fi

test_backlog_md_mint_counts_drafts_and_archive_without_reusing_ids
test_numbered_ticket_does_not_ship_on_legacy_slug_or_number_only
test_backlog_md_keeps_drafts_visible_without_making_them_dispatchable
test_auto_dispatch_never_offers_p2_by_default_on_backlog_md
run_priority_board_twins
test_backlog_md_lifecycle_preserves_a_running_slug_id
test_finished_scan_does_not_reload_the_board_for_each_captain_call
test_bootstrap_does_not_reread_the_archive_for_healthy_workers
test_board_reads_do_not_exclude_readers_or_share_a_writer_lock
test_numbered_followup_replay_does_not_allocate_another_id_after_archiving backlog-md
test_update_note_appends_to_the_body_instead_of_replacing_it backlog-md
test_adapter_followups_over_157_tasks_do_not_read_each_task
test_adapter_followup_marker_past_the_list_cut_is_not_refiled
test_guard_reports_regular_code_root_backlog
test_guard_reports_foreign_link_and_archive
test_guard_silent_for_single_home
if [ "$HAVE_TASKS_AXI" = 1 ]; then
  test_message_log_preserves_both_appends_without_the_flock_command
  test_bare_tasks_axi_fork_is_detected
  test_wrapper_writes_through_to_home
  test_wrapper_does_not_reuse_numbers_from_the_configured_markdown_archive
  test_numbered_followup_replay_does_not_allocate_another_id_after_archiving markdown
  test_update_note_appends_to_the_body_instead_of_replacing_it markdown
  test_wrapper_overrides_ambient_file
  test_wrapper_refusals
  test_wrapper_refuses_add_start
  test_wrapper_done_refuses_an_in_flight_task_whose_record_is_live
  test_wrapper_single_home
  test_wrapper_ready_orders_by_project_tier
  test_auto_dispatch_never_offers_p2_by_default_on_tasks_axi
else
  echo "skip: tasks-axi not found; home-addressing cases not run"
fi
