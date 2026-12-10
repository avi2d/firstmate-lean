#!/usr/bin/env bash
# A leftover config/merge-denied-owners must not refuse a merge.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-merge-denied-removed)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/config" "$HOME_DIR/state"
printf '%s\n' testdeniedorg > "$HOME_DIR/config/merge-denied-owners"

test_leftover_denied_owner_list_does_not_refuse_a_merge() {
  local out rc=0
  [ -e "$ROOT/bin/fm-merge-denied-owners-lib.sh" ] && fail 'the owner-list reader still exists'
  [ -e "$ROOT/bin/fm-merge-pretool-check.sh" ] && fail 'the merge pretool check still exists'
  out=$(FM_HOME="$HOME_DIR" FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    bash "$ROOT/bin/fm-pr-merge.sh" task-x1 https://github.com/TestDeniedOrg/fixture/pull/7 2>&1) || rc=$?
  expect_code 1 "$rc" "leftover owner list changed the refusal: $out"
  assert_not_contains "$out" 'is denied' 'a leftover owner list must not refuse the merge for that reason'
  assert_contains "$out" 'task metadata is unavailable' 'the merge must fall through to the remaining checks'
  pass 'a leftover merge-denied-owners file does not refuse a merge for a listed owner'
}

test_leftover_denied_owner_list_does_not_refuse_a_merge
