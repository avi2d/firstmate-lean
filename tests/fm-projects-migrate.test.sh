#!/usr/bin/env bash
# Behavior tests for bin/fm-projects-migrate.sh. The migration cases use
# verbatim heads from the second and qutra-dev homes.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MIGRATE="$ROOT/bin/fm-projects-migrate.sh"
TMP_ROOT=$(fm_test_tmproot fm-projects-migrate)
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT")
trap fm_test_cleanup EXIT

unset FM_HOME FM_ROOT_OVERRIDE FM_TASK_ID FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE

test_real_heads_migrate_with_union_stripped() {
  local dir out status=0
  dir="$TMP_ROOT/real"
  mkdir -p "$dir/data"
  cat > "$dir/data/projects.md" <<'EOF'
## Projects
- dotfiles [direct-PR +yolo host=servsecond,winsecond,local]
- home-vpn [direct-PR +yolo host=winsecond,local]
- maracuya-videos [direct-PR +yolo]
EOF
  out=$("$MIGRATE" --home "$dir" 2>&1) || status=$?
  expect_code 0 "$status" "migration of real heads failed: $out"
  [ -f "$dir/data/projects.json" ] || fail "migration left no projects.json"
  [ ! -e "$dir/data/projects.md" ] || fail "migration left projects.md behind"
  python3 - "$dir/data/projects.json" <<'EOF' || fail "migrated registry failed its shape checks"
import json, sys
reg = json.load(open(sys.argv[1]))
assert set(reg) == {"dotfiles", "home-vpn", "maracuya-videos"}, set(reg)
assert "hosts" not in reg["dotfiles"], "union list was kept as a pin"
assert reg["home-vpn"]["hosts"] == ["winsecond", "local"], reg["home-vpn"]
assert "hosts" not in reg["maracuya-videos"], "a listless head gained a pin"
for name in reg:
    assert reg[name]["mode"] == "direct-PR", name
    assert reg[name]["yolo"] is True, name
    assert reg[name]["repo"] is None, name
EOF
  assert_contains "$out" "keeps a hosts pin: winsecond,local" "the pin note went missing"
  assert_contains "$out" "had host=servsecond,winsecond,local, the union" "the union note went missing"
  assert_contains "$out" "had no host= list; its placement now comes from config/host-order" "the listless note went missing"
  assert_contains "$out" "# proposed" "no host-order proposal was printed"
  assert_contains "$out" "servsecond rented" "the proposal missed a route"
  pass "real heads migrate with the union stripped and lesser lists pinned"
}

test_migrate_refuses_an_existing_registry() {
  local dir out status=0
  dir="$TMP_ROOT/exists"
  mkdir -p "$dir/data"
  printf -- "- solo [direct-PR]\n" > "$dir/data/projects.md"
  printf '{}\n' > "$dir/data/projects.json"
  out=$("$MIGRATE" --home "$dir" 2>&1) || status=$?
  expect_code 3 "$status" "migration overwrote an existing registry"
  assert_contains "$out" "already exists" "the refusal did not name the conflict"
  pass "migration refuses an existing registry"
}

fm_test_run test_real_heads_migrate_with_union_stripped test_migrate_refuses_an_existing_registry
