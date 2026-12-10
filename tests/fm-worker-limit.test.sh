#!/usr/bin/env bash
# The per-home supervised worker limit and the per-runner fallthrough under it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-worker-limit)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects"
mkdir -p "$HOME_DIR/projects/ordered"
git -C "$HOME_DIR/projects/ordered" init -q
git -C "$HOME_DIR/projects/ordered" config user.email "test@example.com"
git -C "$HOME_DIR/projects/ordered" config user.name "test"
git -C "$HOME_DIR/projects/ordered" commit -q --allow-empty -m init
cat > "$HOME_DIR/data/projects.md" <<'EOF'
- ordered [direct-PR host=route-one,route-two] - falls through runners in order (added 2026-01-01)
EOF
cat > "$HOME_DIR/data/remote-homes.md" <<EOF
- route-one - first execution home (host: host-one; root: $TMP_ROOT/code-one; home: $TMP_ROOT/exec-one; session: fm-lab-test; scope: workers; projects: ordered; added 2026-01-01)
- route-two - second execution home (host: host-two; root: $TMP_ROOT/code-two; home: $TMP_ROOT/exec-two; session: fm-lab-test; scope: workers; projects: ordered; added 2026-01-01)
EOF

FAKE_ROOT="$TMP_ROOT/code"
mkdir -p "$FAKE_ROOT"
cp -R "$ROOT/bin" "$FAKE_ROOT/bin"
cat > "$FAKE_ROOT/bin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = --stdin ]; then route=$2; else route=$1; fi
printf 'contact route=%s\n' "$route" >> "${FM_HOME:?}/contact.log"
case "$*" in
  *' capabilities') printf 'fm-remote-worker-control.v2\n' ;;
  *' ensure-project '*)
    cat >/dev/null
    printf 'project=ordered clone=present\n' ;;
  *' admit '*)
    case ",${FM_TEST_DEFER_ROUTES:-}," in
      *",$route,"*) printf 'defer: host already holds 6 worker(s) at its declared limit 6\n'; exit 75 ;;
    esac
    printf 'admit project=ordered holders=0 load=1.0 load_limit=16 heavy_free=6 heavy_limit=100\n' ;;
  *' launch '*)
    cat >/dev/null
    printf 'schema=fm-remote-worker-control.v1\nbackend=herdr\ntarget=fm-lab-test:w1:pane1\nherdr_session=fm-lab-test\nkind=scout\nharness=pi\nworktree=/remote/worktree\nproject=/remote/home/projects/ordered\n' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FAKE_ROOT/bin/fm-on.sh"

new_scout() {
  tasks-axi add "$1" "Research $1" --kind scout --priority 1 --file "$HOME_DIR/data/backlog.md" >/dev/null
  mkdir -p "$HOME_DIR/data/$1"
  printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$HOME_DIR/data/$1/brief.md"
}
run_spawn() {
  FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" "$1" "$HOME_DIR/projects/ordered" --scout --harness pi 2>&1
}
# A worker on a runner of another home, recorded in this home's own state.
add_worker() {  # <id> <last-status-line> [pr-url]
  fm_write_meta "$HOME_DIR/state/$1.meta" "window=remote:$1" "kind=ship" "project=$TMP_ROOT/exec-one/projects/ordered" "remote_host=host-one" ${3:+"pr=$3"}
  printf '%s\n' "$2" > "$HOME_DIR/state/$1.status"
}
clear_workers() {
  rm -f "$HOME_DIR/state/"w*.meta "$HOME_DIR/state/"w*.status
}
limit_of() {  # <config-dir>
  bash -c '. "$1/bin/fm-backend.sh"; . "$1/bin/fm-classify-lib.sh"; . "$1/bin/fm-worker-limit-lib.sh"; fm_worker_limit_config "$2" && printf "%s\n" "$FM_WORKER_LIMIT" || { printf "error: %s\n" "$FM_WORKER_LIMIT_ERROR"; exit 1; }' _ "$ROOT" "$1"
}

