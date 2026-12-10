#!/usr/bin/env bash
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-remote-worker)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/projects"
# This fixture launches more live workers than the default cap of 8; the cap has its own test.
printf '100\n' > "$HOME_DIR/config/worker-limit"
printf '%s\n' '- alpha [direct-PR host=exec-one] - project' > "$HOME_DIR/data/projects.md"
mkdir -p "$HOME_DIR/data/test-task"
printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$HOME_DIR/data/test-task/brief.md"
out=$(FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$ROOT/bin/fm-spawn.sh" test-task "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) && fail "missing execution-home route was accepted"
printf '%s\n' "$out" | grep -F 'execution-home route' >/dev/null || fail "missing execution-home route was not identified: $out"
[ ! -e "$HOME_DIR/state/test-task.meta" ] || fail "missing route created task metadata"
pass "remote project without an execution-home route refuses before launch"
FAKE_ROOT="$TMP_ROOT/code"
mkdir -p "$FAKE_ROOT"
cp -R "$ROOT/bin" "$FAKE_ROOT/bin"
printf 'manual\n' > "$HOME_DIR/config/backlog-backend"
printf '%s\n' '- exec-one - execution home (host: testhost; root: /remote/code; home: /remote/home; session: fm-lab-test; scope: workers; projects: alpha; added 2026-01-01)' > "$HOME_DIR/data/remote-homes.md"
cat > "$FAKE_ROOT/bin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
set -eu
case "$*" in
  *' capabilities') printf 'fm-remote-worker-control.v2\n' ;;
  *' route test-task')
    printf 'schema=fm-remote-worker-control.v1\nbackend=herdr\ntarget=fm-lab-test:w1:pane1\nherdr_session=fm-lab-test\nworktree=/remote/worktree\nproject=/remote/home/projects/alpha\n' ;;
  *' update-brief test-task')
    cat > "$FM_HOME/updated-brief"
    printf 'brief=updated\n' ;;
  *' spawn-relaunch test-task'*)
    [ ! -f "$FM_HOME/updated-brief" ] || : > "$FM_HOME/brief-before-relaunch"
    printf '%s\n' "$*" > "$FM_HOME/relaunch-args"
    printf 'schema=fm-remote-worker-control.v1\nbackend=herdr\ntarget=fm-lab-test:w2:pane2\nherdr_session=fm-lab-test\nworktree=/remote/worktree\nproject=/remote/home/projects/alpha\n' ;;
  *' claude-account-check '*)
    [ "${FM_TEST_OLD_HOST:-0}" != 1 ] || { printf 'error: unknown remote worker command\n' >&2; exit 1; }
    [ "$6" = main ] || { printf 'error: --claude-account %s needs a login declared for it in config/claude-accounts: /remote/home/config/claude-accounts\n' "$6" >&2; exit 1; }
    printf '%s\n' "$*" > "$FM_HOME/account-check-args"
    printf 'claude_account=%s\n' "$6" ;;
  *' ensure-project '*)
    [ "${FM_TEST_OLD_HOST:-0}" != 1 ] || { printf 'error: unknown remote worker command\n' >&2; exit 1; }
    [ "${FM_TEST_ENSURE_FAIL:-0}" != 1 ] || { printf 'error: could not clone project alpha on the remote host\n' >&2; exit 1; }
    cat > "$FM_HOME/ensure-input"
    printf '%s\n' "$*" > "$FM_HOME/ensure-args"
    printf 'project=alpha clone=present\n' ;;
  *' admit '*)
    if [ "${FM_TEST_ADMIT_DEFER:-0}" = 1 ]; then printf 'defer: host already holds 6 alpha worker(s) at its declared limit 6\n'; exit 75; fi
    printf 'admit project=alpha holders=0 load=%s load_limit=16 heavy_free=%s%s\n' "${FM_TEST_REMOTE_LOAD:-1.0}" "${FM_TEST_REMOTE_FREE:-6}" "${FM_TEST_REMOTE_LIMIT_FIELD- heavy_limit=100}" ;;
  *' launch '*)
    cat >/dev/null
    if [ "${FM_TEST_LAUNCH_ERROR:-0}" = 1 ]; then
      printf 'host progress on stdout\n'
      printf 'error: missing required account\nerror: host-local worker launch failed\n\n' >&2
      exit 42
    fi
    [ "${FM_TEST_LAUNCH_DEFER:-0}" != 1 ] || { printf 'defer: host already holds 6 alpha worker(s) at its declared limit 6\n'; [ "${FM_TEST_NO_RECEIPT:-0}" = 1 ] || printf 'launch=rolled-back\n'; exit 75; }
    printf '%s\n' "$*" > "$FM_HOME/launch-args"
    account=${16:-}
    [ "${FM_TEST_DROP_ACCOUNT:-0}" != 1 ] || account=
    target=fm-lab-test:w1:pane1
    [ "${FM_TEST_BAD_TARGET:-0}" != 1 ] || target=fm-lab-test:bad/path
    printf 'schema=fm-remote-worker-control.v1\nbackend=herdr\ntarget=%s\nherdr_session=fm-lab-test\nkind=%s\nharness=pi\nworktree=/remote/worktree\nproject=/remote/home/projects/alpha\n%s' "$target" "$7" "${account:+claude_account=$account
}" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$FAKE_ROOT/bin/fm-on.sh"
out=$(FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" test-task "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) || fail "remote launch refused: $out"
assert_grep 'remote_host=testhost' "$HOME_DIR/state/test-task.meta" "remote host was not recorded"
assert_grep 'remote_route=exec-one' "$HOME_DIR/state/test-task.meta" "execution-home route was not recorded"
assert_grep 'remote_target=fm-lab-test:w1:pane1' "$HOME_DIR/state/test-task.meta" "remote endpoint was not recorded"
pass "remote launch records the host, route and actual endpoint"
FM_ROOT_OVERRIDE="$FAKE_ROOT" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_validate_task_endpoint "$2" test-task; [ "$FM_BACKEND_VALIDATED_BACKEND" = remote ]' _ "$FAKE_ROOT" "$HOME_DIR/state/test-task.meta" || fail "remote task record was rejected by endpoint validation"
pass "endpoint validation accepts a remote worker record"
rm "$HOME_DIR/config/backlog-backend"
tasks-axi add task-two 'Research alpha' --kind scout --file "$HOME_DIR/data/backlog.md" >/dev/null
mkdir -p "$HOME_DIR/data/task-two"
printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$HOME_DIR/data/task-two/brief.md"
out=$(FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" task-two "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) && fail "remote spawn accepted a queued item without priority"
assert_contains "$out" "backlog item task-two has no priority" "remote spawn did not name the missing priority"
assert_absent "$HOME_DIR/state/task-two.meta" "remote spawn created a record without priority"
pass "remote spawn does not send a queued item without priority to the execution host"
FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" update task-two --priority 0 >/dev/null || fail "could not set remote item priority"
out=$(FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" task-two "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) || fail "backlog-backed remote launch failed: $out"
list=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" list --state in_flight)
printf '%s\n' "$list" | grep -F 'task-two' >/dev/null || fail "remote task did not move to In flight: spawn=$out list=$list"
pass "remote launch moves its backlog item to In flight"
printf '%s\n' '- alpha [direct-PR forge=forgejo host=exec-one] - project' > "$HOME_DIR/data/projects.md"
tasks-axi add ship-one 'Change alpha' --kind ship --priority 2 --file "$HOME_DIR/data/backlog.md" >/dev/null
FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" ship-one alpha --mode direct-PR --forge forgejo >/dev/null
awk '$0 == "{TASK}" {print "Change alpha."; next} $0 == "{ORCHESTRATOR_SPEC}" {print "Use the selected forge."; next} {print}' "$HOME_DIR/data/ship-one/brief.md" > "$TMP_ROOT/ship-brief"
mv "$TMP_ROOT/ship-brief" "$HOME_DIR/data/ship-one/brief.md"
out=$(FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" ship-one "$HOME_DIR/projects/alpha" --mode direct-PR --yolo off --harness pi 2>&1) || fail "remote forge ship was refused: $out"
assert_grep 'mode=direct-PR' "$HOME_DIR/state/ship-one.meta" "remote ship mode was lost"
assert_grep 'branch=fm/ship-one' "$HOME_DIR/state/ship-one.meta" "remote ship branch was lost"
assert_no_grep 'mode=-' "$HOME_DIR/state/test-task.meta" "scout metadata invented a delivery mode"
pass "remote ship accepts its selected forge contract"
tasks-axi add full-host 'Research alpha' --kind scout --priority 2 --file "$HOME_DIR/data/backlog.md" >/dev/null
mkdir -p "$HOME_DIR/data/full-host"
printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$HOME_DIR/data/full-host/brief.md"
rc=0
out=$(FM_TEST_ADMIT_DEFER=1 FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" full-host "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) || rc=$?
[ "$rc" -eq 75 ] || fail "a full host did not defer with exit 75 (rc=$rc): $out"
[ ! -e "$HOME_DIR/state/full-host.meta" ] || fail "a deferred launch published task metadata"
FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F 'full-host' >/dev/null || fail "a deferred launch moved its item out of Queued"
pass "a full host defers with exit 75 and keeps the item queued instead of reporting a launch"
tasks-axi add no-setup 'Research alpha' --kind scout --priority 2 --file "$HOME_DIR/data/backlog.md" >/dev/null
mkdir -p "$HOME_DIR/data/no-setup"
printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$HOME_DIR/data/no-setup/brief.md"
rc=0
out=$(FM_TEST_ENSURE_FAIL=1 FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" no-setup "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) || rc=$?
[ "$rc" -ne 0 ] || fail "a host that could not set up the project launched anyway: $out"
assert_contains "$out" "could not set up project alpha, and nothing was published" "the project setup refusal was not named"
[ ! -e "$HOME_DIR/state/no-setup.meta" ] || fail "a failed project setup published task metadata"
out=$(FM_TEST_OLD_HOST=1 FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" no-setup "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) && fail "an older host launched without the project setup verb: $out"
assert_contains "$out" "update that host" "the older host refusal did not say to update it"
[ ! -e "$HOME_DIR/state/no-setup.meta" ] || fail "an older host refusal published task metadata"
assert_contains "$(cat "$HOME_DIR/ensure-args")" "ensure-project alpha direct-PR" "the launch did not ask the host to set up the project with its registered mode"
assert_contains "$(cat "$HOME_DIR/ensure-input")" "- alpha " "the launch did not send the project's registry line to the host"
pass "remote_launch_refuses_before_publishing_when_the_host_cannot_set_up_the_project_instead_of_launching_into_a_missing_clone"
tasks-axi add bad-route 'Research alpha' --kind scout --priority 2 --file "$HOME_DIR/data/backlog.md" >/dev/null
mkdir -p "$HOME_DIR/data/bad-route"
printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$HOME_DIR/data/bad-route/brief.md"
out=$(FM_TEST_BAD_TARGET=1 FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" bad-route "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) && fail "remote launch accepted a malformed endpoint"
assert_grep 'remote_target=pending' "$HOME_DIR/state/bad-route.meta" "ambiguous launch was not preserved"
pass "remote launch preserves an unconfirmed record instead of accepting a malformed endpoint"

new_remote_scout() {  # <task-id>
  tasks-axi add "$1" 'Research alpha' --kind scout --priority 2 --file "$HOME_DIR/data/backlog.md" >/dev/null
  mkdir -p "$HOME_DIR/data/$1"
  printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$HOME_DIR/data/$1/brief.md"
}
remote_spawn() {  # <task-id> [spawn flags...]
  local id=$1
  shift
  FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" "$id" "$HOME_DIR/projects/alpha" --scout --harness pi --model claude-bridge/opus "$@" 2>&1
}

new_remote_scout remote-unconfirmed-defer
rc=0
out=$(FM_TEST_LAUNCH_DEFER=1 FM_TEST_NO_RECEIPT=1 remote_spawn remote-unconfirmed-defer --claude-account main) || rc=$?
[ "$rc" -ne 75 ] && [ "$rc" -ne 0 ] || fail "unconfirmed defer allowed a local fallback: $out"
assert_grep 'remote_target=pending' "$HOME_DIR/state/remote-unconfirmed-defer.meta" "unconfirmed defer removed the pending record"
assert_no_grep 'worktree=/remote/home' "$HOME_DIR/state/remote-unconfirmed-defer.meta" "unconfirmed launch falsely records the execution home as its worktree"
pass "unconfirmed remote defer preserves the pending record without naming the execution home as its worktree"

new_remote_scout remote-error
rc=0
out=$(FM_TEST_LAUNCH_ERROR=1 remote_spawn remote-error --claude-account main) || rc=$?
[ "$rc" -eq 42 ] || fail "host exit 42 became $rc"
assert_contains "$out" 'error: missing required account' "the caller lost the host diagnostic"
logs=("$HOME_DIR/data/remote-error"/remote-launch.*)
[ "${#logs[@]}" -eq 1 ] && [ -d "${logs[0]}" ] || fail "no unique launch report"
assert_contains "$out" "exit 42" "the caller lost the host exit code"
assert_contains "$out" "${logs[0]}" "the caller cannot locate the saved diagnostics"
[ "$(cat "${logs[0]}/exit-code")" = 42 ] || fail "the saved host exit code changed"
printf 'error: missing required account\nerror: host-local worker launch failed\n\n' |
  cmp - "${logs[0]}/stderr" || fail "saved stderr lost bytes or included stdout"
pass "a failed remote launch does not lose stderr or its exit code after the caller exits"

new_remote_scout acct-ok
out=$(remote_spawn acct-ok --claude-account main) || fail "remote launch refused a Claude account: $out"
assert_grep 'claude_account=main' "$HOME_DIR/state/acct-ok.meta" "remote task record did not record the Claude account"
printf '%s\n' "$out" | grep -F 'claude_account=main' >/dev/null || fail "spawned line did not name the Claude account: $out"
assert_grep 'claude-account-check pi claude-bridge/opus main' "$HOME_DIR/account-check-args" "the host was not asked to resolve the account against its own map"
[ "$(awk '{print $NF}' "$HOME_DIR/launch-args")" = main ] || fail "remote launch did not carry the account: $(cat "$HOME_DIR/launch-args")"
pass "remote launch forwards --claude-account to the host and records it instead of refusing the flag"

new_remote_scout acct-none
rm -f "$HOME_DIR/launch-args" "$HOME_DIR/account-check-args"
out=$(remote_spawn acct-none) && fail "a bridge model without an account was accepted"
printf '%s\n' "$out" | grep -F -- '--claude-account' >/dev/null || fail "missing account was not reported: $out"
[ ! -e "$HOME_DIR/launch-args" ] && [ ! -e "$HOME_DIR/account-check-args" ] || fail "a missing account reached the remote host"
[ ! -e "$HOME_DIR/state/acct-none.meta" ] || fail "a missing account published task metadata"
pass "a bridge model without an account is rejected before contacting the host"

new_remote_scout acct-missing
out=$(remote_spawn acct-missing --claude-account second) && fail "remote launch accepted an account the host does not map: $out"
printf '%s\n' "$out" | grep -F 'Claude account second' >/dev/null || fail "refusal did not name the missing account: $out"
[ ! -e "$HOME_DIR/state/acct-missing.meta" ] || fail "an unmapped account published a task record"
FM_HOME="$HOME_DIR" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F 'acct-missing' >/dev/null || fail "an unmapped account moved its item out of Queued"
pass "remote launch on an account the host does not map refuses before publishing instead of launching on another login"

new_remote_scout acct-old
out=$(FM_TEST_OLD_HOST=1 remote_spawn acct-old --claude-account main) && fail "an older host accepted an account it cannot apply: $out"
printf '%s\n' "$out" | grep -F 'older than this home' >/dev/null || fail "older host refusal did not say to update the host: $out"
[ ! -e "$HOME_DIR/state/acct-old.meta" ] || fail "an older host published a task record"
pass "remote launch on an older host refuses the account instead of dropping it"

new_remote_scout acct-dropped
out=$(FM_TEST_DROP_ACCOUNT=1 remote_spawn acct-dropped --claude-account main) && fail "remote launch trusted a host that dropped the account: $out"
printf '%s\n' "$out" | grep -F 'inconsistent identity' >/dev/null || fail "dropped account was not reported: $out"
assert_grep 'remote_target=pending' "$HOME_DIR/state/acct-dropped.meta" "dropped account did not preserve the pending record"
pass "remote launch whose host reports no account is not recorded as launched on it"

printf '{}\n' > "$HOME_DIR/config/worker-dispatch.json"
new_remote_scout acct-clear
printf '{"task":"acct-clear","status":"clear","profile":{"harness":"pi","model":"claude-bridge/opus","effort":null,"claude_account":"main"}}\n' > "$HOME_DIR/data/acct-clear/dispatch-resolution.json"
out=$(remote_spawn acct-clear) && fail "remote launch dropped the account the clear dispatch selection chose: $out"
[ ! -e "$HOME_DIR/state/acct-clear.meta" ] || fail "a launch without the selected account published a task record"
out=$(remote_spawn acct-clear --claude-account main) || fail "remote launch refused the clear dispatch profile line unchanged: $out"
assert_grep 'claude_account=main' "$HOME_DIR/state/acct-clear.meta" "the selected account was not recorded"
rm "$HOME_DIR/config/worker-dispatch.json"
pass "remote launch takes the clear dispatch profile line unchanged and refuses one missing its account"

# Contract: docs/configuration.md "Crew dispatch profiles" - the spawn refuses a launch whose task data holds no dispatch proof
# (a clear resolver output or a selection record naming the matched rule), whether the launch is local or remote.
printf '%s\n' '{"rules":[{"when":"test work","use":[{"harness":"pi","model":"claude-bridge/opus"},{"harness":"pi","model":"openai/gpt-5"}]}]}' > "$HOME_DIR/config/worker-dispatch.json"
write_remote_selection() {  # <task-id> [extra record line]
  printf 'dispatch-selection:\nrule: rule_1\ncandidate: pi:claude-bridge/opus provider=claude remaining=80%% -> eligible\ncandidate: pi:openai/gpt-5 provider=openai quota=unavailable -> eligible\nchosen: --harness pi --model claude-bridge/opus --claude-account main\n%s' "${2:+$2
}" > "$HOME_DIR/data/$1/dispatch-selection.md"
}
new_remote_scout proof-none
printf '{"task":"proof-none","status":"ambiguous","profile":null}\n' > "$HOME_DIR/data/proof-none/dispatch-resolution.json"
rm -f "$HOME_DIR/launch-args"
out=$(remote_spawn proof-none --claude-account main) && fail "remote spawn accepted an ambiguous dispatch selection with no dispatch proof: $out"
assert_contains "$out" 'holds no dispatch proof' "remote refusal did not name the missing dispatch proof"
[ ! -e "$HOME_DIR/launch-args" ] || fail "a remote launch with no dispatch proof reached the host"
[ ! -e "$HOME_DIR/state/proof-none.meta" ] || fail "a remote launch with no dispatch proof published a task record"
pass "remote spawn refuses an ambiguous dispatch selection that has no dispatch proof, as a local spawn does"

