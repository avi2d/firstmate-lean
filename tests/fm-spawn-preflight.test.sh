#!/usr/bin/env bash
set -u
# Spawn preflight: explicit flags fill the dispatch gaps, a missing backlog
# priority defaults, and what still cannot proceed refuses once.
#
# Oracle: the 2026-12-09 qutra-dev incident, where spawning checks 115, 117 and
# 119 stopped three times in a row (no explicit model, no dispatch-choice
# record, no backlog priority), plus docs/configuration.md "Spawn
# requirements", which owns the auto-record contract these tests pin.
#
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-preflight)

make_preflight_pi_probe() {
  cat > "$1/pi" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --help ]; then
  printf '%s\n' "Pi ${FM_FAKE_PI_VERSION:-0.84.0}" 'Options: --help --tui-mode <mode> --approve'
fi
exit 0
SH
  chmod +x "$1/pi"
}

make_preflight_case() {
  local name=$1 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  make_preflight_pi_probe "$fakebin"
  cat > "$fakebin/subquo" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fakebin/subquo"
  fm_test_spawn_home "$home" pi
  printf '%s\n' '{"rules":[{"when":"test work","use":[{"harness":"pi","model":"openai/gpt-5"},{"harness":"pi","model":"openrouter/anthropic/claude-sonnet-4.6"}]}]}' > "$home/config/crew-dispatch.json"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  printf '%s\n' "$home|$proj|$wt|$fakebin"
}

read_preflight_record() {
  IFS='|' read -r HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

run_preflight_scout_spawn() {
  local home=$1 wt=$2 fakebin=$3
  shift 3
  FM_FAKE_PI_VERSION="${FM_FAKE_PI_VERSION:-0.84.0}" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$@" --scout
}

write_ambiguous_resolution() {
  printf '{"task":"%s","status":"ambiguous","profile":null}\n' "$2" > "$1/data/$2/dispatch-resolution.json"
}

test_explicit_profile_without_records_is_not_refused() {
  local rec id out status
  id=preflight-missing-z1
  rec=$(make_preflight_case preflight-missing "$id")
  read_preflight_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --harness pi --model openai/gpt-5)
  status=$?
  expect_code 0 "$status" "an explicit profile with no dispatch records should launch: $out"
  assert_contains "$out" "spawned $id" "a covered launch should report success"
  assert_contains "$out" "recorded the explicit launch profile" "the launch should note the records it wrote"
  assert_grep '"status": "clear"' "$HOME_DIR/data/$id/dispatch-resolution.json" "the spawn did not record a clear dispatch resolution"
  assert_absent "$HOME_DIR/data/$id/dispatch-selection.md" "a clear resolution needs no selection record"
  assert_grep 'dispatch_proof=resolve:clear' "$HOME_DIR/state/$id.meta" "task metadata omitted the clear resolution proof"
  pass "an explicit profile with no dispatch records launches and records them"
}

test_explicit_profile_without_proof_records_a_selection_and_launches() {
  local rec id out status
  id=preflight-ambiguous-z2
  rec=$(make_preflight_case preflight-ambiguous "$id")
  read_preflight_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  write_ambiguous_resolution "$HOME_DIR" "$id"
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --harness pi --model openai/gpt-5)
  status=$?
  expect_code 0 "$status" "an explicit profile with an ambiguous resolution should launch: $out"
  assert_contains "$out" "spawned $id" "a covered launch should report success"
  assert_grep '^chosen: --harness pi --model openai/gpt-5$' "$HOME_DIR/data/$id/dispatch-selection.md" "the spawn did not record the explicit profile as its proof"
  assert_grep 'dispatch_proof=record:selection' "$HOME_DIR/state/$id.meta" "task metadata omitted the selection proof"
  pass "an explicit profile with an ambiguous resolution records its proof and launches"
}

test_explicit_override_without_proof_records_and_launches() {
  local rec id out status
  id=preflight-override-z3
  rec=$(make_preflight_case preflight-override "$id")
  read_preflight_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  write_ambiguous_resolution "$HOME_DIR" "$id"
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --harness pi --model openai/gpt-5 --dispatch-override 'captain chose gpt-5')
  status=$?
  expect_code 0 "$status" "an explicit override with no proof should launch: $out"
  assert_contains "$out" "spawned $id" "a covered launch should report success"
  assert_grep '^override: captain chose gpt-5$' "$HOME_DIR/data/$id/dispatch-selection.md" "the spawn did not record the override reason"
  assert_grep 'dispatch_proof=record:override' "$HOME_DIR/state/$id.meta" "task metadata omitted the override proof"
  pass "an explicit override with no proof records it and launches"
}

