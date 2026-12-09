#!/usr/bin/env bash
# Behavior tests for bin/fm-backlog-projects-sync.sh through its command line.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SYNC="$ROOT/bin/fm-backlog-projects-sync.sh"
TMP_ROOT=$(fm_test_tmproot fm-backlog-projects-sync)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT

unset FM_HOME FM_DATA_OVERRIDE FM_PROJECT_OWNERS_FILE

make_world() {  # <name>; prints a directory holding homes mine and theirs and a board config in mine
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/mine/data/backlog" "$dir/theirs"
  cat > "$dir/mine/data/backlog/config.yml" <<'EOF'
project_name: "Firstmate"
statuses: ["Queued", "Waiting", "In Flight", "Done"]
projects:
  - stale-project
  - another-stale
default_status: "Queued"
task_prefix: "task"
EOF
  printf '%s\n' "$dir"
}

run_sync() {  # <dir> <owners-file>; sets OUT and RC
  RC=0
  OUT=$(FM_PROJECT_OWNERS_FILE="$2" FM_HOME="$1/mine" "$SYNC" 2>&1) || RC=$?
}

test_sync_lists_only_this_homes_projects_in_record_order_and_keeps_other_keys() {
  local dir expected
  dir=$(make_world own)
  ln -s "$dir/mine" "$dir/mine-link"
  printf '# owners\nown-tool %s\nshared-site %s\nmy site %s\n' "$dir/mine" "$dir/theirs" "$dir/mine-link" > "$dir/owners"
  run_sync "$dir" "$dir/owners"
  expect_code 0 "$RC" "sync failed: $OUT"
  assert_contains "$OUT" "synced: $dir/mine/data/backlog/config.yml projects from $dir/owners: own-tool, my site" \
    "sync did not report the derived list"
  expected=$(cat <<'EOF'
project_name: "Firstmate"
statuses: ["Queued", "Waiting", "In Flight", "Done"]
projects: ["own-tool", "my site"]
default_status: "Queued"
task_prefix: "task"
EOF
)
  assert_equals "$expected" "$(cat "$dir/mine/data/backlog/config.yml")" \
    "sync listed another home's project or changed a key other than projects"
  pass "sync sets projects to this home's projects in record order and keeps every other key"
}

test_second_sync_is_silent_and_leaves_the_file_unwritten() {
  local dir before
  dir=$(make_world idempotent)
  printf 'own-tool %s\n' "$dir/mine" > "$dir/owners"
  run_sync "$dir" "$dir/owners"
  expect_code 0 "$RC" "first sync failed: $OUT"
  before=$(ls -i "$dir/mine/data/backlog/config.yml")
  run_sync "$dir" "$dir/owners"
  expect_code 0 "$RC" "second sync failed: $OUT"
  assert_equals "" "$OUT" "a sync with nothing to change printed output"
  assert_equals "$before" "$(ls -i "$dir/mine/data/backlog/config.yml")" "a sync with nothing to change rewrote the file"
  pass "a sync with nothing to change is silent and does not rewrite the board config"
}

test_record_change_moves_a_project_off_the_board() {
  local dir
  dir=$(make_world moved)
  printf 'own-tool %s\nshared-site %s\n' "$dir/mine" "$dir/mine" > "$dir/owners"
  run_sync "$dir" "$dir/owners"
  printf 'own-tool %s\nshared-site %s\n' "$dir/mine" "$dir/theirs" > "$dir/owners"
  run_sync "$dir" "$dir/owners"
  expect_code 0 "$RC" "sync failed: $OUT"
  assert_contains "$(cat "$dir/mine/data/backlog/config.yml")" 'projects: ["own-tool"]' \
    "a project handed to another home stayed on this board"
  pass "a project the record hands to another home leaves this board on the next sync"
}

test_absent_record_leaves_the_board_unchanged_instead_of_emptying_it() {
  local dir before
  dir=$(make_world absent)
  before=$(cat "$dir/mine/data/backlog/config.yml")
  run_sync "$dir" "$dir/no-owners"
  expect_code 0 "$RC" "sync without a record failed: $OUT"
  assert_equals "" "$OUT" "sync without a record printed output"
  assert_equals "$before" "$(cat "$dir/mine/data/backlog/config.yml")" "sync without a record changed the board"
  pass "with no ownership record the board config stays unchanged"
}

test_malformed_record_refuses_and_leaves_the_board_unchanged() {
  local dir before
  dir=$(make_world malformed)
  before=$(cat "$dir/mine/data/backlog/config.yml")
  printf 'own-tool\n' > "$dir/owners"
  run_sync "$dir" "$dir/owners"
  expect_code 1 "$RC" "a malformed record was accepted"
  assert_contains "$OUT" "board projects not synced:" "the refusal did not say the board was not synced"
  assert_equals "$before" "$(cat "$dir/mine/data/backlog/config.yml")" "a malformed record changed the board"
  pass "a malformed ownership record exits 1 and leaves the board config unchanged"
}

test_absent_board_config_is_not_created() {
  local dir
  dir="$TMP_ROOT/no-board"
  mkdir -p "$dir/mine/data"
  printf 'own-tool %s\n' "$dir/mine" > "$dir/owners"
  run_sync "$dir" "$dir/owners"
  expect_code 0 "$RC" "sync without a board config failed: $OUT"
  [ ! -e "$dir/mine/data/backlog/config.yml" ] || fail "sync created a board config in a home without one"
  pass "a home with no Backlog.md board gets no board config"
}

test_sync_lists_only_this_homes_projects_in_record_order_and_keeps_other_keys
test_second_sync_is_silent_and_leaves_the_file_unwritten
test_record_change_moves_a_project_off_the_board
test_absent_record_leaves_the_board_unchanged_instead_of_emptying_it
test_malformed_record_refuses_and_leaves_the_board_unchanged
test_absent_board_config_is_not_created

echo '# all fm-backlog-projects-sync tests passed'
