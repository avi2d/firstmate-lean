#!/usr/bin/env bash
# Behavior tests for bin/fm-lavish-board-handoff.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"

HANDOFF="$ROOT/bin/fm-lavish-board-handoff.sh"
TMP_ROOT=$(fm_test_tmproot fm-lavish-board-handoff)

test_declared_board_handoff_needs_firstmate() {
  local dir line open expected
  dir="$TMP_ROOT/declared"; mkdir -p "$dir"
  line='needs-decision [key=board-handoff]: board ready for firstmate handoff: round-2.html'
  printf '%s\n' "$line" > "$dir/task.status"
  status_is_captain_relevant "$line" \
    || fail "declared board handoff is not captain-relevant: $line"
  open=$(status_open_decisions "$dir/task.status")
  expected=$(printf 'board-handoff\tneeds-decision\tboard ready for firstmate handoff: round-2.html\n')
  [ "$open" = "$expected" ] \
    || fail "declared board handoff did not fold open under board-handoff: got '$open'"
  pass "declared board handoff reaches firstmate as an open decision"
}

stub_lavish_axi() {  # <dir> <exit>
  local dir=$1 code=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/lavish-axi" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$1" >> "${dir}/called"
exit $code
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s' "$fakebin"
}

test_refuses_page_without_queueprompt() {
  local dir fakebin out rc
  dir="$TMP_ROOT/refuse"; mkdir -p "$dir/home"
  fakebin=$(stub_lavish_axi "$dir" 0)
  printf '<html><body>no prompt here</body></html>\n' > "$dir/plain.html"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" \
    "$HANDOFF" "$dir/plain.html" --for interview-1 2>&1); rc=$?
  printf '%s' "$out" > "$dir/out.txt"
  expect_code 1 "$rc" "handoff must refuse a page without queuePrompt"
  assert_grep 'queuePrompt' "$dir/out.txt" \
    "refusal did not name queuePrompt: $out"
  [ ! -e "$dir/called" ] \
    || fail "refusal opened lavish-axi before checking the page"
  pass "handoff refuses a page without queuePrompt without touching lavish-axi"
}

test_open_failure_stops_the_handoff() {
  local dir fakebin out rc
  dir="$TMP_ROOT/open-fails"; mkdir -p "$dir/home"
  fakebin=$(stub_lavish_axi "$dir" 1)
  printf '<html><body><script>window.lavish.queuePrompt({})</script></body></html>\n' > "$dir/board.html"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" \
    "$HANDOFF" "$dir/board.html" --for interview-1 2>&1); rc=$?
  printf '%s' "$out" > "$dir/out.txt"
  expect_code 1 "$rc" "handoff must fail when lavish-axi cannot open the page"
  assert_grep 'cannot open' "$dir/out.txt" \
    "open failure did not report the page: $out"
  pass "handoff stops when lavish-axi cannot open the page"
}

test_remote_handoff_never_opens_the_remote_or_stale_page() (
  dir="$TMP_ROOT/remote"
  export FM_HOME="$dir/supervisor" FM_ROOT_OVERRIDE="$ROOT"
  export FM_STATE_OVERRIDE="$FM_HOME/state" FM_DATA_OVERRIDE="$FM_HOME/data"
  mkdir -p "$FM_DATA_OVERRIDE" "$FM_STATE_OVERRIDE" "$dir/exec/data/task"
  printf -- '- route - Fixture (host: route; root: %s; home: %s; scope: test; projects: none; added 2000-01-01)\n' \
    "$ROOT" "$dir/exec" > "$FM_DATA_OVERRIDE/remote-homes.md"
  printf 'window=remote:task\nendpoint_task_id=task\nworktree=/fixture/task\nproject=/fixture/project\nkind=scout\nremote_route=route\nremote_host=route\nremote_target=session:pane\nremote_backend=herdr\nremote_herdr_session=session\nremote_root=%s\n' \
    "$ROOT" > "$FM_STATE_OVERRIDE/task.meta"
  page="$dir/exec/data/task/board.html"
  copy="$FM_DATA_OVERRIDE/task/lavish-handoff/board.html"
  printf 'window.lavish.queuePrompt({})\n' > "$page"
  fakebin=$(stub_lavish_axi "$dir" 1)
  export PATH="$fakebin:$PATH" FM_SSH_BIN="$fakebin/transport"
  cat > "$FM_SSH_BIN" <<'PY'
#!/usr/bin/env python3
import base64
import os
import sys

root, home, argv = (base64.b64decode(s) for s in sys.argv[-3:])
args = argv.rstrip(b"\0").split(b"\0")
assert args == [b"fm-remote-file.sh", b"get", b"data/task/board.html", b"1048576"]
os.execve(root + b"/bin/" + args[0], args, dict(os.environ, FM_HOME=os.fsdecode(home)))
PY
  chmod +x "$FM_SSH_BIN"
  "$HANDOFF" "$page" --for task > "$dir/out" 2>&1 && fail "ignored local Lavish failure"
  cmp "$page" "$copy" || fail "local board differs from the remote page"
  [ "$(cat "$dir/called")" = "$copy" ] || fail "Lavish was not given the supervisor copy"
  rm "$dir/called"
  export FM_SSH_BIN=false
  "$HANDOFF" "$page" --for task > "$dir/out" 2>&1 && fail "ignored transfer refusal"
  assert_contains "$(cat "$dir/out")" "$copy" "no local copy named for the operator"
  [ ! -e "$dir/called" ] || fail "opened the stale copy after transfer refusal"
  "$HANDOFF" --local-copy "$copy" --for task > "$dir/out" 2>&1 && fail "ignored local Lavish failure"
  [ "$(cat "$dir/called")" = "$copy" ] || fail "did not open the supplied local copy"
  rm "$dir/called"
  FM_REMOTE_JOB_ACTIVE=1 "$HANDOFF" "$page" --for task > "$dir/out" 2>&1 && fail "opened on the execution machine"
  [ ! -e "$dir/called" ] || fail "remote handoff invoked Lavish"
  pass "remote handoff opens only the supervisor copy and refuses a stale copy"
)

test_remote_handoff_never_opens_the_remote_or_stale_page || exit 1
test_declared_board_handoff_needs_firstmate
test_refuses_page_without_queueprompt
test_open_failure_stops_the_handoff
