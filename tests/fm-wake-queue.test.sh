#!/usr/bin/env bash
# tests/fm-wake-queue.test.sh - wake-queue losslessness (the queue safety matrix):
# concurrent append/drain, bounded structural enrichment and presentation-lock
# waits, interruption safety, signal catch-up while no watcher runs, stale/check enqueue-before-suppressor
# ordering, atomic double-drain, duplicate collapse, and liveness assertion.
# Nothing is lost and nothing is double-consumed. General watcher/lock liveness
# lives in fm-watcher-lock.test.sh; daemon classification/injection in
# fm-daemon.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
GUARD="$ROOT/bin/fm-guard.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-tests)


test_branch_grant_requires_lock_acquisition() {
  local dir fixture state action outcome rc
  local -a args
  dir=$(make_case grant-lock-failure)
  fixture="$dir/bin"
  mkdir -p "$fixture"
  cp "$GRANT" "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-path-lib.sh" "$fixture/"
  # Inject only the acquire result in this disposable copy. Keep real owner
  # validation, grant mutations, and pid-guarded lock release in use.
  cat >> "$fixture/fm-wake-lib.sh" <<'SH'
fm_lock_acquire_wait() {
  printf 'acquire\n' >> "$STATE/acquire.log"
  [ "${FM_GRANT_FAIL_ACQUIRE:-0}" = 0 ] || return 2
  fm_lock_try_acquire "$1"
}
SH
  for outcome in failure success; do
    for action in release deactivate activate publish; do
      state="$dir/$outcome-$action"
      mkdir -p "$state"
      FM_STATE_OVERRIDE="$state" bash "$GRANT" activate "$$" existing \
        || fail "could not seed $action owner"
      printf '1\n' > "$state/.branch-eligible-rows"
      printf '1\t1\tsignal\ttask.status\tsignal: task\n' > "$state/.wake-queue"
      cp "$state/.branch-eligible-owner" "$state/owner.before"
      cp "$state/.branch-eligible-rows" "$state/rows.before"
      case "$action" in
        release) args=(release existing) ;;
        deactivate) args=(deactivate "$$" existing) ;;
        activate) args=(activate "$$" replacement) ;;
        publish) args=(publish existing 1) ;;
      esac
      if [ "$outcome" = failure ]; then
        # A foreign live holder must survive both the command and its EXIT trap.
        mkdir "$state/.wake-queue.lock"
        printf '%s\n' "$$" > "$state/.wake-queue.lock/pid"
        FM_STATE_OVERRIDE="$state" FM_GRANT_FAIL_ACQUIRE=1 \
          bash "$fixture/fm-wake-grant.sh" "${args[@]}"
        rc=$?
        [ "$rc" -ne 0 ] || fail "$action returned success after failed lock acquisition"
        cmp -s "$state/owner.before" "$state/.branch-eligible-owner" \
          || fail "$action changed the owner after failed lock acquisition"
        cmp -s "$state/rows.before" "$state/.branch-eligible-rows" \
          || fail "$action changed rows after failed lock acquisition"
        [ "$(cat "$state/.wake-queue.lock/pid")" = "$$" ] \
          || fail "$action released another owner's lock"
      else
        # Publication must also work when it needs to install a new snapshot.
        [ "$action" != publish ] || rm "$state/.branch-eligible-rows"
        FM_STATE_OVERRIDE="$state" FM_GRANT_FAIL_ACQUIRE=0 \
          bash "$fixture/fm-wake-grant.sh" "${args[@]}" \
          || fail "$action failed after successful lock acquisition"
        [ ! -e "$state/.wake-queue.lock" ] && [ ! -L "$state/.wake-queue.lock" ] \
          || fail "$action retained its acquired lock"
        case "$action" in
          release)
            [ ! -e "$state/.branch-eligible-rows" ] \
              || fail "release did not remove rows"
            cmp -s "$state/owner.before" "$state/.branch-eligible-owner" \
              || fail "release changed ownership" ;;
          deactivate)
            [ ! -e "$state/.branch-eligible-rows" ] && [ ! -e "$state/.branch-eligible-owner" ] \
              || fail "deactivate did not remove grant records" ;;
          activate)
            [ ! -e "$state/.branch-eligible-rows" ] \
              && [ "$(tail -n 1 "$state/.branch-eligible-owner")" = replacement ] \
              || fail "activate did not replace ownership" ;;
          publish)
            cmp -s "$state/rows.before" "$state/.branch-eligible-rows" \
              || fail "publish did not install rows"
            cmp -s "$state/owner.before" "$state/.branch-eligible-owner" \
              || fail "publish changed ownership" ;;
        esac
      fi
      [ "$(cat "$state/acquire.log")" = acquire ] \
        || fail "$action did not exercise lock acquisition"
      set -- "$state"/.branch-eligible-*.tmp.*
      [ ! -e "$1" ] || fail "$action leaked a temporary grant record"
      pass "branch grant $action lock acquisition: $outcome"
    done
  done
}


test_concurrent_append_and_drain() {
  local dir state out1 out2 pids i pid count unique malformed sequence generation
  dir=$(make_case concurrent)
  state="$dir/state"
  out1="$dir/drain-one.out"
  out2="$dir/drain-two.out"
  pids=
  i=1
  while [ "$i" -le 40 ]; do
    append_wake "$state" signal "status-$i" "signal: $state/status-$i.status" &
    pids="$pids $!"
    i=$((i + 1))
  done
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out1" &
  pids="$pids $!"
  for pid in $pids; do
    wait "$pid" || fail "concurrent append/drain subprocess failed"
  done
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out2" 2> "$dir/drain-two.err" || fail "final drain failed"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out2")
  [ "$count" -eq 40 ] || fail "expected final replay of 40 durable records, got $count"
  malformed=$(awk -F '\t' 'NF && NF != 5 { bad++ } END { print bad + 0 }' "$out2")
  [ "$malformed" -eq 0 ] || fail "drained records had malformed fields"
  unique=$(awk -F '\t' 'NF == 5 { keys[$4] = 1 } END { for (k in keys) count++; print count + 0 }' "$out2")
  [ "$unique" -eq 40 ] || fail "expected 40 unique keys, got $unique"
  [ -s "$state/.wake-queue" ] || fail "concurrent drain consumed records before handling acknowledgement"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/drain-two.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain-two.err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "final replay omitted its acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "concurrent records could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged concurrent records remained queued"
  pass "concurrent append plus drain preserves durable records through acknowledgement"
}

test_heartbeat_reports_a_wake_older_than_one_cycle_as_a_watcher_failure() {
  local dir state fakebin out queue lib fresh old
  dir=$(make_case heartbeat-overdue)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  queue="$state/.wake-queue"
  lib="$ROOT/bin/fm-wake-lib.sh"
  append_wake "$state" signal task.status "signal: $state/task.status"
  fresh=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_queue_overdue_line 300' _ "$lib")
  [ -z "$fresh" ] || fail "a wake queued just now was reported overdue: $fresh"

  old=$(( $(date +%s) - 1000 ))
  awk -F '\t' -v OFS='\t' -v old="$old" '{ $1 = old; print }' "$queue" > "$queue.tmp" && mv "$queue.tmp" "$queue"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_begin_handling "$2"' _ "$lib" "$state/.watcher-down" \
    || fail "could not mark the queued wake as being handled"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    FM_WATCH_HANDLING_SUCCESSOR=1 FM_HEARTBEAT=1 FM_WATCHER_STALE_GRACE=300 "$WATCH" > "$out" &
  wait_for_exit "$!" 100 || fail "the heartbeat did not wake for a wake older than one watcher cycle: $(cat "$out")"
  grep -F "check: wake-queue-overdue: watcher: FAILED - 1 queued wake(s) not handled within one watcher cycle (300s): oldest seq 1 waited" "$out" >/dev/null \
    || fail "the heartbeat did not report the old wake as a watcher failure: $(cat "$out")"
  grep -F "$(printf '\tcheck\twake-queue-overdue\t')" "$queue" >/dev/null \
    || fail "the watcher-failure wake was not queued"
  pass "the heartbeat reports a wake older than one watcher cycle as a watcher failure"
}

test_signal_catchup_without_running_watcher() {
  local dir state fakebin out drain_out drain_err status_file sequence generation watcher
  dir=$(make_case signal)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  drain_err="$dir/drain.err"
  status_file="$state/task.status"
  # The durable-queue catch-up contract applies to ACTIONABLE wakes (the always-on
  # watcher can absorb no-verb working: notes when the crew is provably working).
  # Use a captain-relevant verb so the wake is surfaced and the catch-up path is
  # tested.
  printf 'blocked: first\n' > "$status_file"
  # Each run's deadline starts once the watcher holds its lock. The run is one
  # poll cycle plus the fixed one-second signal grace, measured near 9s under
  # heavy fork contention; with heartbeat and checks disabled, a watcher that
  # misses the catch-up never exits, so the finite bound still fails it.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  watcher=$!
  wait_for_watcher_lock "$watcher" "$state" || fail "watcher never started for first signal"
  wait_for_exit "$watcher" 150 || fail "watcher did not exit for first signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print first signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2> "$drain_err" || fail "drain after first signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "first signal was not queued"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$drain_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$drain_err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "first signal handling acknowledgement failed"

  printf 'done: second\n' >> "$status_file"
  : > "$out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  watcher=$!
  wait_for_watcher_lock "$watcher" "$state" || fail "watcher never started for second signal"
  wait_for_exit "$watcher" 150 || fail "watcher did not exit for second signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "signal written with no watcher was not caught"
  pass "signal written while no watcher runs is caught on next run"
}

test_stale_enqueue_before_suppressor() {
  local dir state fakebin out drain_out capture_file window key pane_hash
  dir=$(make_case stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  capture_file="$dir/pane.txt"
  window="test:fm-stale"
  printf 'idle prompt' > "$capture_file"
  printf 'window=%s\nbackend=herdr\nkind=ship\n' "$window" > "$state/stale.meta"
  # A stale pane sitting on a captain-relevant status is actionable when the crew
  # is not provably working, so give the window one and prime the .seen-* marker
  # to its current signature so the per-poll signal scan does not pre-empt the
  # stale wake with a signal wake.
  printf 'done: ready in branch fm/stale\n' > "$state/stale.status"
  prime_status_seen "$state" "$state/stale.status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle prompt")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_PANE_WINDOW="$window" FM_FAKE_PANE_CAPTURE="$capture_file" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for stale pane"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after stale wake failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "stale wake was not queued"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not written"
  pass "stale wake is queued before suppressor state is advanced"
}

# Absorb-only-when-provably-working adds a new actionable wake: a non-terminal stale
# whose crew is NOT provably working is surfaced immediately. That new path must keep
# the queue-safety invariant - enqueue the stale wake BEFORE advancing the .stale-*
# suppressor - so a watcher killed between the two never swallows the surfaced finish.
test_not_working_stale_enqueue_before_suppressor() {
  local dir state fakebin out drain_out capture_file window key pane_hash
  dir=$(make_case stale-stopped)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nbackend=herdr\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (no captain-relevant verb); prime .seen-* so the per-poll
  # signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  prime_status_seen "$state" "$state/stopped.status"
  key=$(watch_window_key "$window")
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # NOT provably working: no running pipeline, idle pane. (make_case installed the
  # fake fm-worker-state.sh the watcher reads via FM_CREW_STATE_BIN.)
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_PANE_WINDOW="$window" FM_FAKE_PANE_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-worker-state.sh" \
    FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not surface a not-provably-working stale"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after the immediate stale wake failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced after the enqueue"
  unset FM_FAKE_CREW_STATE
  pass "a not-provably-working stale wake is queued before its suppressor is advanced"
}

test_check_output_is_queued() {
  local dir state fakebin out drain_out check_file
  dir=$(make_case check)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'merged: https://example.test/pr/1\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register queue custom check"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for check output"
  grep -F "check: $check_file: merged: https://example.test/pr/1" "$out" >/dev/null || fail "watcher did not print check wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after check wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "$check_file" | grep -F 'merged: https://example.test/pr/1' >/dev/null || fail "check wake was not queued"
  [ -e "$state/.last-check" ] || fail "check cadence marker was not written after queue append"
  pass "registered custom check output is queued before cadence suppression"
}

test_multiline_check_output_wakes_as_one_line() {
  local dir state fakebin out drain_out check_file
  dir=$(make_case check-multiline)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'first event\nsecond event\nthird event\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register multi-line custom check"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for multi-line check output"
  # Wake consumers keep only lines carrying a wake prefix, so every check line
  # must ride the one prefixed line, matching the queued row's payload.
  [ "$(grep -c '' "$out")" -eq 1 ] || fail "multi-line check wake spanned more than one output line"
  grep -Fx "check: $check_file: first event second event third event" "$out" >/dev/null \
    || fail "watcher wake line did not carry every check output line"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after multi-line check wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F 'first event second event third event' >/dev/null \
    || fail "multi-line check wake was not queued in full"
  pass "multi-line check output wakes as one line matching its queued row"
}

test_atomic_double_drain() {
  local dir state out1 out2 count1 count2 sequence generation leftover
  dir=$(make_case double-drain)
  state="$dir/state"
  out1="$dir/drain-one.out"
  out2="$dir/drain-two.out"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "heartbeat append failed"
  append_wake "$state" signal task "signal: $state/task.status" || fail "signal append failed"
  append_wake "$state" stale 's:fm-task' 'stale: s:fm-task' || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out1" 2> "$dir/drain-one.err" &
  pid1=$!
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out2" 2> "$dir/drain-two.err" &
  pid2=$!
  wait "$pid1" || fail "first drain failed"
  wait "$pid2" || fail "second drain failed"
  count1=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out1")
  count2=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out2")
  [ "$count1" -eq 3 ] && [ "$count2" -eq 3 ] \
    || fail "unacknowledged concurrent drains did not replay all three records"
  cmp -s "$out1" "$out2" || fail "concurrent pre-ack replays were not deterministic"
  [ -s "$state/.wake-queue" ] || fail "concurrent drains consumed records before acknowledgement"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/drain-two.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain-two.err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "concurrent replay omitted its acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "concurrent replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledgement did not consume replayed records"
  leftover=$(FM_STATE_OVERRIDE="$state" "$DRAIN" | awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }')
  [ "$leftover" -eq 0 ] || fail "acknowledged records replayed again"
  pass "concurrent drains replay until one post-handling acknowledgement consumes records"
}

test_drain_dedupes_obvious_duplicates() {
  local dir state out count
  dir=$(make_case dedupe)
  state="$dir/state"
  out="$dir/drain.out"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "first heartbeat append failed"
  append_wake "$state" signal task.status "signal: $state/task.status" || fail "first signal append failed"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "second heartbeat append failed"
  append_wake "$state" signal task.status "signal: $state/task.status $state/task.turn-ended" || fail "second signal append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "dedupe drain failed"
  count=$(awk 'NF { count++ } END { print count + 0 }' "$out")
  [ "$count" -eq 2 ] || fail "expected 2 deduped records, got $count"
  grep "$(printf '\theartbeat\theartbeat\theartbeat')" "$out" >/dev/null || fail "heartbeat was not preserved"
  grep "$(printf '\tsignal\ttask.status\t')" "$out" | grep -F "$state/task.turn-ended" >/dev/null || fail "latest signal payload was not preserved"
  pass "drain collapses obvious duplicate heartbeat and signal records"
}

