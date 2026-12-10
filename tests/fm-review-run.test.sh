#!/usr/bin/env bash
# Tests for bin/fm-review-run.sh.
# Same SHAs as fm-review-diff.sh, refusal on checkout mismatch, reference-only writes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

REVIEW_RUN="$ROOT/bin/fm-review-run.sh"
REVIEW_DIFF="$ROOT/bin/fm-review-diff.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-run-tests)
STUB_CANNED='{"status":"Completed","findings":[]}'

make_case() {
  local name=$1 case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/state" "$case_dir/data"

  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  printf "base\n" > "$case_dir/_seed/feature.txt"
  git -C "$case_dir/_seed" add feature.txt
  git -C "$case_dir/_seed" commit -qm "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"

  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true

  touch "$case_dir/state/.last-watcher-beat"
  printf "%s\n" "$case_dir"
}

write_task_meta() {
  local case_dir=$1
  shift
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "$@"
}

plant_task_branch() {
  local case_dir=$1 ref=$2
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" "$ref"
  printf "task work\n" > "$case_dir/wt/task-change.txt"
  git -C "$case_dir/wt" add task-change.txt
  git -C "$case_dir/wt" commit -qm "task work"
}

run_review_run() {
  local case_dir=$1
  shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  FM_DATA_OVERRIDE="$case_dir/data" \
    "$REVIEW_RUN" "$@"
}

run_review_diff() {
  local case_dir=$1
  shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$REVIEW_DIFF" "$@"
}

make_stub_env() {
  local case_dir=$1 exit_code=$2
  mkdir -p "$case_dir/stubbin"
  cat > "$case_dir/stubbin/orc-review" <<'STUB'
#!/usr/bin/env bash
REPO_ARG=""
PREV_ARG=""
for ARG in "$@"; do
  if [ "$PREV_ARG" = "--repo" ]; then
    REPO_ARG="$ARG"
  fi
  PREV_ARG="$ARG"
done
printf '%s\n' "$@" >"$STUB_ARGS"
if [ -n "$REPO_ARG" ] && [ -n "$(git -C "$REPO_ARG" status --porcelain=v1)" ]; then
  printf '{"status":"Failed","reason":{"kind":"input","message":"dirty"}}'
  exit 4
fi
cat "$STUB_JSON"
exit "$STUB_EXIT"
STUB
  chmod +x "$case_dir/stubbin/orc-review"
  export STUB_ARGS="$case_dir/stub.args"
  export STUB_JSON="$case_dir/canned.json"
  export STUB_EXIT="$exit_code"
  rm -f "$STUB_ARGS"
}

test_run_records_json_and_passes_resolved_shas() {
  local case_dir out base_sha head_sha args
  case_dir=$(make_case records-json)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  base_sha=$(git -C "$case_dir/wt" rev-parse origin/main)
  head_sha=$(git -C "$case_dir/wt" rev-parse fm/task-x1)
  make_stub_env "$case_dir" 0
  printf "%s" "$STUB_CANNED" > "$case_dir/canned.json"

  out=$(PATH="$case_dir/stubbin:$PATH" run_review_run "$case_dir" task-x1)

  assert_contains "$out" "review base: origin/main ($base_sha)" \
    "records-json: the run must print the resolved base ref and SHA"
  assert_contains "$out" "review head: $head_sha" \
    "records-json: the run must print the resolved head SHA"
  args=$(tr "\n" " " < "$case_dir/stub.args")
  assert_contains "$args" "--base $base_sha" \
    "records-json: the tool must receive the resolved base SHA"
  assert_contains "$args" "--head $head_sha" \
    "records-json: the tool must receive the resolved head SHA, not the local head"
  [ -f "$case_dir/data/task-x1/review-result.json" ] \
    || fail "records-json: the tool JSON was not saved to data/task-x1/review-result.json"
  [ "$(cat "$case_dir/data/task-x1/review-result.json")" = "$STUB_CANNED" ] \
    || fail "records-json: the saved file differs from the tool stdout"
  pass "fm-review-run saves the tool JSON and passes the resolved SHAs"
}

