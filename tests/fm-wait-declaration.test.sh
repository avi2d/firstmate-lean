#!/usr/bin/env bash
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-wake-lib.sh"

WATCH="$ROOT/bin/fm-watch.sh"

TMP_ROOT=$(fm_test_tmproot fm-wait-declaration-tests)

NOW=1793005200

utc_day() {  # <epoch> -> YYYY-MM-DD
  date -u -r "$1" +%Y-%m-%d 2>/dev/null || date -u -d "@$1" +%Y-%m-%d
}

scan() { scan_wait_declarations "$1" "$NOW"; }

reasons() {  # <scan items> -> one reason per item
  local item
  while IFS= read -r item || [ -n "$item" ]; do
    [ -n "$item" ] || continue
    wait_declaration_item_reason "$item"; printf '\n'
  done <<EOF
$1
EOF
}

record_all() {  # <state> <scan items>
  local item
  while IFS= read -r item || [ -n "$item" ]; do
    [ -n "$item" ] || continue
    wait_declaration_record_raised "$1" "$item" "$NOW" || fail "recording a raised wait failed"
  done <<EOF
$2
EOF
}

test_bare_date_does_not_raise_before_utc_day_ends() {
  local dir state items
  dir=$(make_case wait-bare-date); state="$dir/state"
  printf 'paused: waiting | owner=captain | recheck=2026-11-28\n' > "$state/t.status"
  items=$(scan_wait_declarations "$state" 1795910399) || fail "the scan failed before the UTC day ended"
  [ -z "$items" ] || fail "a bare date was raised before its UTC day ended: $items"
  items=$(scan_wait_declarations "$state" 1795910400) || fail "the scan failed at the next UTC midnight"
  assert_contains "$(reasons "$items")" "wait overdue: t paused waiting on captain, recheck 2026-11-28 passed 0m ago" "a bare date was not raised at the next UTC midnight"
  pass "a bare date becomes overdue at the next UTC midnight"
}

test_accepted_shape_quiet_before_recheck() {
  local dir state items
  dir=$(make_case wait-accepted); state="$dir/state"
  printf 'working: setup\npaused [at=1793000000]: release cut | owner=daily-release workflow | recheck=2026-10-27T00:00Z\n' > "$state/t.status"
  items=$(scan "$state") || fail "the scan failed on a well-formed wait"
  [ -z "$items" ] || fail "a well-formed wait whose recheck time has not passed was raised: $items"
  printf 'paused [at=1793000000]: nm run | owner=the worker | recheck=2026-10-26T09:30Z\n' > "$state/t.status"
  items=$(scan "$state") || fail "the scan failed on a timed recheck"
  [ -z "$items" ] || fail "a wait whose recheck time is still ahead was raised: $items"
  pass "a wait naming owner and a future recheck stays quiet"
}

test_refused_shape_flagged() {
  local dir state items text
  dir=$(make_case wait-refused); state="$dir/state"
  printf 'paused [at=1793000000]: waiting for the release to cut\n' > "$state/a.status"
  printf 'paused [at=1793000000]: waiting | owner=captain\n' > "$state/b.status"
  printf 'blocked [at=1793000000]: no credential | recheck=2026-10-31T00:00Z\n' > "$state/c.status"
  printf 'paused [at=1793000000]: waiting | owner=captain | recheck=tomorrow\n' > "$state/d.status"
  items=$(scan "$state") || fail "the scan failed on undeclared fields"
  text=$(reasons "$items")
  assert_contains "$text" "wait names no owner or recheck date: a paused: waiting for the release to cut" "a wait with neither field was not flagged"
  assert_contains "$text" "wait names no recheck date: b paused: waiting" "a wait with no recheck was not flagged"
  assert_contains "$text" "wait names no owner: c blocked: no credential" "a blocker with no owner was not flagged"
  assert_contains "$text" "wait names no recheck date: d paused: waiting" "an unreadable recheck date was accepted"
  [ "$(printf '%s\n' "$items" | grep -c '^undated')" -eq 4 ] || fail "expected four undated flags: $items"
  pass "a wait missing its owner or a readable recheck date is flagged"
}

test_overdue_raised_with_owner_and_time() {
  local dir state items text
  dir=$(make_case wait-overdue); state="$dir/state"
  printf 'paused [at=1792800000]: release cut | owner=daily-release workflow | recheck=2026-10-25T00:00Z\n' > "$state/t.status"
  items=$(scan "$state") || fail "the scan failed on an overdue wait"
  text=$(reasons "$items")
  assert_contains "$text" "wait overdue: t paused waiting on daily-release workflow, recheck 2026-10-25T00:00Z passed 1d 9h ago: release cut" "the overdue wait was not raised with its task, owner and overdue time"
  dir=$(make_case wait-overdue-blocker); state="$dir/state"
  printf 'blocked [key=cred] [at=1792800000]: no token | owner=captain | recheck=2026-10-26T08:00Z\n' > "$state/t.status"
  items=$(scan "$state") || fail "the scan failed on an overdue blocker"
  assert_contains "$(reasons "$items")" "wait overdue: t blocked waiting on captain, recheck 2026-10-26T08:00Z passed 1h 0m ago: no token" "the overdue blocker was not raised"
  pass "an overdue wait is raised naming task, owner and overdue time"
}

test_cleared_wait_quiet() {
  local dir state items
  dir=$(make_case wait-cleared); state="$dir/state"
  {
    printf 'paused [at=1792800000]: release cut | owner=ci | recheck=2026-10-25T00:00Z\n'
    printf 'working [at=1792900000]: release shipped\n'
    printf 'blocked [key=cred] [at=1792800000]: no token | owner=captain | recheck=2026-10-25T00:00Z\n'
    printf 'resolved [key=cred] [at=1792900000]: token granted\n'
  } > "$state/t.status"
  items=$(scan "$state") || fail "the scan failed on cleared waits"
  [ -z "$items" ] || fail "a wait no longer declared was raised: $items"
  pass "a wait that cleared is not raised"
}

test_raised_once_then_rearmed_by_redeclaration() {
  local dir state items
  dir=$(make_case wait-once); state="$dir/state"
  printf 'paused [at=1792800000]: release cut | owner=release | recheck=2026-10-25T00:00Z\n' > "$state/t.status"
  items=$(scan "$state") || fail "the first scan failed"
  [ -n "$items" ] || fail "the first scan raised nothing"
  record_all "$state" "$items"
  items=$(scan "$state") || fail "the second scan failed"
  [ -z "$items" ] || fail "the same overdue wait was raised twice: $items"
  printf 'paused [at=1793000000]: release cut | owner=release | recheck=2026-10-26T00:00Z\n' >> "$state/t.status"
  items=$(scan "$state") || fail "the scan after redeclaring failed"
  assert_contains "$(reasons "$items")" "recheck 2026-10-26T00:00Z passed 9h 0m ago" "a redeclared wait whose new recheck also passed was not raised"
  printf 'working [at=1793000100]: resumed\n' >> "$state/t.status"
  scan "$state" >/dev/null || fail "the scan after clearing failed"
  if compgen -G "$state/.wait-flag-*" >/dev/null; then
    fail "a raised marker outlived its wait: $(ls -a "$state")"
  fi
  pass "a wait is suppressed within the reminder interval and its marker goes when the wait clears"
}