test_drain_presents_every_distinct_check_payload() {
  local dir state out
  dir=$(make_case dedupe-check)
  state="$dir/state"
  out="$dir/drain.out"
  append_wake "$state" check "$state/task.check.sh" "check: $state/task.check.sh: first event" || fail "first check append failed"
  append_wake "$state" check "$state/task.check.sh" "check: $state/task.check.sh: second event" || fail "second check append failed"
  append_wake "$state" check "$state/task.check.sh" "check: $state/task.check.sh: second event" || fail "repeated check append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "check dedupe drain failed"
  # The acknowledgement consumes every row through the newest sequence, so an
  # earlier distinct payload hidden here would be lost unread.
  grep -F "$state/task.check.sh: first event" "$out" >/dev/null || fail "earlier check payload was not presented"
  [ "$(grep -cF "$state/task.check.sh: second event" "$out")" -eq 1 ] || fail "repeated identical check row was not collapsed"
  pass "drain presents every distinct payload from one check and collapses identical repeats"
}

# The drain runs at the top of every wake-handling turn, so it also asserts
# watcher liveness via fm-guard.sh: a lapsed re-arm chain then surfaces even on a
# plain drain-and-handle turn that runs no other supervision script. It must warn
# when work is in flight with no live watcher, and stay silent right after a
# normal fire from a live watcher with a fresh beacon, so it never false-alarms.
test_drain_asserts_watcher_liveness() {
  local dir state err identity
  dir=$(make_case drain-liveness)
  state="$dir/state"
  err="$dir/drain.err"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || fail "drain failed while asserting liveness"
  grep -F 'WATCHER DOWN' "$err" >/dev/null || fail "drain did not surface the watcher-down banner with work in flight and no live watcher"
  : > "$err"
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$$") \
    || fail "could not identify the live watcher fixture"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=300 "$DRAIN" >/dev/null 2> "$err" \
    || fail "drain failed with a live watcher and fresh beacon"
  if grep -F 'WATCHER DOWN' "$err" >/dev/null; then
    fail "drain false-alarmed with a live watcher and fresh beacon"
  fi
  pass "drain asserts watcher liveness: warns on a lapse, stays silent for a live watcher with a fresh beacon"
}

test_structural_signal_enrichment_preserves_raw_rows() {
  local dir state out expected actual annotation_count outside perl_bin
  dir=$(make_case enrichment)
  state="$dir/state"
  out="$dir/drain.out"
  expected="$dir/expected.out"
  actual="$dir/actual.out"
  outside="$dir/outside-secret"
  printf 'working: first\n\ndone: latest event\n' > "$state/task.status"
  printf 'working: old turn-end context\n' > "$state/turn-only.status"
  printf 'must-not-be-read\n' > "$outside"
  ln -s "$outside" "$state/escape.status"
  perl_bin=$(command -v perl) || fail "perl is required for safe status reads"
  cat > "$dir/fakebin/perl" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -MFcntl=:DEFAULT ]; then
  for arg in "$@"; do
    if [ "$arg" = "${FM_WAKE_ENRICH_SWAP_PATH:-}" ]; then
      rm -f "$arg"
      ln -s "$FM_WAKE_ENRICH_SWAP_TARGET" "$arg"
      break
    fi
  done
fi
exec "$FM_WAKE_ENRICH_REAL_PERL" "$@"
SH
  chmod +x "$dir/fakebin/perl"

  append_wake "$state" signal task.status "signal: $outside" || fail "direct status wake append failed"
  append_wake "$state" signal task.turn-ended "signal: $outside" || fail "coalesced turn-end wake append failed"
  append_wake "$state" signal turn-only.turn-ended "signal: $outside" || fail "bare turn-end wake append failed"
  append_wake "$state" signal escape.status "signal: $outside" || fail "symlink status wake append failed"
  append_wake "$state" signal arbitrary-key "signal: $outside" || fail "non-status signal wake append failed"
  append_wake "$state" check task.check.sh "check: complete payload" || fail "check wake append failed"
  append_wake "$state" stale test:fm-task "stale: test:fm-task" || fail "stale wake append failed"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "heartbeat wake append failed"

  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_print_deduped "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state/.wake-queue" > "$expected"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WAKE_ENRICH_SWAP_PATH="$state/task.status" \
    FM_WAKE_ENRICH_SWAP_TARGET="$outside" FM_WAKE_ENRICH_REAL_PERL="$perl_bin" "$DRAIN" > "$out" \
    || fail "structural enrichment drain failed"
  awk -F '\t' 'NF == 5 { print }' "$out" > "$actual"
  cmp -s "$expected" "$actual" || fail "enrichment changed or reordered an authoritative raw row"

  annotation_count=$(grep -c "^  [^ :]*\.status[ :]" "$out" || true)
  [ "$annotation_count" -eq 1 ] || fail "expected only the unreadable-race-safe status annotation, got $annotation_count"
  if grep -E "^  task\.status[ :]" "$out" >/dev/null; then
    fail "replaced status file produced an annotation"
  fi
  grep -F '  turn-only.status latest, historical, maybe not the trigger:' "$out" >/dev/null \
    || fail "bare turn-end mapping did not carry the historical warning"
  if grep -F 'must-not-be-read' "$out" >/dev/null; then
    fail "drain trusted a payload path or followed an out-of-state status symlink"
  fi
  pass "structural signal enrichment is separate, deduped, home-local, and tier-zero for other wakes"
}

test_enrichment_preserves_all_unread_lines_and_status_file_failures() {
  local dir state out i raw_count expected
  dir=$(make_case complete-enrichment)
  state="$dir/state"
  out="$dir/drain.out"
  awk 'BEGIN { printf "done: "; for (i = 0; i < 20000; i++) printf "x"; printf "\n" }' > "$state/huge.status"
  append_wake "$state" signal huge.status "signal: huge" || fail "huge status wake append failed"
  i=1
  while [ "$i" -le 8 ]; do
    awk -v n="$i" 'BEGIN { printf "working-%d: ", n; for (j = 0; j < 3000; j++) printf "y"; printf "\n" }' > "$state/many-$i.status"
    append_wake "$state" signal "many-$i.status" "signal: many-$i" || fail "many-status wake append failed"
    i=$((i + 1))
  done
  : > "$state/empty.status"
  append_wake "$state" signal empty.status "signal: empty" || fail "empty status wake append failed"
  append_wake "$state" signal missing.status "signal: missing" || fail "missing status wake append failed"
  mkdir "$state/malformed.status"
  append_wake "$state" signal malformed.status "signal: malformed" || fail "malformed status wake append failed"
  printf 'done: unreadable\n' > "$state/unreadable.status"
  chmod 000 "$state/unreadable.status"
  append_wake "$state" signal unreadable.status "signal: unreadable" || fail "unreadable status wake append failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "complete enrichment drain failed"
  raw_count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out")
  [ "$raw_count" -eq 13 ] || fail "missing, unreadable, malformed, empty, or oversized status input hid a raw row"

  expected="  huge.status latest: $(cat "$state/huge.status")"
  grep -Fx "$expected" "$out" >/dev/null \
    || fail "the oversized unread status line was truncated or omitted"
  i=1
  while [ "$i" -le 8 ]; do
    expected="  many-$i.status latest: $(cat "$state/many-$i.status")"
    grep -Fx "$expected" "$out" >/dev/null \
      || fail "readable status many-$i was truncated or omitted"
    i=$((i + 1))
  done
  if grep -E "^  [^ :]*\.status[ :].*(truncated|omitted)" "$out" >/dev/null; then
    fail "complete unread annotation output still reported dropped content"
  fi
  if grep -E '^  (empty|missing|malformed|unreadable)\.status[ :]' "$out" >/dev/null; then
    fail "missing, unreadable, malformed, or empty status file produced an annotation"
  fi
  pass "every readable unread status line is annotated in full while invalid status files preserve their raw wakes"
}

wait_for_file_text() {  # <file> <fixed-text>
  local file=$1 expected=$2 i=0
  while [ "$i" -lt 100 ]; do
    grep -F "$expected" "$file" >/dev/null 2>&1 && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

test_slow_annotation_does_not_block_append_and_deleted_file_fails_open() {
  local dir state out1 out2 pid
  dir=$(make_case slow-annotation)
  state="$dir/state"
  out1="$dir/drain-one.out"
  out2="$dir/drain-two.out"
  printf 'done: disappears before bounded read\n' > "$state/slow.status"
  append_wake "$state" signal slow.status "signal: slow" || fail "slow status wake append failed"

  FM_STATE_OVERRIDE="$state" FM_WAKE_ENRICH_TEST_DELAY=3 "$DRAIN" > "$out1" &
  pid=$!
  wait_for_file_text "$out1" "$(printf '\tsignal\tslow.status\t')" \
    || { kill "$pid" 2>/dev/null || true; fail "slow drain did not commit its raw row"; }
  printf 'done: appended while first drain annotates\n' > "$state/next.status"
  append_wake "$state" signal next.status "signal: next" || fail "append blocked or failed during annotation"
  kill -0 "$pid" 2>/dev/null || fail "slow annotation finished before the concurrent append proved lock independence"
  rm -f "$state/slow.status"
  wait "$pid" || fail "deleted status file made the committed drain fail"
  grep -F "$(printf '\tsignal\tslow.status\t')" "$out1" >/dev/null || fail "deleted status file hid the committed raw row"
  if grep -F ': slow.status:' "$out1" >/dev/null; then
    fail "status deleted during annotation still produced an annotation"
  fi
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out2" || fail "follow-up drain after concurrent append failed"
  grep -F "$(printf '\tsignal\tnext.status\t')" "$out2" >/dev/null || fail "concurrent append was not left for the next drain"
  pass "slow annotation releases the append lock and a deleted status file fails open"
}

# Per-actor consume (docs/watcher-continuity.md "Per-actor acknowledgement").
# Drives a MIXED queue snapshot - an unacked main-only check row alongside two
# task-local rows the Pi supervision branch was granted - directly against
# the real bin/fm-wake-drain.sh, independent of the Pi SDK. This is the core
# safety property: a scoped actor's ack must never remove a row outside its
# own eligible snapshot, no matter that row's sequence number relative to
# what the actor presents or acks itself. Do not regress it.
test_branch_actor_scoped_ack_never_swallows_a_main_owned_row() {
  local dir state out err sequence generation count
  dir=$(make_case actor-scope)
  state="$dir/state"

  append_wake "$state" check "some-poll.check.sh" "check: some-poll.check.sh: merged" \
    || fail "main-only append failed"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  append_wake "$state" stale "fm-window" "stale: fm-window" || fail "stale append failed"

  # The extension's own job (fm-branch-dispatch.ts) is granting exactly the
  # two task-local rows; this test drives the bash consume contract those
  # sequence numbers gate, independent of the Pi SDK.
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" actor-scope || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish actor-scope 2 3 || fail "branch grant publication failed"

  out="$dir/branch-drain.out"
  err="$dir/branch-drain.err"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$out" 2> "$err" \
    || fail "branch-scoped drain failed: $(cat "$err")"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$out" || fail "branch drain omitted its eligible signal row"
  grep -Fq "$(printf '\tstale\tfm-window\t')" "$out" || fail "branch drain omitted its eligible stale row"
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$out" && fail "branch drain presented the main-owned row"

  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "branch drain omitted its acknowledgement boundary"
  [ "$sequence" -eq 3 ] || fail "branch ack cutoff must be the max ELIGIBLE seq (3), got $sequence"

  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "branch-scoped ack failed"

  # The core no-swallow property: the main-only row - seq 1, BELOW the
  # branch's own ack cutoff of 3 - must still be there.
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$state/.wake-queue" \
    || fail "branch's scoped ack swallowed a main-owned row below its own cutoff"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$state/.wake-queue" \
    && fail "branch's own eligible signal row was not consumed"
  grep -Fq "$(printf '\tstale\tfm-window\t')" "$state/.wake-queue" \
    && fail "branch's own eligible stale row was not consumed"

  # Main's own later, ordinary (unscoped) drain sees exactly what remains.
  out="$dir/main-drain.out"
  err="$dir/main-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed: $(cat "$err")"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out")
  [ "$count" -eq 1 ] || fail "main's later drain should see exactly the one remaining main-owned row: $(cat "$out")"
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$out" || fail "main's later drain lost the main-owned row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "main's drain omitted its acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "main's ack failed"
  [ ! -s "$state/.wake-queue" ] || fail "the main-owned row survived main's own ack"

  pass "a branch-actor scoped ack never swallows an unacked main-owned row, and main's later drain sees exactly what remains"
}

test_main_drain_excludes_rows_already_granted_to_branch() {
  local dir state out err sequence generation
  dir=$(make_case main-excludes-branch-grant)
  state="$dir/state"

  append_wake "$state" check "some-poll.check.sh" "check: some-poll.check.sh: merged" \
    || fail "main-only append failed"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" main-excludes || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish main-excludes 2 || fail "branch grant publication failed"

  out="$dir/main-drain.out"
  err="$dir/main-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed: $(cat "$err")"
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$out" || fail "main drain omitted its main-owned row"
  ! grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$out" || fail "main drain presented a branch-granted row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ "$sequence" = 1 ] && [ -n "$generation" ] || fail "main acknowledgement did not bind only its presented row"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "main acknowledgement failed"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$state/.wake-queue" \
    || fail "main acknowledgement consumed the branch-granted row"

  out="$dir/branch-drain.out"
  err="$dir/branch-drain.err"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$out" 2> "$err" \
    || fail "branch drain failed: $(cat "$err")"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$out" || fail "branch lost its granted row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "branch acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "branch acknowledgement left its handled row queued"
  [ ! -e "$state/.branch-eligible-rows" ] || fail "branch acknowledgement retained its completed grant"

  pass "main drain and acknowledgement exclude an active branch grant"
}