test_run_matches_diff_base_and_head() {
  local case_dir diff_out run_out diff_base run_base
  case_dir=$(make_case matches-diff)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  make_stub_env "$case_dir" 0
  printf "%s" "$STUB_CANNED" > "$case_dir/canned.json"

  diff_out=$(run_review_diff "$case_dir" task-x1 --stat)
  run_out=$(PATH="$case_dir/stubbin:$PATH" run_review_run "$case_dir" task-x1)

  diff_base=$(printf "%s\n" "$diff_out" | sed -n 's/^diff base: //p')
  run_base=$(printf "%s\n" "$run_out" | sed -n 's/^review base: \(.*\) (.*)$/\1/p')
  [ "$diff_base" = "$run_base" ] \
    || fail "matches-diff: diff base $diff_base differs from review base $run_base"
  assert_contains "$diff_out" task-change.txt \
    "matches-diff: the diff fixture must show the task change"
  pass "fm-review-run reviews the same base the diff reports"
}

test_both_scripts_share_the_resolver() {
  local script
  for script in fm-review-diff.sh fm-review-run.sh; do
    grep -q 'fm-review-refs-lib.sh' "$ROOT/bin/$script" \
      || fail "shared-resolver: $script does not source the shared ref resolver"
  done
  pass "fm-review-diff and fm-review-run resolve SHAs through one shared helper"
}

test_checkout_mismatch_is_refused() {
  local case_dir status
  case_dir=$(make_case checkout-mismatch)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  git -C "$case_dir/wt" checkout -q --detach origin/main
  make_stub_env "$case_dir" 0
  printf "%s" "$STUB_CANNED" > "$case_dir/canned.json"

  set +e
  PATH="$case_dir/stubbin:$PATH" run_review_run "$case_dir" task-x1 2> "$case_dir/stderr"
  status=$?
  set -e

  [ "$status" -ne 0 ] || fail "checkout-mismatch: a checkout away from the head was accepted"
  assert_contains "$(cat "$case_dir/stderr")" 'does not match review head' \
    "checkout-mismatch: the refusal must name the mismatch"
  [ ! -e "$case_dir/stub.args" ] \
    || fail "checkout-mismatch: the tool ran against the wrong checkout"
  [ ! -e "$case_dir/data/task-x1/review-result.json" ] \
    || fail "checkout-mismatch: a refused run must not write a result file"
  pass "fm-review-run refuses a checkout away from the resolved head"
}

test_missing_ship_branch_is_refused() {
  local case_dir status
  case_dir=$(make_case missing-branch)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  git -C "$case_dir/wt" checkout -q --detach origin/main
  git -C "$case_dir/wt" branch -q -D fm/task-x1
  make_stub_env "$case_dir" 0
  printf "%s" "$STUB_CANNED" > "$case_dir/canned.json"

  set +e
  PATH="$case_dir/stubbin:$PATH" run_review_run "$case_dir" task-x1 2> "$case_dir/stderr"
  status=$?
  set -e

  [ "$status" -ne 0 ] || fail "missing-branch: a missing ship branch fell back to the local head"
  assert_contains "$(cat "$case_dir/stderr")" 'does not exist' \
    "missing-branch: the refusal must name the missing branch"
  [ ! -e "$case_dir/stub.args" ] \
    || fail "missing-branch: the tool ran without a resolved ship branch"
  pass "fm-review-run refuses a missing ship branch instead of falling back"
}

test_missing_tool_is_refused() {
  local case_dir git_dir status
  case_dir=$(make_case missing-tool)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  git_dir=$(dirname "$(command -v git)")

  set +e
  ORC_REVIEW_BIN=/nonexistent/orc-review PATH="$git_dir:/usr/bin:/bin" \
    run_review_run "$case_dir" task-x1 2> "$case_dir/stderr"
  status=$?
  set -e

  [ "$status" -ne 0 ] || fail "missing-tool: a missing binary was accepted"
  assert_contains "$(cat "$case_dir/stderr")" 'orc-review is not installed' \
    "missing-tool: the refusal must say the tool is missing"
  assert_contains "$(cat "$case_dir/stderr")" 'ORC_REVIEW_BIN' \
    "missing-tool: the refusal must name the override that selects the tool"
  [ ! -e "$case_dir/data/task-x1/review-result.json" ] \
    || fail "missing-tool: a refused run must not write a result file"
  pass "fm-review-run refuses clearly when orc-review is not installed"
}

