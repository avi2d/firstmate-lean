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

write_plan_board() {
  cat > "$1/board.html" <<'EOF'
<!doctype html>
<html><body>
<script>window.lavish.queuePrompt({})</script>
<article data-report-type="plan" data-captain-choice="yes">
<section data-section="context" data-form="theses"><ul><li>context</li></ul></section>
<section data-section="proposal" data-form="theses"><ul><li>proposal</li></ul></section>
<section data-section="design" data-form="excalidraw"><figure><img src="design.png" alt="plan diagram"><a href="design.excalidraw">source</a></figure></section>
<section data-section="steps" data-form="table"><table><tr><th>step</th></tr><tr><td>one</td></tr></table></section>
<section data-section="risks" data-form="theses"><ul><li>risk</li></ul></section>
<section data-section="ask" data-form="choice"><form data-lavish-question="pick"></form></section>
<section data-section="evidence" data-form="evidence"><details><summary>proof</summary>text</details></section>
</article>
</body></html>
EOF
  printf 'PNG' > "$1/design.png"
  printf '{"type":"excalidraw","elements":[{"type":"rectangle"}]}' > "$1/design.excalidraw"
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
  write_plan_board "$dir"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" \
    "$HANDOFF" "$dir/board.html" --for interview-1 2>&1); rc=$?
  printf '%s' "$out" > "$dir/out.txt"
  expect_code 1 "$rc" "handoff must fail when lavish-axi cannot open the page"
  assert_grep 'cannot open' "$dir/out.txt" \
    "open failure did not report the page: $out"
  pass "handoff stops when lavish-axi cannot open the page"
}

test_mantis_56_image_only_board_is_refused_before_open() {
  local dir fakebin out rc
  dir="$TMP_ROOT/image-only"; mkdir -p "$dir/home"
  fakebin=$(stub_lavish_axi "$dir" 0)
  cat > "$dir/board.html" <<'EOF'
<!doctype html>
<html><body>
<script>window.lavish.queuePrompt({})</script>
<article data-report-type="plan" data-captain-choice="yes">
<section data-section="context" data-form="theses"><ul><li>context</li></ul></section>
<section data-section="proposal" data-form="theses"><ul><li>proposal</li></ul></section>
<section data-section="design" data-form="excalidraw"><figure><img src="data:image/png;base64,iVBORw0KGgo=" alt="embedded diagram"><a href="design.excalidraw">source</a></figure></section>
<section data-section="steps" data-form="table"><table><tr><th>step</th></tr><tr><td>one</td></tr></table></section>
<section data-section="risks" data-form="theses"><ul><li>risk</li></ul></section>
<section data-section="ask" data-form="choice"><form data-lavish-question="pick"></form></section>
<section data-section="evidence" data-form="evidence"><details><summary>proof</summary>text</details></section>
</article>
</body></html>
EOF
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" \
    "$HANDOFF" "$dir/board.html" --for interview-1 2>&1); rc=$?
  printf '%s' "$out" > "$dir/out.txt"
  expect_code 1 "$rc" "handoff must refuse a board with an image-only section"
  assert_grep 'expected relative local asset' "$dir/out.txt" \
    "refusal did not name the embedded image: $out"
  [ ! -e "$dir/called" ] \
    || fail "refusal opened lavish-axi before checking the sections"
  pass "handoff refuses a mantis-56 image-only board without touching lavish-axi"
}

test_skills_89_valid_report_passes_the_section_gate() {
  local dir fakebin out rc
  dir="$TMP_ROOT/valid-report"; mkdir -p "$dir/home"
  fakebin=$(stub_lavish_axi "$dir" 0)
  write_plan_board "$dir"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$dir/home" \
    "$HANDOFF" "$dir/board.html" --for interview-1 2>&1); rc=$?
  printf '%s' "$out" > "$dir/out.txt"
  expect_code 1 "$rc" "handoff must fail past the open step without a task endpoint"
  [ -f "$dir/called" ] \
    || fail "the section gate refused a valid skills-89 style report"
  [ "$(cat "$dir/called")" = "$dir/board.html" ] \
    || fail "Lavish was not given the valid page"
  assert_no_grep 'breaks the mandatory section set' "$dir/out.txt" \
    "a valid report tripped the section gate: $out"
  pass "handoff passes a skills-89 valid report through the section gate"
}

