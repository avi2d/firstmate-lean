#!/usr/bin/env bash
# Ordered host= fallback across fake execution-home routes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-ordered-host-fallback)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects"
for proj in ordered unreach allfull solo narrow withlocal launchdefer badroute; do
  mkdir -p "$HOME_DIR/projects/$proj"
  git -C "$HOME_DIR/projects/$proj" init -q
  git -C "$HOME_DIR/projects/$proj" config user.email "test@example.com"
  git -C "$HOME_DIR/projects/$proj" config user.name "test"
  git -C "$HOME_DIR/projects/$proj" commit -q --allow-empty -m init
 done
cat > "$HOME_DIR/data/projects.md" <<'EOF'
- ordered [direct-PR host=route-one,route-two] - falls through entries in order (added 2026-01-01)
- unreach [direct-PR host=route-gone,route-two] - skips an unreachable entry (added 2026-01-01)
- allfull [direct-PR host=route-one,route-two] - every entry defers (added 2026-01-01)
- solo [direct-PR host=route-one] - a single entry keeps the old behavior (added 2026-01-01)
- narrow [direct-PR host=route-two] - an omitted route never takes the task (added 2026-01-01)
- withlocal [direct-PR host=route-one,local] - the local machine is the last resort (added 2026-01-01)
- launchdefer [direct-PR host=route-one,route-two] - a launch deferral falls through (added 2026-01-01)
- badroute [direct-PR host=route-bad,route-two] - a non-transient refusal stops with its own error (added 2026-01-01)
- justlocal [direct-PR host=local] - a bare local places nothing remotely (added 2026-01-01)
- dup [direct-PR host=route-one,route-one] - a duplicate route (added 2026-01-01)
- localfirst [direct-PR host=local,route-one] - local anywhere but last (added 2026-01-01)
- trailing [direct-PR host=route-one,] - an empty entry (added 2026-01-01)
EOF
cat > "$HOME_DIR/data/remote-homes.md" <<EOF
- route-one - first execution home (host: host-one; root: $TMP_ROOT/code-one; home: $TMP_ROOT/exec-one; session: fm-lab-test; scope: workers; projects: ordered; added 2026-01-01)
- route-two - second execution home (host: host-two; root: $TMP_ROOT/code-two; home: $TMP_ROOT/exec-two; session: fm-lab-test; scope: workers; projects: ordered; added 2026-01-01)
- route-gone - unreachable execution home (host: host-gone; root: $TMP_ROOT/code-gone; home: $TMP_ROOT/exec-gone; session: fm-lab-test; scope: workers; projects: ordered; added 2026-01-01)
- route-bad - refusing execution home (host: host-bad; root: $TMP_ROOT/code-bad; home: $TMP_ROOT/exec-bad; session: fm-lab-test; scope: workers; projects: ordered; added 2026-01-01)
EOF

run_placement() {
  FM_DATA_OVERRIDE="$HOME_DIR/data" "$ROOT/bin/fm-project-mode.sh" --placement "$1" 2>/dev/null
}
[ "$(run_placement ordered)" = route-one,route-two ] || fail "an ordered host= list did not resolve in order: $(run_placement ordered)"
[ "$(run_placement withlocal)" = route-one,local ] || fail "a trailing local did not resolve: $(run_placement withlocal)"
[ "$(run_placement solo)" = route-one ] || fail "a single host= entry changed: $(run_placement solo)"
[ "$(run_placement justlocal)" = "" ] || fail "a bare local placed itself remotely: $(run_placement justlocal)"
[ "$(run_placement missing-project)" = "" ] || fail "a missing project placed itself"
pass "--placement reads an ordered host= list, keeps a single entry, and maps a bare local to no placement"

for bad in dup localfirst trailing; do
  bad_out=$(FM_DATA_OVERRIDE="$HOME_DIR/data" "$ROOT/bin/fm-project-mode.sh" --placement "$bad" 2>/dev/null)
  bad_rc=$?
  [ "$bad_rc" -eq 3 ] || fail "a malformed host= list $bad did not refuse (rc $bad_rc, got '$bad_out')"
  [ -z "$bad_out" ] || fail "a refused host= list $bad still handed the caller a route: '$bad_out'"
 done
pass "--placement refuses a duplicate route, a non-final local, and an empty entry with nothing on stdout"