test_overdue_reminder_does_not_stop_after_first_wake() {
  local dir state items
  dir=$(make_case wait-repeat); state="$dir/state"
  printf 'paused: release | owner=release | recheck=2020-01-02T00:00Z\n' > "$state/t.status"
  items=$(scan "$state")
  record_all "$state" "$items"
  [ -z "$(scan_wait_declarations "$state" "$((NOW + 3599))")" ] || fail "reminder fired too soon"
  [ -n "$(scan_wait_declarations "$state" "$((NOW + 3600))")" ] || fail "overdue reminder did not repeat"
  printf 'working: resumed\n' >> "$state/t.status"
  [ -z "$(scan_wait_declarations "$state" "$((NOW + 7200))")" ] || fail "cleared wait repeated"
  pass "an unchanged overdue pause repeats at a bounded interval"
}

test_ci_owner_without_run_id_is_flagged() {
  local dir state items
  dir=$(make_case wait-ci-missing); state="$dir/state"
  printf 'paused: waiting for checks | owner=GitHub CI | recheck=2030-01-02T00:00Z\n' > "$state/t.status"
  items=$(scan "$state")
  assert_contains "$(reasons "$items")" "run id" "a CI wait without a run id was not flagged"
  printf 'paused: CI run 123 | owner=GitHub CI | recheck=2030-01-02T00:00Z\n' > "$state/t.status"
  [ -z "$(scan "$state")" ] || fail "a CI wait with a run id was flagged"
  pass "a CI wait without a run id is flagged"
}

test_ci_run_completion_does_not_wake_for_in_progress() {
  local dir state items form
  dir=$(make_case wait-ci); state="$dir/state"
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/example/repo.git
  printf 'project=%s\n' "$dir" > "$state/t.meta"
  cat > "$dir/fakebin/gh-axi" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *'.conclusion'*) printf 'api_response:\n  body: success\n' ;;
  *'.run_attempt'*) printf '1\n' ;;
  *) printf 'api_response:\n  body: %s\n' "$CI_STATUS" ;;
esac
SCRIPT
  chmod +x "$dir/fakebin/gh-axi"
  for form in 'CI run 123' 'ci_run=123' 'https://github.com/example/repo/actions/runs/123'; do
    printf 'paused: %s | owner=GitHub CI | recheck=2030-01-02T00:00Z\n' "$form" > "$state/t.status"
    items=$(PATH="$dir/fakebin:$PATH" CI_STATUS=in_progress scan_wait_ci_completions "$state")
    [ -z "$items" ] || fail "an in-progress run woke firstmate"
    items=$(PATH="$dir/fakebin:$PATH" CI_STATUS=completed scan_wait_ci_completions "$state")
    assert_contains "$items" "$(printf 't\texample/repo\t123\t')" "completed run was missed"
  done
  pass "each supported run reference wakes only after completion"
}

test_completed_ci_failure_reaches_worker_once() {
  local dir state out pid body items
  dir=$(make_case wait-ci-delivery); state="$dir/state"
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/example/repo.git
  fm_write_herdr_meta "$state/t.meta" "sess:w1:p1" "kind=ship" "harness=pi" "project=$dir"
  cat > "$dir/fakebin/herdr" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'status --json') printf '%s\n' '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}' ;;
  'pane get') printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3" ;;
  'pane read') printf '%s\n' '╭────╮' '│    │' '╰────╯' ;;
  'pane send-text') printf '%s' "$4" >> "$FM_SEND_LOG" ;;
  'pane send-keys') : ;;
  *) exit 1 ;;
esac
SCRIPT
  chmod +x "$dir/fakebin/herdr"
  cat > "$dir/fakebin/gh-axi" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *'.conclusion'*) printf 'api_response:\n  body: failure\n' ;;
  *'.run_attempt'*) printf '1\n' ;;
  *) printf 'api_response:\n  body: completed\n' ;;
esac
SCRIPT
  chmod +x "$dir/fakebin/gh-axi"
  printf 'paused: CI run 123 | owner=GitHub CI | recheck=2030-01-02T00:00Z\n' > "$state/t.status"
  prime_status_seen "$state" "$state/t.status" || fail "priming status failed"
  rm -f "$state/.last-check"
  out="$dir/watch.out"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null || true; fail "watcher did not finish: $(cat "$out")"; }
  assert_contains "$(cat "$out")" "check: wait-ci: t CI run 123 completed" "supervisor wake missing"
  [ -f "$state/t.inbox/001.msg" ] || fail "completed run did not reach the worker inbox"
  body=$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state/t.inbox/001.msg")
  assert_contains "$body" "123" "run id missing"
  assert_contains "$body" "failure" "conclusion missing"
  assert_contains "$body" "gh run view 123 -R example/repo --log-failed" "failure command missing"
  assert_contains "$(cat "$dir/send.log")" "Firstmate instruction waiting" "worker doorbell missing"
  grep -Fqx 'delivery=fire-and-forget' "$state/t.inbox/001.msg" || fail "completion was not recorded as fire-and-forget"
  items=$(PATH="$dir/fakebin:$PATH" scan_wait_ci_completions "$state")
  [ -z "$items" ] || fail "the same run was sent twice"
  pass "a failed CI run reaches the worker once and preserves the supervisor wake"
}

make_ci_worker_case() {  # <name> -> case dir; a worker t on a fake pane, a gh-axi reading $dir/attempt
  local dir
  dir=$(make_case "$1")
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  printf '1\n' > "$dir/attempt"
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/example/repo.git
  fm_write_herdr_meta "$dir/state/t.meta" "sess:w1:p1" "kind=ship" "harness=pi" "project=$dir"
  cat > "$dir/fakebin/herdr" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'status --json') printf '%s\n' '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}' ;;
  'pane get') printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3" ;;
  'pane read') printf '%s\n' '╭────╮' '│    │' '╰────╯' ;;
  'pane send-text') printf '%s' "$4" >> "$FM_SEND_LOG" ;;
  'pane send-keys') : ;;
  *) exit 1 ;;
esac
SCRIPT
  cat > "$dir/fakebin/gh-axi" <<'SCRIPT'
#!/usr/bin/env bash
case "$*" in
  *'.conclusion'*) printf 'api_response:\n  body: success\n' ;;
  *'.run_attempt'*) printf '%s\n' "$(cat "$CI_CASE/attempt")" ;;
  *) printf 'api_response:\n  body: completed\n' ;;
esac
SCRIPT
  chmod +x "$dir/fakebin/herdr" "$dir/fakebin/gh-axi"
  printf '%s\n' "$dir"
}

watch_ci_worker_once() {  # <case dir>
  local dir=$1 out="$1/watch.out" pid
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" PATH="$dir/fakebin:$PATH" \
    "$ROOT/bin/fm-wake-drain.sh" > /dev/null 2>&1 < /dev/null || true
  rm -f "$dir/state/.last-check"
  CI_CASE="$dir" PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null || true; fail "watcher did not finish: $(cat "$out")"; }
}