new_remote_scout proof-override-bare
printf '{"task":"proof-override-bare","status":"clear","profile":{"harness":"pi","model":"claude-bridge/opus","effort":null,"claude_account":"main"}}\n' > "$HOME_DIR/data/proof-override-bare/dispatch-resolution.json"
rm -f "$HOME_DIR/launch-args"
out=$(remote_spawn proof-override-bare --claude-account main --dispatch-override 'user chose it') && fail "remote spawn accepted a bare --dispatch-override with no dispatch proof: $out"
assert_contains "$out" 'holds no dispatch proof' "remote refusal did not name the missing dispatch proof for a bare override"
[ ! -e "$HOME_DIR/launch-args" ] || fail "a bare override reached the host"
pass "remote spawn refuses a --dispatch-override with no dispatch proof behind it"

new_remote_scout proof-record
printf '{"task":"proof-record","status":"ambiguous","profile":null}\n' > "$HOME_DIR/data/proof-record/dispatch-resolution.json"
write_remote_selection proof-record
out=$(remote_spawn proof-record --claude-account main) || fail "remote spawn refused an ambiguous selection backed by a selection record: $out"
assert_grep 'claude_account=main' "$HOME_DIR/state/proof-record.meta" "a remote launch backed by a selection record was not recorded"
pass "remote spawn accepts an ambiguous dispatch selection backed by a selection record naming its rule"