FAKE_ROOT="$TMP_ROOT/code"
mkdir -p "$FAKE_ROOT"
cp -R "$ROOT/bin" "$FAKE_ROOT/bin"
cat > "$FAKE_ROOT/bin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = --stdin ]; then route=$2; else route=$1; fi
case ",${FM_TEST_UNREACHABLE_ROUTES:-}," in
  *",$route,"*) printf 'ssh: connect to host %s: No route to host\n' "$route" >&2; exit 255 ;;
esac
case "$*" in
  *' capabilities') printf 'fm-remote-worker-control.v2\n' ;;
  *' ensure-project '*)
    cat >/dev/null
    printf 'ensure route=%s\n' "$route" >> "${FM_HOME:?}/contact.log"
    printf 'project=alpha clone=present\n' ;;
  *' admit '*)
    printf 'admit route=%s\n' "$route" >> "${FM_HOME:?}/contact.log"
    case "$route" in
      route-bad)
        printf '%s\n' '--claude-account main needs a login declared for it in config/claude-accounts' >&2
        exit 1 ;;
    esac
    case ",${FM_TEST_DEFER_ROUTES:-}," in
      *",$route,"*) printf 'defer: host already holds 6 worker(s) at its declared limit 6\n'; exit 75 ;;
    esac
    printf 'admit project=alpha holders=0 load=1.0 load_limit=16 heavy_free=6 heavy_limit=100\n' ;;
  *' launch '*)
    cat >/dev/null
    printf 'launch route=%s\n' "$route" >> "${FM_HOME:?}/contact.log"
    case ",${FM_TEST_LAUNCH_DEFER_ROUTES:-}," in
      *",$route,"*) printf 'defer: host already holds 6 worker(s) at its declared limit 6\n'; printf 'launch=rolled-back\n'; exit 75 ;;
    esac
    printf 'schema=fm-remote-worker-control.v1\nbackend=herdr\ntarget=fm-lab-test:w1:pane1\nherdr_session=fm-lab-test\nkind=scout\nharness=pi\nworktree=/remote/worktree\nproject=/remote/home/projects/alpha\n' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FAKE_ROOT/bin/fm-on.sh"

new_scout() {
  tasks-axi add "$1" "Research $2" --kind scout --priority 2 --file "$HOME_DIR/data/backlog.md" >/dev/null
  mkdir -p "$HOME_DIR/data/$1"
  printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Firstmate spec\nReport evidence.\n' > "$HOME_DIR/data/$1/brief.md"
}
run_spawn() {
  FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" "$1" "$HOME_DIR/projects/$2" --scout --harness pi 2>&1
}

new_scout first-full ordered
: > "$HOME_DIR/contact.log"
out=$(FM_TEST_DEFER_ROUTES=route-one run_spawn first-full ordered) || fail "a deferred first entry refused the task: $out"
assert_grep 'remote_route=route-two' "$HOME_DIR/state/first-full.meta" "a deferred first entry did not hand the task to the second"
assert_grep 'remote_host=host-two' "$HOME_DIR/state/first-full.meta" "the recorded host did not follow the route that took the task"
printf '%s\n' "$out" | grep -F 'remote=host-two' >/dev/null || fail "the spawn line did not name the route that took the task: $out"
grep -F 'admit route=route-one' "$HOME_DIR/contact.log" >/dev/null || fail "the first entry was never tried"
grep -F 'admit route=route-two' "$HOME_DIR/contact.log" >/dev/null || fail "the second entry was never tried after the deferral"
pass "a full first entry hands the task to the second entry and records the route that took it"

new_scout first-unreach unreach
: > "$HOME_DIR/contact.log"
out=$(FM_TEST_UNREACHABLE_ROUTES=route-gone run_spawn first-unreach unreach) || fail "an unreachable first entry refused the task: $out"
assert_grep 'remote_route=route-two' "$HOME_DIR/state/first-unreach.meta" "an unreachable first entry did not hand the task to the second"
pass "an unreachable first entry hands the task to the second entry"

new_scout launch-defer launchdefer
: > "$HOME_DIR/contact.log"
out=$(FM_TEST_LAUNCH_DEFER_ROUTES=route-one run_spawn launch-defer launchdefer) || fail "a launch deferral refused the task: $out"
assert_grep 'remote_route=route-two' "$HOME_DIR/state/launch-defer.meta" "a launch deferral did not hand the task to the second"
grep -F 'launch route=route-one' "$HOME_DIR/contact.log" >/dev/null || fail "the first entry never attempted its launch"
pass "a launch deferral with a rolled-back receipt hands the task to the second entry"

