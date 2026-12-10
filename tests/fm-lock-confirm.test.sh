#!/usr/bin/env bash
# Same-session lock confirmation while state/.lock.acquire is held by a
# deferred network worker: the owner returns at once, anything else waits.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOCK="$ROOT/bin/fm-lock.sh"

TMP_ROOT=$(fm_test_tmproot fm-lock-confirm-tests)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

# A disposable Pi-shaped harness: comm reads as pi, so each run anchors its
# own session under a plain CI shell instead of joining the developer's.
make_pi_fixture() {
  local fixture
  fixture=$(fm_fakebin "$1")
  ln -s /bin/bash "$fixture/pi"
  printf '%s\n' "$fixture"
}

# Hold <state>/.lock.acquire the way the deferred network worker does: a live
# holder behind a symlink. Echoes the sleeper pid; the caller kills it and
# removes the link once the wait under test has been observed. The sleeper
# must not inherit stdout: the caller reads this function through a command
# substitution, which would otherwise block until the sleeper exits.
hold_claim_lock() {
  local state=$1 sleeper owner
  sleep 45 >/dev/null 2>&1 &
  sleeper=$!
  owner="$state/.lock.acquire.owner.manual"
  mkdir -p "$owner"
  printf '%s\n' "$sleeper" > "$owner/pid"
  ln -s "$owner" "$state/.lock.acquire"
  printf '%s\n' "$sleeper"
}

release_claim_lock() {
  local state=$1 sleeper=$2
  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  rm -f "$state/.lock.acquire"
  rm -rf "$state/.lock.acquire.owner.manual"
}

# No ambient session id: the sidecar branch under test is the presence check,
# not whatever session the surrounding shell happens to carry.
run_lock() {
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID "$@"
}

write_holder() {
  cat > "$1" <<'SH'
"$LOCK" >"$FM_HOME/state/acquire-out" 2>&1 || exit 1
: >"$FM_HOME/state/ready"
while [ ! -e "$FM_HOME/state/go" ] && [ "$SECONDS" -lt 30 ]; do sleep 0.05; done
[ -e "$FM_HOME/state/go" ] || exit 2
start=$(date +%s)
"$LOCK" >"$FM_HOME/state/confirm-out" 2>&1; rc=$?
printf '%s %s\n' "$rc" "$(( $(date +%s) - start ))" >"$FM_HOME/state/confirm-result"
while [ ! -e "$FM_HOME/state/release" ] && [ "$SECONDS" -lt 60 ]; do sleep 0.05; done
SH
}

wait_for_file() {
  local file=$1 limit=$2 n=0
  while [ ! -e "$file" ] && [ "$n" -lt "$limit" ]; do
    sleep 0.1
    n=$((n + 1))
  done
  [ -e "$file" ]
}

test_same_session_confirm_does_not_wait_out_a_held_claim_lock() {
  local dir home fixture holder_script holder sleeper lock_before rc elapsed n=0
  dir="$TMP_ROOT/same-session"
  home="$dir/home"
  mkdir -p "$home/state"
  fixture=$(make_pi_fixture "$dir")
  holder_script="$dir/holder.sh"
  write_holder "$holder_script"
  run_lock FM_HOME="$home" LOCK="$LOCK" "$fixture/pi" "$holder_script" &
  holder=$!
  while [ ! -e "$home/state/ready" ] && kill -0 "$holder" 2>/dev/null && [ "$n" -lt 100 ]; do
    sleep 0.05
    n=$((n + 1))
  done
  [ -e "$home/state/ready" ] || fail "the holder never acquired its lock: $(cat "$home/state/acquire-out" 2>/dev/null)"
  [ ! -e "$home/state/.lock-session" ] || fail "the fixture session carries a sidecar, so this case cannot prove the no-write path"
  lock_before=$(cat "$home/state/.lock")
  sleeper=$(hold_claim_lock "$home/state")
  : > "$home/state/go"
  if ! wait_for_file "$home/state/confirm-result" 150; then
    release_claim_lock "$home/state" "$sleeper"
    : > "$home/state/release"
    wait "$holder" 2>/dev/null || true
    fail "the same-session confirm was still waiting after 15 s with the claim lock held"
  fi
  read -r rc elapsed < "$home/state/confirm-result"
  release_claim_lock "$home/state" "$sleeper"
  : > "$home/state/release"
  wait "$holder" || fail "the holder exited before its release"
  expect_code 0 "$rc" "the same-session confirm failed while the claim lock was held: $(cat "$home/state/confirm-out")"
  [ "$elapsed" -lt 10 ] || fail "the same-session confirm took ${elapsed}s with the claim lock held"
  assert_contains "$(cat "$home/state/confirm-out")" "lock acquired: harness pid $lock_before" "the same-session confirm did not confirm the recorded pid"
  [ "$(cat "$home/state/.lock")" = "$lock_before" ] || fail "the fast confirm rewrote the lock"
  assert_absent "$home/state/.lock-session" "the fast confirm created a sidecar"
  pass "lock-confirm: a same-session confirm returns at once while the claim lock is held"
}