test_rerun_of_a_completed_ci_run_does_not_leave_the_worker_waiting() {
  local dir state body
  dir=$(make_ci_worker_case wait-ci-rerun); state="$dir/state"
  printf 'paused [at=1793000000]: CI run 123 | owner=CI | recheck=2030-01-02T00:00Z\n' > "$state/t.status"
  prime_status_seen "$state" "$state/t.status" || fail "priming status failed"
  watch_ci_worker_once "$dir"
  [ -f "$state/t.inbox/001.msg" ] || fail "the first completion did not reach the worker: $(cat "$dir/watch.out")"
  printf 'working [at=1793000100]: re-running the failed jobs\npaused [at=1793000200]: CI run 123 | owner=CI | recheck=2030-01-02T00:00Z\n' >> "$state/t.status"
  printf '2\n' > "$dir/attempt"
  prime_status_seen "$state" "$state/t.status" || fail "priming status failed"
  watch_ci_worker_once "$dir"
  assert_contains "$(cat "$dir/watch.out")" "check: wait-ci: t CI run 123 completed" "the re-run's completion did not wake the supervisor"
  [ -f "$state/t.inbox/002.msg" ] || fail "the re-run's completion did not reach the worker"
  body=$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state/t.inbox/002.msg")
  assert_contains "$body" "CI run 123 in example/repo completed with conclusion success (attempt 2)." "the worker could not tell the re-run's result from the first"
  pass "a re-run of an already answered CI run wakes the worker again"
}

test_ci_run_reference_with_a_hash_or_colon_is_not_ignored() {
  local dir state items form
  dir=$(make_ci_worker_case wait-ci-forms); state="$dir/state"
  for form in 'CI run #123' 'CI run: 123' 'CI run = 123'; do
    printf 'paused: %s | owner=CI | recheck=2030-01-02T00:00Z\n' "$form" > "$state/t.status"
    items=$(CI_CASE="$dir" PATH="$dir/fakebin:$PATH" scan_wait_ci_completions "$state")
    assert_contains "$items" "$(printf 't\texample/repo\t123\t')" "a wait written as '$form' was not matched to run 123"
  done
  pass "a CI run id written after a hash or colon is matched"
}

make_remote_ci_case() {
  local dir=$1 host="$1/execution"
  mkdir -p "$dir/data" "$host/state" "$host/projects/repo"
  printf 'lab\n' > "$host/.fm-exec-home"
  git -C "$host/projects/repo" init -q || fail "remote project setup failed"
  git -C "$host/projects/repo" remote add origin https://github.com/example/remote-ci.git || fail "remote origin setup failed"
  printf '%s\n' "- lab - stub host (host: stub; root: $ROOT; home: $host; scope: tests; projects: repo; added 2026-01-01)" > "$dir/data/remote-homes.md"
  fm_write_meta "$dir/state/remote-ci.meta" "window=remote:remote-ci" "endpoint_task_id=remote-ci" "kind=ship" "mode=local-only" \
    "remote_host=stub" "remote_route=lab" "worktree=/remote-only/worktree" "project=/remote-only/project"
  fm_write_herdr_meta "$host/state/remote-ci.meta" 'fm-remote:w1:p1' 'kind=ship' 'harness=pi' "worktree=$host/worktree" "project=$host/projects/repo"
  printf 'paused: CI run 456 | owner=GitHub CI | recheck=2099-01-02T00:00Z\n' > "$dir/state/remote-ci.status"
  prime_status_seen "$dir/state" "$dir/state/remote-ci.status" || fail "priming remote status failed"

  cat > "$dir/fakebin/ssh" <<'SCRIPT'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "$1" = stub ] || exit 91
shift 2
args=$(printf '%s' "$4" | base64 --decode | tr '\000' '\n')
command=$(printf '%s\n' "$args" | head -1)
[ "$command" = fm-remote-worker-control.sh ] || exit 92
verb=$(printf '%s\n' "$args" | sed -n '2p')
task=$(printf '%s\n' "$args" | sed -n '3p')
extra=$(printf '%s\n' "$args" | sed -n '4p')
last=$(printf '%s\n' "$args" | sed -n '5p')
if [ "$verb" = fleet ] && [ -f "$CI_CASE/stop-after-retry" ] && [ -s "$CI_CASE/submitted" ]; then
  printf 'needs-decision: watched another poll after the remote doorbell landed\n' >> "$CI_CASE/state/probe.status"
fi
unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE
forward=("$verb")
[ -z "$task" ] || forward+=("$task")
[ -z "$extra" ] || forward+=("$extra")
[ -z "$last" ] || forward+=("$last")
FM_HOME="$CI_CASE/execution" "$CI_ROOT/bin/$command" "${forward[@]}"
SCRIPT
  cat > "$dir/fakebin/herdr" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'status --json') printf '%s\n' '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}' ;;
  'pane get') printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3" ;;
  'pane read') printf '%s\n' '╭────╮' '│    │' '╰────╯' ;;
  'pane send-text')
    [ "${FM_HOME:-}" = "$CI_CASE/execution" ] || exit 90
    printf '%s\n' "$4" >> "$CI_CASE/attempts"
    [ -e "$CI_CASE/allow-submit" ]
    ;;
  'pane send-keys') printf 'Enter\n' >> "$CI_CASE/submitted" ;;
  *) exit 1 ;;
esac
SCRIPT
  cat > "$dir/fakebin/gh-axi" <<'SCRIPT'
#!/usr/bin/env bash
[ "$1 $2" = 'api repos/example/remote-ci/actions/runs/456' ] || exit 1
case "$4" in
  .status) printf 'api_response:\n  body: completed\n' ;;
  .conclusion) printf 'api_response:\n  body: failure\n' ;;
  .run_attempt) printf '1\n' ;;
  *) exit 1 ;;
esac
SCRIPT
  chmod +x "$dir/fakebin/ssh" "$dir/fakebin/herdr" "$dir/fakebin/gh-axi"
}

remote_ci_watch() {
  local dir=$1 output=$2 pid
  CI_CASE="$dir" CI_ROOT="$ROOT" PATH="$dir/fakebin:$PATH" FM_SSH_BIN="$dir/fakebin/ssh" \
    FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$dir/state" \
    FM_REMOTE_FLEET_CACHE_SECS=0 FM_REMOTE_RING_GRACE=1 FM_REMOTE_RING_MAX="${3:-1}" \
    FM_POLL=1 FM_CHECK_INTERVAL=1 FM_SIGNAL_GRACE=1 FM_HEARTBEAT=999999 \
    "$WATCH" > "$output" 2>&1 &
  pid=$!
  wait_for_watcher_lock "$pid" "$dir/state" || fail "remote CI watcher did not take its lock"
  wait_for_exit "$pid" 300 || fail "remote CI watcher did not finish: $(cat "$output")"
}

ack_remote_ci_wake() {
  local dir=$1
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" PATH="$dir/fakebin:$PATH" \
    "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2> "$dir/drain.err" || fail "could not read the CI completion wake"
  FM_HOME="$dir" PATH="$dir/fakebin:$PATH" ack_drain_err "$dir/state" "$dir/drain.err" || fail "could not acknowledge the CI completion wake"
}

