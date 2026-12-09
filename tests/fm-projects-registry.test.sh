#!/usr/bin/env bash
# Behavior tests for the data/projects.json registry: strict records,
# derived and pinned placement, pin audit, and legacy fallback.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MODE="$ROOT/bin/fm-project-mode.sh"
ORDER="$ROOT/bin/fm-host-order.sh"
TMP_ROOT=$(fm_test_tmproot fm-projects-registry)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT

unset FM_HOME FM_ROOT_OVERRIDE FM_TASK_ID FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

make_home() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/data" "$dir/config"
  printf -- "- servx - S (host: h; root: /r; home: /e; session: s; scope: W; added 2026-01-01)\n- winy - W (host: h; root: /r; home: /e; session: s; scope: W; added 2026-01-01)\n" > "$dir/data/remote-homes.md"
  printf "servx own\nwiny rented\nlocal own\n" > "$dir/config/host-order"
  printf "%s\n" "$dir"
}

write_reg() {
  printf "%s" "$2" > "$1/data/projects.json"
}

in_home() {
  local dir=$1
  shift
  FM_HOME="$dir" "$@"
}

GOOD_REG='{"full": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/full.git"}, "vpn": {"mode": "direct-PR", "yolo": true, "repo": "https://example.com/vpn.git", "hosts": ["winy", "local"]}, "owned": {"mode": "no-mistakes", "yolo": false, "repo": "https://example.com/owned.git", "own": true}, "ownpin": {"mode": "no-mistakes", "yolo": false, "repo": "https://example.com/ownpin.git", "own": true, "hosts": ["servx", "winy", "local"]}}'

test_derived_and_pinned_placement() {
  local dir out
  dir=$(make_home placement)
  write_reg "$dir" "$GOOD_REG"
  out=$(in_home "$dir" "$MODE" --placement full) || fail "derived placement failed"
  assert_equals "servx,winy,local" "$out" "a record without hosts rode the wrong order"
  out=$(in_home "$dir" "$MODE" --placement owned) || fail "own placement failed"
  assert_equals "servx,local" "$out" "an own record rode a rented route"
  out=$(in_home "$dir" "$MODE" --placement vpn) || fail "pinned placement failed"
  assert_equals "winy,local" "$out" "a hosts pin did not ride verbatim"
  out=$(in_home "$dir" "$MODE" --placement ownpin) || fail "own pinned placement failed"
  assert_equals "servx,local" "$out" "a pin on an own record kept its rented route"
  pass "placement derives the order, rides pins verbatim, and drops rented routes for own pins"
}

test_pin_audit_passes_clean_pins() {
  local dir out status=0
  dir=$(make_home audit-clean)
  write_reg "$dir" "$GOOD_REG"
  out=$(in_home "$dir" "$ORDER" audit 2>&1) || status=$?
  expect_code 0 "$status" "audit refused clean pins: $out"
  out=$(in_home "$dir" "$ORDER" check vpn 2>&1) || status=$?
  expect_code 0 "$status" "check refused a clean pin: $out"
  pass "audit and check pass pins inside the machine order"
}

test_registry_with_a_description_key_is_refused() {
  local dir out status=0
  dir=$(make_home described)
  write_reg "$dir" '{"described": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/d.git", "description": "extra"}}'
  out=$(in_home "$dir" "$MODE" described 2>&1) || status=$?
  expect_code 3 "$status" "a record with an unknown key passed"
  assert_contains "$out" "described" "the refusal did not name the project"
  pass "a registry with a description key is refused"
}

test_registry_with_an_unknown_mode_is_refused() {
  local dir out status=0
  dir=$(make_home modeless)
  write_reg "$dir" '{"modeless": {"mode": "careful", "yolo": false, "repo": "https://example.com/m.git"}}'
  out=$(in_home "$dir" "$MODE" modeless 2>&1) || status=$?
  expect_code 3 "$status" "a record with an unknown mode passed"
  assert_contains "$out" "modeless" "the refusal did not name the project"
  pass "a registry with an unknown mode is refused"
}

test_registry_with_a_string_yolo_is_refused() {
  local dir out status=0
  dir=$(make_home yolostring)
  write_reg "$dir" '{"yolostring": {"mode": "direct-PR", "yolo": "yes", "repo": "https://example.com/y.git"}}'
  out=$(in_home "$dir" "$MODE" yolostring 2>&1) || status=$?
  expect_code 3 "$status" "a record with a string yolo passed"
  assert_contains "$out" "yolostring" "the refusal did not name the project"
  pass "a registry with a string yolo is refused"
}

