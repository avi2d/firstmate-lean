#!/usr/bin/env bash
# Behavior tests for bin/fm-learnings-check.sh through its command line.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-learnings-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-learnings-check)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT

ADDRESS=10.20.30.40
ITEM_ID=0f8fad5b-d9cb-469f-a165-70867728950e
TOKEN_PATH=/home/me/.config/firstmate/github-token
TOKEN="gh""p_$(printf 'A%.0s' $(seq 36))"

run_check() {  # <file>; sets OUT and RC
  RC=0
  OUT=$("$CHECK" --learnings "$1" 2>&1) || RC=$?
}

write_learnings() {  # <name> <lines...>; prints the file path
  local file="$TMP_ROOT/$1.md"
  shift
  printf '%s\n' "$@" > "$file"
  printf '%s\n' "$file"
}

test_clean_file_passes_silently_instead_of_flagging_versions_and_tool_names() {
  local file
  file=$(write_learnings clean \
    '<!-- memory tiers: see the stow skill -->' \
    '# Learnings' \
    '' \
    '- Treehouse pool slots share one repo, so workers create their task branch before editing. <!--a:2026-08-03-->' \
    '- Files are utf-8, hashes are sha-256, dates are iso-8601, and builds target x86-64. <!--a:2026-08-03-->' \
    '- The claude-opus-5-5 model and release v1.46.0.2 behave alike here. <!--a:2026-08-03-->' \
    '- orc-12 waits on the vendor API until it ships. <!--p:2026-08-03-->' \
    '- tasks-axi has a bug that drops notes; firstmate-40 fixes it. <!--p:2026-08-03-->' \
    '- bin/fm-gh-token-check.sh owns the token check. <!--a:2026-08-03-->' \
    '- Keep the deploy key in the secret store under its service name. <!--P-->')
  run_check "$file"
  expect_code 0 "$RC" "a clean learnings file was refused: $OUT"
  assert_equals "" "$OUT" "a clean learnings file printed output"
  pass "a clean learnings file passes silently"
}

test_absent_file_passes_and_a_symlink_is_unreadable_rather_than_followed() {
  run_check "$TMP_ROOT/absent.md"
  expect_code 0 "$RC" "an absent learnings file was refused: $OUT"
  ln -s "$(write_learnings target '- fine <!--a:2026-08-03-->')" "$TMP_ROOT/link.md"
  run_check "$TMP_ROOT/link.md"
  expect_code 2 "$RC" "a symlinked learnings file was followed"
  pass "an absent learnings file passes and a symlinked one exits 2"
}

test_ipv4_address_is_refused_without_printing_it() {
  local file
  file=$(write_learnings ipv4 '# Learnings' "- The build box at $ADDRESS runs the daemon. <!--a:2026-08-03-->")
  run_check "$file"
  expect_code 1 "$RC" "an IPv4 address was accepted"
  assert_contains "$OUT" "refused: data/learnings.md line 2: holds an IPv4 address" "the refusal did not name the line and kind"
  assert_not_contains "$OUT" "$ADDRESS" "the refusal printed the address"
  pass "an IPv4 address is refused by line and kind without printing it"
}

test_secret_identifiers_are_refused_without_printing_them() {
  local file
  file=$(write_learnings secrets \
    "- Bitwarden item $ITEM_ID holds the deploy key. <!--a:2026-08-03-->" \
    "- The gh token lives at $TOKEN_PATH for this host. <!--a:2026-08-03-->" \
    "- The fallback token is $TOKEN until rotation. <!--a:2026-08-03-->")
  run_check "$file"
  expect_code 1 "$RC" "a secret identifier was accepted"
  assert_contains "$OUT" "line 1: holds a secret identifier (a Bitwarden-style item id)" "the item id was not refused"
  assert_contains "$OUT" "line 2: holds a secret identifier (a token or credential file path)" "the token path was not refused"
  assert_contains "$OUT" "line 3: holds a secret identifier (a token)" "the token was not refused"
  assert_not_contains "$OUT" "$ITEM_ID" "the refusal printed the item id"
  assert_not_contains "$OUT" "github-token" "the refusal printed the token path"
  assert_not_contains "$OUT" "$TOKEN" "the refusal printed the token"
  pass "Bitwarden item ids, token paths, and tokens are refused by line and kind without printing them"
}

test_task_id_without_perishable_marker_is_refused_while_aging_marker_is_not_enough() {
  local file
  file=$(write_learnings task \
    '- orc-12 needs a rebase before merge. <!--a:2026-08-03-->' \
    '- firstmate-31 found the drift' \
    '  in the board config.')
  run_check "$file"
  expect_code 1 "$RC" "a task id without a perishable marker was accepted"
  assert_contains "$OUT" "line 1: names task orc-12 without a perishable" "an aging entry naming a task was not refused"
  assert_contains "$OUT" "line 2: names task firstmate-31 without a perishable" "an unmarked entry naming a task was not refused"
  pass "an entry naming a task id is refused unless it carries a perishable marker"
}

test_tool_bug_note_needs_perishable_marker_and_fixing_task_id() {
  local file
  file=$(write_learnings bug \
    '- tasks-axi has a bug that drops notes. <!--p:2026-08-03-->' \
    '- herdr has a bug that loses panes; herdr-7 fixes it. <!--a:2026-08-03-->' \
    '- gh-axi has a bug that drops labels; firstmate-40 fixes it. <!--p:2026-08-03-->')
  run_check "$file"
  expect_code 1 "$RC" "a tool-bug note without its fixing task was accepted"
  assert_contains "$OUT" "line 1: notes a tool bug" "a perishable bug note with no task id was accepted"
  assert_contains "$OUT" "line 2: notes a tool bug" "an aging bug note naming its task was accepted"
  assert_not_contains "$OUT" "line 3:" "a perishable bug note naming its fixing task was refused"
  pass "a tool-bug note passes only when perishable and naming the fixing task id"
}

test_duplicate_entry_is_refused_even_with_different_marker_and_case() {
  local file
  file=$(write_learnings duplicate \
    '- Treehouse pool slots share one repo. <!--a:2026-08-03-->' \
    '- Pi re-arms the watcher by itself. <!--a:2026-08-03-->' \
    '- treehouse pool slots   share one repo <!--a:2026-09-01-->')
  run_check "$file"
  expect_code 1 "$RC" "a duplicate entry was accepted"
  assert_contains "$OUT" "line 3: duplicates the entry at line 1" "the duplicate did not name the first entry"
  assert_not_contains "$OUT" "line 2:" "a unique entry was refused"
  pass "a duplicate entry is refused with the line of the first copy"
}

test_clean_file_passes_silently_instead_of_flagging_versions_and_tool_names
test_absent_file_passes_and_a_symlink_is_unreadable_rather_than_followed
test_ipv4_address_is_refused_without_printing_it
test_secret_identifiers_are_refused_without_printing_them
test_task_id_without_perishable_marker_is_refused_while_aging_marker_is_not_enough
test_tool_bug_note_needs_perishable_marker_and_fixing_task_id
test_duplicate_entry_is_refused_even_with_different_marker_and_case

echo '# all fm-learnings-check tests passed'