test_remote_ci_does_not_drop_a_failed_doorbell() {
  local dir inbox body
  dir=$(make_case wait-ci-remote-retry)
  make_remote_ci_case "$dir"
  inbox="$dir/execution/state/remote-ci.inbox"
  remote_ci_watch "$dir" "$dir/complete.out"
  assert_grep 'check: wait-ci: remote-ci CI run 456 completed in example/remote-ci' "$dir/complete.out" "the watcher did not find CI for a remote-only project"
  [ -f "$inbox/001.msg" ] || fail "the CI result was not recorded in the execution home"
  body=$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$inbox/001.msg")
  assert_contains "$body" "CI run 456 in example/remote-ci completed with conclusion failure." "remote worker did not get the CI result"
  assert_grep 'Firstmate instruction waiting' "$dir/attempts" "initial ring was not attempted on the remote worker"
  [ ! -s "$dir/submitted" ] || fail "the initial failure fixture actually submitted"
  : > "$dir/allow-submit"
  : > "$dir/stop-after-retry"
  ack_remote_ci_wake "$dir"
  remote_ci_watch "$dir" "$dir/retry.out"
  grep -Eq 'signal:.*probe' "$dir/retry.out" || fail "the watcher did not reach the poll after the successful retry: $(cat "$dir/retry.out")"
  [ "$(grep -c 'Firstmate instruction waiting' "$dir/attempts")" -eq 2 ] || fail "the watcher dropped or repeated the remote retry"
  [ -s "$dir/submitted" ] || fail "the retry did not submit the doorbell"
  [ ! -e "$inbox/002.msg" ] || fail "the watcher enqueued the same CI result again"
  pass "a failed initial remote CI doorbell is retried without repeating a submitted doorbell or duplicating the message"
}

test_remote_ci_does_not_retry_forever() {
  local dir inbox
  dir=$(make_case wait-ci-remote-exhausted)
  make_remote_ci_case "$dir"
  inbox="$dir/execution/state/remote-ci.inbox"
  remote_ci_watch "$dir" "$dir/complete.out"
  assert_grep 'check: wait-ci: remote-ci CI run 456 completed' "$dir/complete.out" "the CI completion wake was missing"
  ack_remote_ci_wake "$dir"
  remote_ci_watch "$dir" "$dir/exhausted.out" 2
  grep -Eq 'stale: remote:remote-ci.*2 doorbell delivery attempts' "$dir/exhausted.out" || fail "exhausted retries did not name the remote task: $(cat "$dir/exhausted.out")"
  [ "$(grep -c 'Firstmate instruction waiting' "$dir/attempts")" -eq 3 ] || fail "the initial attempt and both retries did not reach the remote pane"
  [ -f "$inbox/001.msg" ] && [ ! -e "$inbox/002.msg" ] || fail "retry exhaustion lost or duplicated the CI result"
  [ ! -s "$dir/submitted" ] || fail "the exhausted failure fixture actually submitted"
  pass "a remote CI doorbell that never lands wakes the supervisor when the retry budget is spent"
}

test_remote_ci_retry_does_not_ring_an_acknowledged_record() {
  local dir inbox result
  dir=$(make_case wait-ci-remote-ack)
  make_remote_ci_case "$dir"
  inbox="$dir/execution/state/remote-ci.inbox"
  remote_ci_watch "$dir" "$dir/complete.out"
  [ -f "$inbox/001.msg" ] || fail "the completion was missing from the execution inbox"
  mv "$inbox/001.msg" "$inbox/handled/" || fail "the worker could not acknowledge the record"
  : > "$dir/allow-submit"
  result=$(CI_CASE="$dir" CI_ROOT="$ROOT" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/execution" \
    "$ROOT/bin/fm-remote-worker-control.sh" ring-record remote-ci 001.msg) || fail "a stale retry was not accepted as a no-op"
  [ "$result" = ring=0 ] || fail "the stale retry did not report that no more retries were needed"
  [ "$(grep -c 'Firstmate instruction waiting' "$dir/attempts")" -eq 1 ] || fail "a stale fleet result re-rang the acknowledged record"
  [ ! -s "$dir/submitted" ] || fail "a retry typed after acknowledgement"
  pass "an acknowledgement ends remote CI retries even when a stale fleet read schedules one more ring"
}

test_unchanged_log_is_not_folded_again() {
  local dir state probe items appended
  dir=$(make_case wait-unchanged); state="$dir/state"; probe="$dir/fold-probe"
  {
    printf 'working [at=1792700000]: setup\n'
    printf 'blocked [key=cred] [at=1792800000]: no token | owner=captain | recheck=2026-10-26T08:00Z\n'
  } > "$state/t.status"
  items=$(FM_OPEN_DECISIONS_READ_PROBE="$probe" scan "$state") || fail "the first scan failed"
  [ "$(cut -f2 "$probe")" = "$(wc -c < "$state/t.status" | tr -d ' ')" ] \
    || fail "the first scan did not fold the whole log once: $(cat "$probe")"
  : > "$probe"
  items=$(FM_OPEN_DECISIONS_READ_PROBE="$probe" scan "$state") || fail "the second scan failed"
  [ ! -s "$probe" ] || fail "a log with no new line was folded again: $(cat "$probe")"
  assert_contains "$(reasons "$items")" "wait overdue: t blocked waiting on captain, recheck 2026-10-26T08:00Z passed 1h 0m ago: no token" \
    "the open blocker was lost when its log was not folded again"
  appended='resolved [key=cred] [at=1793000000]: token granted'
  printf '%s\n' "$appended" >> "$state/t.status"
  items=$(FM_OPEN_DECISIONS_READ_PROBE="$probe" scan "$state") || fail "the scan after an append failed"
  [ "$(cut -f2 "$probe")" = "$(( ${#appended} + 1 ))" ] \
    || fail "the scan after an append folded more than the appended line: $(cat "$probe")"
  [ -z "$items" ] || fail "a blocker resolved by an appended line was still raised: $items"
  pass "a scan folds only the lines appended since the last one"
}

test_older_line_flagged_once_and_still_read() {
  local dir state items until
  dir=$(make_case wait-older); state="$dir/state"
  printf 'working: setup\npaused: awaiting external CI until 2026-10-26T12:00Z\n' > "$state/t.status"
  printf 'blocked: launched in primary checkout\n' > "$state/u.status"
  items=$(scan "$state") || fail "the scan failed on older undated lines"
  assert_contains "$(reasons "$items")" "wait names no owner or recheck date: t paused: awaiting external CI until 2026-10-26T12:00Z" "an older paused line was not flagged as undated"
  assert_contains "$(reasons "$items")" "wait names no owner or recheck date: u blocked: launched in primary checkout" "an older blocked line was not flagged as undated"
  record_all "$state" "$items"
  items=$(scan "$state") || fail "the rescan failed"
  [ -z "$items" ] || fail "an older undated line was flagged twice: $items"
  status_is_paused "$(status_declared_wait_line "$state/t.status")" || fail "the older line no longer reads as a declared wait"
  until=$(status_paused_until "$(status_declared_wait_line "$state/t.status")") || fail "the older line's until time is no longer read"
  [ "$until" = 1793016000 ] || fail "the older line's until time changed: $until"
  pass "an older undated line is flagged once and keeps its existing reading"
}

test_unverified_recovery_does_not_forward_routine_signals_with_an_unrelated_approval() {
  local dir state pid
  dir=$(make_case progress-unavailable); state="$dir/state"
  printf 'kind=ship\n' > "$state/a.meta"
  printf 'working: validating revision B | owner=worker | recheck=2020-01-01T00:00Z\n' > "$state/a.status"
  touch "$state/a.turn-ended"
  printf 'needs-decision [key=approval] [at=%s]: approve release\n' "$(date +%s)" > "$state/b.status"
  touch "$state/.last-heartbeat"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_POLL=1 \
    FM_SIGNAL_GRACE=0 FM_HEARTBEAT=999999 "$WATCH" > "$dir/watch.out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null || true; fail "the approval was not delivered"; }
  grep -F 'declared progress deadline passed' "$state/.wake-queue" >/dev/null || fail "missing recovery blocker"
  grep -F 'b.status' "$state/.wake-queue" >/dev/null || fail "lost the unrelated approval"
  if grep -F 'a.turn-ended' "$state/.wake-queue" >/dev/null || grep -F 'a.status' "$state/.wake-queue" >/dev/null; then
    fail "the routine pair was also forwarded"
  fi
  pass "one recovery blocker preserves an unrelated approval without forwarding routine signals"
}

test_watcher_raises_overdue_wait() {
  local dir state out pid day
  dir=$(make_case wait-watcher); state="$dir/state"
  day=$(utc_day "$(( $(date +%s) - 3 * 86400 ))")
  printf 'paused [at=1792800000]: release cut | owner=daily-release workflow | recheck=%s\n' "$day" > "$state/t.status"
  prime_status_seen "$state" "$state/t.status" || fail "priming the already-surfaced marker failed"
  out="$dir/watch.out"
  rm -f "$state/.last-check"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null || true; fail "the watcher did not exit on an overdue wait: $(cat "$out")"; }
  grep -F "check: wait-declaration: wait overdue: t paused waiting on daily-release workflow, recheck $day passed" "$out" >/dev/null \
    || fail "the watcher did not raise the overdue wait: $(cat "$out")"
  pass "the watcher raises an overdue wait through the real entry point"
}

