#!/usr/bin/env bash
# tests/fm-send-inbox.test.sh - fm-send's inbox data plane.
#
# An ordinary text steer to a task recorded in this home no longer types its
# payload: fm-send appends a durable sequenced record to state/<id>.inbox/ and
# rings one constant self-describing doorbell line, best-effort. These tests
# drive the real fm-send executable over a stubbed Herdr and pin:
#   1. The payload is durably recorded and never typed; only the doorbell
#      crosses the terminal, and the send exits 0 at enqueue.
#      The doorbell names the inbox once and never grows with the home's depth.
#   2. Multi-line steers are legal and round-trip byte-exact.
#   3. A re-send enqueues a NEW sequence and still never retypes a payload,
#      so the terminal can never truncate, garble, or duplicate a steer.
#   4. The composer pre-check is advisory: visibly pending text skips the ring
#      with a notice, and the steer is still durably sent (exit 0).
#   5. A failed doorbell is still a sent steer (exit 0, record durable): the
#      watcher's re-ring ladder owns delivery from the record on.
#   6. Carve-outs keep the typed plane: a leading "/" (any harness), a leading
#      an explicit Herdr target, or the --key path.
#   7. An unwritable inbox is a real local failure: nonzero exit, nothing
#      typed.
#   8. An empty or whitespace-only text steer is refused before anything is
#      recorded or typed.
# Every case below that passes a literal `$...` message quotes it on purpose
# (the point is sending an unexpanded `$` line), so SC2016 is disabled.
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SEND="$ROOT/bin/fm-send.sh"

TMP_ROOT=$(fm_test_tmproot fm-send-inbox)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# Stub Herdr: logs literal typed text to FM_SEND_LOG and lets the submit and
# composer paths reach clean verdicts. FM_FAKE_HERDR_COMPOSER=pending renders a
# composer visibly holding text; FM_FAKE_HERDR_SEND_FAIL=1 fails send-keys.
make_stubs() { # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  fm_test_fake_herdr_send "$fb"
  cat >"$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  printf '%s\n' "$fb"
}

setup_case() { # <name> [harness] -> echoes case dir with home/state + t1 meta
  local name=$1 harness=${2:-pi} dir
  dir="$TMP_ROOT/$name"
  mkdir -p "$dir/home/state"
  make_stubs "$dir" >/dev/null
  fm_write_herdr_meta "$dir/home/state/t1.meta" "sess:w1:p1" "kind=ship" "harness=$harness"
  printf '%s\n' "$dir"
}

run_send() { # <case-dir> <err-file> [env...] -- <fm-send args...>
  local dir=$1 err=$2
  shift 2
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  shift
  : >"$dir/send.log"
  env PATH="$dir/fakebin:$PATH" \
    FM_ROOT_OVERRIDE="$dir/home" FM_HOME="$dir/home" FM_SEND_LOG="$dir/send.log" \
    FM_SEND_SETTLE=0 ${envs[@]+"${envs[@]}"} \
    "$SEND" "$@" >/dev/null 2>"$err"
}

record_body() { # <record>
  bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$2"
}

test_text_steer_rides_inbox() {
  local dir err rc rec body typed
  dir=$(setup_case rides)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "please rebase onto main"
  rc=$?
  expect_code 0 "$rc" "an inbox-plane steer should exit 0 at enqueue"
  rec="$dir/home/state/t1.inbox/001.msg"
  [ -f "$rec" ] || fail "the steer was not durably recorded at $rec"
  body=$(record_body _ "$rec")
  [ "$body" = "please rebase onto main" ] || fail "the recorded body differs: $body"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 't1.inbox' steering inbox" \
    "the doorbell should direct the worker to drain the inbox"
  case "$typed" in
  *"please rebase onto main"*) fail "the payload must never be typed:"$'\n'"$typed" ;;
  esac
  pass "fm-send inbox: the payload is recorded durably and only the doorbell is typed"
}