# The pending-warning condition and what a drain can actually present must name
# the same rows. A row reserved by a live branch grant is invisible to a main
# drain by design, so counting it as "queued for main" told main to run a drain
# that could only print nothing - no row, no acknowledgement command - on every
# guarded command, for as long as the branch held the grant.
test_main_is_never_told_to_drain_rows_only_the_branch_owns() {
  local dir state out err sequence generation
  dir=$(make_case main-not-told-to-drain-branch-rows)
  state="$dir/state"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"

  append_wake "$state" stale "fleet:w2:p3" "stale: fleet:w2:p3 (paused, awaiting external)" \
    || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" held-by-branch || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish held-by-branch 1 || fail "branch grant publication failed"
  local claim
  claim=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --claim-timeout) || fail "timeout claim failed"
  [ "$claim" = branch-or-consumed ] || fail "timeout routed branch-owned work to main: $claim"

  out="$dir/main-drain.out"
  err="$dir/main-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed: $(cat "$err")"
  ! grep -Fq "$(printf '\tstale\tfleet:w2:p3\t')" "$out" || fail "main drain presented a branch-granted row"
  grep -Fq 'WAKE ROWS HELD BY SUPERVISION BRANCH' "$out" \
    || fail "main drain went silent instead of naming who holds the queued rows"
  ! grep -Fq 'WAKE_ACK_REQUIRED' "$err" || fail "main drain offered an acknowledgement for a row it never presented"
  ! grep -Fq 'queued wakes pending' "$err" \
    || fail "main was told to drain rows only the branch can present"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-held.err" || fail "guard failed while the branch held the rows"
  ! grep -Fq 'queued wakes pending' "$dir/guard-held.err" \
    || fail "guard counted branch-held rows as pending for main"
  grep -Fq 'wake rows held by the live supervision branch' "$dir/guard-held.err" \
    || fail "guard went silent about a non-empty queue instead of naming the branch as its holder"
  grep -Fq 'do not drain them from here' "$dir/guard-held.err" \
    || fail "the held advisory did not say the rows must not be drained from here"
  grep -Fq "$(printf '\tstale\tfleet:w2:p3\t')" "$state/.wake-queue" \
    || fail "the branch-held row must stay durable for its own owner"

  # Disconfirming half: the same row, same kind, same stopped endpoint, with the
  # grant released. Nothing about the row makes it unpresentable - only the
  # live grant did - so main now presents it with an executable acknowledgement.
  FM_STATE_OVERRIDE="$state" "$GRANT" release held-by-branch || fail "branch grant release failed"
  claim=$(FM_STATE_OVERRIDE="$state" "$DRAIN" --claim-timeout) || fail "released row claim failed"
  [ "$claim" = main ] || fail "timeout did not route released work to main"
  if FM_STATE_OVERRIDE="$state" "$GRANT" publish held-by-branch 1; then
    fail "the branch took back a row already routed to main"
  fi
  out="$dir/main-drain-after.out"
  err="$dir/main-drain-after.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed after release: $(cat "$err")"
  grep -Fq "$(printf '\tstale\tfleet:w2:p3\t')" "$out" || fail "main drain omitted the released row"
  ! grep -Fq 'WAKE ROWS HELD BY SUPERVISION BRANCH' "$out" \
    || fail "main drain reported a hold that no longer exists"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "the released row was presented without an acknowledgement command"
  ! grep -Fq 'queued wakes pending' "$err" || fail "the drain told its own reader to drain the rows it just presented"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-released.err" || fail "guard failed after release"
  grep -Fq 'queued wakes pending' "$dir/guard-released.err" || fail "guard stopped warning about a row main can actually drain"
  ! grep -Fq 'wake rows held by the live supervision branch' "$dir/guard-released.err" \
    || fail "guard kept advising about a hold that was already released"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "acknowledgement of the released row failed"
  [ ! -s "$state/.wake-queue" ] || fail "the acknowledged row stayed queued"

  pass "a branch-held row raises no queued-wake warning for main, and the same row is presented and acknowledged once the grant clears"
}

# The pending-warning condition must also survive a queue nobody could read: a
# queue that exists but cannot be counted is not evidence that it was drained.
# The per-actor count runs awk over the queue, and awk implementations differ on
# whether a failed input open aborts before the END rule; one that reaches END
# reports a 0 count for a queue that was never proved empty.
test_uncountable_queue_still_raises_the_pending_alarm() {
  local dir state awkbin real_awk
  dir=$(make_case uncountable-queue)
  state="$dir/state"
  awkbin="$dir/awkbin"
  mkdir -p "$awkbin"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"

  # An awk that still runs its END rule after failing to open its input: it
  # prints a 0 count and exits non-zero. Every other invocation is the real awk.
  real_awk=$(command -v awk) || fail "no awk on PATH"
  cat > "$awkbin/awk" <<SH
#!/usr/bin/env bash
set -u
for _arg in "\$@"; do _last=\$_arg; done
if [ -n "\${_last:-}" ] && [ -e "\$_last" ] && [ ! -r "\$_last" ]; then
  printf '0\\n'
  exit 2
fi
exec "$real_awk" "\$@"
SH
  chmod +x "$awkbin/awk"

  append_wake "$state" stale "fleet:w2:p3" "stale: fleet:w2:p3 (paused, awaiting external)" \
    || fail "stale append failed"
  chmod 000 "$state/.wake-queue" || fail "could not make the queue unreadable"
  PATH="$awkbin:$PATH" FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/unreadable.err" \
    || fail "guard failed on an unreadable queue"
  grep -Fq 'queued wakes pending' "$dir/unreadable.err" \
    || fail "a queue that could not be counted silenced the queued-wake alarm"
  chmod 600 "$state/.wake-queue" || fail "could not restore the queue"

  # Disconfirming half: the same fake awk over a queue that is readable and
  # provably empty stays silent, so the warning above came from the failed count
  # and not from the fake awk itself.
  : > "$state/.wake-queue"
  PATH="$awkbin:$PATH" FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/empty.err" \
    || fail "guard failed on an empty queue"
  ! grep -Fq 'queued wakes pending' "$dir/empty.err" \
    || fail "a provably empty queue raised the queued-wake alarm"

  pass "a queue that cannot be counted keeps the queued-wake alarm up"
}

# A row that lost its structure can never be claimed, presented, or named by an
# --ack-through cutoff, while it still counts as queued: without retirement it
# wedges the queue permanently and keeps waking supervision.
test_unconsumable_rows_are_retired_instead_of_wedging_the_queue() {
  local dir state out err sequence generation
  dir=$(make_case unconsumable-row-retirement)
  state="$dir/state"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"

  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  printf '1788792074\t574\tstale\tfleet:w2:p3\n' >> "$state/.wake-queue"
  printf '1788792075\tnot-a-sequence\tstale\tfleet:w2:p4\tstale: fleet:w2:p4\n' >> "$state/.wake-queue"

  # A branch actor never repairs the queue: it may only touch its own grant.
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" retire-scope || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish retire-scope 1 || fail "branch grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed: $(cat "$dir/branch.err")"
  ! grep -Fq 'retired' "$dir/branch.err" || fail "a branch drain retired rows outside its grant"
  [ "$(awk 'END { print NR }' "$state/.wake-queue")" -eq 3 ] \
    || fail "a branch drain changed rows it was never granted"
  FM_STATE_OVERRIDE="$state" "$GRANT" release retire-scope || fail "branch grant release failed"

  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-before.err" || fail "guard failed with unusable rows queued"
  grep -Fq 'queued wakes pending' "$dir/guard-before.err" \
    || fail "guard stayed silent about rows main still has to clear"
  ! grep -Fq 'wake rows held by the live supervision branch' "$dir/guard-before.err" \
    || fail "guard advised a branch hold for rows no grant covers"

  out="$dir/main.out"
  err="$dir/main.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed: $(cat "$err")"
  grep -Fq 'retired 2 unusable queue row(s)' "$err" || fail "main drain did not report the rows it retired"
  grep -Fq "$(printf '1788792074\t574\tstale\tfleet:w2:p3')" "$err" \
    || fail "the retired row's content was discarded instead of reported"
  grep -Fq "$(printf '1788792075\tnot-a-sequence\tstale\tfleet:w2:p4\tstale: fleet:w2:p4')" "$err" \
    || fail "the second retired row's content was discarded instead of reported"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$out" || fail "retirement dropped a usable row"
  [ "$(awk 'END { print NR }' "$state/.wake-queue")" -eq 1 ] || fail "unusable rows survived the drain"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "the usable row was presented without an acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "the queue stayed wedged after acknowledgement"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-after.err" || fail "guard failed after the queue drained"
  ! grep -Fq 'queued wakes pending' "$dir/guard-after.err" || fail "guard kept warning about an empty queue"

  pass "structurally unusable rows are retired by main alone, leaving every remaining row presentable and acknowledgeable"
}

test_branch_grant_refuses_rows_already_claimed_by_main() {
  local dir state rc
  dir=$(make_case branch-refuses-main-claim)
  state="$dir/state"

  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" \
    || fail "main presentation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" branch-refuses || fail "branch owner activation failed"
  rc=0
  FM_STATE_OVERRIDE="$state" "$GRANT" publish branch-refuses 1 || rc=$?
  [ "$rc" -eq 3 ] || fail "branch grant did not report the existing main ownership: rc=$rc"
  [ ! -e "$state/.branch-eligible-rows" ] || fail "refused branch grant published an ownership snapshot"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$dir/main.out" \
    || fail "the main owner did not present its claimed row"

  pass "branch grant cannot take a row already claimed by main"
}

# A wake that lands between main's drain and its acknowledgement was never
# presented to main and sits above the printed cutoff, so the acknowledgement
# must leave it unowned: an away-session grant can still take it, and main's
# next drain still presents it. Claiming it for main instead handed every later
# away wake back to main until main drained again.
test_main_ack_leaves_a_row_that_arrived_after_its_drain_unclaimed() {
  local dir state sequence generation rc
  dir=$(make_case main-ack-leaves-late-row)
  state="$dir/state"

  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "first signal append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" \
    || fail "main presentation failed"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/main.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/main.err")
  [ "$sequence" = 1 ] || fail "main was not asked to acknowledge exactly its presented row: $(cat "$dir/main.err")"

  append_wake "$state" signal "task-b.status" "signal: task-b" || fail "late signal append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    > "$dir/ack.out" 2> "$dir/ack.err" || fail "main acknowledgement failed: $(cat "$dir/ack.err")"
  grep -Fq "$(printf '\tsignal\ttask-b.status\t')" "$state/.wake-queue" \
    || fail "main's acknowledgement consumed a row it was never shown"

  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" late-row || fail "branch owner activation failed"
  rc=0
  FM_STATE_OVERRIDE="$state" "$GRANT" publish late-row 2 || rc=$?
  [ "$rc" -eq 0 ] || fail "an away-session grant could not take a row main never saw: rc=$rc"
  FM_STATE_OVERRIDE="$state" "$GRANT" release late-row || fail "branch grant release failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" deactivate "$$" late-row || fail "branch owner deactivation failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main2.out" 2> "$dir/main2.err" \
    || fail "main's next drain failed"
  grep -Fq "$(printf '\tsignal\ttask-b.status\t')" "$dir/main2.out" \
    || fail "main's next drain did not present the late row: $(cat "$dir/main2.out" "$dir/main2.err")"

  pass "main's acknowledgement leaves a row that arrived after its drain for whichever actor takes it next"
}

test_actor_filter_precedes_same_key_deduplication() {
  local dir state main_sequence main_generation branch_sequence branch_generation
  dir=$(make_case actor-dedup-order)
  state="$dir/state"

  append_wake "$state" signal "task-a.status" "signal: branch version" || fail "branch row append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" actor-dedup || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish actor-dedup 1 || fail "branch grant publication failed"
  append_wake "$state" signal "task-a.status" "signal: main version" || fail "main row append failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed"
  [ "$(awk -F '\t' '$3 == "signal" { print $2 }' "$dir/main.out")" = 2 ] \
    || fail "main did not present its same-key claimed row"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed"
  [ "$(awk -F '\t' '$3 == "signal" { print $2 }' "$dir/branch.out")" = 1 ] \
    || fail "global deduplication hid the branch's older same-key row"

  main_sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/main.err")
  main_generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/main.err")
  branch_sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/branch.err")
  branch_generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/branch.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$main_sequence" --recovery-generation "$main_generation" \
    || fail "main same-key acknowledgement failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$branch_sequence" --recovery-generation "$branch_generation" \
    || fail "branch same-key acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "same-key actor rows remained stranded"

  pass "actor ownership filtering precedes same-key deduplication"
}

test_main_reclaims_a_grant_whose_branch_owner_exited() {
  local dir state owner sequence generation
  dir=$(make_case stale-branch-owner)
  state="$dir/state"

  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  sleep 30 &
  owner=$!
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$owner" stale-owner || {
    kill "$owner" 2>/dev/null || true
    fail "branch owner activation failed"
  }
  FM_STATE_OVERRIDE="$state" "$GRANT" publish stale-owner 1 || {
    kill "$owner" 2>/dev/null || true
    fail "branch grant publication failed"
  }
  kill "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main reclaim drain failed"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$dir/main.out" \
    || fail "main did not reclaim the dead branch owner's row"
  [ ! -e "$state/.branch-eligible-rows" ] && [ ! -e "$state/.branch-eligible-owner" ] \
    || fail "dead branch ownership evidence survived reclaim"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/main.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/main.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "reclaimed row acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "reclaimed branch row remained queued"

  pass "main reclaims rows granted to an exited branch owner"
}

# A branch-actor drain or ack without a snapshot is a wiring bug, never
# "nothing eligible": it must refuse loudly rather than silently draining or
# acking nothing.
test_branch_actor_without_eligible_snapshot_refuses() {
  local dir state
  dir=$(make_case actor-no-snapshot)
  state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  if FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" >/dev/null 2>"$dir/err"; then
    fail "a branch-actor drain with no eligible-row snapshot must refuse, not silently drain"
  fi
  grep -q "no branch-eligible row snapshot" "$dir/err" || fail "the refusal did not name the missing snapshot: $(cat "$dir/err")"
  [ -s "$state/.wake-queue" ] || fail "the refused drain must leave the queue untouched"
  pass "a branch-actor drain with no eligible-row snapshot refuses loudly instead of draining nothing"
}

test_branch_repeat_ack_after_consumed_grant_names_the_consumed_grant() {
  local dir state seq gen
  dir=$(make_case branch-repeat-ack-consumed)
  state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" branch-repeat || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish branch-repeat 1 || fail "grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "branch drain failed: $(cat "$dir/drain.err")"
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$dir/drain.err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain.err")
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$seq" --recovery-generation "$gen" \
    || fail "first branch acknowledgement failed"
  if FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$seq" --recovery-generation "$gen" \
    >/dev/null 2>"$dir/repeat.err"; then
    fail "a repeat branch acknowledgement after its grant was consumed must still refuse"
  fi
  grep -q "already consumed" "$dir/repeat.err" \
    || fail "the repeat acknowledgement did not say the grant was already consumed: $(cat "$dir/repeat.err")"
  if grep -q "wiring" "$dir/repeat.err"; then
    fail "the repeat acknowledgement still blamed wiring: $(cat "$dir/repeat.err")"
  fi
  FM_STATE_OVERRIDE="$state" "$GRANT" deactivate "$$" branch-repeat || fail "branch owner deactivation failed"
  pass "a repeat branch acknowledgement after its own ack consumed the grant says the grant was already consumed"
}