test_no_mistakes_wait_is_not_silenced_by_a_distant_recheck() {
  local dir state items text
  dir=$(make_case wait-agent-bound); state="$dir/state"
  printf 'paused [at=1793000000]: no-mistakes drive waits for its next gate or CI verdict | owner=no-mistakes | recheck=2026-10-26T12:14Z\n' > "$state/a.status"
  printf 'paused [at=1793000000]: no-mistakes resolving rebase conflict | owner=no-mistakes pipeline | recheck=2026-10-26T12:32Z\n' > "$state/b.status"
  printf 'paused [at=1793000000]: my test run | owner=me | recheck=2026-10-28T00:00Z\n' > "$state/c.status"
  items=$(scan "$state") || fail "the first-sight scan failed"
  [ -z "$items" ] || fail "an agent-side wait was raised on first sight: $items"
  items=$(scan_wait_declarations "$state" "$((NOW + 1199))") || fail "the scan before the bound failed"
  [ -z "$items" ] || fail "an agent-side wait was raised before its bound: $items"
  items=$(scan_wait_declarations "$state" "$((NOW + 1200))") || fail "the scan at the bound failed"
  text=$(reasons "$items")
  assert_contains "$text" "wait overdue: a paused waiting on no-mistakes, still standing 20m after first seen, past the 20m limit for a no-mistakes, pipeline or agent wait (declared recheck 2026-10-26T12:14Z): no-mistakes drive waits for its next gate or CI verdict" \
    "a no-mistakes wait with a recheck hours out was not raised at the bound"
  assert_contains "$text" "wait overdue: b paused waiting on no-mistakes pipeline, still standing 20m" "a pipeline wait was not raised at the bound"
  assert_contains "$text" "wait overdue: c paused waiting on me, still standing 20m" "the worker's own wait was not raised at the bound"
  [ "$(printf '%s\n' "$items" | while IFS= read -r item; do wait_declaration_item_bounded_task "$item" && printf '\n'; done | sort | tr '\n' ' ')" = "a b c " ] \
    || fail "the bounded items did not name their tasks: $items"
  pass "a no-mistakes, pipeline or agent wait is raised at the bound whatever recheck it names"
}

test_ci_wait_naming_its_run_keeps_its_declared_recheck() {
  local dir state items
  dir=$(make_case wait-ci-bound); state="$dir/state"
  printf 'paused [at=1793000000]: CI run 123456 | owner=GitHub CI | recheck=2026-10-26T12:32Z\n' > "$state/a.status"
  printf 'paused [at=1793000000]: no-mistakes CI step, CI run 123456 | owner=no-mistakes CI | recheck=2026-10-26T12:32Z\n' > "$state/b.status"
  printf 'paused [at=1793000000]: release cut | owner=daily-release workflow | recheck=2026-10-26T12:32Z\n' > "$state/c.status"
  scan "$state" >/dev/null || fail "the first-sight scan failed"
  items=$(scan_wait_declarations "$state" "$((NOW + 1200))") || fail "the scan at the bound failed"
  [ -z "$items" ] || fail "a CI wait naming its run or an outside wait was cut to the agent bound: $items"
  items=$(scan_wait_declarations "$state" "$((NOW + 3 * 3600 + 1920))") || fail "the scan after the recheck failed"
  [ "$(printf '%s\n' "$items" | grep -c '^overdue')" -eq 3 ] || fail "the declared recheck no longer raises these waits: $items"
  pass "a CI wait naming its run id, and a wait owned outside the agent, keep their declared recheck"
}

test_redeclared_agent_wait_does_not_inherit_old_first_sight() {
  local dir state items
  dir=$(make_case wait-agent-redeclared); state="$dir/state"
  printf 'paused [at=1793000000]: nm run | owner=no-mistakes | recheck=2026-10-28T00:00Z\n' > "$state/t.status"
  scan "$state" >/dev/null || fail "the first-sight scan failed"
  printf 'paused [at=1793001000]: nm run, second round | owner=no-mistakes | recheck=2026-10-28T00:00Z\n' >> "$state/t.status"
  scan_wait_declarations "$state" "$((NOW + 1000))" >/dev/null || fail "the redeclared scan failed"
  items=$(scan_wait_declarations "$state" "$((NOW + 1200))") || fail "the scan at the old bound failed"
  [ -z "$items" ] || fail "a fresh paused line inherited the bound of the line it replaced: $items"
  items=$(scan_wait_declarations "$state" "$((NOW + 2200))") || fail "the scan at the new bound failed"
  assert_contains "$(reasons "$items")" "nm run, second round" "the fresh paused line was not raised at its own bound"
  printf 'working [at=1793002000]: resumed\n' >> "$state/t.status"
  scan_wait_declarations "$state" "$((NOW + 2300))" >/dev/null || fail "the scan after clearing failed"
  if compgen -G "$state/.wait-flag-*" >/dev/null; then
    fail "a first-sight marker outlived its wait: $(ls -a "$state")"
  fi
  pass "a fresh paused line starts its own bound and its marker goes when the wait clears"
}