# A home nested deep must not lengthen the doorbell: a long line wraps past
# what a composer read can prove, so a Herdr submit reports it never reached
# the pane and every re-ring fails the same way.
test_deep_home_doorbell_stays_short() {
  local shallow deep home err rest typed shallow_typed found
  shallow=$(setup_case shallow-home)
  run_send "$shallow" "$shallow/send.err" -- t1 "please continue" || fail "the shallow-home send failed"
  shallow_typed=$(cat "$shallow/send.log")
  deep="$TMP_ROOT/deep-home"
  home="$deep/one/two/three/four/five/six/seven/eight-homes-nest-under-long-worktree-paths"
  mkdir -p "$home/state"
  make_stubs "$deep" >/dev/null
  fm_write_herdr_meta "$home/state/t1.meta" "sess:w1:p1" "kind=ship" "harness=pi"
  err="$deep/send.err"
  env PATH="$deep/fakebin:$PATH" \
    FM_ROOT_OVERRIDE="$home" FM_HOME="$home" FM_SEND_LOG="$deep/send.log" \
    FM_SEND_SETTLE=0 "$SEND" t1 "please continue" >/dev/null 2>"$err" ||
    fail "the deep-home send failed: $(cat "$err")"
  [ -f "$home/state/t1.inbox/001.msg" ] || fail "the deep-home steer was not durably recorded"
  typed=$(cat "$deep/send.log")
  [ "$typed" = "$shallow_typed" ] ||
    fail "the doorbell should not depend on the home's depth:"$'\n'"shallow: $shallow_typed"$'\n'"deep:    $typed"
  [ "${#typed}" -le 200 ] || fail "the doorbell should stay under 200 characters, got ${#typed}: $typed"
  case "$typed" in
  *"$deep"* | *"$TMP_ROOT"*) fail "the doorbell should not carry the home's absolute path: $typed" ;;
  esac
  rest=${typed#*t1.inbox}
  [ "$rest" != "$typed" ] || fail "the doorbell should name the inbox: $typed"
  case "$rest" in
  *t1.inbox*) fail "the doorbell should name the inbox once: $typed" ;;
  esac
  found=$(cd / && FM_TASK_INBOX="$home/state/t1.inbox" bash -c 'ls "$FM_TASK_INBOX"/*.msg') ||
    fail "a shell with FM_TASK_INBOX exported could not list the deep inbox"
  [ "$found" = "$home/state/t1.inbox/001.msg" ] ||
    fail "the doorbell's list instruction did not resolve the deep inbox from an unrelated cwd: $found"
  (cd / && FM_TASK_INBOX="$home/state/t1.inbox" bash -c 'mv "$FM_TASK_INBOX"/001.msg "$FM_TASK_INBOX"/handled/') ||
    fail "the doorbell's mv instruction did not acknowledge through FM_TASK_INBOX"
  [ -f "$home/state/t1.inbox/handled/001.msg" ] || fail "the acknowledged record did not land in handled/"
  pass "fm-send inbox: a deep home rings the same short doorbell naming the inbox once"
}

test_multiline_steer_is_legal() {
  local dir err rc body
  dir=$(setup_case multiline)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 $'first line\nsecond line\nthird: with punctuation'
  rc=$?
  expect_code 0 "$rc" "a multi-line steer should succeed"
  body=$(record_body _ "$dir/home/state/t1.inbox/001.msg")
  [ "$body" = $'first line\nsecond line\nthird: with punctuation' ] ||
    fail "the multi-line body did not round-trip:"$'\n'"$body"
  case "$(cat "$dir/send.log")" in
  *"second line"*) fail "a payload line leaked onto the typed channel" ;;
  esac
  pass "fm-send inbox: newlines are legal and the terminal can no longer truncate a steer"
}

test_resend_enqueues_new_sequence() {
  local dir err doorbells typed
  dir=$(setup_case resend)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "check the CI result" || fail "first send failed"
  run_send "$dir" "$err" -- t1 "check the CI result" || fail "second send failed"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] && [ -f "$dir/home/state/t1.inbox/002.msg" ] ||
    fail "a re-send should enqueue a new sequence:"$'\n'"$(ls "$dir/home/state/t1.inbox")"
  doorbells=$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)
  [ "$doorbells" = 1 ] || fail "each send rings once (the log is truncated per send), got $doorbells"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "numeric order" \
    "a newer record's doorbell should preserve inbox sequence ordering"
  case "$typed" in
  *"check the CI result"*) fail "a re-send typed the payload" ;;
  esac
  pass "fm-send inbox: a re-send is a new durable record, never a retyped payload"
}