test_wake_publish_requires_atomic_recovery_evidence() {
  local dir state fakebin real_mv rc out
  dir=$(make_case wake-publish-recovery-evidence)
  state="$dir/state"
  fakebin="$dir/fakebin"
  real_mv=$(command -v mv) || fail "could not locate mv for recovery publication fixture"
  printf 'pending:handling:existing\n' > "$state/.watcher-down"
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "${FM_TEST_PUBLISH_MARKER:-}" ]; then
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$fakebin/mv"

  set +e
  PATH="$fakebin:$PATH" FM_TEST_REAL_MV="$real_mv" FM_TEST_PUBLISH_MARKER="$state/.watcher-down" \
    append_wake "$state" signal task.status "signal: publish failure"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "recovery publication failure allowed wake append to succeed"
  [ "$(cat "$state/.watcher-down")" = 'pending:handling:existing' ] \
    || fail "failed atomic publication erased existing recovery evidence"
  [ ! -s "$state/.wake-queue" ] \
    || fail "wake became durable before its recovery evidence"

  PATH="$fakebin:$PATH" FM_TEST_REAL_MV="$real_mv" \
    append_wake "$state" signal task.status "signal: recovered retry" \
    || fail "wake retry did not publish durable recovery evidence"
  out="$dir/drain.out"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "wake retry did not drain"
  grep -F "signal: recovered retry" "$out" >/dev/null \
    || fail "retried wake was not recovered by the durable drain"
  pass "wake append publishes atomic recovery evidence before durable rows"
}

# Recovery mint and wake-delivery logging must not use sibling $() on one
# command (bash 5.2 CHLD-trap parse landmine). Mint failure semantics stay as
# before: a pid/date miss still yields a grammar-valid token and a durable row.
test_recovery_mint_and_delivery_log_avoid_sibling_subst() {
  local dir state marker generation line
  dir=$(make_case recovery-mint-sibling-subst)
  state="$dir/state"

  append_wake "$state" check task 'check: recovery mint' \
    || fail "recovery mint wake append failed"
  marker=$(cat "$state/.watcher-down")
  case "$marker" in
    pending:handling:*|pending:downtime:*) ;;
    *) fail "recovery mint did not write a pending marker: $marker" ;;
  esac
  generation=${marker##*:}
  case "$generation" in
    ''|*[!A-Za-z0-9._-]*) fail "recovery mint produced an empty or invalid generation: [$generation]" ;;
  esac
  case "$generation" in
    [0-9]*.[0-9]*.*) ;;
    *) fail "recovery mint generation lost pid.epoch.suffix shape: $generation" ;;
  esac

  # Delivery log: sequential cleaners, then one printf (no sibling $() args).
  FM_STATE_OVERRIDE="$state" bash -c '
    # shellcheck disable=SC1090,SC1091
    . "$1/bin/fm-push-transition-lib.sh"
    FM_WATCH_DELIVERY_PID=4242
    FM_WATCH_DELIVERY_IDENTITY="pane'$'\t''id"
    watch_delivery_publish "signal: delivery log"
  ' _ "$ROOT" || fail "watch_delivery_publish failed"
  [ -s "$state/.watch-deliveries.log" ] \
    || fail "watch_delivery_publish wrote no delivery log"
  line=$(tail -n 1 "$state/.watch-deliveries.log")
  case "$line" in
    4242*$'\t'*signal:\ delivery\ log) ;;
    *) fail "delivery log line lost pid/identity/reason shape: $line" ;;
  esac

  # Historical bash 5.2 repro used CHLD + sibling $(); when bash >= 5 is the
  # runner, confirm the public mint still yields a nonempty generation with no
  # trap parse error. Bash 5.2 is not installed on this host — skip otherwise.
  if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then
    rm -f -- "$state/.watcher-down"
    FM_STATE_OVERRIDE="$state" bash -c '
      trap : CHLD
      # shellcheck disable=SC1090,SC1091
      . "$1/bin/fm-wake-lib.sh"
      fm_recovery_marker_publish "$2/.watcher-down" downtime
    ' _ "$ROOT" "$state" >"$dir/chld.out" 2>"$dir/chld.err" \
      || fail "bash>=5 CHLD recovery publish failed: $(cat "$dir/chld.err")"
    ! grep -F 'unexpected EOF while looking for matching' "$dir/chld.err" >/dev/null \
      || fail "bash>=5 CHLD still hit sibling-\$() parse error: $(cat "$dir/chld.err")"
    generation=$(cut -d: -f3- "$state/.watcher-down")
    case "$generation" in
      ''|*[!A-Za-z0-9._-]*) fail "bash>=5 CHLD mint left empty/invalid generation" ;;
    esac
  fi

  pass "recovery mint and delivery log avoid sibling \$()"
}

# Sequence identifiers are exact digit-only decimals end to end. The allocator
# keeps bash's 64-bit counter contract whatever the counter's state; the drain
# compares sequences as awk numbers, so presentation and acknowledgement are
# exercised through the largest exactly representable one (2^53).
test_large_sequences_stay_exact_decimal_identifiers() {
  local start counter dir state queued expected new_seq sequence generation
  for start in 2147483647 9007199254740991 9223372036854775806; do
    for counter in intact missing malformed; do
      dir=$(make_case "large-sequence-$start-$counter")
      state="$dir/state"
      queued=$(printf '1700000000\t%s\tcheck\tinbox:queued\tcheck: queued large row' "$start")
      printf '%s\n' "$queued" > "$state/.wake-queue"
      case "$counter" in
        intact) printf '%s\n' "$start" > "$state/.wake-queue.seq" ;;
        malformed) printf 'not-a-sequence\n' > "$state/.wake-queue.seq" ;;
      esac
      append_wake "$state" check inbox:next 'check: appended after large row' \
        || fail "append after sequence $start ($counter counter) failed"
      expected=$((start + 1))
      new_seq=$(awk -F '\t' '$4 == "inbox:next" { print $2 }' "$state/.wake-queue")
      [ "$new_seq" = "$expected" ] \
        || fail "sequence $start ($counter counter) advanced to '$new_seq', not $expected"
      [ "$(cat "$state/.wake-queue.seq")" = "$expected" ] \
        || fail "counter after $start ($counter counter) is not $expected"
      [ "$start" = 9223372036854775806 ] && continue
      FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
        || fail "drain failed after sequence $expected"
      grep -F "$queued" "$dir/drain.out" >/dev/null \
        || fail "drain did not present the queued row at sequence $start"
      grep -F "$(printf '\t%s\tcheck\tinbox:next\t' "$expected")" "$dir/drain.out" >/dev/null \
        || fail "drain did not present the appended row at sequence $expected"
      sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/drain.err")
      generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain.err")
      [ "$sequence" = "$expected" ] && [ -n "$generation" ] \
        || fail "drain named acknowledgement '$sequence', not $expected"
      FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
        --recovery-generation "$generation" \
        || fail "acknowledgement through $expected failed"
      [ ! -s "$state/.wake-queue" ] || fail "acknowledgement through $expected left rows queued"
    done
  done
  pass "wake queue: large sequences advance and acknowledge as exact digit-only decimals"
}

test_legacy_generationless_wake_is_adopted() {
  local dir state row sequence generation
  dir=$(make_case legacy-generationless-wake)
  state="$dir/state"
  row=$(printf '1700000000\t7\tcheck\tlegacy-process-event\tcheck: legacy process-event')
  printf '%s\n' "$row" > "$state/.wake-queue"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" \
    || fail "generation-less legacy wake could not be adopted"
  grep -F "$row" "$dir/first.out" >/dev/null \
    || fail "adopted legacy wake was not presented"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/first.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/first.err")
  [ "$sequence" = 7 ] && [ -n "$generation" ] \
    || fail "legacy wake adoption omitted its generation-bound acknowledgement"
  [ "$(cat "$state/.watcher-down" 2>/dev/null || true)" = "pending:handling:$generation" ] \
    || fail "legacy wake was not adopted into durable handling recovery"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/replay.out" 2> "$dir/replay.err" \
    || fail "unacknowledged adopted wake could not be re-drained"
  grep -F "$row" "$dir/replay.out" >/dev/null \
    || fail "unacknowledged adopted wake was lost"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation" \
    || fail "adopted legacy wake could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged legacy wake remained queued"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/after-ack.out" 2> "$dir/after-ack.err" \
    || fail "post-acknowledgement legacy drain failed"
  ! grep -F "$row" "$dir/after-ack.out" >/dev/null \
    || fail "acknowledged legacy wake was consumed more than once"
  pass "wake drain: generation-less legacy wakes are adopted and acknowledged"
}

# Pin the recovery acknowledgement contract from docs/watcher-continuity.md at
# the queue-library boundary.
# A handover (bin/fm-watch-arm.sh --take-over) undoes only the downtime its own
# watcher stop published over an acknowledged episode. A wake appended between
# the snapshot and the stop, or an episode that was still open, is left for the
# next watcher's arm check to surface.
handover_case() {  # <state> <acked|handling> <append-between 0|1>
  FM_STATE_OVERRIDE="$1" bash -c '
    # shellcheck disable=SC1090,SC1091
    . "$1/bin/fm-wake-lib.sh"
    marker="$STATE/.watcher-down"
    fm_recovery_marker_publish "$marker" downtime || exit 1
    fm_recovery_marker_read "$marker" || exit 1
    case "$2" in
      acked) fm_recovery_marker_ack "$marker" "${FM_RECOVERY_MARKER_TOKEN##*:}" || exit 1 ;;
      handling) fm_recovery_marker_begin_handling "$marker" || exit 1 ;;
    esac
    fm_recovery_marker_read "$marker" || exit 1
    printf "before=%s\n" "$FM_RECOVERY_MARKER_TOKEN"
    fm_recovery_marker_handover_snapshot "$marker" || exit 1
    [ "$3" = 0 ] || fm_wake_append signal handover "signal: appended during the handover" || exit 1
    # The stopped watcher closes and publishes downtime, as its EXIT cleanup does.
    fm_recovery_marker_publish "$marker" downtime || exit 1
    fm_recovery_marker_handover_restore "$marker" "$FM_RECOVERY_HANDOVER_TOKEN" "$FM_RECOVERY_HANDOVER_SEQ" || exit 1
    fm_recovery_marker_read "$marker" || exit 1
    printf "after=%s\n" "$FM_RECOVERY_MARKER_TOKEN"
  ' _ "$ROOT" "$2" "$3"
}

test_handover_restore_undoes_only_its_own_stop() {
  local out before after
  out=$(handover_case "$(make_case handover-acked)/state" acked 0) || fail "acked handover case failed: $out"
  before=$(printf '%s\n' "$out" | sed -n 's/^before=//p')
  after=$(printf '%s\n' "$out" | sed -n 's/^after=//p')
  case "$before" in acked:downtime:*) ;; *) fail "fixture: the episode was not acknowledged: $out" ;; esac
  [ "$after" = "$before" ] || fail "a handover with nothing queued left a downtime episode: $out"

  out=$(handover_case "$(make_case handover-appended)/state" acked 1) || fail "appended handover case failed: $out"
  before=$(printf '%s\n' "$out" | sed -n 's/^before=//p')
  after=$(printf '%s\n' "$out" | sed -n 's/^after=//p')
  case "$after" in
    pending:downtime:*) [ "${after##*:}" != "${before##*:}" ] || fail "fixture: no fresh episode opened: $out" ;;
    *) fail "a handover hid a wake appended during it: $out" ;;
  esac

  out=$(handover_case "$(make_case handover-handling)/state" handling 0) || fail "handling handover case failed: $out"
  before=$(printf '%s\n' "$out" | sed -n 's/^before=//p')
  after=$(printf '%s\n' "$out" | sed -n 's/^after=//p')
  case "$before" in pending:handling:*) ;; *) fail "fixture: the episode was not being handled: $out" ;; esac
  [ "$after" = "pending:downtime:${before##*:}" ] || fail "a handover rewrote an episode main had not acknowledged: $out"
  pass "a handover undoes only the downtime its own stop published over an acknowledged episode"
}

test_stale_recovery_generation_cannot_touch_a_newer_episode() {
  local dir state first_err replay_err sequence generation handling_marker
  local newer_marker newer_sequence newer_generation rc
  dir=$(make_case stale-recovery-generation)
  state="$dir/state"

  append_wake "$state" check first 'check: first generation' \
    || fail "first generation wake append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" \
    || fail "first generation drain failed"
  first_err="$dir/first.err"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$first_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$first_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "first drain did not emit a generation-bound acknowledgement"

  append_wake "$state" check second 'check: same episode' \
    || fail "first same-episode wake append failed"
  append_wake "$state" check third 'check: same episode again' \
    || fail "second same-episode wake append failed"
  handling_marker=$(cat "$state/.watcher-down")
  [ "${handling_marker##*:}" = "$generation" ] \
    || fail "repeated publications replaced the outstanding recovery generation"

  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation" > "$dir/handled-ack.out" 2> "$dir/handled-ack.err" \
    || fail "a publication during handling invalidated the printed acknowledgement"
  ! grep "$(printf '\tcheck\tfirst\t')" "$state/.wake-queue" >/dev/null \
    || fail "the handled row was not consumed"
  grep "$(printf '\tcheck\tsecond\t')" "$state/.wake-queue" >/dev/null \
    || fail "a row above the acknowledged sequence was consumed"
  grep "$(printf '\tcheck\tthird\t')" "$state/.wake-queue" >/dev/null \
    || fail "the second row above the acknowledged sequence was consumed"
  case "$(cat "$state/.watcher-down")" in
    pending:*) ;;
    *) fail "an episode with rows still queued was retired" ;;
  esac

  # Retire that episode, then let a genuinely newer one open.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/replay.out" 2> "$dir/replay.err" \
    || fail "remaining wake could not be re-drained"
  replay_err="$dir/replay.err"
  grep "$(printf '\tcheck\tsecond\t')" "$dir/replay.out" >/dev/null \
    || fail "remaining wake did not re-surface"
  grep "$(printf '\tcheck\tthird\t')" "$dir/replay.out" >/dev/null \
    || fail "second remaining wake did not re-surface"
  newer_sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  newer_generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$newer_sequence" \
    --recovery-generation "$newer_generation" \
    || fail "the handled episode could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledgement left durable wakes queued"

  append_wake "$state" check fourth 'check: newer recovery generation' \
    || fail "newer generation wake append failed"
  newer_marker=$(cat "$state/.watcher-down")
  [ "${newer_marker##*:}" != "$generation" ] \
    || fail "a retired episode did not open a new recovery generation"

  rc=0
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation" > "$dir/stale-ack.out" 2> "$dir/stale-ack.err" || rc=$?
  [ "$rc" -eq 0 ] \
    || fail "a stale acknowledgement failed instead of degrading safely: $(cat "$dir/stale-ack.err")"
  if ! grep -F 'WAKE_ACK_REQUIRED' "$dir/stale-ack.err" >/dev/null \
    || ! grep -F 're-run' "$dir/stale-ack.err" >/dev/null; then
    fail "a stale acknowledgement did not name its own remedy: $(cat "$dir/stale-ack.err")"
  fi
  [ "$(cat "$state/.watcher-down")" = "$newer_marker" ] \
    || fail "a stale acknowledgement retired the newer recovery episode"
  grep "$(printf '\tcheck\tfourth\t')" "$state/.wake-queue" >/dev/null \
    || fail "a stale acknowledgement consumed the newer durable wake"
  pass "wake drain: a stale acknowledgement cannot retire or consume a newer recovery episode"
}