new_scout every-full allfull
: > "$HOME_DIR/contact.log"
rc=0
out=$(FM_TEST_DEFER_ROUTES='route-one,route-two' run_spawn every-full allfull) || rc=$?
[ "$rc" -eq 75 ] || fail "every entry full did not defer with exit 75 (rc=$rc): $out"
[ ! -e "$HOME_DIR/state/every-full.meta" ] && [ ! -L "$HOME_DIR/state/every-full.meta" ] || fail "every entry full published a task record"
FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F 'every-full' >/dev/null || fail "every entry full moved its item out of Queued"
printf '%s\n' "$out" | grep -F 'every route in host=route-one,route-two' >/dev/null || fail "every entry full did not name the tried list: $out"
pass "every entry full exits 75, publishes nothing, and keeps the item queued"

new_scout one-full solo
rc=0
out=$(FM_TEST_DEFER_ROUTES=route-one run_spawn one-full solo) || rc=$?
[ "$rc" -eq 75 ] || fail "a full single entry did not defer with exit 75 (rc=$rc): $out"
assert_contains "$out" "remote launch deferred for task one-full; its backlog item stays queued" "a single entry lost its established deferral wording"
[ ! -e "$HOME_DIR/state/one-full.meta" ] || fail "a full single entry published a task record"
pass "a single host= entry keeps its established deferral word for word"

new_scout omitted narrow
: > "$HOME_DIR/contact.log"
out=$(run_spawn omitted narrow) || fail "a narrowed list refused the task: $out"
assert_grep 'remote_route=route-two' "$HOME_DIR/state/omitted.meta" "a narrowed list did not use its entry"
grep -F 'route=route-one' "$HOME_DIR/contact.log" >/dev/null && fail "an omitted route was contacted"
pass "a route left out of the list is never contacted"

new_scout local-last withlocal
: > "$HOME_DIR/contact.log"
rc=0
out=$(FM_TEST_DEFER_ROUTES=route-one FM_MAC_LOAD_MOCK_5MIN=999 run_spawn local-last withlocal) || rc=$?
[ "$rc" -eq 75 ] || fail "a full entry before a trailing local did not reach the local deferral (rc=$rc): $out"
[ ! -e "$HOME_DIR/state/local-last.meta" ] && [ ! -L "$HOME_DIR/state/local-last.meta" ] || fail "a trailing local published a task record on a deferral"
grep -F 'admit route=route-one' "$HOME_DIR/contact.log" >/dev/null || fail "the trailing local skipped its entry"
printf '%s\n' "$out" | grep -F 'five-minute load average' >/dev/null || fail "the trailing local did not reach the local machine: $out"
pass "a trailing local is the last resort after its entries defer"

new_scout bad-first badroute
: > "$HOME_DIR/contact.log"
ORD_TMP="$TMP_ROOT/ordered-stderr-check"
mkdir -p "$ORD_TMP"
OLD_TMPDIR="${TMPDIR:-}"
export TMPDIR="$ORD_TMP"
rc=0
out=$(run_spawn bad-first badroute) || rc=$?
if [ -z "$OLD_TMPDIR" ]; then unset TMPDIR; else export TMPDIR="$OLD_TMPDIR"; fi
[ "$rc" -ne 0 ] || fail "a non-transient first-entry refusal exited zero: $out"
assert_contains "$out" "--claude-account main needs a login declared for it in config/claude-accounts" "a non-transient refusal hid the route's own error"
grep -F 'route=route-two' "$HOME_DIR/contact.log" >/dev/null && fail "a non-transient refusal fell through to the second entry"
leftover=$(find "$ORD_TMP" -maxdepth 1 -name 'fm-spawn-ordered-stderr.*' -print)
[ -z "$leftover" ] || fail "a non-transient refusal left its capture behind: $leftover"
[ ! -e "$HOME_DIR/state/bad-first.meta" ] && [ ! -L "$HOME_DIR/state/bad-first.meta" ] || fail "a non-transient refusal published a task record"
pass "ordered_nontransient_not_silent_exit_1: a non-transient refusal prints its captured error, exits non-zero, and leaves no capture file"

echo "# fm-spawn-ordered-host-fallback.test.sh: all assertions passed"