new_remote_scout proof-unknown-rule
printf '{"task":"proof-unknown-rule","status":"ambiguous","profile":null}\n' > "$HOME_DIR/data/proof-unknown-rule/dispatch-resolution.json"
write_remote_selection proof-unknown-rule
sed -i 's/^rule: rule_1$/rule: rule_9/' "$HOME_DIR/data/proof-unknown-rule/dispatch-selection.md"
out=$(remote_spawn proof-unknown-rule --claude-account main) && fail "remote spawn accepted a selection record naming a rule the config lacks: $out"
assert_contains "$out" 'unknown rule' "remote refusal did not name the unknown rule"
pass "remote spawn refuses a selection record whose rule is not in the dispatch rules"
rm "$HOME_DIR/config/worker-dispatch.json"

NOTMUX="$TMP_ROOT/no-tmux"
mkdir -p "$NOTMUX"
printf '#!/usr/bin/env bash\nexit 1\n' > "$NOTMUX/tmux"
chmod +x "$NOTMUX/tmux"
choose_home() {  # <task-id>
  local h="$TMP_ROOT/$1"
  mkdir -p "$h/data/$1" "$h/state" "$h/config" "$h/projects/alpha"
  printf '%s\n' '- alpha [direct-PR host=exec-one] - project' > "$h/data/projects.md"
  cp "$HOME_DIR/data/remote-homes.md" "$h/data/remote-homes.md"
  printf '# Task\n## Captain\x27s intent\nResearch.\n\n## Orchestrator spec\nReport evidence.\n' > "$h/data/$1/brief.md"
  tasks-axi add "$1" 'Research alpha' --kind scout --priority 2 --file "$h/data/backlog.md" >/dev/null
  printf '%s\n' "$h"
}
choose_run() {  # <home> <task-id> <local-load> <remote-load> <remote-free> [remote-defers]
  local h=$1 id=$2
  PATH="$NOTMUX:$PATH" FM_MAC_LOAD_MOCK_5MIN="$3" FM_TEST_REMOTE_LOAD="$4" FM_TEST_REMOTE_FREE="$5" FM_TEST_ADMIT_DEFER="${6:-0}" FM_TEST_LAUNCH_DEFER="${7:-0}" \
    FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$h" FM_SPAWN_NO_GUARD=1 \
    bash "$FAKE_ROOT/bin/fm-spawn.sh" "$id" "$h/projects/alpha" --scout --harness pi 2>&1
}