test_a_home_without_config_supervises_eight() {
  mkdir -p "$TMP_ROOT/none"
  assert_equals 8 "$(limit_of "$TMP_ROOT/none")" "the shipped default was not 8"
  printf '# local override\n3  # three at once\n' > "$TMP_ROOT/none/worker-limit"
  assert_equals 3 "$(limit_of "$TMP_ROOT/none")" "a home's own worker-limit did not override the default"
  printf '3\n4\n' > "$TMP_ROOT/none/worker-limit"
  limit_of "$TMP_ROOT/none" >/dev/null && fail "a worker-limit with two values was accepted"
  printf 'eight\n' > "$TMP_ROOT/none/worker-limit"
  limit_of "$TMP_ROOT/none" >/dev/null && fail "a worker-limit that is not a positive integer was accepted"
  pass "the shipped default is 8, a home overrides it with one positive integer, and anything else is refused"
}

test_spawn_at_eight_live_is_refused_before_any_runner_is_contacted() {
  local i rc=0 out
  clear_workers
  for i in 1 2 3 4 5 6 7 8; do add_worker "w$i" "working [at=1]: busy"; done
  new_scout at-cap
  : > "$HOME_DIR/contact.log"
  out=$(run_spawn at-cap) || rc=$?
  [ "$rc" -eq 75 ] || fail "a spawn at 8 live workers did not defer with exit 75 (rc=$rc): $out"
  assert_contains "$out" "supervises at most 8 worker(s) at once across all runners, and 8 are live" "the refusal did not name the cap and the live count"
  [ ! -s "$HOME_DIR/contact.log" ] || fail "a spawn at the cap contacted a runner: $(cat "$HOME_DIR/contact.log")"
  [ ! -e "$HOME_DIR/state/at-cap.meta" ] || fail "a spawn at the cap published a task record"
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F at-cap >/dev/null || fail "a spawn at the cap moved its item out of Queued"
  pass "a spawn with 8 live workers exits 75 naming the cap and live count, contacts no runner, and keeps the item queued"
}

test_ready_queue_at_eight_live_names_the_count_against_the_cap() {
  local out
  out=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-ready-capacity.sh" --disposition 2>&1)
  assert_contains "$out" "READY QUEUE: at-cap: capacity-full: this home supervises 8/8 live workers" "the ready queue offered work at the cap"
  out=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-ready-capacity.sh" 2>&1)
  [ -z "$out" ] || fail "the ready-capacity wake listed a task at the cap: $out"
  pass "the ready queue at 8 live workers leaves the task queued and shows 8/8"
}

test_finished_and_handed_off_workers_free_a_place_and_the_first_runner_with_room_takes_it() {
  local out
  clear_workers
  for i in 1 2 3 4 5 6; do add_worker "w$i" "working [at=1]: busy"; done
  add_worker w7 "done [at=1]: finished"
  add_worker w8 "working [at=1]: busy" "https://example.invalid/pr/8"
  out=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-ready-capacity.sh" --disposition 2>&1)
  assert_contains "$out" "supervised workers 6/8" "the ready queue did not show the live count against the cap"
  : > "$HOME_DIR/contact.log"
  out=$(FM_TEST_DEFER_ROUTES=route-one run_spawn at-cap) || fail "a spawn under the cap was refused: $out"
  assert_grep 'remote_route=route-two' "$HOME_DIR/state/at-cap.meta" "a full first runner did not hand the task to the second"
  grep -F 'contact route=route-one' "$HOME_DIR/contact.log" >/dev/null || fail "the first runner in host order was never tried"
  pass "done and handed-off workers free a place, and under the cap the first runner in host order with room takes the task"
}

test_a_live_waiting_worker_still_holds_a_place() {
  local rc=0 out
  add_worker w7 "needs-decision [at=1]: which way"
  new_scout waits-count
  out=$(run_spawn waits-count) || rc=$?
  [ "$rc" -eq 75 ] || fail "a worker waiting on a decision did not count toward the cap (rc=$rc): $out"
  add_worker w7 "done [at=1]: finished
note [at=2]: aside"
  out=$(run_spawn waits-count) || fail "a note after done brought a finished worker back: $out"
  pass "a worker waiting on a decision holds a place, and a note after done does not"
}

test_a_home_without_config_supervises_eight
test_spawn_at_eight_live_is_refused_before_any_runner_is_contacted
test_ready_queue_at_eight_live_names_the_count_against_the_cap
test_finished_and_handed_off_workers_free_a_place_and_the_first_runner_with_room_takes_it
test_a_live_waiting_worker_still_holds_a_place

echo "# fm-worker-limit.test.sh: all assertions passed"