test_pending_composer_skips_ring_advisorily() {
  local dir err rc
  dir=$(setup_case pendingskip)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_HERDR_COMPOSER=pending -- t1 "steer past a stuck composer"
  rc=$?
  expect_code 0 "$rc" "a skipped ring is still a sent steer"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the steer was not recorded"
  [ ! -s "$dir/send.log" ] || fail "a visibly pending composer should skip the ring:"$'\n'"$(cat "$dir/send.log")"
  assert_contains "$(cat "$err")" "watcher will re-ring" \
    "the skip notice should point at the re-ring"
  pass "fm-send inbox: a visibly pending composer skips the ring, and the steer stays durably sent"
}

test_failed_ring_is_still_sent() {
  local dir err rc
  dir=$(setup_case ringfail)
  err="$dir/send.err"
  run_send "$dir" "$err" FM_FAKE_HERDR_SEND_FAIL=1 -- t1 "steer into a dead pane"
  rc=$?
  expect_code 0 "$rc" "a failed doorbell must not fail the send"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "the steer was not recorded"
  assert_contains "$(cat "$err")" "watcher will re-ring" \
    "the failed-ring notice should point at the re-ring"
  pass "fm-send inbox: a failed doorbell is still a durably sent steer"
}

test_harness_invocations_stay_typed() {
  local dir err typed
  # A slash command must reach the harness's own parser, on any harness.
  dir=$(setup_case slash)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "/no-mistakes" || fail "a slash send should succeed"
  typed=$(cat "$dir/send.log")
  assert_contains "$typed" "/no-mistakes" "the slash command should be typed literally"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a slash command must not be routed to the inbox"
  # A dollar-prefixed message is plain text to Pi.
  dir=$(setup_case dollartext pi)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 '$5/month is cheap' || fail "a pi \$-text send should succeed"
  [ -f "$dir/home/state/t1.inbox/001.msg" ] || fail "a Pi \$-message should ride the inbox"
  case "$(cat "$dir/send.log")" in
  *'$5/month'*) fail "a Pi \$-message payload was typed" ;;
  esac
  pass "fm-send planes: slash invocations stay typed; dollar-prefixed text rides the inbox"
}

test_explicit_target_stays_typed() {
  local dir err
  dir=$(setup_case explicit)
  err="$dir/send.err"
  run_send "$dir" "$err" -- sess:w1:p1 "hello there" || fail "an explicit-target send should succeed"
  assert_contains "$(cat "$dir/send.log")" "hello there" \
    "an explicit backend target should receive the literal text"
  [ -z "$(find "$dir/home/state" -maxdepth 1 -name '*.inbox' -print 2>/dev/null)" ] ||
    fail "an explicit target has no task record here and must not grow an inbox"
  pass "fm-send planes: an explicit backend target keeps the typed plane"
}

test_key_path_never_touches_inbox() {
  local dir err
  dir=$(setup_case keypath)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 --key Enter || fail "a --key send should succeed"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "the --key path must never write an inbox record"
  pass "fm-send planes: the --key lifecycle path never touches the inbox"
}

test_meta_lock_contention_fails_bounded() {
  local dir err rc holder marker lock i
  dir=$(setup_case meta-lock)
  err="$dir/send.err"
  marker="$dir/meta-lock-held"
  lock="$dir/home/state/.meta-t1.lock"
  bash -c '
    . "$1"
    fm_lock_acquire_wait "$2"
    touch "$3"
    sleep 30
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$lock" "$marker" &
  holder=$!
  i=0
  while [ ! -e "$marker" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$marker" ] || {
    kill "$holder" 2>/dev/null
    fail "the metadata lock holder did not start"
  }
  run_send "$dir" "$err" FM_TASK_INBOX_LOCK_WAIT_SECS=0 -- t1 "must not hang"
  rc=$?
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  [ "$rc" -ne 0 ] || fail "metadata lock contention should fail after the bounded wait"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a lock refusal must not enqueue a record"
  assert_contains "$(cat "$err")" "metadata could not be locked" \
    "the bounded metadata lock refusal should be explicit"
  pass "fm-send inbox: metadata lock contention fails bounded without enqueue"
}

test_unwritable_inbox_fails_loudly() {
  local dir err rc
  dir=$(setup_case unwritable)
  err="$dir/send.err"
  : >"$dir/home/state/t1.inbox" # a FILE where the inbox dir must go
  run_send "$dir" "$err" -- t1 "this cannot be recorded"
  rc=$?
  [ "$rc" -ne 0 ] || fail "an unwritable inbox must fail the send"
  assert_contains "$(cat "$err")" "inbox record could not be written" \
    "the failure should name the unwritable inbox"
  [ ! -s "$dir/send.log" ] || fail "a failed enqueue still typed something:"$'\n'"$(cat "$dir/send.log")"
  pass "fm-send inbox: an unwritable record is a loud local failure"
}