h=$(choose_home routed-full)
rc=0
out=$(choose_run "$h" routed-full 2.8 26 0 1) || rc=$?
[ "$rc" -eq 75 ] || fail "a full route with a local clone did not stay queued (rc=$rc): $out"
[ ! -e "$h/state/routed-full.meta" ] || fail "a full route started a local worker: $out"
FM_HOME="$h" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F 'routed-full' >/dev/null || fail "a full route removed its task from the queue"
pass "a full route does not start a worker on a machine with a clone"

h=$(choose_home remote-preferred)
out=$(choose_run "$h" remote-preferred 1 10 1) || fail "routed launch failed: $out"
assert_grep 'remote_host=testhost' "$h/state/remote-preferred.meta" "local load displaced the configured route"
pass "a configured route wins even when the local machine has more room"

h=$(choose_home launch-deferred)
rc=0
out=$(choose_run "$h" launch-deferred 2.8 1.0 99 0 1) || rc=$?
[ "$rc" -eq 75 ] || fail "a host launch deferral fell back locally (rc=$rc): $out"
[ ! -e "$h/state/launch-deferred.meta" ] || fail "a deferred launch left a worker record"
FM_HOME="$h" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F 'launch-deferred' >/dev/null || fail "a deferred launch left the queue"
pass "a confirmed host launch deferral stays queued with a local clone"