test_foreign_session_still_waits_out_a_held_claim_lock() {
  local dir home fixture child_script foreign sleeper dead n
  dir="$TMP_ROOT/foreign-session"
  home="$dir/home"
  mkdir -p "$home/state"
  fixture=$(make_pi_fixture "$dir")
  sleep 0.01 & dead=$!
  wait "$dead" 2>/dev/null || true
  printf '%s\n' "$dead" > "$home/state/.lock"
  child_script="$dir/child.sh"
  cat > "$child_script" <<'SH'
"$LOCK" >"$FM_HOME/state/foreign-out" 2>&1
printf '%s\n' "$?" >"$FM_HOME/state/foreign-rc"
SH
  sleeper=$(hold_claim_lock "$home/state")
  run_lock FM_HOME="$home" LOCK="$LOCK" "$fixture/pi" "$child_script" &
  foreign=$!
  sleep 4
  if kill -0 "$foreign" 2>/dev/null; then
    [ ! -e "$home/state/foreign-rc" ] || fail "a foreign session finished while the claim lock was held"
  else
    release_claim_lock "$home/state" "$sleeper"
    wait "$foreign" 2>/dev/null || true
    fail "a foreign session confirmed without waiting out the held claim lock: $(cat "$home/state/foreign-out" 2>/dev/null)"
  fi
  kill "$foreign" 2>/dev/null || true
  wait "$foreign" 2>/dev/null || true
  [ "$(cat "$home/state/.lock")" = "$dead" ] || fail "a waiting foreign session rewrote the lock"
  release_claim_lock "$home/state" "$sleeper"
  run_lock FM_HOME="$home" LOCK="$LOCK" "$fixture/pi" "$child_script"
  expect_code 0 "$(cat "$home/state/foreign-rc")" "the foreign session did not reclaim the stale lock once the claim lock was free: $(cat "$home/state/foreign-out")"
  [ "$(cat "$home/state/.lock")" != "$dead" ] || fail "the foreign session left the stale lock in place"
  pass "lock-confirm: a foreign session still waits out a held claim lock"
}

test_stale_sidecar_still_waits_out_a_held_claim_lock() {
  local dir home fixture holder_script holder sleeper rc elapsed n=0
  dir="$TMP_ROOT/stale-sidecar"
  home="$dir/home"
  mkdir -p "$home/state"
  fixture=$(make_pi_fixture "$dir")
  holder_script="$dir/holder.sh"
  write_holder "$holder_script"
  run_lock FM_HOME="$home" LOCK="$LOCK" "$fixture/pi" "$holder_script" &
  holder=$!
  while [ ! -e "$home/state/ready" ] && kill -0 "$holder" 2>/dev/null && [ "$n" -lt 100 ]; do
    sleep 0.05
    n=$((n + 1))
  done
  [ -e "$home/state/ready" ] || fail "the holder never acquired its lock: $(cat "$home/state/acquire-out" 2>/dev/null)"
  printf 'stale-id\n' > "$home/state/.lock-session"
  sleeper=$(hold_claim_lock "$home/state")
  : > "$home/state/go"
  sleep 4
  if [ -e "$home/state/confirm-result" ]; then
    release_claim_lock "$home/state" "$sleeper"
    : > "$home/state/release"
    wait "$holder" 2>/dev/null || true
    fail "the confirm skipped the claim lock despite a stale sidecar"
  fi
  release_claim_lock "$home/state" "$sleeper"
  wait_for_file "$home/state/confirm-result" 100 || {
    : > "$home/state/release"
    wait "$holder" 2>/dev/null || true
    fail "the confirm never finished after the claim lock was released"
  }
  read -r rc elapsed < "$home/state/confirm-result"
  : > "$home/state/release"
  wait "$holder" || fail "the holder exited before its release"
  expect_code 0 "$rc" "the confirm failed after the claim lock was released: $(cat "$home/state/confirm-out")"
  assert_absent "$home/state/.lock-session" "the full-path confirm kept the stale sidecar"
  pass "lock-confirm: a stale sidecar still waits out a held claim lock"
}

test_same_session_confirm_does_not_wait_out_a_held_claim_lock
test_foreign_session_still_waits_out_a_held_claim_lock
test_stale_sidecar_still_waits_out_a_held_claim_lock