test_empty_message_refused() {
  local dir err rc
  dir=$(setup_case empty-message)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1
  rc=$?
  [ "$rc" -ne 0 ] || fail "a steer with no message should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the empty-message refusal should be explicit"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "an empty steer still wrote an inbox record"
  [ ! -s "$dir/send.log" ] || fail "an empty steer still typed something:"$'\n'"$(cat "$dir/send.log")"

  # An explicit empty-string argument is the same refusal.
  dir=$(setup_case empty-string-arg)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 ""
  rc=$?
  [ "$rc" -ne 0 ] || fail "an explicit empty-string message should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the empty-string refusal should be explicit"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "an empty-string steer still wrote an inbox record"

  # A whitespace-only message is equally contentless and refuses.
  dir=$(setup_case whitespace-only)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 "   "
  rc=$?
  [ "$rc" -ne 0 ] || fail "a whitespace-only message should refuse"
  assert_contains "$(cat "$err")" "nonempty message" \
    "the whitespace-only refusal should be explicit"
  [ ! -d "$dir/home/state/t1.inbox" ] || fail "a whitespace-only steer still wrote an inbox record"

  # The --key lifecycle path is unaffected: it takes no text at all.
  dir=$(setup_case keypath-after-refusal)
  err="$dir/send.err"
  run_send "$dir" "$err" -- t1 --key Enter || fail "a --key send should still succeed"
  pass "fm-send: an empty or whitespace-only text steer refuses before recording or typing"
}

test_ci_completion_retries_a_failed_doorbell_without_duplicate_records() {
  local dir rec action
  dir=$(setup_case ci-completion-retry)
  mkdir -p "$dir/home/config"
  : > "$dir/home/config/wait-no-turns"
  run_send "$dir" "$dir/send.err" FM_SEND_CI_COMPLETION=1 FM_FAKE_HERDR_SEND_FAIL=1 -- t1 "CI run 123 completed with failure" ||
    fail "CI completion was not enqueued"
  rec="$dir/home/state/t1.inbox/001.msg"
  [ -f "$rec" ] || fail "CI completion inbox record missing"
  action=$(FM_HOME="$dir/home" FM_TASK_INBOX_GRACE_SECS=0 bash -c '. "$1"; fm_task_inbox_due_action "$2" t1' _ \
    "$ROOT/bin/fm-task-inbox-lib.sh" "$dir/home/state")
  [ "$action" = "retry $rec" ] || fail "failed CI doorbell has no retry: $action"
  run_send "$dir" "$dir/send.err" FM_SEND_CI_COMPLETION=1 -- t1 "CI run 123 completed with failure" ||
    fail "CI completion retry failed"
  [ ! -e "$dir/home/state/t1.inbox/002.msg" ] || fail "retry duplicated the completion record"
  assert_contains "$(cat "$dir/send.log")" "Firstmate instruction waiting" "retry did not ring"
  pass "CI completion retries a failed doorbell without duplicating its record"
}

make_descriptor_dropping_python3() { # <fakebin>
  local real
  real=$(command -v python3) || real=/nonexistent/python3
  printf '#!/usr/bin/env bash\nexec 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&-\nexec %q "$@"\n' "$real" >"$1/python3"
  chmod +x "$1/python3"
}

test_delivered_send_does_not_drop_its_backlog_message_under_a_descriptor_dropping_python3() {
  local dir home err rc show
  dir=$(setup_case backlog-message)
  home="$dir/home"
  mkdir -p "$home/data"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' >"$home/data/backlog.md"
  FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" add demo-1 "Log the steer" --repo demo >/dev/null ||
    fail "could not file the backlog item"
  fm_write_herdr_meta "$home/state/demo-1.meta" "sess:w1:p1" "kind=ship" "harness=pi"
  make_descriptor_dropping_python3 "$dir/fakebin"
  err="$dir/send.err"
  run_send "$dir" "$err" -- demo-1 "please rebase onto main"
  rc=$?
  expect_code 0 "$rc" "the send should deliver"
  [ -f "$home/state/demo-1.inbox/001.msg" ] || fail "the steer was not delivered"
  show=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" show demo-1 --full) || fail "could not read the backlog item"
  assert_contains "$show" "firstmate: please rebase onto main" \
    "the delivered send dropped its backlog message: $(cat "$err")"
  assert_not_contains "$(cat "$err")" "could not be added to backlog item" \
    "the send warned that its backlog message was dropped"
  pass "fm-send: a delivered steer is logged on its backlog item when python3 forwards no inherited descriptors"
}