seed_first_seen() {  # <state> <task> <age>
  wait_first_seen "$1" "$2" "$(status_declared_wait_line "$1/$2.status")" "$(( $(date +%s) - $3 ))" >/dev/null
}

bounded_wait_watch_case() {  # <name> <axi-status-toon> [status-line] -> case dir, after the watcher nudged once with no supervisor wake
  local dir state out pid wt i
  dir=$(make_case "$1"); state="$dir/state"; wt="$dir/wt"
  mkdir -p "$dir/config" "$wt"
  : > "$dir/config/wait-no-turns"
  git -C "$wt" init -q
  git -C "$wt" symbolic-ref HEAD refs/heads/fm/stall
  fm_write_herdr_meta "$state/t.meta" "sess:w1:p1" "kind=ship" "harness=pi" "worktree=$wt"
  cat > "$dir/fakebin/herdr" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'status --json') printf '%s\n' '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}' ;;
  'pane get') printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3" ;;
  'pane read') printf '%s\n' '╭────╮' '│    │' '╰────╯' ;;
  'pane send-text') printf '%s' "$4" >> "$FM_SEND_LOG" ;;
  'pane send-keys') : ;;
  *) exit 1 ;;
esac
SCRIPT
  printf '%s\n' "$2" > "$dir/axi-status.toon"
  cat > "$dir/fakebin/no-mistakes" <<SCRIPT
#!/usr/bin/env bash
[ "\$*" = 'axi status' ] || exit 1
cat '$dir/axi-status.toon'
SCRIPT
  chmod +x "$dir/fakebin/herdr" "$dir/fakebin/no-mistakes"
  if [ -n "${3:-}" ]; then
    printf '%s\n' "$3" > "$state/t.status"
  else
    printf 'paused [at=1793000000]: no-mistakes drive waits for its next gate or CI verdict | owner=no-mistakes | recheck=2099-01-02T00:00Z\n' > "$state/t.status"
  fi
  prime_status_seen "$state" "$state/t.status" || fail "priming status failed"
  seed_first_seen "$state" t 1300
  rm -f "$state/.last-check"
  out="$dir/watch.out"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -f "$state/t.inbox/001.msg" ]; do sleep 0.1; i=$((i + 1)); done
  [ -f "$state/t.inbox/001.msg" ] || { kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fail "the worker got no nudge: $(ls -a "$state" 2>/dev/null; cat "$out")"; }
  sleep 2
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  else
    wait "$pid" 2>/dev/null || true
    fail "the watcher woke the supervisor on the first overdue sight instead of nudging only: $(cat "$out")"
  fi
  printf '%s\n' "$dir"
}

bounded_wait_escalate() {  # <case dir> -> run the watcher again after the second window, expecting a supervisor wake
  local dir=$1 state="$1/state" out="$1/watch-escalate.out" pid sig nudge f
  nudge=
  for f in "$state"/.wait-nudge-t--*; do [ -e "$f" ] || continue; nudge=$f; break; done
  [ -n "$nudge" ] || fail "no nudge marker to age: $(ls -a "$state")"
  sig=$(cut -d: -f1 < "$nudge") || fail "could not read the nudge marker"
  printf '%s:1' "$sig" > "$nudge" || fail "could not age the nudge marker"
  rm -f "$state/.last-check" "$state/.watcher-down"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SEND_LOG="$dir/send.log" FM_SEND_SETTLE=0 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null || true; fail "the watcher did not escalate after the second window: $(cat "$out")"; }
  printf '%s\n' "$out"
}

bounded_wait_inbox_body() {  # <case dir>
  [ -f "$1/state/t.inbox/001.msg" ] || fail "the worker got no steer: $(ls -a "$1/state")"
  bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$1/state/t.inbox/001.msg"
}

test_watcher_does_not_leave_a_runless_no_mistakes_wait_silent() {
  local dir body out
  dir=$(bounded_wait_watch_case wait-bound-no-run "$(printf 'current_branch: fm/stall\nruns_on_current_branch: 0\n')")
  assert_no_grep 'check: wait-declaration:' "$dir/watch.out" "the first overdue sight woke the supervisor instead of nudging only"
  body=$(bounded_wait_inbox_body "$dir")
  assert_contains "$body" "recheck 2099-01-02T00:00Z" "the nudge did not name the overdue recheck"
  assert_contains "$body" "run no-mistakes axi status and act" "the nudge did not tell the worker to run no-mistakes axi status and act"
  assert_contains "$body" "no no-mistakes run exists for branch fm/stall" "the worker steer did not say the branch has no run"
  assert_contains "$(cat "$dir/send.log")" "Firstmate instruction waiting" "the worker doorbell was not rung"
  [ ! -e "$dir/state/t.inbox/002.msg" ] || fail "the first overdue sight sent more than one nudge"
  out=$(bounded_wait_escalate "$dir")
  assert_contains "$(cat "$out")" "check: wait-declaration: wait overdue: t paused waiting on no-mistakes, still standing" "the unchanged wait did not escalate after the second window: $(cat "$out")"
  assert_contains "$(cat "$out")" "; no no-mistakes run exists for branch fm/stall" "the escalation did not say the branch has no run: $(cat "$out")"
  [ ! -e "$dir/state/t.inbox/002.msg" ] || fail "the escalation sent a second nudge"
  pass "a wait on no-mistakes with no run for the branch nudges once, then reaches firstmate after the second window"
}

test_watcher_does_not_leave_a_wait_on_a_parked_gate_silent() {
  local dir body toon
  toon=$(cat <<'EOF'
run:
  id: "01REVIEWPARKED01"
  branch: fm/stall
  status: awaiting_approval
  awaiting_agent: parked 61m2s
  head: "abc1234"
  pr: ""
  findings[1]{id,severity,file,line,action,description}:
    r1,warning,a.go,,auto-fix,ignored error
gate: review
EOF
)
  dir=$(bounded_wait_watch_case wait-bound-parked "$toon")
  local out
  assert_no_grep 'check: wait-declaration:' "$dir/watch.out" "the first overdue sight woke the supervisor instead of nudging only"
  body=$(bounded_wait_inbox_body "$dir")
  assert_contains "$body" "recheck 2099-01-02T00:00Z" "the nudge did not name the overdue recheck"
  assert_contains "$body" "run no-mistakes axi status and act" "the nudge did not tell the worker to run no-mistakes axi status and act"
  assert_contains "$body" "parked at review waiting on the agent" "the worker steer did not name the parked gate"
  [ ! -e "$dir/state/t.inbox/002.msg" ] || fail "the first overdue sight sent more than one nudge"
  out=$(bounded_wait_escalate "$dir")
  assert_contains "$(cat "$out")" "; no-mistakes run 01REVIEWPARKED01 for branch fm/stall is parked at review waiting on the agent" "the escalation did not name the parked gate: $(cat "$out")"
  [ ! -e "$dir/state/t.inbox/002.msg" ] || fail "the escalation sent a second nudge"
  pass "a wait on no-mistakes whose run is parked at a gate nudges once, then reaches firstmate after the second window"
}