# An acknowledgement for an EARLIER wake while the current one is still
# presented consumes nothing. That must be said plainly, with the exact command
# for the current wake, because "re-run the drain" re-presents the same row and
# invites the same stale acknowledgement again (the refused-ack loop).
stale_ack_remedy() {  # <stderr-file> -> "<seq>\t<generation>"
  local seq generation
  seq=$(sed -n 's/^wake drain: nothing was acknowledged through [0-9][0-9]*.*run bin\/fm-wake-drain.sh --ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]* after handling it$/\1/p' "$1")
  generation=$(sed -n 's/^wake drain: nothing was acknowledged through [0-9][0-9]*.*run bin\/fm-wake-drain.sh --ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\) after handling it$/\1/p' "$1")
  [ -n "$seq" ] && [ -n "$generation" ] || return 1
  printf '%s\t%s\n' "$seq" "$generation"
}

test_stale_ack_that_consumes_nothing_names_the_current_wake() {
  local dir state first_seq first_gen second_seq second_gen remedy rc
  dir=$(make_case stale-ack-current-wake)
  state="$dir/state"

  append_wake "$state" check first 'check: first wake' || fail "first append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" || fail "first drain failed"
  first_seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$dir/first.err")
  first_gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/first.err")
  [ -n "$first_seq" ] && [ -n "$first_gen" ] || fail "first drain printed no acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$first_seq" --recovery-generation "$first_gen" \
    || fail "first acknowledgement failed"

  append_wake "$state" check second 'check: second wake' || fail "second append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/second.out" 2> "$dir/second.err" || fail "second drain failed"
  second_seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$dir/second.err")
  second_gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/second.err")
  [ "$second_seq" -gt "$first_seq" ] || fail "second drain did not present a newer row"

  # The stale acknowledgement: the previous wake's command, re-run from memory.
  rc=0
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$first_seq" --recovery-generation "$first_gen" \
    > "$dir/stale.out" 2> "$dir/stale.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "a stale acknowledgement failed instead of degrading safely: $(cat "$dir/stale.err")"
  grep -F "nothing was acknowledged through $first_seq" "$dir/stale.err" >/dev/null \
    || fail "a no-op acknowledgement was not reported as acknowledging nothing: $(cat "$dir/stale.err")"
  grep -F "the current wake is row $second_seq" "$dir/stale.err" >/dev/null \
    || fail "a no-op acknowledgement did not name the current wake: $(cat "$dir/stale.err")"
  ! grep -F 're-run' "$dir/stale.err" >/dev/null \
    || fail "a no-op acknowledgement told the caller to drain again instead of naming the exact command: $(cat "$dir/stale.err")"
  remedy=$(stale_ack_remedy "$dir/stale.err") \
    || fail "a no-op acknowledgement did not print the exact current command: $(cat "$dir/stale.err")"
  [ "${remedy%%$'\t'*}" = "$second_seq" ] && [ "${remedy##*$'\t'}" = "$second_gen" ] \
    || fail "the printed remedy differs from the drain's own WAKE_ACK_REQUIRED command: $remedy vs $second_seq/$second_gen"
  grep "$(printf '\tcheck\tsecond\t')" "$state/.wake-queue" >/dev/null \
    || fail "a stale acknowledgement consumed the current wake"

  # Following the printed command, verbatim, closes the wake and the episode.
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "${remedy%%$'\t'*}" --recovery-generation "${remedy##*$'\t'}" \
    2> "$dir/remedy.err" || fail "the printed remedy failed: $(cat "$dir/remedy.err")"
  [ ! -s "$state/.wake-queue" ] || fail "the printed remedy left the current wake queued"
  ! grep -F 'nothing was acknowledged' "$dir/remedy.err" >/dev/null \
    || fail "a real acknowledgement was reported as acknowledging nothing: $(cat "$dir/remedy.err")"
  case "$(cat "$state/.watcher-down")" in
    acked:*) ;;
    *) fail "the printed remedy did not retire the recovery episode" ;;
  esac
  pass "wake drain: an acknowledgement that consumes nothing says so and names the exact command for the current wake"
}

test_branch_stale_ack_that_consumes_nothing_names_its_granted_wake() {
  local dir state first_seq first_gen second_seq second_gen remedy
  dir=$(make_case branch-stale-ack-current-wake)
  state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a first" || fail "first signal append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" branch-stale || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish branch-stale 1 || fail "first grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" \
    || fail "first branch drain failed: $(cat "$dir/first.err")"
  first_seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$dir/first.err")
  first_gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/first.err")
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$first_seq" --recovery-generation "$first_gen" \
    || fail "first branch acknowledgement failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" release branch-stale || fail "first grant release failed"

  # The next prompt: a stale escalation for another pane, granted on its own.
  append_wake "$state" stale "fm-window-b" "stale: fm-window-b (idle 378s, possible wedge)" || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish branch-stale 2 || fail "second grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/second.out" 2> "$dir/second.err" \
    || fail "second branch drain failed: $(cat "$dir/second.err")"
  second_seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$dir/second.err")
  second_gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/second.err")
  [ "$second_seq" -eq 2 ] || fail "second branch drain did not present the granted stale row: $(cat "$dir/second.out")"

  # The refused-ack loop's first step: the PREVIOUS wake's command.
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$first_seq" --recovery-generation "$first_gen" \
    > "$dir/stale.out" 2> "$dir/stale.err" || fail "a stale branch acknowledgement failed instead of degrading safely: $(cat "$dir/stale.err")"
  grep -F "nothing was acknowledged through $first_seq" "$dir/stale.err" >/dev/null \
    || fail "the branch's no-op acknowledgement was not reported as acknowledging nothing: $(cat "$dir/stale.err")"
  remedy=$(stale_ack_remedy "$dir/stale.err") \
    || fail "the branch's no-op acknowledgement did not print the exact current command: $(cat "$dir/stale.err")"
  [ "${remedy%%$'\t'*}" = "$second_seq" ] && [ "${remedy##*$'\t'}" = "$second_gen" ] \
    || fail "the branch remedy differs from its drain's WAKE_ACK_REQUIRED command: $remedy vs $second_seq/$second_gen"
  grep "$(printf '\tstale\tfm-window-b\t')" "$state/.wake-queue" >/dev/null \
    || fail "a stale branch acknowledgement consumed the granted wake"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "${remedy%%$'\t'*}" --recovery-generation "${remedy##*$'\t'}" \
    || fail "the branch's printed remedy failed"
  [ ! -s "$state/.wake-queue" ] || fail "the branch's printed remedy left its wake queued"
  FM_STATE_OVERRIDE="$state" "$GRANT" deactivate "$$" branch-stale || fail "branch owner deactivation failed"
  pass "wake drain: a branch acknowledgement that consumes nothing names the exact command for its granted wake"
}

test_recovery_ack_failure_is_reported() {
  local dir state fakebin real_mv rc generation
  dir=$(make_case recovery-ack-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  real_mv=$(command -v mv) || fail "could not locate mv for recovery acknowledgement fixture"
  printf 'pending:handling:fixture\n' > "$state/.watcher-down"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/initial.out" 2> "$dir/initial.err" \
    || fail "initial recovery drain failed"
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through 0 --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/initial.err")
  [ -n "$generation" ] || fail "initial recovery drain omitted its generation"
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "${FM_TEST_ACK_MARKER:-}" ]; then
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$fakebin/mv"

  set +e
  PATH="$fakebin:$PATH" FM_TEST_REAL_MV="$real_mv" FM_TEST_ACK_MARKER="$state/.watcher-down" \
    FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 0 --recovery-generation "$generation" \
      > "$dir/drain.out" 2> "$dir/drain.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "recovery acknowledgement failure was reported as success"
  grep -F 'recovery episode could not be retired safely' "$dir/drain.err" >/dev/null \
    || fail "recovery acknowledgement failure had no explicit diagnostic"
  grep -F 'WAKE_ACK_REQUIRED' "$dir/drain.err" >/dev/null \
    || fail "recovery acknowledgement failure did not name its own remedy"
  [ "$(cat "$state/.watcher-down")" = "pending:handling:$generation" ] \
    || fail "failed acknowledgement corrupted the pending recovery marker"

  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 0 --recovery-generation "$generation" \
    > "$dir/retry.out" 2> "$dir/retry.err" \
    || fail "recovery acknowledgement did not succeed on retry"
  [ "$(cat "$state/.watcher-down")" = "acked:handling:$generation" ] \
    || fail "successful retry did not acknowledge pending recovery state"
  pass "wake drain: recovery acknowledgement failures are explicit and retryable"
}

test_interruption_before_and_after_raw_commit() {
  local dir state before_out after_out replay_out empty_out pid rc count i sequence generation
  dir=$(make_case interruption)
  state="$dir/state"
  before_out="$dir/before.out"
  after_out="$dir/after.out"
  replay_out="$dir/replay.out"
  empty_out="$dir/empty.out"
  printf 'done: interruption fixture\n' > "$state/task.status"
  append_wake "$state" signal task.status "signal: task" || fail "pre-commit interruption wake append failed"

  FM_STATE_OVERRIDE="$state" FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT=5 "$DRAIN" > "$before_out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    if [ "$(cat "$state/.wake-queue.lock/pid" 2>/dev/null || true)" = "$pid" ] \
      && grep -Eq '^(pending|announced):handling:' "$state/.watcher-down" 2>/dev/null; then
      break
    fi
    sleep 0.05
    i=$((i + 1))
  done
  [ "$i" -lt 100 ] || { kill "$pid" 2>/dev/null || true; fail "pre-commit drain never entered its serialized read boundary"; }
  kill -TERM "$pid" 2>/dev/null || fail "could not interrupt drain before raw commitment"
  set +e
  wait "$pid"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "pre-commit interruption unexpectedly succeeded"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$replay_out" 2> "$dir/replay.err" || fail "restored pre-commit wake did not drain"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$replay_out")
  [ "$count" -eq 1 ] || fail "pre-commit interruption lost or duplicated the durable row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/replay.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/replay.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "pre-commit replay acknowledgement failed"

  append_wake "$state" signal task.status "signal: task after commit" || fail "post-commit interruption wake append failed"
  FM_STATE_OVERRIDE="$state" FM_WAKE_ENRICH_TEST_DELAY=5 "$DRAIN" > "$after_out" &
  pid=$!
  wait_for_file_text "$after_out" "$(printf '\tsignal\ttask.status\t')" \
    || { kill "$pid" 2>/dev/null || true; fail "post-commit drain did not print its raw row"; }
  [ -s "$state/.wake-queue" ] \
    || { kill "$pid" 2>/dev/null || true; fail "post-commit drain consumed its raw row before handling acknowledgement"; }
  kill -TERM "$pid" 2>/dev/null || fail "could not interrupt drain after raw presentation"
  set +e
  wait "$pid"
  set -e
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$empty_out" 2> "$dir/after-replay.err" \
    || fail "drain after post-presentation interruption failed"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$empty_out")
  [ "$count" -eq 1 ] || fail "interrupted handling did not replay its durable row exactly once"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/after-replay.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/after-replay.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "post-interruption replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged interrupted wake remained durable"
  pass "interruptions preserve durable rows until post-handling acknowledgement"
}

# The guarded self-announced status append (fm_wake_status_append_self_announced)
# and the seen-signature gate it shares with the watcher's signal scan. Both
# directions of the dedup contract are pinned through the real library
# functions: a file this home already knows (seen marker or OPEN DECISIONS
# fold) plus the home's own bookkeeping close stays
# announced (no wake), while ANY unannounced byte - a pending foreign line, a
# missing cursor, a later different note - reads as wake-worthy.
test_self_announced_append_guards() {
  local dir state status folded rc=0
  dir=$(make_case self-announced-append)
  state="$dir/state"
  status="$state/t.status"
  folded="$state/folded.status"

  run_wake_lib() {
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; shift; "$@"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$@"
  }

  # FIRST status change: a fresh file with no marker is unannounced (wakes).
  printf 'working: first line\n' > "$status"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "a never-announced status file read as already announced"

  # A close over those never-announced bytes must not swallow them.
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=k0]: answered: too early' || rc=$?
  [ "$rc" -eq 1 ] || fail "a close over never-announced bytes did not fail toward waking (rc=$rc)"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "a close over never-announced bytes swallowed the pending wake"

  # Prime the marker to current (the watcher just surfaced/absorbed everything).
  prime_status_seen "$state" "$status" || fail "could not prime the seen marker"

  # A self-announced bookkeeping close on a fully announced file is suppressed.
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=k1]: answered: closed by this home' \
    || fail "self-announced append on an announced file was not suppressed (rc=$?)"
  sed -E 's/ \[at=[0-9]+\]//' "$status" | grep -Fq 'resolved [key=k1]: answered: closed by this home' \
    || fail "the suppressed close was not appended"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    || fail "the self-announced close left unannounced bytes behind"

  # A later DIFFERENT note from any other writer still wakes.
  printf 'needs-decision [key=k2]: a new decision\n' >> "$status"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "a later different note on the same task read as already announced"

  # With that foreign line pending, a bookkeeping close must NOT advance the
  # marker over it: the close appends but the file stays wake-worthy.
  rc=0
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=k1]: answered: second close' || rc=$?
  [ "$rc" -eq 1 ] || fail "a close over pending foreign bytes did not fail toward waking (rc=$rc)"
  sed -E 's/ \[at=[0-9]+\]//' "$status" | grep -Fq 'resolved [key=k1]: answered: second close' \
    || fail "the fail-toward-waking close was not appended"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "a close over pending foreign bytes swallowed the pending wake"

  # UTF-8 close on an announced file: byte accounting must hold for multibyte.
  prime_status_seen "$state" "$status" || fail "could not re-prime the seen marker"
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    "$(printf 'resolved [key=k2]: answered: caf\xc3\xa9 rentr\xc3\xa9e')" \
    || fail "a multibyte self-announced close was not suppressed (rc=$?)"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    || fail "multibyte byte accounting broke the self-announce guard"

  # Issue 4767: a drain that folded OPEN DECISIONS has already presented those
  # bytes to this home even when the watcher has not written a matching seen
  # marker. The bookkeeping close must stay quiet; a later worker line must not.
  printf 'needs-decision [key=k3]: pick one\n' > "$folded"
  run_wake_lib fm_wake_signal_seen_current "$state" "$folded" \
    && fail "an unfolded file without a seen marker read as announced"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    status_open_decisions_incremental "$2" >/dev/null
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$folded" \
    || fail "could not fold the open decision"
  run_wake_lib fm_wake_status_append_self_announced "$state" "$folded" \
    'resolved [key=k3]: answered: folded close' \
    || fail "a close after an OPEN DECISIONS fold was not self-announced (rc=$?)"
  run_wake_lib fm_wake_signal_seen_current "$state" "$folded" \
    || fail "the folded close left unannounced bytes behind"
  printf 'blocked: worker still needs help\n' >> "$folded"
  run_wake_lib fm_wake_signal_seen_current "$state" "$folded" \
    && fail "a later worker line after a folded close was swallowed"

  pass "self-announced appends suppress only their own bytes and fail toward waking"
}

