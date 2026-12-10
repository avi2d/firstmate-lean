#!/usr/bin/env bash
# fm-control relaunch lease wait and stale-generation refusal.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-control-relaunch-lease)

cleanup() {
  fm_test_cleanup
}
trap cleanup EXIT

make_case() {
  local name=$1 id=$2 dir
  dir=$(mktemp -d "$TMP_ROOT/$name.XXXXXX") || return 1
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config" "$dir/user-home"
  printf 'kind=ship\nharness=pi\nspawn_gen=s-%s-start\n' "$id" > "$dir/home/state/$id.meta"
  printf '%s\n' "$dir"
}

hold_lease_from_branch() {
  local dir=$1 id=$2
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf 'branch\t%s\t%s\n' "$$" "$(date +%s)" > "$dir/home/state/.lease-$id"
}

run_control() {
  local dir=$1; shift
  env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_SOCKET_PATH \
    -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    FM_HOME="$dir/home" HOME="$dir/user-home" FM_SUPERVISION_ACTOR=main \
    FM_CONTROL_LEASE_WAIT=15 FM_CONTROL_LEASE_POLL=0.05 \
    "$CONTROL" "$@" 2>&1
}

test_relaunch_waits_for_the_other_actors_lease_then_proceeds() {
  local dir out rc=0 bg
  dir=$(make_case wait-ok rl-wait-ok)
  hold_lease_from_branch "$dir" rl-wait-ok
  # A background removal stands in for the other actor releasing its lease.
  ( sleep 1; rm -f "$dir/home/state/.lease-rl-wait-ok" ) & bg=$!
  out=$(run_control "$dir" rl-wait-ok relaunch --note "x") || rc=$?
  wait "$bg" || true
  [ "$rc" != 6 ] || fail "a lease that cleared inside the bound still refused as held"$'\n'"$out"
  [ "$rc" != 7 ] || fail "an unchanged spawn generation refused as a duplicate relaunch"$'\n'"$out"
  assert_not_contains "$out" "is leased to the branch" "the cleared lease still reads as held"
  assert_not_contains "$out" "spawn generation changed" "an unchanged generation reads as stale"
  pass "relaunch waits out the other actor lease, then proceeds on an unchanged generation"
}

test_relaunch_refuses_when_the_spawn_generation_changed() {
  local dir out rc=0 bg
  dir=$(make_case stale-gen rl-stale-gen)
  hold_lease_from_branch "$dir" rl-stale-gen
  # A background rewrite stands in for the concurrent relaunch.
  ( sleep 1
    printf 'kind=ship\nharness=pi\nspawn_gen=s-rl-stale-gen-next\n' > "$dir/home/state/rl-stale-gen.meta"
    rm -f "$dir/home/state/.lease-rl-stale-gen" ) & bg=$!
  out=$(run_control "$dir" rl-stale-gen relaunch --note "x") || rc=$?
  wait "$bg" || true
  expect_code 7 "$rc" "a relaunch after the generation changed should refuse with the stale-generation exit"$'\n'"$out"
  assert_contains "$out" "already relaunched" "the refusal should name the duplicate"
  assert_contains "$out" "spawn generation changed from 's-rl-stale-gen-start' to 's-rl-stale-gen-next'" "the refusal should name both generations"
  assert_contains "$out" "refuses a duplicate relaunch" "the refusal should name what it did not do"
  assert_contains "$out" "branch outcomes" "the refusal should point at the outcome store"
  assert_grep "spawn_gen=s-rl-stale-gen-next" "$dir/home/state/rl-stale-gen.meta" "the refusal rewrote the concurrent relaunch"
  [ ! -e "$dir/home/state/rl-stale-gen.control-relaunch" ] || fail "a refused relaunch opened a transaction journal"
  pass "relaunch refuses with exit 7 when the spawn generation changed after the caller began"
}

test_relaunch_refuses_when_the_lease_outlasts_the_bound() {
  local dir out rc=0
  dir=$(make_case lease-held rl-lease-held)
  hold_lease_from_branch "$dir" rl-lease-held
  out=$(FM_HOME="$dir/home" HOME="$dir/user-home" FM_SUPERVISION_ACTOR=main \
    FM_CONTROL_LEASE_WAIT=1 FM_CONTROL_LEASE_POLL=0.05 \
    "$CONTROL" rl-lease-held relaunch --note "x" 2>&1) || rc=$?
  expect_code 6 "$rc" "a lease held past the bound should keep the lease-held refusal"$'\n'"$out"
  assert_contains "$out" "is leased to the branch" "the refusal should name the holding actor"
  pass "relaunch keeps the lease-held refusal once the bounded wait runs out"
}

test_relaunch_waits_for_the_other_actors_lease_then_proceeds
test_relaunch_refuses_when_the_spawn_generation_changed
test_relaunch_refuses_when_the_lease_outlasts_the_bound

echo "all fm-control relaunch lease tests passed"
