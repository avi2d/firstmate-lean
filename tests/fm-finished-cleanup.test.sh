#!/usr/bin/env bash
# Finished cleanup releases a remote worker through its execution home, once.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-finished-cleanup)

make_case() {
  local name=$1 d=
  d="$TMP_ROOT/$name"
  rm -rf "$d"
  mkdir -p "$d/state" "$d/config" "$d/data" "$d/fakebin"
  printf 'kind=ship\nmode=direct-PR\nharness=pi\nremote_host=lab-host\nremote_route=lab\n' > "$d/state/w1.meta"
  printf 'done [at=100]: implementation complete\n' > "$d/state/w1.status"
  cat > "$d/fakebin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_TEST_FM_ON_LOG"
case "${FM_TEST_FM_ON_MODE:-ok}" in
  ok) printf 'released %s (agent and pane closed; worktree, record, and merge watch kept)\n' "$3" ;;
  already) printf 'already-released %s (pane already gone; worktree and record kept)\n' "$3" ;;
  refused) printf 'error: task %s pane at its target could not be closed; nothing changed\n' "$3" >&2; exit 1 ;;
esac
SH
  cat > "$d/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf 'herdr called: %s\n' "$*" >> "$FM_TEST_HERDR_LOG"
exit 99
SH
  chmod +x "$d/fakebin/fm-on.sh" "$d/fakebin/herdr"
  : > "$d/fm-on.log"
  printf '%s\n' "$d"
}

run_sweep() {
  local d=$1
  FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" FM_DATA_OVERRIDE="$d/data" FM_CONFIG_OVERRIDE="$d/config" \
    FM_FINISHED_CLEANUP_FM_ON_BIN="$d/fakebin/fm-on.sh" \
    FM_TEST_FM_ON_LOG="$d/fm-on.log" FM_TEST_FM_ON_MODE="$FM_TEST_FM_ON_MODE" \
    FM_TEST_HERDR_LOG="$d/herdr.log" \
    PATH="$d/fakebin:$PATH" \
    bash "$ROOT/bin/fm-finished-cleanup.sh" sweep 2>&1
}

hop_count() {
  awk 'END{print NR}' "$1/fm-on.log"
}

test_no_local_refusal_for_a_remote_release() {
  local d out
  d=$(make_case remote-release)
  export FM_TEST_FM_ON_MODE=ok
  out=$(run_sweep "$d")
  case "$out" in *"released worker: w1"*) ;; *) fail "the sweep did not report the remote release: $out";; esac
  case "$out" in *"finished workspace open"*) fail "the sweep left the released remote worker open: $out";; esac
  grep -Fxq 'lab fm-release.sh w1' "$d/fm-on.log" || fail "the sweep did not hop the release to the execution home: $(cat "$d/fm-on.log")"
  [ -f "$d/state/.released-w1" ] || fail "the sweep left no release record for the remote worker"
  [ ! -e "$d/herdr.log" ] || fail "the remote release drove the local Herdr pane: $(cat "$d/herdr.log")"
  pass "the sweep releases a remote worker through its execution home"
}

test_no_repeated_wake_after_releasing_a_remote_worker() {
  local d out
  d=$(make_case remote-resweep)
  export FM_TEST_FM_ON_MODE=ok
  out=$(run_sweep "$d")
  case "$out" in *"released worker: w1"*) ;; *) fail "the first sweep did not report the remote release: $out";; esac
  out=$(run_sweep "$d")
  [ -z "$out" ] || fail "the second sweep woke again for the released remote worker: $out"
  [ "$(hop_count "$d")" = 1 ] || fail "the second sweep hopped the release again"
  pass "the sweep stays silent after a released remote worker"
}

test_no_open_wake_for_an_already_released_remote_pane() {
  local d out
  d=$(make_case remote-already)
  export FM_TEST_FM_ON_MODE=already
  out=$(run_sweep "$d")
  case "$out" in *"released worker: w1"*already-released*) ;; *) fail "an already-released remote pane did not count as released: $out";; esac
  case "$out" in *"finished workspace open"*) fail "an already-released remote pane woke as open: $out";; esac
  [ -f "$d/state/.released-w1" ] || fail "an already-released remote pane left no release record"
  out=$(run_sweep "$d")
  [ -z "$out" ] || fail "the sweep woke again after the already-released remote pane: $out"
  pass "an already-released remote pane counts as released"
}

test_no_silence_when_the_remote_release_is_refused() {
  local d out
  d=$(make_case remote-refused)
  export FM_TEST_FM_ON_MODE=refused
  out=$(run_sweep "$d")
  case "$out" in *"finished workspace open: w1 (release exit 1)"*) ;; *) fail "a refused remote release did not keep its wake: $out";; esac
  [ ! -e "$d/state/.released-w1" ] || fail "a refused remote release was recorded as released"
  out=$(run_sweep "$d")
  case "$out" in *"finished workspace open: w1"*) ;; *) fail "a refused remote release did not wake again for retry: $out";; esac
  [ "$(hop_count "$d")" = 2 ] || fail "a refused remote release was not retried on the next sweep"
  pass "a refused remote release keeps its wake"
}

test_no_hop_without_an_execution_home_route() {
  local d out
  d=$(make_case remote-noroute)
  grep -v '^remote_route=' "$d/state/w1.meta" > "$d/state/w1.meta.tmp"
  mv "$d/state/w1.meta.tmp" "$d/state/w1.meta"
  export FM_TEST_FM_ON_MODE=ok
  out=$(run_sweep "$d")
  case "$out" in *"finished workspace open: w1 (release exit 1)"*) ;; *) fail "a routeless remote release did not keep its wake: $out";; esac
  [ "$(hop_count "$d")" = 0 ] || fail "the sweep hopped a release with no route"
  [ ! -e "$d/state/.released-w1" ] || fail "a routeless remote release was recorded as released"
  pass "a remote release with no route keeps its wake without a hop"
}

test_no_local_refusal_for_a_remote_release
test_no_repeated_wake_after_releasing_a_remote_worker
test_no_open_wake_for_an_already_released_remote_pane
test_no_silence_when_the_remote_release_is_refused
test_no_hop_without_an_execution_home_route