# Two distinct --resolve-key closes after an OPEN DECISIONS fold record their
# own byte ranges, so the watcher's span classification never reports the
# answers. The fold alone does not mark the worker's decisions seen, because
# any actor's drain folds: a folded decision this home has not answered still
# classifies as a new signal. Once the watcher has classified the worker's
# decisions and nothing beyond them, only the owned-append ledger can vouch
# for the two answers sitting past that offset, and a later worker line past
# the recorded ranges still wakes.
test_separate_self_announced_answers_after_fold_are_owned() {
  local dir state status rc events pre_answer ident
  dir=$(make_case multi-answer-owned)
  state="$dir/state"
  status="$state/t.status"

  run_wake_lib() {
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; shift; "$@"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$@"
  }

  {
    printf 'needs-decision [key=k1]: pick REST or RPC\n'
    printf 'needs-decision [key=k2]: pick us-east or eu-west\n'
    printf 'needs-decision [key=k3]: pick a database\n'
  } > "$status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>"$dir/fold.err" \
    || fail "the OPEN DECISIONS fold drain failed"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "a fold alone marked unclassified worker decisions as seen"

  pre_answer=$(wc -c < "$status" | tr -d '[:space:]')
  rc=0
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=k1]: answered: REST' || rc=$?
  [ "$rc" -eq 1 ] || fail "the first answer over unclassified decisions did not fail toward waking (rc=$rc)"
  rc=0
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=k2]: answered: eu-west' || rc=$?
  [ "$rc" -eq 1 ] || fail "the second answer over unclassified decisions did not fail toward waking (rc=$rc)"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "unclassified worker decisions were hidden behind this home's answers"

  events=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; status_span_first_actionable "$2" 0' _ "$ROOT/bin/fm-classify-lib.sh" "$status") \
    || fail "the unanswered folded decision was not classified as actionable"
  [ "$events" = 'needs-decision [key=k3]: pick a database' ] \
    || fail "the span classification reported more than the unanswered decision: $events"

  ident=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"; _fm_open_decisions_file_ident "$2"
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$status") \
    || fail "could not read the status identity"
  run_wake_lib fm_wake_status_seen_commit "$state" "$status" "$pre_answer" "$ident" \
    || fail "could not record the watcher classifying the worker's decisions"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    || fail "the owned answers past the classified offset were left to re-wake this home"

  printf 'blocked [key=creds]: need staging credentials\n' >> "$status"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "a later worker line after two owned answers was swallowed"

  pass "separate self-announced answers after a fold stay owned; worker decisions and later lines still wake"
}

# The owned ledger only vouches for growth it recorded. A signature change
# with no growth past the classified offset, such as the log turning
# unreadable, must still read as unreported, before and after owned growth.
test_unreadable_status_is_not_owned() {
  local dir state status
  dir=$(make_case owned-unreadable)
  state="$dir/state"
  status="$state/t.status"

  run_wake_lib() {
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; shift; "$@"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$@"
  }

  if [ "$(id -u)" -eq 0 ]; then
    pass "unreadable status check skipped: root reads mode-000 files"
    return 0
  fi
  printf 'needs-decision [key=k1]: pick one\n' > "$status"
  run_wake_lib fm_wake_status_mark_current "$state" "$status" \
    || fail "could not prime the announced baseline"
  chmod 000 "$status"
  if run_wake_lib fm_wake_signal_seen_current "$state" "$status"; then
    chmod 600 "$status"
    fail "an unreadable fully classified status read as already seen"
  fi
  chmod 600 "$status"

  run_wake_lib fm_wake_status_mark_current "$state" "$status" \
    || fail "could not re-prime the announced baseline"
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=k1]: answered: one' \
    || fail "the owned close was not self-announced"
  printf 'needs-decision [key=k2]: pick two\n' >> "$status"
  run_wake_lib fm_wake_status_mark_current "$state" "$status" \
    || fail "could not record the watcher classifying the worker line"
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=k2]: answered: two' \
    || fail "the second owned close was not self-announced"
  chmod 000 "$status"
  if run_wake_lib fm_wake_signal_seen_current "$state" "$status"; then
    chmod 600 "$status"
    fail "an unreadable status after owned growth read as already seen"
  fi
  chmod 600 "$status"
  pass "an unreadable status still reads as unreported, with or without owned growth"
}

test_folded_worker_resolved_is_not_owned_lag() {
  local dir state status rc
  dir=$(make_case folded-worker-resolved)
  state="$dir/state"
  status="$state/t.status"

  run_wake_lib() {
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; shift; "$@"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$@"
  }

  {
    printf 'needs-decision [key=budget]: approve spend?\n'
    printf 'needs-decision [key=vendor]: vendor A or B?\n'
    printf 'resolved [key=vendor]: picked vendor B myself, cheaper\n'
  } > "$status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>"$dir/fold.err" \
    || fail "the OPEN DECISIONS fold drain failed"

  rc=0
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=budget]: answered: approved' || rc=$?
  [ "$rc" -eq 1 ] || fail "a close over a folded worker resolved did not fail toward waking (rc=$rc)"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    && fail "a worker resolved in the folded span was treated as already owned"

  pass "a worker resolved in fold lag still wakes after this home's close"
}

# A trap that fires inside a lock's critical section abandons the holding
# frame, and the exit path then re-acquires the same lock (a TERM inside a
# recovery-marker section is the reproduced case: the watcher's reap wedged
# forever spinning against its own pid). The same-process re-acquire must
# reclaim the abandoned hold, while a SUBSHELL still waits on its parent's
# live hold exactly as before.
test_self_held_lock_reclaims_instead_of_deadlocking() {
  local dir state rc
  dir=$(make_case self-held-lock)
  state="$dir/state"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    lock="$2/.fixture.lock"
    fm_lock_acquire_wait "$lock" || exit 10
    fm_lock_try_acquire "$lock" || exit 11
    fm_lock_release "$lock"
    [ ! -e "$lock" ] && [ ! -L "$lock" ] || exit 12
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" || rc=$?
  [ "$rc" -eq 0 ] || fail "self-held lock was not reclaimed cleanly (rc=$rc)"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    lock="$2/.fixture2.lock"
    fm_lock_acquire_wait "$lock" || exit 10
    ( fm_lock_try_acquire "$lock" && exit 13; exit 0 ) || exit 13
    fm_lock_release "$lock"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" || rc=$?
  [ "$rc" -eq 0 ] || fail "a subshell reclaimed its parent's live hold (rc=$rc)"
  pass "an abandoned same-process lock hold is reclaimed; a parent's live hold is not"
}

# A waiter behind a live holder keeps waiting while the lock's directory
# exists, but once a teardown removes that directory the lock can never be
# created, so the wait must return within its stated 0.2s bound instead of
# polling at 0.1s forever - the shape that kept orphaned watchers and
# reconcile scans of removed test homes spinning under init.
test_lock_wait_returns_when_its_directory_is_removed() {
  local dir state holder waiter rc i
  dir=$(make_case lock-dir-removed)
  state="$dir/state"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2/.fixture.lock" || exit 10
    : > "$2/holder.ready"
    exec sleep "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$FM_TEST_STUB_MAX_BLOCK_SECONDS" &
  holder=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -e "$state/holder.ready" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$state/holder.ready" ] || fail "the fixture holder never took the lock"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2/.fixture.lock"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" &
  waiter=$!
  sleep 1
  if ! kill -0 "$waiter" 2>/dev/null; then
    kill -TERM "$holder" 2>/dev/null || true
    fail "the waiter stopped waiting on a live hold while its directory still existed"
  fi
  remove_dir_at_once "$state" || fail "the fixture could not remove the lock's directory"
  i=0
  while [ "$i" -lt 20 ] && kill -0 "$waiter" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  kill -TERM "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  if kill -0 "$waiter" 2>/dev/null; then
    kill -TERM "$waiter" 2>/dev/null || true
    wait "$waiter" 2>/dev/null || true
    fail "the lock wait kept polling after its directory was removed"
  fi
  rc=0
  wait "$waiter" || rc=$?
  [ "$rc" -eq 1 ] || fail "the lock wait over a removed directory returned $rc, not 1"
  pass "a lock wait returns within its bound once its directory is removed"
}

test_subshell_lock_ownership_without_bashpid() {
  local dir state rc
  dir=$(make_case subshell-lock-ownership)
  state="$dir/state"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    unset BASHPID
    . "$1"
    lock="$2/.fixture.lock"
    fm_lock_acquire_wait "$lock" || exit 10
    ( fm_lock_release "$lock" )
    [ "$(cat "$lock/pid")" = "$$" ] || exit 11
    ( fm_lock_try_acquire "$lock" && exit 12; exit 0 ) || exit 12
    fm_lock_release "$lock"
    (
      fm_lock_acquire_wait "$lock" || exit 13
      [ "$(cat "$lock/pid")" != "$$" ] || exit 14
      fm_lock_try_acquire "$lock" || exit 15
      fm_lock_set_role "$lock" terminal-check || exit 16
      fm_lock_release "$lock"
      [ ! -e "$lock" ] && [ ! -L "$lock" ] || exit 17
    ) || exit $?
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" || rc=$?
  [ "$rc" -eq 0 ] || fail "subshell lock ownership without BASHPID failed (rc=$rc)"
  pass "without BASHPID a subshell cannot release or reclaim its parent lock and owns its own hold"
}

# A bounded waiter acquires in a helper process, but the caller must own the
# lock once contention clears so it can safely hold and release the critical
# section itself.
test_bounded_lock_handoff_after_contention() {
  local dir state lock holder_pid waiter_pid i recorded_pid real_sleep sleep_log
  dir=$(make_case bounded-lock-handoff)
  state="$dir/state"
  lock="$state/.fixture.lock"
  sleep_log="$dir/waiter-sleeps"
  real_sleep=$(command -v sleep) || fail "sleep is unavailable for the handoff fixture"
  cat > "$dir/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_HANDOFF_SLEEP_LOG"
exec "$FM_HANDOFF_REAL_SLEEP" "$@"
SH
  chmod +x "$dir/fakebin/sleep"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2" || exit 10
    printf "ready\n" > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$dir/holder.ready" "$dir/release-holder" &
  holder_pid=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/holder.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/holder.ready" ] \
    || { kill "$holder_pid" 2>/dev/null || true; fail "handoff fixture holder never acquired its lock"; }

  PATH="$dir/fakebin:$PATH" FM_HANDOFF_SLEEP_LOG="$sleep_log" FM_HANDOFF_REAL_SLEEP="$real_sleep" \
    FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait_bounded "$2" 5 || exit 11
    current=${BASHPID:-$$}
    printf "%s\n" "$current" > "$3"
    while [ ! -e "$4" ]; do sleep 0.05; done
    [ "$(cat "$2/pid" 2>/dev/null || true)" = "$current" ] || exit 12
    fm_lock_release "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$dir/waiter.ready" "$dir/release-waiter" &
  waiter_pid=$!
  i=0
  while [ "$i" -lt 100 ] && ! grep -Fx '0.1' "$sleep_log" >/dev/null 2>&1; do
    sleep 0.05
    i=$((i + 1))
  done
  grep -Fx '0.1' "$sleep_log" >/dev/null 2>&1 \
    || { kill "$holder_pid" "$waiter_pid" 2>/dev/null || true; fail "bounded helper never entered its contended wait"; }
  [ ! -e "$dir/waiter.ready" ] \
    || { kill "$holder_pid" "$waiter_pid" 2>/dev/null || true; fail "bounded waiter bypassed a live holder"; }

  : > "$dir/release-holder"
  wait "$holder_pid" || { kill "$waiter_pid" 2>/dev/null || true; fail "fixture holder did not release cleanly"; }
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/waiter.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/waiter.ready" ] \
    || { kill "$waiter_pid" 2>/dev/null || true; fail "bounded waiter did not acquire after contention cleared"; }
  recorded_pid=$(cat "$dir/waiter.ready")
  [ "$recorded_pid" = "$waiter_pid" ] && [ "$(cat "$lock/pid" 2>/dev/null || true)" = "$waiter_pid" ] \
    || { kill "$waiter_pid" 2>/dev/null || true; fail "bounded acquire did not hand lock ownership to its caller"; }
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    if fm_lock_try_acquire "$2"; then fm_lock_release "$2"; exit 1; fi
    [ "${FM_LOCK_HELD_PID:-}" = "$3" ]
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$waiter_pid" \
    || { kill "$waiter_pid" 2>/dev/null || true; fail "a contender took the lock from its live handed-off caller"; }

  : > "$dir/release-waiter"
  wait "$waiter_pid" || fail "caller could not release its handed-off lock"
  [ ! -e "$lock" ] && [ ! -L "$lock" ] || fail "handed-off lock remained after caller release"
  pass "bounded acquire hands ownership to the waiting caller after contention"
}