test_file_flag_sends_the_file_not_the_flag_text() {
  local dir err rc body want
  dir=$(setup_case filesend)
  err="$dir/send.err"
  want=$'line one\nline two with $dollar and "quotes"'
  printf '%s\n' "$want" >"$dir/msg.txt"
  run_send "$dir" "$err" -- t1 --file "$dir/msg.txt"
  rc=$?
  expect_code 0 "$rc" "a --file steer should exit 0 at enqueue: $(cat "$err")"
  body=$(record_body _ "$dir/home/state/t1.inbox/001.msg")
  [ "$body" = "$want" ] || fail "the recorded body should be the file's contents, got: $body"
  pass "fm-send inbox: --file sends the file's contents, not the text '--file <path>'"
}

test_file_flag_dash_reads_stdin() {
  local dir err body want
  dir=$(setup_case filestdin)
  err="$dir/send.err"
  want=$'from stdin\nsecond line'
  printf '%s\n' "$want" | env PATH="$dir/fakebin:$PATH" \
    FM_ROOT_OVERRIDE="$dir/home" FM_HOME="$dir/home" FM_SEND_LOG="$dir/send.log" \
    FM_SEND_SETTLE=0 "$SEND" t1 --file - >/dev/null 2>"$err" || fail "the stdin steer failed: $(cat "$err")"
  body=$(record_body _ "$dir/home/state/t1.inbox/001.msg")
  [ "$body" = "$want" ] || fail "the recorded body should be the stdin text, got: $body"
  pass "fm-send inbox: --file - sends stdin, not the text '--file -'"
}

test_file_flag_misuse_is_refused_before_anything_is_sent() {
  local dir err rc
  dir=$(setup_case filemisuse)
  err="$dir/send.err"
  printf 'body\n' >"$dir/msg.txt"
  : >"$dir/empty.txt"
  run_send "$dir" "$err" -- t1 --file "$dir/msg.txt" "and more text"
  rc=$?
  expect_code 1 "$rc" "text after --file should be refused"
  run_send "$dir" "$err" -- t1 --file "$dir/missing.txt"
  rc=$?
  expect_code 1 "$rc" "an unreadable --file path should be refused"
  assert_contains "$(cat "$err")" "not a readable file" "the refusal should name the cause"
  run_send "$dir" "$err" -- t1 --file "$dir/empty.txt"
  rc=$?
  expect_code 1 "$rc" "an empty --file should be refused"
  run_send "$dir" "$err" -- t1 --file
  rc=$?
  expect_code 1 "$rc" "--file without a path should be refused"
  run_send "$dir" "$err" -- t1 --file "$dir/msg.txt" --key Enter
  rc=$?
  expect_code 1 "$rc" "--file with --key should be refused"
  [ ! -e "$dir/home/state/t1.inbox/001.msg" ] || fail "a refused --file send left a record"
  [ ! -s "$dir/send.log" ] || fail "a refused --file send typed something:"$'\n'"$(cat "$dir/send.log")"
  pass "fm-send inbox: a misused --file is refused and nothing is recorded or typed"
}

test_ci_completion_retries_a_failed_doorbell_without_duplicate_records
test_file_flag_sends_the_file_not_the_flag_text
test_file_flag_dash_reads_stdin
test_file_flag_misuse_is_refused_before_anything_is_sent
test_delivered_send_does_not_drop_its_backlog_message_under_a_descriptor_dropping_python3
test_text_steer_rides_inbox
test_deep_home_doorbell_stays_short
test_multiline_steer_is_legal
test_resend_enqueues_new_sequence
test_pending_composer_skips_ring_advisorily
test_failed_ring_is_still_sent
test_harness_invocations_stay_typed
test_explicit_target_stays_typed
test_key_path_never_touches_inbox
test_meta_lock_contention_fails_bounded
test_unwritable_inbox_fails_loudly
test_empty_message_refused
