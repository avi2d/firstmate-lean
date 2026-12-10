#!/usr/bin/env bash
set -eu
# A rebooted execution home loses its Herdr session while the task records
# survive. The watcher must wake once per route naming the live tasks to
# relaunch, never twice per episode, and never with finished work listed.
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-remote-session-gone)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$TMP_ROOT/fakebin"
export FM_HOME="$HOME_DIR" STATE="$HOME_DIR/state" SCRIPT_DIR="$TMP_ROOT/fakebin" POLL=30
export FM_REMOTE_SESSION_BUDGET=60 FM_REMOTE_DISK_BUDGET=60
cat > "$TMP_ROOT/fakebin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
set -eu
target=$1; shift
case "$*" in
  *' session')
    case "${FM_TEST_SESSION_EXISTS:-yes}" in
      fail) exit 1 ;;
      yes) printf 'session=fm-remote\nexists=yes\n' ;;
      no) printf 'session=fm-remote\nexists=no\n' ;;
      *) printf 'session=fm-remote\nexists=unknown\n' ;;
    esac
    ;;
  *' disk')
    printf 'mount=/\nfree_mb=90000\nfree_pct=80\n'
    ;;
  *) exit 1 ;;
esac
SH
chmod +x "$TMP_ROOT/fakebin/fm-on.sh"
export PATH="$TMP_ROOT/fakebin:$PATH"
fm_run_timed() { shift; "$@"; }
wake() { printf 'wake:%s\n' "$1" >> "$TMP_ROOT/wakes"; }
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-remote-worker-poll-lib.sh
. "$ROOT/bin/fm-remote-worker-poll-lib.sh"
printf 'kind=ship\nharness=pi\nremote_host=winbox\nremote_route=lab\n' > "$STATE/w1.meta"
printf 'kind=scout\nharness=pi\nremote_host=winbox\nremote_route=lab\n' > "$STATE/w2.meta"
FM_TEST_SESSION_EXISTS=no remote_worker_poll 2>/dev/null || fail "the sweep refused a gone session"
grep -Fq 'wake:check: remote-session:lab' "$TMP_ROOT/wakes" || fail "a gone session did not wake the orchestrator"
grep -Fq 'winbox' "$TMP_ROOT/wakes" || fail "the session wake lost the host"
grep -Fq 'fm-remote' "$TMP_ROOT/wakes" || fail "the session wake lost the session name"
grep -Fq 'live: w1 w2' "$TMP_ROOT/wakes" || fail "the session wake lost a live task"
pass "a gone session wakes once naming the host, session, and live tasks"
wakes_before=$(wc -l < "$TMP_ROOT/wakes")
FM_TEST_SESSION_EXISTS=no remote_worker_poll 2>/dev/null || fail "the second sweep refused"
[ "$(wc -l < "$TMP_ROOT/wakes")" = "$wakes_before" ] || fail "a persisting disappearance woke twice"
pass "a persisting disappearance stays silent on its marker"
printf 'kind=ship\nharness=pi\nremote_host=winbox\nremote_route=lab\npr=https://forge.example/qutraDev/pull/7\n' > "$STATE/w2.meta"
printf 'working [at=1700000000]: still going\n' > "$STATE/w1.status"
printf 'done [at=1700000001]: https://forge.example/qutraDev/pull/9\n' > "$STATE/w3.status"
printf 'kind=ship\nharness=pi\nremote_host=winbox\nremote_route=lab\n' > "$STATE/w3.meta"
rm -f "$STATE/.remote-session-lab"
: > "$TMP_ROOT/wakes"
FM_TEST_SESSION_EXISTS=no remote_worker_poll 2>/dev/null || fail "the sweep refused with finished tasks present"
grep -Fq 'live: w1' "$TMP_ROOT/wakes" || fail "the relaunch list lost the live task"
case "$(cat "$TMP_ROOT/wakes")" in *w2*|*w3*) fail "finished work joined the relaunch list" ;; esac
pass "a landed PR and a done status stay out of the relaunch list"
wakes_before=$(wc -l < "$TMP_ROOT/wakes")
FM_TEST_SESSION_EXISTS=yes remote_worker_poll 2>/dev/null || fail "the sweep refused a live session"
[ ! -e "$STATE/.remote-session-lab" ] || fail "recovery left the disappearance marker armed"
FM_TEST_SESSION_EXISTS=no remote_worker_poll 2>/dev/null || fail "the sweep refused a second outage"
[ "$(wc -l < "$TMP_ROOT/wakes")" -gt "$wakes_before" ] || fail "a second outage after recovery woke nothing"
pass "recovery clears the marker so the next outage wakes again"
rm -f "$STATE/.remote-session-lab" "$STATE/w3.meta" "$STATE/w3.status"
: > "$TMP_ROOT/wakes"
FM_TEST_SESSION_EXISTS=unknown remote_worker_poll 2>/dev/null || fail "the sweep refused an unreadable probe"
FM_TEST_SESSION_EXISTS=fail remote_worker_poll 2>/dev/null || fail "the sweep refused a dead transport"
[ ! -s "$TMP_ROOT/wakes" ] || fail "an unknown session state woke the orchestrator"
pass "an unreadable session probe stays silent instead of crying reboot"