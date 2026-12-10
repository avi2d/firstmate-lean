#!/usr/bin/env bash
set -eu
# Main-home remote-worker plane: control hop, crew-state arm, done gate,
# and send routing, all through a canned remote entrypoint (no real host).
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-remote-worker-main-plane)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" "$TMP_ROOT/fakebin"
printf '%s\n' '- lab - lab route (host: lab-host; root: /remote/code; home: /remote/home; scope: test; projects: alpha; added 2026-01-01)' > "$HOME_DIR/data/remote-homes.md"
printf 'kind=ship\nharness=pi\nremote_host=lab-host\nremote_route=lab\nworktree=/tmp/wt\nproject=/tmp/proj\n' > "$HOME_DIR/state/w1.meta"
cat > "$TMP_ROOT/fakebin/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
shift 2
exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
SH
cat > "$TMP_ROOT/fakebin/canned-entrypoint" <<'SH'
#!/usr/bin/env bash
set -eu
argvb64=$4
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
if ! printf '%s' "$argvb64" | base64 --decode > "$tmp" 2>/dev/null; then
  printf '%s' "$argvb64" | base64 -D > "$tmp" 2>/dev/null || exit 99
fi
verb=$(tr '\000' '\n' < "$tmp" | sed -n '2p')
task=$(tr '\000' '\n' < "$tmp" | sed -n '3p')
case "$verb" in
  capabilities) printf 'fm-remote-worker-control.v2\n' ;;
  interrupt|exit|relaunch)
    case "${FM_TEST_HOP_MODE:-ok}" in
      ok) printf 'interrupt delivered to %s on host\nschema=fm-remote-worker-control.v2\nbackend=herdr\ntarget=lab:w1:p1\nherdr_session=lab\nkind=ship\nharness=pi\n' "$task" ;;
      old) printf "unknown remote worker command '%s'\n" "$verb"; exit 1 ;;
      lost) exit 255 ;;
    esac ;;
  crew-state)
    if [ "${FM_TEST_CREW_MODE:-ok}" = ok ]; then printf 'state: working: building the widget\n'; else exit 1; fi ;;
  done-gate)
    case "${FM_TEST_GATE_MODE:-ok}" in
      ok) printf 'ok\n' ;;
      refused) printf 'refused: host checks red\n' ;;
      down) exit 1 ;;
    esac ;;
  update-brief) cat > "$FM_TEST_BRIEF_CAPTURE"; printf 'brief=updated\n' ;;
  stage-inputs) cat > "$FM_TEST_INPUTS_CAPTURE"; printf 'inputs=staged\n' ;;
  send-stdin) cat > "$FM_TEST_STDIN_CAPTURE"; printf 'published %s\n' "$task" ;;
  key) printf 'key sent to %s\n' "$task" ;;
  fleet) printf 'w1\tworking\tbusy\thash1\n' ;;
  *) printf "unknown remote worker command '%s'\n" "$verb"; exit 1 ;;
