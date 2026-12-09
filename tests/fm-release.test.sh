#!/usr/bin/env bash
# Release closes the pane and keeps the record.

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-release)
fm_git_identity fmtest fmtest@example.invalid

make_case() {
  local name=$1 d=$2
  d="$TMP_ROOT/$name"
  rm -rf "$d"
  mkdir -p "$d/state" "$d/config" "$d/data" "$d/wt" "$d/fakebin"
  git -C "$d/wt" init -q
  git -C "$d/wt" commit -q --allow-empty -m init
  git -C "$d/wt" checkout -q -b "fm/$name"
  printf "%s\n" "$d"
}

make_fakebin() {
  local d=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/herdr" <<'HERDR'
#!/usr/bin/env bash
set -u
closed="${FM_FAKE_HERDR_CLOSED:-}"
case "${1:-}" in
  pane)
    case "${2:-}" in
      get)
        if [ -n "$closed" ] && [ -f "$closed" ]; then
          printf "{\"error\":{\"code\":\"pane_not_found\",\"message\":\"no such pane\"}}\n"
          exit 1
        fi
        printf "{\"result\":{\"pane\":{\"pane_id\":\"%s\"}}}\n" "${3:-}"
        exit 0 ;;
      close)
        if [ -n "$closed" ]; then : > "$closed"; fi
        exit 0 ;;
      read)
        if [ -n "$closed" ] && [ -f "$closed" ]; then exit 1; fi
        printf "{\"result\":{\"text\":\"all quiet\"}} \n"
        exit 0 ;;
    esac ;;
  status)
    printf "{\"client\":{\"version\":\"0.9.5\",\"protocol\":22},\"server\":{\"running\":true}}\n"
    exit 0 ;;
  session)
    printf "{\"sessions\":[{\"name\":\"crew-fixture\",\"running\":true,\"socket_path\":\"/tmp/fm-fake-herdr-crew-fixture.sock\"}]}\n"
    exit 0 ;;
  server)
    exit 0 ;;
esac
exit 0
HERDR
  cat > "$fb/no-mistakes" <<'NM'
#!/usr/bin/env bash
exit 0
NM
  chmod +x "$fb/herdr" "$fb/no-mistakes"
  printf "%s\n" "$fb"
}

run_release() {
  local d=$1 id=$2
  FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" FM_DATA_OVERRIDE="$d/data" FM_CONFIG_OVERRIDE="$d/config" PATH="$d/fakebin:$PATH" FM_FAKE_HERDR_CLOSED="$d/closed" "$ROOT/bin/fm-release.sh" "$id" 2>&1
}

run_crew_state() {
  local d=$1 id=$2
  FM_HOME="$d" FM_STATE_OVERRIDE="$d/state" FM_DATA_OVERRIDE="$d/data" FM_CONFIG_OVERRIDE="$d/config" PATH="$d/fakebin:$PATH" FM_FAKE_HERDR_CLOSED="$d/closed" "$ROOT/bin/fm-crew-state.sh" "$id" 2>&1
}

test_release_refuses_a_live_worker() {
  local d out rc=0
  d=$(make_case live-worker)
  make_fakebin "$d" >/dev/null
  fm_write_herdr_meta "$d/state/worker.meta" "crew-fixture:w1:p-worker" "worktree=$d/wt" "project=$d/wt" "kind=ship" "mode=direct-PR" "harness=pi"
  printf "%s\n" "working [at=100]: building" > "$d/state/worker.status"
  out=$(run_release "$d" worker) || rc=$?
  [ "$rc" -eq 1 ] || { fail "release of a live worker exited $rc, not 1: $out"; return 1; }
  case "$out" in *"has not reported done"*) ;; *) fail "release refusal did not name the live state: $out"; return 1 ;; esac
  [ ! -e "$d/closed" ] || { fail "release closed the pane of a live worker"; return 1; }
  [ -f "$d/state/worker.meta" ] || { fail "refused release removed the task record"; return 1; }
  pass "release refuses a live worker"
}

test_release_closes_pane_and_keeps_record() {
  local d out rc=0
  d=$(make_case done-worker)
  make_fakebin "$d" >/dev/null
  fm_write_herdr_meta "$d/state/worker.meta" "crew-fixture:w1:p-worker" "worktree=$d/wt" "project=$d/wt" "kind=ship" "mode=direct-PR" "harness=pi" "pr=https://github.com/o/r/pull/9"
  printf "%s\n" "done [at=100]: PR https://github.com/o/r/pull/9" > "$d/state/worker.status"
  out=$(run_release "$d" worker) || rc=$?
  [ "$rc" -eq 0 ] || { fail "release exited $rc: $out"; return 1; }
  case "$out" in *"released worker"*) ;; *) fail "release did not report released: $out"; return 1 ;; esac
  [ -f "$d/closed" ] || { fail "release did not close the pane"; return 1; }
  [ -f "$d/state/worker.meta" ] || { fail "release removed the task record"; return 1; }
  [ -d "$d/wt" ] || { fail "release removed the worktree"; return 1; }
  grep -q "^pr=https://github.com/o/r/pull/9" "$d/state/worker.meta" || { fail "release dropped the recorded PR"; return 1; }
  grep -q "^done " "$d/state/worker.status" || { fail "release rewrote the status log"; return 1; }
  out=$(run_release "$d" worker) || rc=$?
  case "$out" in *"already-released"*) ;; *) fail "second release did not report already-released: $out"; return 1 ;; esac
  pass "release closes the pane and keeps the record"
}

test_released_done_reads_done() {
  local d out rc=0
  d=$(make_case released-done)
  make_fakebin "$d" >/dev/null
  fm_write_herdr_meta "$d/state/worker.meta" "crew-fixture:w1:p-worker" "worktree=$d/wt" "project=$d/wt" "kind=ship" "mode=no-mistakes" "harness=pi"
  printf "%s\n" "done [at=100]: implementation complete" > "$d/state/worker.status"
  out=$(run_release "$d" worker) || rc=$?
  [ "$rc" -eq 0 ] || { fail "release exited $rc: $out"; return 1; }
  out=$(run_crew_state "$d" worker) || rc=$?
  case "$out" in *"state: done"*) ;; *) fail "released done did not read done: $out"; return 1 ;; esac
  pass "a released done still reads done"
}

test_release_refuses_a_live_worker
test_release_closes_pane_and_keeps_record
test_released_done_reads_done