test_agent_overdue_nudges_once_before_escalating() {
  local dir body out past
  past='paused [at=1793000000]: no-mistakes drive waits for its next gate | owner=no-mistakes | recheck=2000-01-01T00:00Z'
  dir=$(bounded_wait_watch_case wait-declared-past "$(printf 'current_branch: fm/stall\nruns_on_current_branch: 0\n')" "$past")
  assert_no_grep 'check: wait-declaration:' "$dir/watch.out" "a declared-past recheck woke the supervisor instead of nudging only"
  body=$(bounded_wait_inbox_body "$dir")
  assert_contains "$body" "recheck 2000-01-01T00:00Z" "the nudge did not name the overdue recheck"
  assert_contains "$body" "run no-mistakes axi status and act" "the nudge did not tell the worker to run no-mistakes axi status and act"
  [ ! -e "$dir/state/t.inbox/002.msg" ] || fail "a declared-past recheck sent more than one nudge"
  out=$(bounded_wait_escalate "$dir")
  assert_contains "$(cat "$out")" "check: wait-declaration: wait overdue: t paused waiting on no-mistakes, recheck 2000-01-01T00:00Z passed" "the unchanged wait did not escalate after the second window: $(cat "$out")"
  [ ! -e "$dir/state/t.inbox/002.msg" ] || fail "the escalation sent a second nudge"
  pass "a worker whose declared recheck passed gets exactly one nudge and no supervisor wake until the second window"
}

test_watcher_does_not_raise_a_held_choice_before_an_independent_blocker() {
  local dir state out pid
  dir=$(make_case wait-matching-captain); state="$dir/state"; out="$dir/watch.out"
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  {
    printf 'blocked [key=review] [at=1793000000]: approve the review exception | owner=firstmate | recheck=2000-01-01T00:00Z\n'
    printf 'blocked [key=credentials] [at=1793000001]: missing credentials | owner=firstmate | recheck=2000-01-01T00:00Z\n'
  } > "$state/review.status"
  FM_HOME="$dir" "$ROOT/bin/fm-captain-hold.sh" hold review --title Review \
    --reason 'Approve the review exception?' >/dev/null || fail "could not record the captain call"
  prime_status_seen "$state" "$state/review.status" || fail "could not mark the earlier status presented"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" \
    FM_STALLED_QA_ESCALATE_SECS=999999999 FM_POLL=1 FM_CHECK_INTERVAL=1 \
    FM_SIGNAL_GRACE=1 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 200 || { kill "$pid" 2>/dev/null || true; fail "watcher did not raise the independent blocker: $(cat "$out")"; }
  grep -Eq '^check: wait-declaration:.*missing credentials' "$out" \
    || fail "the old timer preempted the independent blocker: $(cat "$out")"
  assert_no_grep 'approve the review exception' "$out" "the retired timer still raised the held choice"
  pass "the held review timer cannot preempt the independent blocker"
}

make_wait_ci_pr_fakes() {  # <case-dir> -> fake gh + gh-axi reading recorded fixtures from the environment
  local dir=$1
  mkdir -p "$dir/fakebin"
  cat > "$dir/fakebin/gh" <<'SCRIPT'
#!/usr/bin/env bash
q=
prev=
for a in "$@"; do
  if [ "$prev" = "-q" ]; then q=$a; fi
  prev=$a
done
case "$*" in
  *'pr view'*'pull/160'*) src="$WAIT_CI_PR_160_JSON" ;;
  *'pr view'*'pull/161'*) src="$WAIT_CI_PR_161_JSON" ;;
  *'pr list'*'fm/low'*) src="$WAIT_CI_PR_LIST_160_JSON" ;;
  *'pr list'*'fm/high'*) src="$WAIT_CI_PR_LIST_161_JSON" ;;
  *) exit 1 ;;
esac
if [ -n "$q" ]; then jq -r "$q" "$src"; else cat "$src"; fi
SCRIPT
  cat > "$dir/fakebin/gh-axi" <<'SCRIPT'
#!/usr/bin/env bash
expr=
prev=
for a in "$@"; do
  if [ "$prev" = "--jq" ]; then expr=$a; fi
  prev=$a
done
case "$*" in
  *'actions/runs?head_sha='*'.total_count'*)
    result=$(jq -r "$expr" "$WAIT_CI_RUNS_JSON") || exit 1
    printf 'api_response:\n  body: %s\n' "$result" ;;
  *) exit 1 ;;
esac
SCRIPT
  chmod +x "$dir/fakebin/gh" "$dir/fakebin/gh-axi"
}

test_conflicting_pr_does_not_leave_ci_wait_silent() {
  local dir state items msg reason
  command -v jq >/dev/null 2>&1 || fail "jq is required to evaluate the recorded gh fixture"
  dir=$(make_case wait-ci-pr-conflict); state=$dir/state
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/example/repo.git
  printf 'project=%s\nbranch=%s\n' "$dir" "fm/low" > "$state/t.meta"
  printf 'paused [at=1793000000]: waiting on CI for the branch | owner=CI | recheck=2030-01-02T00:00Z\n' > "$state/t.status"
  make_wait_ci_pr_fakes "$dir"
  seed_first_seen "$state" t 600
  items=$(WAIT_CI_PR_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/160-conflicting.json" \
    WAIT_CI_PR_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/161-clean.json" \
    WAIT_CI_PR_LIST_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-160.json" \
    WAIT_CI_PR_LIST_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-161.json" \
    WAIT_CI_RUNS_JSON="$ROOT/tests/fixtures/wait-ci-pr/runs-empty.json" \
    PATH="$dir/fakebin:$PATH" scan_wait_ci_pr_blocked "$state") || fail "the blocked-PR scan failed"
  assert_contains "$items" "$(printf 't\texample/repo\t160\tconflict')" "the conflicting PR ends the CI wait"
  assert_not_contains "$items" 'no-runs' "a conflicting PR is not reported as missing runs"
  msg=$(wait_ci_blocked_message conflict example/repo 160 aaaabbbbccccddddeeeeffff0000111122223333 main) || fail "the conflict message failed"
  assert_contains "$msg" "CONFLICTING with base main" "the message names the conflict with the base"
  assert_contains "$msg" "Rebase onto origin/main and push" "the message names the rebase next step"
  reason=$(wait_ci_blocked_reason conflict t example/repo 160 aaaabbbbccccddddeeeeffff0000111122223333 main) || fail "the conflict wake reason failed"
  assert_contains "$reason" "check: wait-ci:" "the orchestrator wake carries the wait-ci check"
  assert_contains "$reason" "Rebase onto origin/main and push" "the wake names the rebase next step"
  pass "a conflicting PR does not leave the CI wait silent"
}