test_bare_spawn_refuses_once_listing_every_missing_item() {
  local rec id out status
  id=preflight-bare-z4
  rec=$(make_preflight_case preflight-bare "$id")
  read_preflight_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "a bare spawn with no records should refuse: $out"
  assert_contains "$out" "error: spawn refused for task $id: " "the refusal did not list every missing item in one error"
  assert_contains "$out" "pass an explicit harness resolved from the dispatch rules" "the refusal did not name the missing harness"
  assert_contains "$out" "has no recorded dispatch resolution" "the refusal did not name the missing resolution"
  assert_contains "$out" "holds no dispatch proof" "the refusal did not name the missing proof"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn wrote task metadata"
  pass "a bare spawn refuses once listing every missing item"
}

test_mistyped_handwritten_proof_is_still_refused() {
  local rec id out status before
  id=preflight-mistyped-z5
  rec=$(make_preflight_case preflight-mistyped "$id")
  read_preflight_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  write_ambiguous_resolution "$HOME_DIR" "$id"
  cat > "$HOME_DIR/data/$id/dispatch-selection.md" <<'EOF'
dispatch-selection:
rule: rule_1
candidate: pi:openai/gpt-5 provider=openai remaining=10% -> eligible
chosen: --harness pi --model openai/gpt-5
EOF
  before=$(md5sum < "$HOME_DIR/data/$id/dispatch-selection.md")
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --harness pi --model openai/gpt-5)
  status=$?
  expect_code 1 "$status" "a mistyped handwritten proof should refuse: $out"
  assert_contains "$out" 'missing a candidate' "the refusal did not name the specific proof defect"
  assert_equals "$before" "$(md5sum < "$HOME_DIR/data/$id/dispatch-selection.md")" "a refused spawn rewrote the handwritten proof"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn wrote task metadata"
  pass "a mistyped handwritten proof is still refused and kept"
}

test_pair_list_records_the_same_profile_for_every_task() {
  local rec id1 id2 out status first second
  id1=preflight-pair-a-z6
  id2=preflight-pair-b-z6
  rec=$(make_preflight_case preflight-pair "$id1" "$id2")
  read_preflight_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id1"
  fm_test_spawn_brief "$HOME_DIR" "$id2"
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness pi --model openai/gpt-5)
  status=$?
  expect_code 0 "$status" "a pair list with shared explicit flags should launch every task: $out"
  assert_contains "$out" "spawned $id1" "the pair list did not launch the first task"
  assert_contains "$out" "spawned $id2" "the pair list did not launch the second task"
  first=$(jq -c '.profile' "$HOME_DIR/data/$id1/dispatch-resolution.json")
  second=$(jq -c '.profile' "$HOME_DIR/data/$id2/dispatch-resolution.json")
  assert_equals "$first" "$second" "the pair list recorded different profiles per task"
  pass "a pair list records the same profile for every task"
}

test_missing_backlog_priority_is_defaulted_not_refused() {
  local rec id pinned out status
  command -v tasks-axi >/dev/null 2>&1 || { pass "missing backlog priority defaults to p2 (tasks-axi not installed)"; return 0; }
  id=preflight-noprio-z7
  pinned=preflight-noprio-pinned-z7
  rec=$(make_preflight_case preflight-noprio "$id" "$pinned")
  read_preflight_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  fm_test_spawn_brief "$HOME_DIR" "$pinned"
  tasks-axi add "$id" "Work $id" --kind scout --file "$HOME_DIR/data/backlog.md" >/dev/null || fail "could not queue $id"
  tasks-axi add "$pinned" "Work $pinned" --kind scout --priority 1 --file "$HOME_DIR/data/backlog.md" >/dev/null || fail "could not queue $pinned"
  write_ambiguous_resolution "$HOME_DIR" "$id"
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --harness pi --model openai/gpt-5)
  status=$?
  expect_code 0 "$status" "an item with no priority should launch on the home default: $out"
  assert_contains "$out" "had no backlog priority; set to p2" "the spawn did not note the defaulted priority"
  assert_contains "$(tasks-axi show "$id" --file "$HOME_DIR/data/backlog.md")" "priority: 2" "the spawn did not default the priority to p2"
  out=$(run_preflight_scout_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$pinned" "$PROJ_DIR" --harness pi --model openai/gpt-5)
  status=$?
  expect_code 0 "$status" "an item with an explicit priority should launch: $out"
  assert_not_contains "$out" "had no backlog priority" "the spawn rewrote an explicit priority"
  assert_contains "$(tasks-axi show "$pinned" --file "$HOME_DIR/data/backlog.md")" "priority: 1" "the spawn changed an explicit priority"
  pass "a missing backlog priority defaults to p2 and an explicit one is kept"
}

fm_test_run \
  test_explicit_profile_without_records_is_not_refused \
  test_explicit_profile_without_proof_records_a_selection_and_launches \
  test_explicit_override_without_proof_records_and_launches \
  test_bare_spawn_refuses_once_listing_every_missing_item \
  test_mistyped_handwritten_proof_is_still_refused \
  test_pair_list_records_the_same_profile_for_every_task \
  test_missing_backlog_priority_is_defaulted_not_refused