test_registry_with_an_empty_repo_is_refused() {
  local dir out status=0
  dir=$(make_home repoempty)
  write_reg "$dir" '{"repoempty": {"mode": "direct-PR", "yolo": false, "repo": ""}}'
  out=$(in_home "$dir" "$MODE" repoempty 2>&1) || status=$?
  expect_code 3 "$status" "a record with an empty repo passed"
  assert_contains "$out" "repoempty" "the refusal did not name the project"
  pass "a registry with an empty repo is refused"
}

test_registry_with_a_null_repo_off_local_only_is_refused() {
  local dir out status=0
  dir=$(make_home reponull)
  write_reg "$dir" '{"reponull": {"mode": "direct-PR", "yolo": false, "repo": null}}'
  out=$(in_home "$dir" "$MODE" reponull 2>&1) || status=$?
  expect_code 3 "$status" "a record with a null repo off local-only passed"
  assert_contains "$out" "reponull" "the refusal did not name the project"
  pass "a registry with a null repo off local-only is refused"
}

test_local_only_registry_with_a_repo_is_refused() {
  local dir out status=0
  dir=$(make_home localwithrepo)
  write_reg "$dir" '{"localwithrepo": {"mode": "local-only", "yolo": false, "repo": "https://example.com/l.git"}}'
  out=$(in_home "$dir" "$MODE" localwithrepo 2>&1) || status=$?
  expect_code 3 "$status" "a local-only record with a repo passed"
  assert_contains "$out" "localwithrepo" "the refusal did not name the project"
  pass "a local-only registry with a repo is refused"
}

test_registry_with_a_bad_forge_is_refused() {
  local dir out status=0
  dir=$(make_home forgegitlab)
  write_reg "$dir" '{"forgegitlab": {"mode": "no-mistakes", "yolo": false, "repo": "https://example.com/f.git", "forge": "gitlab"}}'
  out=$(in_home "$dir" "$MODE" forgegitlab 2>&1) || status=$?
  expect_code 3 "$status" "a record with a bad forge passed"
  assert_contains "$out" "forgegitlab" "the refusal did not name the project"
  pass "a registry with a bad forge is refused"
}

test_registry_with_a_bad_pr_is_refused() {
  local dir out status=0
  dir=$(make_home prwrong)
  write_reg "$dir" '{"prwrong": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/p.git", "pr": "manual"}}'
  out=$(in_home "$dir" "$MODE" prwrong 2>&1) || status=$?
  expect_code 3 "$status" "a record with a bad pr passed"
  assert_contains "$out" "prwrong" "the refusal did not name the project"
  pass "a registry with a bad pr is refused"
}

test_registry_with_an_empty_hosts_pin_is_refused() {
  local dir out status=0
  dir=$(make_home hostsempty)
  write_reg "$dir" '{"hostsempty": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": []}}'
  out=$(in_home "$dir" "$MODE" hostsempty 2>&1) || status=$?
  expect_code 3 "$status" "a record with an empty hosts pin passed"
  assert_contains "$out" "hostsempty" "the refusal did not name the project"
  pass "a registry with an empty hosts pin is refused"
}

test_registry_with_a_string_hosts_pin_is_refused() {
  local dir out status=0
  dir=$(make_home hostastring)
  write_reg "$dir" '{"hostastring": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": "winy"}}'
  out=$(in_home "$dir" "$MODE" hostastring 2>&1) || status=$?
  expect_code 3 "$status" "a record with a string hosts pin passed"
  assert_contains "$out" "hostastring" "the refusal did not name the project"
  pass "a registry with a string hosts pin is refused"
}

test_registry_with_a_spaced_hosts_pin_is_refused() {
  local dir out status=0
  dir=$(make_home hostspaced)
  write_reg "$dir" '{"hostspaced": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": ["win y"]}}'
  out=$(in_home "$dir" "$MODE" hostspaced 2>&1) || status=$?
  expect_code 3 "$status" "a record with a spaced hosts pin passed"
  assert_contains "$out" "hostspaced" "the refusal did not name the project"
  pass "a registry with a spaced hosts pin is refused"
}

test_registry_with_a_duplicate_hosts_pin_is_refused() {
  local dir out status=0
  dir=$(make_home hostsdup)
  write_reg "$dir" '{"hostsdup": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": ["winy", "winy"]}}'
  out=$(in_home "$dir" "$MODE" hostsdup 2>&1) || status=$?
  expect_code 3 "$status" "a record with a duplicate hosts pin passed"
  assert_contains "$out" "hostsdup" "the refusal did not name the project"
  pass "a registry with a duplicate hosts pin is refused"
}

