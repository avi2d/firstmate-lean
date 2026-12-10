#!/usr/bin/env bash
set -eu
# A full disk kills an execution home before anyone looks. The watcher must
# wake once per route naming the host, mount, and free space while the floor
# is crossed, stay silent while healthy, and re-arm after recovery.
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-remote-disk)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/config" "$TMP_ROOT/fakebin"
export FM_HOME="$HOME_DIR" STATE="$HOME_DIR/state" SCRIPT_DIR="$TMP_ROOT/fakebin" POLL=30
export FM_REMOTE_SESSION_BUDGET=60 FM_REMOTE_DISK_BUDGET=60
cat > "$TMP_ROOT/fakebin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
set -eu
target=$1; shift
case "$*" in
  *' session')
    printf 'session=fm-remote\nexists=yes\n'
    ;;
  *' disk')
    case "${FM_TEST_DISK:-ok}" in
      fail) exit 1 ;;
      low-pct) printf 'mount=/data\nfree_mb=90000\nfree_pct=4\n' ;;
      low-mb) printf 'mount=/data\nfree_mb=1500\nfree_pct=60\n' ;;
      *) printf 'mount=/data\nfree_mb=90000\nfree_pct=80\n' ;;
    esac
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
FM_TEST_DISK=ok remote_worker_poll 2>/dev/null || fail "the sweep refused a healthy disk"
[ ! -s "$TMP_ROOT/wakes" ] || fail "a healthy disk woke the orchestrator"
pass "a healthy disk stays silent"
FM_TEST_DISK=low-pct remote_worker_poll 2>/dev/null || fail "the sweep refused a full disk"
grep -Fq 'wake:check: remote-disk:lab' "$TMP_ROOT/wakes" || fail "low disk percent did not wake"
grep -Fq 'winbox' "$TMP_ROOT/wakes" || fail "the disk wake lost the host"
grep -Fq '/data' "$TMP_ROOT/wakes" || fail "the disk wake lost the mount"
grep -Fq '90000 MB (4% free)' "$TMP_ROOT/wakes" || fail "the disk wake lost the free space"
pass "low free percent wakes once naming host, mount, and free space"
wakes_before=$(wc -l < "$TMP_ROOT/wakes")
FM_TEST_DISK=low-mb remote_worker_poll 2>/dev/null || fail "the sweep refused a second probe"
[ "$(wc -l < "$TMP_ROOT/wakes")" = "$wakes_before" ] || fail "low disk woke twice for one episode"
pass "a persisting full disk stays silent on its marker"
FM_TEST_DISK=ok remote_worker_poll 2>/dev/null || fail "the sweep refused recovery"
[ ! -e "$STATE/.remote-disk-lab" ] || fail "recovery left the disk marker armed"
FM_TEST_DISK=low-mb remote_worker_poll 2>/dev/null || fail "the sweep refused a returning shortage"
grep -Fq '1500 MB (60% free)' "$TMP_ROOT/wakes" || fail "low free megabytes did not wake after recovery"
pass "recovery re-arms the wake so the next shortage wakes again"
rm -f "$STATE/.remote-disk-lab"
: > "$TMP_ROOT/wakes"
FM_TEST_DISK=fail remote_worker_poll 2>/dev/null || fail "the sweep refused a dead transport"
[ ! -s "$TMP_ROOT/wakes" ] || fail "an unreadable disk probe woke the orchestrator"
pass "an unreadable disk probe stays silent instead of crying full"
printf 'min-free-pct 50\nmin-free-gb 1\n' > "$HOME_DIR/config/remote-disk-low"
FM_TEST_DISK=low-mb remote_worker_poll 2>/dev/null || fail "the sweep refused a configured floor"
[ ! -s "$TMP_ROOT/wakes" ] || fail "a configured floor was ignored"
pass "a configured floor replaces the default"
printf 'min-free-pct lots\n' > "$HOME_DIR/config/remote-disk-low"
: > "$TMP_ROOT/wakes"
FM_TEST_DISK=low-pct remote_worker_poll 2>"$TMP_ROOT/stderr" >/dev/null || fail "a malformed floor refused the sweep"
grep -Fq 'remote disk config' "$TMP_ROOT/stderr" || fail "a malformed floor stayed silent on stderr"
[ ! -s "$TMP_ROOT/wakes" ] || fail "a malformed floor woke the orchestrator"
pass "a malformed floor refuses loudly and wakes nothing"
