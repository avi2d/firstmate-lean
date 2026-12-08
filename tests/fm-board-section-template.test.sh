#!/usr/bin/env bash
# Behavior tests for bin/fm-board-section-template.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEMPLATE="$ROOT/bin/fm-board-section-template.sh"
PRESETS="$ROOT/bin/board-sections/presets.json"
TMP_ROOT=$(fm_test_tmproot fm-board-section-template)

preset_sections() {
  python3 -c 'import json,sys; print("\n".join("- %s (%s)" % (r[0], r[1]) for r in json.load(open(sys.argv[1]))[sys.argv[2]]))' "$PRESETS" "$1"
}

test_plan_template_carries_preset_sections() {
  local out sections expected
  out=$("$TEMPLATE" plan) || fail "template refused the plan type"
  sections=$(printf '%s\n' "$out" | grep '^- ') || fail "template listed no sections"
  expected=$(preset_sections plan)
  [ "$sections" = "$expected" ] || fail "template sections diverged from presets.json (got: $sections)"
  assert_contains "$out" 'data-captain-choice="yes"' "plan template omitted the choice rule"
  assert_contains "$out" 'python3 $FM_ROOT/bin/board-sections/check-sections.py' "template omitted the validation command"
  assert_not_contains "$out" "data-relationship" "plan has no conditional section, so the template must not declare one"
  pass "plan template carries the preset sections in order"
}

test_decision_template_declares_relationship_without_choice_rule() {
  local out
  out=$("$TEMPLATE" decision) || fail "template refused the decision type"
  assert_contains "$out" 'Declare data-relationship="yes" or "no"' "decision template omitted the relationship declaration"
  assert_contains "$out" "Include the mechanism section only when the answer is yes" "decision template omitted the conditional section"
  assert_not_contains "$out" "data-captain-choice" "decision already lists ask, so the template must not repeat the choice rule"
  pass "decision template declares the relationship and skips the choice rule"
}

test_unknown_type_is_refused_with_valid_names() {
  local out rc=0
  out=$("$TEMPLATE" bogus 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "template accepted an unknown report type"
  assert_contains "$out" "unknown report type" "refusal did not name the bad type"
  assert_contains "$out" "plan" "refusal did not name a valid type"
  assert_contains "$out" "status" "refusal did not name a valid type"
  pass "unknown report type is refused with the valid names"
}

test_plan_template_carries_preset_sections
test_decision_template_declares_relationship_without_choice_rule
test_unknown_type_is_refused_with_valid_names