test_env_and_flag_select_the_tool() {
  local case_dir envbin flagbin out
  case_dir=$(make_case tool-path)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  envbin="$case_dir/envbin"
  flagbin="$case_dir/flagbin"
  mkdir -p "$envbin" "$flagbin"
  printf "#!/usr/bin/env bash\nprintf 'env\n'\n" > "$envbin/orc-review"
  printf "#!/usr/bin/env bash\nprintf 'flag\n'\n" > "$flagbin/orc-review"
  chmod +x "$envbin/orc-review" "$flagbin/orc-review"

  out=$(ORC_REVIEW_BIN="$envbin/orc-review" run_review_run "$case_dir" task-x1)
  assert_contains "$out" 'review result:' \
    "tool-path: the env-selected tool must run to completion"
  assert_contains "$(cat "$case_dir/data/task-x1/review-result.json")" 'env' \
    "tool-path: ORC_REVIEW_BIN must select the tool"
  rm "$case_dir/data/task-x1/review-result.json"

  out=$(ORC_REVIEW_BIN="$envbin/orc-review" run_review_run "$case_dir" task-x1 --review-bin "$flagbin/orc-review")
  assert_contains "$(cat "$case_dir/data/task-x1/review-result.json")" 'flag' \
    "tool-path: --review-bin must win over ORC_REVIEW_BIN"
  pass "fm-review-run takes the tool path from the flag, then the environment"
}

test_tool_outcome_is_recorded() {
  local case_dir status
  case_dir=$(make_case tool-outcome)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  make_stub_env "$case_dir" 1
  printf "%s" '{"status":"Completed","findings":[{"topic":"t"}]}' > "$case_dir/canned.json"

  set +e
  PATH="$case_dir/stubbin:$PATH" run_review_run "$case_dir" task-x1 >/dev/null
  status=$?
  set -e

  [ "$status" -eq 1 ] || fail "tool-outcome: the tool exit status was not mirrored"
  assert_contains "$(cat "$case_dir/data/task-x1/review-result.json")" '{"status":"Completed"' \
    "tool-outcome: a completed-with-findings result must still be saved"

  : > "$case_dir/canned.json"
  export STUB_EXIT=3
  set +e
  PATH="$case_dir/stubbin:$PATH" run_review_run "$case_dir" task-x1 >/dev/null 2> "$case_dir/stderr"
  status=$?
  set -e

  [ "$status" -eq 3 ] || fail "tool-outcome: a blocked tool result must exit 3"
  assert_contains "$(cat "$case_dir/stderr")" 'wrote no JSON result' \
    "tool-outcome: an empty tool result must be reported"
  pass "fm-review-run records the tool outcome and mirrors its exit status"
}

test_run_changes_nothing_but_the_result_file() {
  local case_dir before after
  case_dir=$(make_case reference-only)
  plant_task_branch "$case_dir" main
  write_task_meta "$case_dir"
  make_stub_env "$case_dir" 0
  printf "%s" "$STUB_CANNED" > "$case_dir/canned.json"
  before=$(snapshot_state "$case_dir")

  PATH="$case_dir/stubbin:$PATH" run_review_run "$case_dir" task-x1 >/dev/null

  after=$(snapshot_state "$case_dir")
  [ "$before" = "$after" ] \
    || fail "reference-only: task checkout, state, or delivery outcome changed"
  [ -f "$case_dir/data/task-x1/review-result.json" ] \
    || fail "reference-only: the result file is the one allowed write"
  pass "fm-review-run changes nothing but data/<task-id>/review-result.json"
}

snapshot_state() {
  local case_dir=$1
  (
    git -C "$case_dir/wt" status --porcelain=v1
    git -C "$case_dir/wt" worktree list --porcelain
    git -C "$case_dir/wt" for-each-ref
    git -C "$case_dir/project" status --porcelain=v1
    git -C "$case_dir/project" for-each-ref
    sha256sum "$case_dir/state/task-x1.meta"
    ls "$case_dir/state"
  )
}

test_run_records_json_and_passes_resolved_shas
test_run_matches_diff_base_and_head
test_both_scripts_share_the_resolver
test_checkout_mismatch_is_refused
test_missing_ship_branch_is_refused
test_missing_tool_is_refused
test_env_and_flag_select_the_tool
test_tool_outcome_is_recorded
test_run_changes_nothing_but_the_result_file