test_remote_handoff_fetches_sibling_assets_before_the_gate() {
  local dir fakebin page copy home
  dir="$TMP_ROOT/remote-assets"
  home="$dir/supervisor"
  mkdir -p "$home/data" "$home/state" "$dir/exec/data/task"
  printf -- '- route - Fixture (host: route; root: %s; home: %s; scope: test; projects: none; added 2000-01-01)\n' \
    "$ROOT" "$dir/exec" > "$home/data/remote-homes.md"
  printf 'window=remote:task\nendpoint_task_id=task\nworktree=/fixture/task\nproject=/fixture/project\nkind=scout\nremote_route=route\nremote_host=route\nremote_target=session:pane\nremote_backend=herdr\nremote_herdr_session=session\nremote_root=%s\n' \
    "$ROOT" > "$home/state/task.meta"
  page="$dir/exec/data/task/board.html"
  copy="$FM_DATA_OVERRIDE/task/lavish-handoff/board.html"
  cat > "$page" <<'EOF'
<!doctype html>
<html><body>
<script>window.lavish.queuePrompt({})</script>
<article data-report-type="plan" data-captain-choice="yes">
<section data-section="context" data-form="theses"><ul><li>context</li></ul></section>
<section data-section="proposal" data-form="theses"><ul><li>proposal</li></ul></section>
<section data-section="design" data-form="excalidraw"><figure><img src="extract-assets/design.png" alt="remote diagram"><a href="extract-assets/design.excalidraw">source</a></figure></section>
<section data-section="steps" data-form="table"><table><tr><th>step</th></tr><tr><td>one</td></tr></table></section>
<section data-section="risks" data-form="theses"><ul><li>risk</li></ul></section>
<section data-section="ask" data-form="choice"><form data-lavish-question="pick"></form></section>
<section data-section="evidence" data-form="evidence"><details><summary>proof</summary>text</details></section>
</article>
</body></html>
EOF
  fakebin=$(stub_lavish_axi "$dir" 1)
  cat > "$fakebin/transport" <<'PY'
#!/usr/bin/env python3
import base64
import os
import sys

root, home, argv = (base64.b64decode(s) for s in sys.argv[-3:])
args = argv.rstrip(b"\0").split(b"\0")
assert args[0:2] == [b"fm-remote-file.sh", b"get"]
assert args[3] == b"1048576"
table = {
    b"data/task/board.html": open(os.path.join(os.fsdecode(home), "data/task/board.html"), "rb").read(),
    b"data/task/extract-assets/design.png": b"PNG",
    b"data/task/extract-assets/design.excalidraw": b'{"type":"excalidraw","elements":[{"type":"rectangle"}]}',
}
sys.stdout.buffer.write(table[args[2]])
PY
  chmod +x "$fakebin/transport"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    PATH="$fakebin:$PATH" FM_SSH_BIN="$fakebin/transport" \
    "$HANDOFF" "$page" --for task > "$dir/out" 2>&1 && fail "ignored lavish-axi failure after fetching assets"
  cmp "$page" "$copy" || fail "local board differs from the remote page"
  [ -f "$FM_DATA_OVERRIDE/task/lavish-handoff/extract-assets/design.png" ] \
    || fail "the diagram preview did not travel with the page"
  [ "$(cat "$FM_DATA_OVERRIDE/task/lavish-handoff/extract-assets/design.excalidraw")" = '{"type":"excalidraw","elements":[{"type":"rectangle"}]}' ] \
    || fail "the editable scene did not travel with the page"
  [ "$(cat "$dir/called")" = "$copy" ] \
    || fail "Lavish was not given the supervisor copy with its assets"
  assert_grep 'cannot open' "$dir/out" \
    "a gated page with fetched assets did not reach the open step"
  pass "remote handoff fetches sibling assets so the gate checks what the captain would see"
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
  cat > "$page" <<'EOF'
<!doctype html>
<html><body>
<script>window.lavish.queuePrompt({})</script>
<article data-report-type="status">
<section data-section="context" data-form="theses"><ul><li>context</li></ul></section>
<section data-section="state" data-form="table"><table><tr><th>state</th></tr><tr><td>here</td></tr></table></section>
<section data-section="next" data-form="theses"><ul><li>next</li></ul></section>
<section data-section="evidence" data-form="evidence"><details><summary>proof</summary>text</details></section>
</article>
</body></html>
EOF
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
test_mantis_56_image_only_board_is_refused_before_open
test_skills_89_valid_report_passes_the_section_gate
test_remote_handoff_fetches_sibling_assets_before_the_gate
