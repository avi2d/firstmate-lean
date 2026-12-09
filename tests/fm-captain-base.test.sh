#!/usr/bin/env bash
# Tests for the shared captain base and the startup memory checks: digest printing, refusals, budget counting.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-captain-check.sh"
BUDGET="$ROOT/bin/fm-startup-memory-budget.sh"
SESSION_START="$ROOT/bin/fm-session-start.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-captain-base-tests)

fm_git_identity fmtest fmtest@example.invalid

new_world() {
  local name=$1 w root home fakebin
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  fakebin="$w/fakebin"
  mkdir -p "$home/state" "$home/data" "$home/config" "$fakebin" "$root/docs"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  cp "$ROOT/docs/captain-base.md" "$root/docs/captain-base.md"
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

make_fake_toolchain() {
  local fakebin=$1
  fm_fake_exit0 "$fakebin" tmux node chrome-devtools-axi
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.80
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease]'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
}

make_fake_ps_harness() {
  local fakebin=$1 harness=$2
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
harness=\${FM_FAKE_HARNESS:-$harness}
SH
  cat >> "$fakebin/ps" <<'SH'
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    printf '/usr/local/bin/%s\n' "$harness"
    exit 0
    ;;
  *"args="*)
    printf '%s\n' "$harness"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
}

make_fake_ps_claude() {
  make_fake_ps_harness "$1" claude
}

run_session_start() {
  local home=$1 root=$2 path=$3
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START"
}

test_empty_captain_shows_shared_block() {
  local rec root home fakebin out
  rec=$(new_world shared-empty)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/data/captain.md"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "docs/captain-base.md (shared)" "digest did not label the shared base section"
  assert_contains "$out" "How to work with me" "digest did not print the shared section heading"
  assert_contains "$out" "Answer in my language" "digest did not print the shared base with an empty captain.md"
  assert_contains "$out" "Only I set p0 or p1" "digest dropped the rule that only the user sets p0 or p1"
  assert_contains "$out" "instance, worker, task" "digest dropped the common-names rule"
  pass "empty captain.md home shows the shared block in the digest"
}

test_task_and_priority_line_is_refused_to_backlog() {
  local home out rc
  home="$TMP_ROOT/check-home"
  mkdir -p "$home/data"
  printf '%s\n' 'orc-12 is p0' > "$home/data/captain.md"
  set +e
  out=$("$CHECK" --captain "$home/data/captain.md" 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "captain line naming a task and a priority should be refused"
  assert_contains "$out" "Backlog.md" "refusal did not name the Backlog.md destination"
  assert_contains "$out" "orc-12" "refusal lost the offending task id"
  printf '%s\n' 'Answer in my language.' > "$home/data/captain.md"
  out=$("$CHECK" --captain "$home/data/captain.md" 2>&1) \
    || fail "plain preference line should pass the captain check"
  [ -z "$out" ] || fail "plain preference line printed output: $out"
  pass "captain line orc-12 is p0 is refused to Backlog.md while a plain preference passes"
}

test_session_start_reports_refusal() {
  local rec root home fakebin out
  rec=$(new_world shared-refusal)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '%s\n' 'orc-12 is p0' > "$home/data/captain.md"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "Backlog.md" "digest did not report the refused captain line destination"
  assert_contains "$out" "orc-12" "digest report lost the offending task id"
  pass "session start reports a refused captain.md line"
}

test_session_start_reports_learnings_refusal_but_not_for_a_clean_file() {
  local rec root home fakebin out
  rec=$(new_world learnings-refusal)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '%s\n' '# Learnings' '- The build box at 10.20.30.40 runs the daemon. <!--a:2026-08-03-->' > "$home/data/learnings.md"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "Learnings check" "digest did not print the learnings check subsection"
  assert_contains "$out" "refused: data/learnings.md line 2: holds an IPv4 address" "digest did not report the refused learnings line"
  printf '%s\n' '# Learnings' '- Pi re-arms the watcher by itself. <!--a:2026-08-03-->' > "$home/data/learnings.md"
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_not_contains "$out" "Learnings check" "digest printed a learnings check for a clean file"
  pass "session start reports a refused learnings.md line and stays quiet for a clean file"
}

test_budget_counts_shared_base() {
  local home out shared_bytes shared_tokens total
  home="$TMP_ROOT/budget-home"
  mkdir -p "$home/config" "$home/data"
  printf '%s\n' '100000' > "$home/config/startup-memory-budget"
  : > "$home/data/captain.md"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$BUDGET" report) \
    || fail "budget report failed with the shared base present"
  assert_contains "$out" "file=docs/captain-base.md" "budget report did not count the shared base"
  assert_contains "$out" "status=present" "budget report did not mark the shared base present"
  shared_bytes=$(wc -c < "$ROOT/docs/captain-base.md" | tr -d '[:space:]')
  shared_tokens=$(( (shared_bytes + 2) / 3 ))
  total=$(printf '%s\n' "$out" | sed -n 's/^total_estimated_tokens=//p')
  [ "$total" = "$shared_tokens" ] \
    || fail "budget total $total did not equal the shared base tokens $shared_tokens with empty home memory"
  pass "budget report counts the shared base"
}

test_empty_captain_shows_shared_block
test_task_and_priority_line_is_refused_to_backlog
test_session_start_reports_refusal
test_session_start_reports_learnings_refusal_but_not_for_a_clean_file
test_budget_counts_shared_base

echo '# all fm-captain-base tests passed'