# A live-but-stuck presentation lock must not strand the executable drain. The
# presentation remains retriable on the next pass, while the separate queue
# mutation lock keeps its blocking all-or-nothing acknowledgement contract.
test_live_presentation_holder_is_deadlined_without_weakening_ack() {
  local dir state status queue_out queue_err first_out first_err second_out second_err replay_out replay_err
  local queue_holder presentation_holder ack_holder i start elapsed rc advisory_count
  dir=$(make_case presentation-lock-deadline)
  state="$dir/state"
  status="$state/task.status"
  queue_out="$dir/queue.out"
  queue_err="$dir/queue.err"
  first_out="$dir/first.out"
  first_err="$dir/first.err"
  second_out="$dir/second.out"
  second_err="$dir/second.err"
  replay_out="$dir/replay.out"
  replay_err="$dir/replay.err"

  printf 'needs-decision [key=fixture]: presentation remains retriable\n' > "$status"
  append_wake "$state" signal task.status "signal: $status" \
    || fail "could not seed the presentation-deadline wake"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    printf "ready\n" > "$3"
    exec sleep 30
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.wake-queue.lock" "$dir/queue.ready" &
  queue_holder=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/queue.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/queue.ready" ] \
    || { kill "$queue_holder" 2>/dev/null || true; fail "queue holder never acquired its lock"; }

  start=$(date +%s)
  FM_STATE_OVERRIDE="$state" FM_STATUS_PRESENTATION_LOCK_TIMEOUT=1 \
    "$DRAIN" > "$queue_out" 2> "$queue_err" \
    || { kill "$queue_holder" 2>/dev/null || true; fail "bounded queue presentation drain failed"; }
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -le 4 ] \
    || { kill "$queue_holder" 2>/dev/null || true; fail "queue lock delayed the drain for ${elapsed}s"; }
  advisory_count=$(grep -Fc \
    "WAKE DRAIN SKIPPED: queue lock remains held by live pid $queue_holder" \
    "$queue_out" || true)
  [ "$advisory_count" -eq 1 ] \
    || { kill "$queue_holder" 2>/dev/null || true; fail "queue deadline did not emit exactly one holder advisory"; }
  [ ! -s "$queue_err" ] \
    || { kill "$queue_holder" 2>/dev/null || true; fail "queue deadline leaked helper-process diagnostics"; }
  if grep "$(printf '\tsignal\t')" "$queue_out" >/dev/null \
    || grep -F 'WAKE_ACK_REQUIRED:' "$queue_err" >/dev/null; then
    kill "$queue_holder" 2>/dev/null || true
    fail "contended queue lock allowed a partial drain"
  fi
  grep "$(printf '\tsignal\t')" "$state/.wake-queue" >/dev/null \
    || { kill "$queue_holder" 2>/dev/null || true; fail "contended queue lock changed the durable wake"; }

  kill "$queue_holder" 2>/dev/null || true
  wait "$queue_holder" 2>/dev/null || true

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    printf "ready\n" > "$3"
    exec sleep 30
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.status-presentation-lock" "$dir/presentation.ready" &
  presentation_holder=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/presentation.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/presentation.ready" ] \
    || { kill "$presentation_holder" 2>/dev/null || true; fail "presentation holder never acquired its lock"; }

  start=$(date +%s)
  FM_STATE_OVERRIDE="$state" FM_STATUS_PRESENTATION_LOCK_TIMEOUT=1 \
    "$DRAIN" > "$first_out" 2> "$first_err" \
    || { kill "$presentation_holder" 2>/dev/null || true; fail "bounded presentation drain failed"; }
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -le 4 ] \
    || { kill "$presentation_holder" 2>/dev/null || true; fail "presentation lock delayed the drain for ${elapsed}s"; }
  advisory_count=$(grep -Fc \
    "STATUS PRESENTATION SKIPPED: lock remains held by live pid $presentation_holder" \
    "$first_out" || true)
  [ "$advisory_count" -eq 1 ] \
    || { kill "$presentation_holder" 2>/dev/null || true; fail "presentation deadline did not emit exactly one holder advisory"; }
  if grep -v '^WAKE_ACK_REQUIRED:' "$first_err" | grep . >/dev/null; then
    kill "$presentation_holder" 2>/dev/null || true
    fail "presentation deadline leaked helper-process diagnostics"
  fi
  grep "$(printf '\tsignal\t')" "$first_out" >/dev/null \
    || { kill "$presentation_holder" 2>/dev/null || true; fail "bounded presentation dropped the durable wake row"; }
  if grep -E '^  task\.status[ ,a-z]*: needs-decision \[key=fixture\]' "$first_out" >/dev/null; then
    kill "$presentation_holder" 2>/dev/null || true
    fail "contended presentation emitted status content without its cursor lock"
  fi

  kill "$presentation_holder" 2>/dev/null || true
  wait "$presentation_holder" 2>/dev/null || true
  FM_STATE_OVERRIDE="$state" FM_STATUS_PRESENTATION_LOCK_TIMEOUT=1 \
    "$DRAIN" > "$second_out" 2> "$second_err" || fail "presentation retry failed"
  grep -F '  task.status latest: needs-decision [key=fixture]: presentation remains retriable' "$second_out" >/dev/null \
    || fail "the next presentation pass did not surface the skipped status"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    printf "ready\n" > "$3"
    exec sleep 30
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.wake-queue.lock" "$dir/ack.ready" &
  ack_holder=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$dir/ack.ready" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -s "$dir/ack.ready" ] \
    || { kill "$ack_holder" 2>/dev/null || true; fail "acknowledgement holder never acquired the queue lock"; }

  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    shift
    fm_run_timed 1 "$@"
  ' _ "$ROOT/bin/fm-timeout-lib.sh" "$DRAIN" \
    --ack-through "$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$second_err")" \
    --recovery-generation "$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$second_err")" \
    > "$dir/ack-held.out" 2> "$dir/ack-held.err" || rc=$?
  [ "$rc" -eq 124 ] \
    || { kill "$ack_holder" 2>/dev/null || true; fail "held acknowledgement lock did not retain blocking semantics (rc=$rc)"; }

  kill "$ack_holder" 2>/dev/null || true
  wait "$ack_holder" 2>/dev/null || true
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$replay_out" 2> "$replay_err" \
    || fail "drain after the interrupted acknowledgement failed"
  grep "$(printf '\tsignal\t')" "$replay_out" >/dev/null \
    || fail "the held acknowledgement lock allowed a partial consume"
  ack_drain_err "$state" "$replay_err" \
    || fail "the intact wake could not be acknowledged after contention cleared"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged presentation fixture remained queued"
  pass "presentation lock waits are bounded and retriable without weakening acknowledgement atomicity"
}

test_malformed_presentation_lock_reports_acquire_failure() {
  local dir state status out err
  dir=$(make_case malformed-presentation-lock)
  state="$dir/state"
  status="$state/task.status"
  out="$dir/drain.out"
  err="$dir/drain.err"

  printf 'needs-decision [key=fixture]: malformed lock remains retriable\n' > "$status"
  append_wake "$state" signal task.status "signal: $status" \
    || fail "could not seed the malformed-lock wake"
  : > "$state/.status-presentation-lock"

  # Keep the malformed lock within the freshness window during this case.
  # Even after that window expires, recovery refuses this regular-file lock.
  FM_STATE_OVERRIDE="$state" FM_STATUS_PRESENTATION_LOCK_TIMEOUT=1 FM_LOCK_STALE_AFTER=3600 \
    "$DRAIN" > "$out" 2> "$err" || fail "malformed-lock drain failed"
  grep -F 'wake drain: status presentation lock could not be acquired safely' "$err" >/dev/null \
    || fail "malformed presentation lock did not report an acquire failure"
  if grep -F 'STATUS PRESENTATION SKIPPED: lock remains held by live pid' "$out" >/dev/null; then
    fail "malformed presentation lock was reported as live-holder contention"
  fi
  grep "$(printf '\tsignal\t')" "$out" >/dev/null \
    || fail "malformed presentation lock dropped the durable wake row"
  pass "malformed presentation locks report acquire failure instead of contention"
}

# The owned-append ledger is wake-only: it must never withhold a person-facing
# turn-ended annotation. An in-flight watcher classification that commits after
# this home's own close regresses the classified offset behind the owned bytes -
# exactly the state the wake scan treats as already owned - so the wake stays
# suppressed while the historical annotation must still present the line.
test_owned_growth_still_annotates_turn_ended() {
  local dir state out err status pre_close ident
  dir=$(make_case owned-historical)
  state="$dir/state"
  out="$dir/drain.out"
  err="$dir/drain.err"
  status="$state/scout.status"

  run_wake_lib() {
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; shift; "$@"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$@"
  }

  printf 'needs-decision [key=budget]: approve spend?\n' > "$status"
  prime_status_seen "$state" "$status" || fail "could not prime the scout seen marker"
  pre_close=$(wc -c < "$status" | tr -d '[:space:]')
  run_wake_lib fm_wake_status_append_self_announced "$state" "$status" \
    'resolved [key=budget]: answered: approved' \
    || fail "the answerer close was not self-announced"
  ident=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"; _fm_open_decisions_file_ident "$2"
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$status") \
    || fail "could not read the status identity"
  run_wake_lib fm_wake_status_seen_commit "$state" "$status" "$pre_close" "$ident" \
    || fail "could not replay the stale watcher classification"
  run_wake_lib fm_wake_signal_seen_current "$state" "$status" \
    || fail "owned-only growth did not suppress the wake"

  : > "$state/scout.turn-ended"
  append_wake "$state" signal scout.turn-ended "signal: $state/scout.turn-ended" \
    || fail "turn-ended wake append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "drain failed"
  sed -E 's/ \[at=[0-9]+\]//' "$out" | grep -E '^  scout\.status[ ,a-z]*: resolved \[key=budget\]: answered: approved' >/dev/null \
    || fail "owned growth hid this home's own close from the turn-ended annotation: $(cat "$out")"
  pass "owned growth suppresses the wake without hiding the turn-ended annotation"
}

# Drain-time historical annotation staleness: a turn-ended-only wake row must
# not present an already-announced status line as a new update, while a status
# file with unannounced bytes keeps its annotation and a direct status row is
# always annotated. Driven through the real drain executable.
test_historical_annotation_skips_announced_status() {
  local dir state out err
  dir=$(make_case historical-annotation)
  state="$dir/state"
  out="$dir/drain.out"
  err="$dir/drain.err"

  printf 'working: long scout still going\n' > "$state/scout.status"
  prime_status_seen "$state" "$state/scout.status" \
    || fail "could not prime the scout seen marker"
  : > "$state/scout.turn-ended"
  append_wake "$state" signal scout.turn-ended "signal: $state/scout.turn-ended" \
    || fail "turn-ended wake append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "drain failed"
  if grep -E '^  scout\.status[ ,a-z]*: working: long scout still going' "$out" >/dev/null; then
    fail "a fully announced status line was replayed as a historical annotation"
  fi
  grep -F 'scout.turn-ended' "$out" >/dev/null \
    || fail "suppressing the stale annotation dropped the turn-ended wake row itself"
  ack_drain_err "$state" "$err" || fail "could not acknowledge the first drain"

  # Unannounced status bytes: the historical annotation is genuinely new
  # information and must stay.
  printf 'working: fresh unannounced progress\n' >> "$state/scout.status"
  : > "$state/scout.turn-ended"
  append_wake "$state" signal scout.turn-ended "signal: $state/scout.turn-ended" \
    || fail "second turn-ended wake append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "second drain failed"
  grep -F 'historical, maybe not the trigger: working: fresh unannounced progress' "$out" >/dev/null \
    || fail "an unannounced status line lost its historical annotation"
  ack_drain_err "$state" "$err" || fail "could not acknowledge the second drain"

  # A direct status row is the announcement itself and is always annotated,
  # even when the seen marker already covers the file.
  printf 'done: scout finished\n' >> "$state/scout.status"
  prime_status_seen "$state" "$state/scout.status" \
    || fail "could not prime the marker for the direct-row leg"
  append_wake "$state" signal scout.status "signal: $state/scout.status" \
    || fail "direct status wake append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "third drain failed"
  grep -F '  scout.status latest: done: scout finished' "$out" >/dev/null \
    || fail "a direct status row lost its annotation"
  pass "historical annotations replay nothing already announced and keep everything new"
}

test_wake_queue_prune_task() {
  local dir state queue
  dir=$(make_case prune)
  state="$dir/state"
  queue="$state/.wake-queue"

  append_wake "$state" stale "test:window-a" "stale: test:window-a"
  append_wake "$state" signal "task-a.status" "signal: $state/task-a.status"
  append_wake "$state" signal "task-a.turn-ended" "signal: $state/task-a.turn-ended"
  append_wake "$state" check "$state/task-a.check.sh" "check: $state/task-a.check.sh: merged: https://example.test/pr/1"
  append_wake "$state" stale "test:window-b" "stale: test:window-b"
  append_wake "$state" signal "task-b.status" "signal: $state/task-b.status"
  append_wake "$state" check "$state/task-b.check.sh" "check: $state/task-b.check.sh: merged: https://example.test/pr/2"

  FM_STATE_OVERRIDE="$state" bash -c '. "$0/bin/fm-wake-lib.sh"; fm_wake_queue_prune_task "$1" "$2" "$3"' "$ROOT" "$state" "task-a" "test:window-a" \
    || fail "fm_wake_queue_prune_task returned non-zero"

  grep -F 'test:window-a' "$queue" >/dev/null && fail "prune left stale wake for task-a"
  grep -F 'task-a.status' "$queue" >/dev/null && fail "prune left status wake for task-a"
  grep -F 'task-a.turn-ended' "$queue" >/dev/null && fail "prune left turn-ended wake for task-a"
  grep -F 'task-a.check.sh' "$queue" >/dev/null && fail "prune left check wake for task-a"
  grep -F 'test:window-b' "$queue" >/dev/null || fail "prune removed stale wake for task-b"
  grep -F 'task-b.status' "$queue" >/dev/null || fail "prune removed status wake for task-b"
  grep -F 'task-b.check.sh' "$queue" >/dev/null || fail "prune removed check wake for task-b"

  pass "fm_wake_queue_prune_task: prunes wakes for target task without touching other tasks"
}

# Scratch a drain minted under the queue lock and never removed was left by a
# drain that died mid-write; the next locked drain rotates it away.
test_drain_rotates_orphaned_scratch() {
  local dir state name
  dir=$(make_case scratch-rotation)
  state="$dir/state"
  for name in .main-eligible-rows.tmp.dead01 .wake-rows.consume.dead02 .wake-queue.retire.dead03 \
    .wake-queue.ack.dead04 .wake-queue.actor-view.dead05; do
    : > "$state/$name"
  done
  : > "$state/.main-eligible-rows"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "drain failed with orphaned scratch present"
  for name in .main-eligible-rows.tmp.dead01 .wake-rows.consume.dead02 .wake-queue.retire.dead03 \
    .wake-queue.ack.dead04 .wake-queue.actor-view.dead05; do
    [ ! -e "$state/$name" ] || fail "drain left orphaned scratch $name behind"
  done
  [ -e "$state/.main-eligible-rows" ] || fail "scratch rotation removed the live main rows claim"
  pass "drain rotates scratch files an interrupted drain left under the queue lock"
}

test_refused_disposition_type_is_named_not_silently_exited() {
  local dir state url generation
  dir=$(make_case reported-disposition)
  state="$dir/state"
  url=https://example.test/owner/repo/pull/13
  printf 'kind=ship\nbackend=herdr\nwindow=test:landed\n' > "$state/landed.meta"
  append_wake "$state" check "merged-landed-$url" "check: merge landed: landed $url" || fail "could not queue merge"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$dir/drain.err" || fail "initial drain failed"
  generation=$(recovery_marker_generation "$state/.watcher-down")
  if FM_STATE_OVERRIDE="$state" "$DRAIN" --disposition 1 --recovery-generation "$generation" reported "report:The fix landed in $url" > "$dir/out" 2> "$dir/err"; then
    fail "reported was accepted as a wake-drain disposition"
  fi
  grep -Fq "unknown disposition 'reported'" "$dir/err" || fail "refusal did not name the refused type: $(cat "$dir/err")"
  grep -Fq 'already-handled' "$dir/err" || fail "refusal did not name the accepted types: $(cat "$dir/err")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --disposition 1 --recovery-generation "$generation" already-handled "report:The fix landed in $url" >/dev/null 2>&1 \
    || fail "the documented terminal receipt was refused after the wrong type"
  pass "a refused disposition type names the accepted types instead of exiting silently"
}