test_missing_ci_run_after_grace_does_not_leave_ci_wait_silent() {
  local dir state items msg reason
  command -v jq >/dev/null 2>&1 || fail "jq is required to evaluate the recorded gh fixture"
  dir=$(make_case wait-ci-pr-no-runs); state=$dir/state
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/example/repo.git
  printf 'project=%s\n' "$dir" > "$state/t.meta"
  printf 'paused [at=1793000000]: waiting on CI https://github.com/example/repo/pull/161 | owner=CI | recheck=2030-01-02T00:00Z\n' > "$state/t.status"
  printf 'project=%s\n' "$dir" > "$state/t2.meta"
  printf 'paused [at=1793000000]: waiting on CI https://github.com/example/repo/pull/161 | owner=CI | recheck=2030-01-02T00:00Z\n' > "$state/t2.status"
  make_wait_ci_pr_fakes "$dir"
  seed_first_seen "$state" t 600
  items=$(WAIT_CI_PR_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/160-conflicting.json" \
    WAIT_CI_PR_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/161-clean.json" \
    WAIT_CI_PR_LIST_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-160.json" \
    WAIT_CI_PR_LIST_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-161.json" \
    WAIT_CI_RUNS_JSON="$ROOT/tests/fixtures/wait-ci-pr/runs-empty.json" \
    PATH="$dir/fakebin:$PATH" scan_wait_ci_pr_blocked "$state") || fail "the blocked-PR scan failed"
  assert_contains "$items" "$(printf 't\texample/repo\t161\tno-runs')" "the runless head ends the CI wait after the grace period"
  assert_not_contains "$items" 't2' "a young wait stays silent inside the grace period"
  msg=$(wait_ci_blocked_message no-runs example/repo 161 1111222233334444555566667777888899990000 main) || fail "the no-runs message failed"
  assert_contains "$msg" "No CI runs exist" "the message names the missing runs"
  assert_contains "$msg" "Rebase onto origin/main and push" "the message names the rebase next step"
  reason=$(wait_ci_blocked_reason no-runs t example/repo 161 1111222233334444555566667777888899990000 main) || fail "the no-runs wake reason failed"
  assert_contains "$reason" "has no CI runs for its head" "the wake names the missing runs"
  pass "a missing CI run after the grace period does not leave the CI wait silent"
}

test_stacked_pr_reports_lower_conflict_not_upper_missing_ci() {
  local dir state items hline msg
  command -v jq >/dev/null 2>&1 || fail "jq is required to evaluate the recorded gh fixture"
  dir=$(make_case wait-ci-pr-stack); state=$dir/state
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/example/repo.git
  printf 'project=%s\nbranch=%s\n' "$dir" "fm/low" > "$state/low.meta"
  printf 'paused [at=1793000000]: waiting on CI for the lower branch | owner=CI | recheck=2030-01-02T00:00Z\n' > "$state/low.status"
  printf 'project=%s\nbranch=%s\n' "$dir" "fm/high" > "$state/high.meta"
  printf 'paused [at=1793000000]: waiting on CI for the upper branch | owner=CI | recheck=2030-01-02T00:00Z\n' > "$state/high.status"
  make_wait_ci_pr_fakes "$dir"
  seed_first_seen "$state" low 600
  seed_first_seen "$state" high 600
  items=$(WAIT_CI_PR_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/160-conflicting.json" \
    WAIT_CI_PR_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/161-clean.json" \
    WAIT_CI_PR_LIST_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-160.json" \
    WAIT_CI_PR_LIST_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-161.json" \
    WAIT_CI_RUNS_JSON="$ROOT/tests/fixtures/wait-ci-pr/runs-empty.json" \
    PATH="$dir/fakebin:$PATH" scan_wait_ci_pr_blocked "$state") || fail "the blocked-PR scan failed"
  assert_contains "$items" "$(printf 'low\texample/repo\t160\tconflict')" "the lower conflict ends its own wait"
  assert_contains "$items" "$(printf 'high\texample/repo\t161\tstack')" "the upper wait reports the stack conflict"
  assert_not_contains "$items" 'no-runs' "the upper wait is not reported as missing CI"
  hline=$(printf '%s\n' "$items" | grep '^high')
  printf '%s\n' "$hline" | grep -q "$(printf '\t160$')" || fail "the upper wait names the lower PR: $hline"
  msg=$(wait_ci_blocked_message stack example/repo 161 1111222233334444555566667777888899990000 main 160) || fail "the stack message failed"
  assert_contains "$msg" "waits on stacked PR #160" "the message names the lower conflict"
  assert_contains "$msg" "Rebase onto origin/main" "the message names the rebase next step"
  pass "a stacked PR reports the lower conflict, not upper missing CI"
}

test_present_ci_runs_do_not_end_ci_wait() {
  local dir state items
  command -v jq >/dev/null 2>&1 || fail "jq is required to evaluate the recorded gh fixture"
  dir=$(make_case wait-ci-pr-runs-present); state=$dir/state
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/example/repo.git
  printf 'project=%s\n' "$dir" > "$state/t.meta"
  printf 'paused [at=1793000000]: waiting on CI https://github.com/example/repo/pull/161 | owner=CI | recheck=2030-01-02T00:00Z\n' > "$state/t.status"
  make_wait_ci_pr_fakes "$dir"
  seed_first_seen "$state" t 600
  items=$(WAIT_CI_PR_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/160-conflicting.json" \
    WAIT_CI_PR_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/161-clean.json" \
    WAIT_CI_PR_LIST_160_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-160.json" \
    WAIT_CI_PR_LIST_161_JSON="$ROOT/tests/fixtures/wait-ci-pr/pr-list-161.json" \
    WAIT_CI_RUNS_JSON="$ROOT/tests/fixtures/wait-ci-pr/runs-present.json" \
    PATH="$dir/fakebin:$PATH" scan_wait_ci_pr_blocked "$state") || fail "the blocked-PR scan failed"
  [ -z "$items" ] || fail "a head with runs must not end the wait: $items"
  pass "present CI runs do not end the CI wait"
}

test_watcher_does_not_raise_a_held_choice_before_an_independent_blocker
test_bare_date_does_not_raise_before_utc_day_ends

test_accepted_shape_quiet_before_recheck
test_refused_shape_flagged
test_overdue_raised_with_owner_and_time
test_cleared_wait_quiet
test_raised_once_then_rearmed_by_redeclaration
test_overdue_reminder_does_not_stop_after_first_wake
test_ci_owner_without_run_id_is_flagged
test_ci_run_completion_does_not_wake_for_in_progress
test_completed_ci_failure_reaches_worker_once
test_rerun_of_a_completed_ci_run_does_not_leave_the_worker_waiting
test_ci_run_reference_with_a_hash_or_colon_is_not_ignored
test_remote_ci_does_not_drop_a_failed_doorbell
test_remote_ci_does_not_retry_forever
test_remote_ci_retry_does_not_ring_an_acknowledged_record
test_unchanged_log_is_not_folded_again
test_older_line_flagged_once_and_still_read
test_unverified_recovery_does_not_forward_routine_signals_with_an_unrelated_approval
test_watcher_raises_overdue_wait
test_no_mistakes_wait_is_not_silenced_by_a_distant_recheck
test_ci_wait_naming_its_run_keeps_its_declared_recheck
test_redeclared_agent_wait_does_not_inherit_old_first_sight
test_watcher_does_not_leave_a_runless_no_mistakes_wait_silent
test_watcher_does_not_leave_a_wait_on_a_parked_gate_silent
test_agent_overdue_nudges_once_before_escalating
test_conflicting_pr_does_not_leave_ci_wait_silent
test_missing_ci_run_after_grace_does_not_leave_ci_wait_silent
test_stacked_pr_reports_lower_conflict_not_upper_missing_ci
test_present_ci_runs_do_not_end_ci_wait