esac
SH
chmod +x "$TMP_ROOT/fakebin/fake-ssh" "$TMP_ROOT/fakebin/canned-entrypoint"
export FM_SSH_BIN="$TMP_ROOT/fakebin/fake-ssh"
export FM_FAKE_REMOTE_ENTRYPOINT="$TMP_ROOT/fakebin/canned-entrypoint"
out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-control.sh" w1 interrupt 2>&1) || fail "remote interrupt hop refused: $out"
printf '%s\n' "$out" | grep -F 'interrupt delivered to w1' >/dev/null || fail "remote interrupt hid the host receipt: $out"
assert_grep 'remote_target=lab:w1:p1' "$HOME_DIR/state/w1.meta" "remote interrupt did not record the host endpoint"
pass "remote interrupt hops to the execution home and records its endpoint"
mkdir -p "$HOME_DIR/data/w1/inputs"
printf 'evidence\n' > "$HOME_DIR/data/w1/inputs/ref.txt"
printf "# Task\n## Person's intent\nRead %s/data/w1/inputs/ref.txt\n\n## Orchestrator spec\nReport.\n" "$HOME_DIR" > "$HOME_DIR/data/w1/brief.md"
export FM_TEST_BRIEF_CAPTURE="$TMP_ROOT/captured-brief" FM_TEST_INPUTS_CAPTURE="$TMP_ROOT/captured-inputs"
out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-control.sh" w1 relaunch 2>&1) || fail "remote relaunch refused: $out"
assert_grep 'Read /remote/home/data/w1/inputs/ref.txt' "$TMP_ROOT/captured-brief" "remote relaunch sent a brief that names this machine's path"
tar -tf "$TMP_ROOT/captured-inputs" | grep -Fx 'inputs/ref.txt' >/dev/null || fail "remote relaunch did not send the task's input files"
pass "remote_relaunch_through_fm_control_sends_inputs_and_a_host_path_brief_instead_of_relaunching_from_the_stale_host_copy"
out=$(FM_TEST_HOP_MODE=old FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-control.sh" w1 interrupt 2>&1) && fail "remote interrupt trusted an older remote code root"
printf '%s\n' "$out" | grep -F 'older than this home' >/dev/null || fail "remote interrupt did not identify the older root: $out"
pass "remote lifecycle refuses an older remote code root by name"
out=$(FM_TEST_HOP_MODE=lost FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-control.sh" w1 interrupt 2>&1) && fail "remote interrupt trusted a lost transport"
printf '%s\n' "$out" | grep -F 'lost its transport; completion unknown' >/dev/null || fail "a lost transport was reported as a host refusal: $out"
pass "a lost lifecycle transport reads as completion unknown, not a host refusal"
out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-worker-state.sh" w1 2>&1) || fail "remote crew-state refused: $out"
[ "$out" = 'state: working: building the widget' ] || fail "remote crew-state did not relay the host line: $out"
pass "remote crew-state relays the execution-home state line"
out=$(FM_TEST_CREW_MODE=down FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-worker-state.sh" w1 2>&1) || fail "unreachable crew-state exited nonzero: $out"
printf '%s\n' "$out" | grep -F 'unknown-remote' >/dev/null || fail "unreachable crew-state did not say unknown-remote: $out"
pass "an unreachable host reads as unknown-remote, never as death"
dod() {
  FM_HOME="$HOME_DIR" bash -c '. "$1"; fm_dod_accept_ship_done "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9"' _ "$ROOT/bin/fm-dod-lib.sh" "$@"
}
out=$(dod ship direct-PR /tmp/wt /tmp/proj 'done: all green' "$HOME_DIR/state" w1 "$HOME_DIR/state/w1.meta") || fail "remote done gate refused: $out"
[ -z "$out" ] || fail "the done gate printed on a pass: $out"
pass "the done gate passes silently on a host ok"
out=$(FM_TEST_GATE_MODE=refused dod ship direct-PR /tmp/wt /tmp/proj 'done: all green' "$HOME_DIR/state" w1 "$HOME_DIR/state/w1.meta" 2>&1) && fail "the done gate passed a refused host verdict"
[ "$out" = 'host checks red' ] || fail "the done gate hid the host reason: $out"
pass "the done gate relays a host refusal as the reason"
out=$(FM_TEST_GATE_MODE=down dod ship direct-PR /tmp/wt /tmp/proj 'done: all green' "$HOME_DIR/state" w1 "$HOME_DIR/state/w1.meta" 2>&1) && fail "the done gate passed an unreachable host"
printf '%s\n' "$out" | grep -F 'host done gate unreachable' >/dev/null || fail "the done gate did not say unreachable: $out"
pass "an unreachable done gate refuses with completion unknown"
export FM_TEST_STDIN_CAPTURE="$TMP_ROOT/captured"
out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-send.sh" w1 'inspect the session' 2>&1) || fail "remote text steer refused: $out"
[ "$(cat "$FM_TEST_STDIN_CAPTURE")" = 'inspect the session' ] || fail "the steer body did not reach the host verbatim"
pass "a remote text steer rides the inbox with its body verbatim"
out=$(FM_HOME="$HOME_DIR" bash "$ROOT/bin/fm-send.sh" w1 --key C-c 2>&1) || fail "remote key steer refused: $out"
pass "a remote key steer crosses to the remote endpoint"

mkdir -p "$HOME_DIR/state/procevent-inbox"
printf 'session:\n  status: feedback\nprompts[1]{uid,prompt,selector,tag,text}:\n  "","move the button","","message",""\n' > "$HOME_DIR/state/procevent-inbox/remote-board.1.result"
printf 'lavish\n' > "$HOME_DIR/state/procevent-inbox/remote-board.1.adapter"
printf 'w1\n' > "$HOME_DIR/state/procevent-inbox/remote-board.1.owner-task"
chmod 600 "$HOME_DIR/state/procevent-inbox/remote-board.1."*
rm -f "$FM_TEST_STDIN_CAPTURE"
FM_HOME="$HOME_DIR" FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims" bash "$ROOT/bin/fm-procevent.sh" reconcile >/dev/null 2>&1 || true
[ -f "$FM_TEST_STDIN_CAPTURE" ] || fail "remote board feedback was written only to the local inbox"
assert_grep 'move the button' "$FM_TEST_STDIN_CAPTURE" "remote board feedback omitted the captured answer"
assert_not_contains "$(cat "$FM_TEST_STDIN_CAPTURE")" "$HOME_DIR/state/procevent-inbox" "remote board feedback named an inaccessible local result"
[ ! -e "$HOME_DIR/state/w1.inbox/001.msg" ] || fail "remote board feedback was also written to the local inbox"
pass "remote board feedback reaches the remote inbox with the answer instead of a local path"