test_placement_with_an_unknown_pinned_route_is_refused() {
  local dir out status=0
  dir=$(make_home pinunknown)
  write_reg "$dir" '{"pinunknown": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": ["nope", "local"]}}'
  out=$(in_home "$dir" "$MODE" --placement pinunknown 2>&1) || status=$?
  expect_code 3 "$status" "a pin with an unknown route placed"
  assert_contains "$out" "nope" "the refusal did not name the route"
  pass "placement with an unknown pinned route is refused"
}

test_audit_with_an_unknown_pinned_route_is_refused() {
  local dir out status=0
  dir=$(make_home auditunknown)
  write_reg "$dir" '{"auditunknown": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": ["nope", "local"]}}'
  out=$(in_home "$dir" "$ORDER" audit 2>&1) || status=$?
  expect_code 3 "$status" "audit passed a pin with an unknown route"
  assert_contains "$out" "nope" "the refusal did not name the route"
  pass "audit with an unknown pinned route is refused"
}

test_audit_with_a_rented_pin_on_an_own_project_is_refused() {
  local dir out status=0
  dir=$(make_home owndirty)
  write_reg "$dir" '{"owndirty": {"mode": "no-mistakes", "yolo": false, "repo": "https://example.com/h.git", "own": true, "hosts": ["winy", "local"]}}'
  out=$(in_home "$dir" "$ORDER" audit 2>&1) || status=$?
  expect_code 3 "$status" "audit passed an own pin with a rented route"
  assert_contains "$out" "owndirty" "the refusal did not name the project"
  assert_contains "$out" "winy" "the refusal did not name the rented route"
  pass "audit with a rented pin on an own project is refused"
}

test_placement_with_a_non_final_local_pin_is_refused() {
  local dir out status=0
  dir=$(make_home localfirst)
  write_reg "$dir" '{"localfirst": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": ["local", "winy"]}}'
  out=$(in_home "$dir" "$MODE" --placement localfirst 2>&1) || status=$?
  expect_code 3 "$status" "a pin with a non-final local placed"
  assert_contains "$out" "local" "the refusal did not name the route"
  pass "placement with a non-final local pin is refused"
}

test_placement_with_a_local_only_pin_places_nowhere() {
  local dir out
  dir=$(make_home localpin)
  write_reg "$dir" '{"localpin": {"mode": "direct-PR", "yolo": false, "repo": "https://example.com/h.git", "hosts": ["local"]}}'
  out=$(in_home "$dir" "$MODE" --placement localpin) || fail "a local-only pin failed"
  assert_equals "" "$out" "a local-only pin placed somewhere"
  pass "placement with a local-only pin places nowhere"
}

test_legacy_registry_reads_without_json() {
  local dir out
  dir=$(make_home legacy)
  rm "$dir/data/projects.json"
  printf -- "- legacy [direct-PR host=servx,local] - an old head (added 2026-01-01)\n" > "$dir/data/projects.md"
  out=$(in_home "$dir" "$MODE" legacy) || fail "posture on a legacy registry failed"
  assert_equals "direct-PR off" "$out" "posture on a legacy registry changed"
  out=$(in_home "$dir" "$MODE" --placement legacy) || fail "placement on a legacy registry failed"
  assert_equals "servx,local" "$out" "placement on a legacy registry changed"
  pass "a legacy registry reads without json"
}

fm_test_run test_derived_and_pinned_placement test_pin_audit_passes_clean_pins test_registry_with_a_description_key_is_refused test_registry_with_an_unknown_mode_is_refused test_registry_with_a_string_yolo_is_refused test_registry_with_an_empty_repo_is_refused test_registry_with_a_null_repo_off_local_only_is_refused test_local_only_registry_with_a_repo_is_refused test_registry_with_a_bad_forge_is_refused test_registry_with_a_bad_pr_is_refused test_registry_with_an_empty_hosts_pin_is_refused test_registry_with_a_string_hosts_pin_is_refused test_registry_with_a_spaced_hosts_pin_is_refused test_registry_with_a_duplicate_hosts_pin_is_refused test_placement_with_an_unknown_pinned_route_is_refused test_audit_with_an_unknown_pinned_route_is_refused test_audit_with_a_rented_pin_on_an_own_project_is_refused test_placement_with_a_non_final_local_pin_is_refused test_placement_with_a_local_only_pin_places_nowhere test_legacy_registry_reads_without_json