test_wait_and_wedge_observations_keep_the_ordinary_ack_path() {
  local actor dir state out err
  for actor in main branch; do
    dir=$(make_case "ordinary-stale-$actor")
    state="$dir/state"
    printf 'kind=ship\nwindow=test:waiter\n' > "$state/waiter.meta"
    printf 'kind=ship\nwindow=test:worker\n' > "$state/worker.meta"
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; fm_wake_append_observation test:waiter "stale: test:waiter"
    ' _ "$ROOT/bin/fm-wake-lib.sh" || fail "could not queue wait"
    [ "$(cut -f5 "$state/.wake-queue")" = 'stale: test:waiter' ] || fail "classifying a wait changed its wake payload"
    append_wake "$state" stale test:worker 'stale: test:worker (idle 500s, possible wedge, escalation 1)' || fail "could not queue wedge"
    if [ "$actor" = branch ]; then
      FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" ordinary-stale || fail "branch owner activation failed"
      FM_STATE_OVERRIDE="$state" "$GRANT" publish ordinary-stale 1 2 || fail "branch grant publication failed"
    fi
    out="$dir/drain.out"
    err="$dir/drain.err"
    FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR="$actor" "$DRAIN" > "$out" 2> "$err" || fail "$actor drain failed"
    grep -Fq 'stale: test:waiter' "$out" || fail "$actor did not present the wait observation"
    grep -Fq 'possible wedge, escalation 1' "$out" || fail "$actor did not present the wedge observation"
    if [ "$actor" = branch ]; then
      [ -z "$(FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --pending-action)" ] \
        || fail "branch kept its grant open for an observation"
    fi
    FM_SUPERVISION_ACTOR="$actor" ack_drain_err "$state" "$err" \
      || fail "$actor mistook an observation for endpoint recovery"
    [ ! -s "$state/.wake-queue" ] || fail "$actor left an observation queued"
  done
  pass "main and branch acknowledge observations without claiming to recover an endpoint"
}

test_ack_does_not_drop_a_vanished_endpoint_without_reconciliation() {
  local dir state
  dir=$(make_case vanished-endpoint-receipt)
  state="$dir/state"
  printf 'kind=ship\nwindow=missing:worker\n' > "$state/vanished.meta"
  append_wake "$state" stale missing:worker 'stale: missing:worker (endpoint disappeared)' \
    || fail "could not queue the vanished endpoint"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" \
    || fail "could not present the vanished endpoint"
  ack_drain_err "$state" "$dir/first.err" > "$dir/ack.out" 2>&1 || true
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/replay.out" 2> "$dir/replay.err" \
    || fail "could not replay the drain"
  grep -Fq 'stale: missing:worker (endpoint disappeared)' "$dir/replay.out" \
    || fail "bare acknowledgement discarded the unreconciled endpoint"
  pass "a vanished endpoint survives acknowledgement without a disposition"
}

test_partial_ack_keeps_a_refused_steer_and_does_not_repeat_a_reported_merge() {
  local dir state first replay generation newer old_seq heartbeat_seq merged_seq url
  dir=$(make_case mixed-action-receipts)
  state="$dir/state"
  url=https://example.test/owner/repo/pull/12
  printf 'kind=ship\nbackend=herdr\nwindow=missing:worker\n' > "$state/vanished.meta"
  printf 'kind=ship\nbackend=herdr\nwindow=test:runner\n' > "$state/runner.meta"
  append_wake "$state" stale missing:worker 'stale: missing:worker (endpoint disappeared)' || fail "could not queue stale"
  append_wake "$state" heartbeat fleet heartbeat || fail "could not queue heartbeat"
  append_wake "$state" check "merged-landed-$url" "check: merge landed: landed $url" || fail "could not queue merge"
  export FM_STATE_OVERRIDE="$state"
  first=$("$DRAIN" 2> "$dir/first.err") || fail "initial drain failed"
  printf '%s\n' "$first" | grep -Fq 'row 1 endpoint vanished' || fail "the stale action did not name the vanished endpoint"
  printf '%s\n' "$first" | grep -Fq 'row 3 terminal landed' || fail "the terminal action did not name the merged task"
  old_seq=1 heartbeat_seq=2 merged_seq=3
  generation=$(recovery_marker_generation "$state/.watcher-down")
  if "$DRAIN" --deliver "$heartbeat_seq" --recovery-generation "$generation" runner --resolve-key nonexistent 'Check your changes.' > "$dir/refused" 2>&1; then
    fail "nonexistent decision key did not refuse the steer"
  fi
  grep -Fq 'nothing was sent' "$dir/refused" || fail "steer failed before reaching its decision guard: $(cat "$dir/refused")"
  "$DRAIN" --disposition "$old_seq" --recovery-generation "$generation" endpoint-reconciled 'The recorded endpoint is gone. Preserve the work and route recovery.' \
    || fail "endpoint disposition refused"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-branch-outcome.sh" append --task landed --verdict routine \
    --silent true --summary 'Nothing changed.' >/dev/null || fail "could not record the no-op branch result"
  if "$DRAIN" --disposition "$merged_seq" --recovery-generation "$generation" already-handled branch:1; then
    fail "a no-op branch result counted as a terminal handoff"
  fi
  "$DRAIN" --disposition "$merged_seq" --recovery-generation "$generation" already-handled "report:The fix landed in $url" \
    || fail "verified prior report was refused"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_recovery_marker_publish "$STATE/.watcher-down" handling' _ "$ROOT/bin/fm-wake-lib.sh" \
    || fail "could not publish the replacement generation"
  newer=$(recovery_marker_generation "$state/.watcher-down")
  [ "$newer" != "$generation" ] || fail "the replacement did not change the generation"
  if "$DRAIN" --disposition "$heartbeat_seq" --recovery-generation "$generation" blocker-routed 'Recovery could not reach the runner.'; then
    fail "an obsolete generation accepted a disposition"
  fi
  if ack_drain_err "$state" "$dir/first.err" > "$dir/ack.out" 2>&1; then
    fail "partial acknowledgement hid the refused steer"
  fi
  replay=$("$DRAIN" 2> "$dir/replay.err") || fail "replay drain failed"
  printf '%s\n' "$replay" | grep -Fq 'row 2 delivery runner' || fail "the refused steer did not survive replay"
  if printf '%s\n' "$replay" | grep -Fq -e "$url" -e 'endpoint disappeared'; then
    fail "a completed wake reappeared"
  fi
  "$DRAIN" --remind | grep -Fq 'Outstanding wake row 2' || fail "turn-end did not name the unresolved action"
  [ -z "$("$DRAIN" --remind)" ] || fail "turn-end repeated the same unresolved action"
  newer=$(recovery_marker_generation "$state/.watcher-down")
  "$DRAIN" --disposition "$heartbeat_seq" --recovery-generation "$newer" blocker-routed 'Routed the refused steer to the supervisor.' \
    || fail "explicit blocker disposition refused"
  ack_drain_err "$state" "$dir/replay.err" || fail "could not acknowledge the final row"
  [ -z "$("$DRAIN")" ] || fail "completed rows reappeared"
  unset FM_STATE_OVERRIDE
  pass "partial ack keeps the refused steer across generation changes without repeating completed work"
}

test_ack_cannot_bury_an_open_display_blocker_under_working_status() {
  local dir state out generation
  dir=$(make_case display-blocker)
  state="$dir/state"
  printf 'kind=ship\nwindow=test:display\n' > "$state/display.meta"
  printf 'blocked [key=real-display]: inspect the real display\nworking: preserving local proof\n' > "$state/display.status"
  append_wake "$state" signal display.status 'signal: display' || fail "could not queue blocker"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2> "$dir/drain.err") || fail "blocker drain failed"
  printf '%s\n' "$out" | grep -Fq 'row 1 blocker display: blocked [key=real-display]: inspect the real display' \
    || fail "the latest working status hid the open blocker: $out"
  if ack_drain_err "$state" "$dir/drain.err"; then
    fail "bare acknowledgement hid the unresolved blocker"
  fi
  generation=$(recovery_marker_generation "$state/.watcher-down")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --disposition 1 --recovery-generation "$generation" \
    blocker-routed 'Asked Firstmate to arrange the real-display inspection.' || fail "routed blocker was refused"
  ack_drain_err "$state" "$dir/drain.err" || fail "could not acknowledge the routed blocker"
  [ ! -s "$state/.wake-queue" ] || fail "routed blocker remained queued"
  pass "an open display blocker survives a newer working status and a bare acknowledgement"
}

test_multi_row_ack_does_not_send_newlines_in_awk_assignments() {
  local dir state real_awk
  dir=$(make_case portable-multi-ack)
  state="$dir/state"
  real_awk=$(command -v awk)
  cat > "$dir/fakebin/awk" <<'SH'
#!/usr/bin/env bash
previous=
for arg in "$@"; do
  if [ "$previous" = -v ]; then
    case "$arg" in
      *$'\n'*) printf 'awk: newline in -v assignment\n' >&2; exit 1 ;;
    esac
  fi
  previous=$arg
done
exec "$REAL_AWK" "$@"
SH
  chmod +x "$dir/fakebin/awk"
  append_wake "$state" signal one.status first || fail "could not queue first wake"
  append_wake "$state" signal two.status second || fail "could not queue second wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "could not present two wakes"
  [ "$(wc -l < "$state/.wake-queue" | tr -d ' ')" = 2 ] || fail "expected two queued wakes"
  REAL_AWK="$real_awk" PATH="$dir/fakebin:$PATH" ack_drain_err "$state" "$dir/drain.err" \
    || fail "multi-row acknowledgement rejected by portable awk"
  [ ! -s "$state/.wake-queue" ] || fail "multi-row acknowledgement left wakes queued"
  pass "multi-row acknowledgement works when awk rejects newline assignments"
}

test_multiple_receipts_remain_visible_with_portable_awk() {
  local dir state generation real_awk out
  dir=$(make_case portable-receipts)
  state="$dir/state"
  real_awk=$(command -v awk)
  printf 'kind=ship\nwindow=test:one\n' > "$state/one.meta"
  printf 'kind=ship\nwindow=test:two\n' > "$state/two.meta"
  printf 'blocked: first blocker\n' > "$state/one.status"
  printf 'blocked: second blocker\n' > "$state/two.status"
  append_wake "$state" signal one.status first || fail "could not queue first blocker"
  append_wake "$state" signal two.status second || fail "could not queue second blocker"
  append_wake "$state" signal ordinary.status ordinary || fail "could not queue ordinary wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" || fail "initial drain failed"
  if REAL_AWK="$real_awk" PATH="$TMP_ROOT/portable-multi-ack/fakebin:$PATH" \
    ack_drain_err "$state" "$dir/first.err" > "$dir/ack.out" 2>&1; then
    fail "acknowledgement hid outstanding blockers"
  fi
  [ "$(wc -l < "$state/.wake-queue" | tr -d ' ')" = 2 ] \
    || fail "partial acknowledgement did not retain both blockers"
  generation=$(recovery_marker_generation "$state/.watcher-down")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --disposition 1 --recovery-generation "$generation" blocker-routed 'Routed first blocker.' \
    || fail "first disposition failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --disposition 2 --recovery-generation "$generation" blocker-routed 'Routed second blocker.' \
    || fail "second disposition failed"
  out=$(REAL_AWK="$real_awk" PATH="$TMP_ROOT/portable-multi-ack/fakebin:$PATH" \
    FM_STATE_OVERRIDE="$state" "$DRAIN" 2> "$dir/replay.err") || fail "settled receipt drain failed"
  if printf '%s\n' "$out" | grep -Eq '^  row [12] blocker '; then
    fail "settled blocker actions reappeared"
  fi
  REAL_AWK="$real_awk" PATH="$TMP_ROOT/portable-multi-ack/fakebin:$PATH" \
    ack_drain_err "$state" "$dir/replay.err" || fail "settled blockers could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "settled blockers stayed queued"
  pass "multiple pending and settled receipts work with portable awk"
}

test_multi_row_ack_does_not_send_newlines_in_awk_assignments
test_multiple_receipts_remain_visible_with_portable_awk
test_wait_and_wedge_observations_keep_the_ordinary_ack_path
test_ack_does_not_drop_a_vanished_endpoint_without_reconciliation
test_partial_ack_keeps_a_refused_steer_and_does_not_repeat_a_reported_merge
test_ack_cannot_bury_an_open_display_blocker_under_working_status
test_branch_grant_requires_lock_acquisition
test_self_held_lock_reclaims_instead_of_deadlocking
test_lock_wait_returns_when_its_directory_is_removed
test_subshell_lock_ownership_without_bashpid
test_bounded_lock_handoff_after_contention
test_live_presentation_holder_is_deadlined_without_weakening_ack
test_malformed_presentation_lock_reports_acquire_failure
test_self_announced_append_guards
test_separate_self_announced_answers_after_fold_are_owned
test_unreadable_status_is_not_owned
test_folded_worker_resolved_is_not_owned_lag
test_owned_growth_still_annotates_turn_ended
test_historical_annotation_skips_announced_status
test_concurrent_append_and_drain
test_signal_catchup_without_running_watcher
test_heartbeat_reports_a_wake_older_than_one_cycle_as_a_watcher_failure
test_stale_enqueue_before_suppressor
test_not_working_stale_enqueue_before_suppressor
test_check_output_is_queued
test_multiline_check_output_wakes_as_one_line
test_atomic_double_drain
test_drain_dedupes_obvious_duplicates
test_drain_presents_every_distinct_check_payload
test_drain_asserts_watcher_liveness
test_structural_signal_enrichment_preserves_raw_rows
test_enrichment_preserves_all_unread_lines_and_status_file_failures
test_slow_annotation_does_not_block_append_and_deleted_file_fails_open
test_branch_actor_scoped_ack_never_swallows_a_main_owned_row
test_main_drain_excludes_rows_already_granted_to_branch
test_main_is_never_told_to_drain_rows_only_the_branch_owns
test_uncountable_queue_still_raises_the_pending_alarm
test_unconsumable_rows_are_retired_instead_of_wedging_the_queue
test_branch_grant_refuses_rows_already_claimed_by_main
test_main_ack_leaves_a_row_that_arrived_after_its_drain_unclaimed
test_actor_filter_precedes_same_key_deduplication
test_main_reclaims_a_grant_whose_branch_owner_exited
test_branch_actor_without_eligible_snapshot_refuses
test_branch_repeat_ack_after_consumed_grant_names_the_consumed_grant
test_wake_publish_requires_atomic_recovery_evidence
test_recovery_mint_and_delivery_log_avoid_sibling_subst
test_large_sequences_stay_exact_decimal_identifiers
test_legacy_generationless_wake_is_adopted
test_handover_restore_undoes_only_its_own_stop
test_stale_recovery_generation_cannot_touch_a_newer_episode
test_stale_ack_that_consumes_nothing_names_the_current_wake
test_branch_stale_ack_that_consumes_nothing_names_its_granted_wake
test_recovery_ack_failure_is_reported
test_interruption_before_and_after_raw_commit
test_wake_queue_prune_task
test_drain_rotates_orphaned_scratch
test_refused_disposition_type_is_named_not_silently_exited