missing_out=$(FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" missing-brief "$HOME_DIR/projects/alpha" --scout --harness pi 2>&1) && missing_rc=0 || missing_rc=$?
awk '{ if ($0 == "worktree=/remote/worktree") print "worktree=/remote/home"; else print }' "$HOME_DIR/state/test-task.meta" > "$TMP_ROOT/stale-meta"
mv "$TMP_ROOT/stale-meta" "$HOME_DIR/state/test-task.meta"
relaunch_out=$(FM_ROOT_OVERRIDE="$FAKE_ROOT" FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 bash "$FAKE_ROOT/bin/fm-spawn.sh" test-task --relaunch 2>&1) && relaunch_rc=0 || relaunch_rc=$?
failed=0
if [ "$missing_rc" -eq 0 ] || ! printf '%s\n' "$missing_out" | grep -F 'fm-brief.sh' >/dev/null; then
  printf 'FAIL: missing remote brief does not name the scaffold step: %s\n' "$missing_out" >&2
  failed=1
else
  pass "missing remote brief names the scaffold instead of an opaque directory error"
fi
if [ "$relaunch_rc" -ne 0 ] || [ ! -f "$HOME_DIR/relaunch-args" ] ||
  ! grep -Fx 'exec-one fm-remote-worker-control.sh spawn-relaunch test-task' "$HOME_DIR/relaunch-args" >/dev/null ||
  ! grep -Fx 'worktree=/remote/worktree' "$HOME_DIR/state/test-task.meta" >/dev/null ||
  ! grep -Fx 'remote_target=fm-lab-test:w2:pane2' "$HOME_DIR/state/test-task.meta" >/dev/null; then
  printf 'FAIL: remote relaunch did not use its host, backend and task worktree: %s\n' "$relaunch_out" >&2
  failed=1
else
  pass "remote relaunch uses the recorded host and worktree instead of treating remote as a backend"
  [ -f "$HOME_DIR/brief-before-relaunch" ] || fail "remote_relaunch_sends_the_current_brief_to_the_host_before_relaunching_instead_of_reusing_the_stale_host_brief"
  grep -Fx 'Research.' "$HOME_DIR/updated-brief" >/dev/null || fail "the brief sent before relaunch lost the task text"
  pass "remote_relaunch_sends_the_current_brief_to_the_host_before_relaunching_instead_of_reusing_the_stale_host_brief"
fi
[ "$failed" -eq 0 ] || exit 1
