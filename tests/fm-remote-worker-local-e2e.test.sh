#!/usr/bin/env bash
set -eu
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-remote-worker-local-e2e)
PARENT="$TMP_ROOT/parent"
REMOTE_ROOT="$TMP_ROOT/code"
REMOTE_HOME="$TMP_ROOT/exec"
FAKE="$TMP_ROOT/fake"
JOB_STATE="$TMP_ROOT/jobs"
mkdir -p "$PARENT/data" "$PARENT/state" "$PARENT/config" "$PARENT/projects" "$REMOTE_ROOT" "$FAKE"
SANDBOX=()
if [ "$(uname -s)" = Darwin ]; then
  [ -x /usr/bin/sandbox-exec ] || fail "macOS sandbox is required to isolate launch agents"
  ACCOUNT_HOME=$(env -u HOME bash -c 'cd ~ && pwd -P')
  AGENTS="$ACCOUNT_HOME/Library/LaunchAgents"
  PRIVATE_AGENTS="$TMP_ROOT/private-home/Library/LaunchAgents"
  mkdir -p "$PRIVATE_AGENTS"
  cp /usr/bin/true "$FAKE/launchctl"
  case "$AGENTS:$PRIVATE_AGENTS:$FAKE" in *'"'*|*\\*) fail "sandbox paths contain unsupported quoting" ;; esac
  printf '(version 1)(allow default)(deny file-write* (subpath "%s") (subpath "%s"))(deny process-exec (literal "/bin/launchctl") (literal "%s/launchctl"))\n' "$AGENTS" "$PRIVATE_AGENTS" "$FAKE" > "$TMP_ROOT/sandbox.sb"
  SANDBOX=(/usr/bin/sandbox-exec -f "$TMP_ROOT/sandbox.sb")
  touch "$PRIVATE_AGENTS/probe"
  rm "$PRIVATE_AGENTS/probe"
  if "${SANDBOX[@]}" /usr/bin/touch "$PRIVATE_AGENTS/probe" 2>/dev/null; then fail "sandbox permitted a launch-agent write"; fi
  if "${SANDBOX[@]}" "$FAKE/launchctl" 2>/dev/null; then fail "sandbox permitted launchctl execution"; fi
  if [ -d "$AGENTS" ]; then
    /usr/bin/find "$AGENTS" -maxdepth 1 -exec /usr/bin/stat -f '%N %i %z %m %c' {} \; | sort > "$TMP_ROOT/agents-before"
  else
    printf 'absent\n' > "$TMP_ROOT/agents-before"
  fi
fi
cleanup_remote_worker() {
  local rc=$?
  trap - EXIT
  if [ "$rc" -ne 0 ] && [ -d "$JOB_STATE/logs" ]; then
    for log in "$JOB_STATE"/logs/*.log; do [ ! -f "$log" ] || tail -n 30 "$log"; done
  fi
  if [ -f "$JOB_STATE/worker.pid" ]; then
    . "$ROOT/bin/fm-remote-job-lib.sh"
    fm_remote_job_stop_worker_tree "$(cat "$JOB_STATE/worker.pid")" || rc=1
  fi
  if pgrep -f "$REMOTE_ROOT/bin/fm-remote-job-worker.sh" >/dev/null 2>&1; then
    printf 'not ok - local transport left a test worker running\n' >&2
    rc=1
  fi
  if [ "$(uname -s)" = Darwin ] && [ -f "$TMP_ROOT/agents-before" ]; then
    if [ -d "$AGENTS" ]; then
      /usr/bin/find "$AGENTS" -maxdepth 1 -exec /usr/bin/stat -f '%N %i %z %m %c' {} \; | sort > "$TMP_ROOT/agents-after"
    else
      printf 'absent\n' > "$TMP_ROOT/agents-after"
    fi
    if ! cmp -s "$TMP_ROOT/agents-before" "$TMP_ROOT/agents-after"; then
      printf 'not ok - account launch-agent directory changed during local transport\n' >&2
      rc=1
    fi
  fi
  fm_test_cleanup
  exit "$rc"
}
trap cleanup_remote_worker EXIT
(cd "$ROOT" && tar --exclude=.git --exclude=data --exclude=state --exclude=config --exclude=.no-mistakes -cf - .) | (cd "$REMOTE_ROOT" && tar -xf -)
fm_test_spawn_home "$REMOTE_HOME" pi
printf 'exec-one\n' > "$REMOTE_HOME/.fm-exec-home"
printf 'manual\n' > "$REMOTE_HOME/config/backlog-backend"
printf 'fm-lab-test\n' > "$REMOTE_HOME/config/herdr-session"
fm_git_init_commit "$REMOTE_HOME/projects/alpha"
git -C "$REMOTE_HOME/projects/alpha" worktree add -q --detach "$TMP_ROOT/slot"
printf '%s' "$TMP_ROOT/slot" > "$FAKE/slot"
printf '%s' "$REMOTE_HOME/projects/alpha" > "$FAKE/cwd"
printf '%s' "$REMOTE_HOME/projects/alpha" > "$FAKE/fg"
cat > "$REMOTE_ROOT/bin/treehouse" <<SH
#!/usr/bin/env bash
case "\$*" in
  'get --lease '*)
    if [ -f '$FAKE/lease-fails' ]; then printf 'injected lease refusal\\n' >&2; exit 1; fi
    cat '$FAKE/slot'; printf '\\n' ;;
esac
SH
cat > "$REMOTE_ROOT/bin/herdr" <<SH
#!/usr/bin/env bash
D='$FAKE'
SLOT=\$(cat '$FAKE/slot')
case "\${1:-} \${2:-}" in
  'status --json') printf '{"client":{"version":"0.9.0","protocol":22},"server":{"running":true}}\\n' ;;
  'session list') printf '{"sessions":[{"name":"fm-lab-test","running":true,"socket_path":"%s/herdr.sock"}]}\\n' "\$D" ;;
  'pane get')
    if [ -e "\$D/closed-\${3:-}" ]; then printf '{"error":{"code":"pane_not_found"}}\\n'; exit 1; fi
    printf '{"result":{"pane":{"pane_id":"%s","cwd":"%s","foreground_cwd":"%s"}}}\\n' "\${3:-}" "\$(cat "\$D/cwd")" "\$(cat "\$D/fg")" ;;
  'pane close') : > "\$D/closed-\${3:-}" ;;
  'pane run'|'pane send-text')
    payload=\${4:-}
    payload=\${payload# }
    case "\$payload" in
      ". '"*"'") staged=\${payload#". '"}; staged=\${staged%"'"}; [ ! -f "\$staged" ] || payload=\$(cat "\$staged") ;;
    esac
    case "\$payload" in
      'cd -- '*) printf '%s' "\$SLOT" > "\$D/cwd"; printf '%s' "\$SLOT" > "\$D/fg" ;;
      *'encode launch-brief'*|*'Firstmate operational input waiting: read'*) printf '%s\\n' "\$payload" > "\$D/launch"; : > "\$D/live"; printf '%s\\n' 'working: reading brief' > '$REMOTE_HOME/state/e2e-scout.status' ;;
    esac ;;
  'agent get')
    if [ -f "\$D/live" ]; then printf '{"result":{"agent":{"agent_status":"idle"}}}\\n'; else printf '{"result":{"agent":{"agent_status":"shell-starting"}}}\\n'; fi ;;
  'workspace list') printf '{"result":{"workspaces":[]}}\\n' ;;
  'workspace create') printf '{"result":{"workspace":{"workspace_id":"wsnew"},"tab":{"tab_id":"seedtab"},"root_pane":{"pane_id":"%%1"}}}\\n' ;;
  'tab list') printf '{"result":{"tabs":[]}}\\n' ;;
  'tab create') rm -f "\$D/closed-%9"; printf '{"result":{"tab":{"tab_id":"tabnew"},"root_pane":{"pane_id":"%%9"}}}\\n' ;;
  'pane read') printf 'reading remote brief\\n' ;;
esac
SH
cat > "$REMOTE_ROOT/bin/pi" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cp "$REMOTE_ROOT/bin/pi" "$REMOTE_ROOT/bin/claude"
chmod +x "$REMOTE_ROOT/bin/treehouse" "$REMOTE_ROOT/bin/herdr" "$REMOTE_ROOT/bin/pi" "$REMOTE_ROOT/bin/claude"
git -C "$REMOTE_ROOT" init -q -b main
git -C "$REMOTE_ROOT" config user.name Test
git -C "$REMOTE_ROOT" config user.email test@example.com
git -C "$REMOTE_ROOT" add .
git -C "$REMOTE_ROOT" commit -qm 'test fixture'
cat > "$FAKE/ssh" <<SH
#!/usr/bin/env bash
while [ "\$#" -gt 0 ]; do case "\$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac; done
[ "\$1" = testhost ] || exit 91
[ "\$2" = "'$REMOTE_ROOT/bin/fm-remote-entrypoint.sh'" ] || exit 92
shift 2
if [ -f '$FAKE/fail-launch' ] && printf '%s' "\$4" | base64 -d 2>/dev/null | tr '\\0' '\\n' | grep -qx launch; then exit 255; fi
if [ -d '$FAKE/race' ] && printf '%s' "\$4" | base64 -d 2>/dev/null | tr '\\0' '\\n' | grep -qx launch; then
  cp '$FAKE'/race/*.meta '$REMOTE_HOME/state/'
fi
export FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux FM_REMOTE_JOB_STATE_ROOT='$JOB_STATE' FM_MAC_LOAD_MOCK_5MIN=0
exec '$REMOTE_ROOT/bin/fm-remote-entrypoint.sh' "\$@"
SH
chmod +x "$FAKE/ssh"
printf '%s\n' '- alpha [direct-PR host=exec-one] - project' > "$PARENT/data/projects.md"
printf '%s\n' "- exec-one - execution (host: testhost; root: $REMOTE_ROOT; home: $REMOTE_HOME; session: fm-lab-test; scope: workers; projects: alpha; added 2026-01-01)" > "$PARENT/data/remote-homes.md"
tasks-axi add e2e-scout 'Research alpha' --kind scout --priority 2 --file "$PARENT/data/backlog.md" >/dev/null
mkdir -p "$PARENT/data/e2e-scout"
mkdir -p "$PARENT/data/e2e-scout/inputs"
printf 'reference v1\n' > "$PARENT/data/e2e-scout/inputs/ref.txt"
write_scout_brief() {  # <intent> <spec>
  printf "# Task\n## Person's intent\n%s\n\n## Orchestrator spec\n%s\n" "$1" "$2" > "$PARENT/data/e2e-scout/brief.md"
}
write_scout_brief 'Research the project.' "Report evidence. Read $PARENT/data/e2e-scout/inputs/ref.txt first."
out=$(FM_HOME="$PARENT" FM_SPAWN_NO_GUARD=1 FM_SSH_BIN="$FAKE/ssh" FM_REMOTE_JOB_STATE_ROOT="$JOB_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$ROOT/bin/fm-spawn.sh" e2e-scout "$PARENT/projects/alpha" --scout --harness pi 2>&1) || fail "remote local-transport launch failed: $out"
assert_grep 'remote_route=exec-one' "$PARENT/state/e2e-scout.meta" "main route missing"
assert_grep 'Research the project.' "$REMOTE_HOME/data/e2e-scout/brief.md" "remote intent missing"
[ -f "$FAKE/launch" ] || fail "remote spawn did not deliver its brief"
assert_grep 'working: reading brief' "$REMOTE_HOME/state/e2e-scout.status" "remote worker did not publish its first status"
capture=$(FM_HOME="$PARENT" FM_SSH_BIN="$FAKE/ssh" FM_REMOTE_JOB_STATE_ROOT="$JOB_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$ROOT/bin/fm-on.sh" exec-one fm-remote-worker-control.sh capture e2e-scout)
printf '%s\n' "$capture" | grep -F 'reading remote brief' >/dev/null || fail "capture did not reach the remote endpoint"
[ ! -e "$PARENT/state/e2e-scout.status" ] || fail "remote status reached main before the feed exists"
FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state in_flight | grep -F e2e-scout >/dev/null || fail "backlog did not move"
if [ "$(uname -s)" = Darwin ]; then
  if [ -d "$AGENTS" ]; then
    /usr/bin/find "$AGENTS" -maxdepth 1 -exec /usr/bin/stat -f '%N %i %z %m %c' {} \; | sort > "$TMP_ROOT/agents-after"
  else
    printf 'absent\n' > "$TMP_ROOT/agents-after"
  fi
  cmp -s "$TMP_ROOT/agents-before" "$TMP_ROOT/agents-after" || fail "account launch-agent directory changed during local transport"
fi
pass "local transport launches through the remote job worker and host-local spawn"

[ "$(cat "$REMOTE_HOME/data/e2e-scout/inputs/ref.txt" 2>/dev/null)" = 'reference v1' ] || fail "remote launch left the input file the brief names off the host"
assert_grep "$REMOTE_HOME/data/e2e-scout/inputs/ref.txt" "$REMOTE_HOME/data/e2e-scout/brief.md" "the host brief does not name the host copy of the input"
assert_no_grep "$PARENT" "$REMOTE_HOME/data/e2e-scout/brief.md" "the host brief still names a path on the supervising machine"
pass "remote_launch_copies_inputs_and_names_host_paths_instead_of_leaving_supervisor_paths_the_host_cannot_read"

[ "$(grep '^worktree=' "$PARENT/state/e2e-scout.meta")" = "worktree=$TMP_ROOT/slot" ] || fail "remote launch recorded the execution home instead of its task worktree"
rm -f "$FAKE/live" "$FAKE/launch"
touch "$FAKE/closed-%9"
printf 'reference v2\n' > "$PARENT/data/e2e-scout/inputs/ref.txt"
printf 'second input\n' > "$PARENT/data/e2e-scout/inputs/second.txt"
write_scout_brief 'Research the project, then check the second input.' "Report evidence. Read $PARENT/data/e2e-scout/inputs/second.txt too."
out=$(FM_HOME="$PARENT" FM_SPAWN_NO_GUARD=1 FM_SSH_BIN="$FAKE/ssh" FM_REMOTE_JOB_STATE_ROOT="$JOB_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$ROOT/bin/fm-spawn.sh" e2e-scout --relaunch 2>&1) || fail "remote relaunch rejected a missing endpoint instead of replacing it: $out"
[ -f "$FAKE/launch" ] || fail "remote relaunch did not send a replacement launch"
[ "$(grep '^worktree=' "$PARENT/state/e2e-scout.meta")" = "worktree=$TMP_ROOT/slot" ] || fail "remote relaunch changed the task worktree to the execution home"
[ "$(cat "$FAKE/fg")" = "$TMP_ROOT/slot" ] || fail "remote replacement did not enter its recorded worktree"
pass "remote relaunch replaces a missing endpoint in its task worktree instead of treating remote as a backend"
[ "$(cat "$REMOTE_HOME/data/e2e-scout/inputs/ref.txt")" = 'reference v2' ] || fail "remote relaunch kept the old input file"
[ "$(cat "$REMOTE_HOME/data/e2e-scout/inputs/second.txt" 2>/dev/null)" = 'second input' ] || fail "remote relaunch did not copy the new input file"
assert_grep 'check the second input' "$REMOTE_HOME/data/e2e-scout/brief.md" "remote relaunch kept the old brief intent on the host"
assert_grep "$REMOTE_HOME/data/e2e-scout/inputs/second.txt" "$REMOTE_HOME/data/e2e-scout/brief.md" "remote relaunch kept the old brief spec on the host"
assert_no_grep "$PARENT" "$REMOTE_HOME/data/e2e-scout/brief.md" "the updated host brief names a path on the supervising machine"
pass "remote_relaunch_copies_brief_updates_and_new_inputs_instead_of_relaunching_from_the_stale_host_brief"

fm_git_init_commit "$TMP_ROOT/beta-origin"
git clone -q "$TMP_ROOT/beta-origin" "$PARENT/projects/beta"
printf '%s\n' '- beta [direct-PR host=exec-one] - newly routed project' >> "$PARENT/data/projects.md"
tasks-axi add beta-scout 'Research beta' --kind scout --priority 2 --file "$PARENT/data/backlog.md" >/dev/null
mkdir -p "$PARENT/data/beta-scout"
printf "# Task\n## Person's intent\nResearch the project.\n\n## Orchestrator spec\nReport evidence.\n" > "$PARENT/data/beta-scout/brief.md"
[ ! -e "$REMOTE_HOME/projects/beta" ] || fail "the fixture host already had a clone of the newly routed project"
git clone -q "$TMP_ROOT/beta-origin" "$TMP_ROOT/slot-beta"
cp "$FAKE/slot" "$FAKE/slot-alpha"
printf '%s' "$TMP_ROOT/slot-beta" > "$FAKE/slot"
out=$(FM_HOME="$PARENT" FM_SPAWN_NO_GUARD=1 FM_SSH_BIN="$FAKE/ssh" FM_REMOTE_JOB_STATE_ROOT="$JOB_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$ROOT/bin/fm-spawn.sh" beta-scout "$PARENT/projects/beta" --scout --harness pi 2>&1) || fail "first launch of a newly routed project needed a manual clone on the host: $out"
cp "$FAKE/slot-alpha" "$FAKE/slot"
[ "$(git -C "$REMOTE_HOME/projects/beta" remote get-url origin)" = "$TMP_ROOT/beta-origin" ] || fail "the host clone does not follow the project origin"
[ "$(grep -c '^- beta ' "$REMOTE_HOME/data/projects.md")" = 1 ] || fail "the host registry does not hold the project exactly once"
pass "first_launch_of_a_newly_routed_project_clones_it_on_the_host_instead_of_refusing_with_project_unavailable"

remote_parent() {  # <script> [args...]
  local script=$1
  shift
  FM_HOME="$PARENT" FM_SSH_BIN="$FAKE/ssh" FM_REMOTE_JOB_STATE_ROOT="$JOB_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$ROOT/bin/$script" "$@"
}
open_keys() {  # <status-file>
  bash -c '. "$1/bin/fm-classify-lib.sh"; status_open_decisions "$2" | cut -f1' _ "$ROOT" "$1"
}
printf 'third input\n' > "$PARENT/data/e2e-scout/inputs/third.txt"
write_scout_brief 'Research the project, then check the third input.' 'Report evidence.'
out=$(remote_parent fm-remote-sync.sh e2e-scout 2>&1) || fail "fm-remote-sync.sh refused a running remote worker: $out"
[ "$(cat "$REMOTE_HOME/data/e2e-scout/inputs/third.txt" 2>/dev/null)" = 'third input' ] || fail "fm-remote-sync.sh did not copy a new input to the host: $out"
assert_grep 'check the third input' "$REMOTE_HOME/data/e2e-scout/brief.md" "fm-remote-sync.sh did not copy the brief update to the host: $out"
out=$(remote_parent fm-remote-sync.sh e2e-scout 2>&1) || fail "a repeat fm-remote-sync.sh failed: $out"
pass "remote_sync_copies_new_inputs_and_brief_updates_to_a_running_worker_and_repeats_cleanly"
mkdir -p "$TMP_ROOT/outside"
printf 'mac only\n' > "$TMP_ROOT/outside/mac-note.txt"
write_scout_brief "Read $TMP_ROOT/outside/mac-note.txt" 'Report evidence.'
out=$(HOME="$TMP_ROOT" remote_parent fm-remote-sync.sh e2e-scout 2>&1) || fail "fm-remote-sync.sh failed on a brief naming an unstaged path: $out"
assert_contains "$out" "$TMP_ROOT/outside/mac-note.txt" "the sync did not warn that the host cannot read a path the brief names"
assert_contains "$out" 'data/e2e-scout/inputs' "the warning did not say where to stage the file"
pass "remote_sync_warns_about_a_supervisor_path_the_host_cannot_read_instead_of_silently_shipping_it"
write_scout_brief 'Research the project.' 'Report evidence.'
remote_parent fm-remote-sync.sh e2e-scout >/dev/null 2>&1 || fail "could not restore the scout brief"

printf '# Findings\n\nEvidence.\n\n## References\n- alpha\n' > "$REMOTE_HOME/data/e2e-scout/report.md"
cp "$REMOTE_HOME/data/e2e-scout/report.md" "$PARENT/data/e2e-scout/report.md"
decision='needs-decision [key=fixes-to-build] [at=1700000000]: which fixes to build'
printf '%s\n' "$decision" >> "$REMOTE_HOME/state/e2e-scout.status"
printf '%s\n' "$decision" > "$PARENT/state/e2e-scout.status"
out=$(remote_parent fm-teardown.sh e2e-scout 2>&1) && fail "a remote scout with an unanswered person call was cleaned up: $out"
printf '%s\n' "$out" | grep -F 'has not passed the person-call completion gate' >/dev/null || fail "the refusal did not name the completion gate: $out"
[ -f "$REMOTE_HOME/state/e2e-scout.meta" ] || fail "the supervising home's refusal still cleaned up the host"
[ -f "$PARENT/state/e2e-scout.meta" ] || fail "the refusal removed the parent task record"
pass "remote_scout_with_an_unanswered_call_is_refused_by_the_supervising_home_before_the_host_is_touched"

out=$(remote_parent fm-send.sh e2e-scout --resolve-key fixes-to-build 'build the first fix' 2>&1) || fail "answering the remote scout's decision failed: $out"
printf '%s\n' "$out" | grep -F 'did not reach the status stream' >/dev/null && fail "the close did not reach the host: $out"
[ -z "$(open_keys "$PARENT/state/e2e-scout.status")" ] || fail "the answered key stayed open in the parent: $(cat "$PARENT/state/e2e-scout.status")"
[ -z "$(open_keys "$REMOTE_HOME/state/e2e-scout.status")" ] || fail "the answered key stayed open on the host: $(cat "$REMOTE_HOME/state/e2e-scout.status")"
close_line=$(grep -F 'resolved [key=fixes-to-build]' "$PARENT/state/e2e-scout.status")
grep -Fx -- "$close_line" "$REMOTE_HOME/state/e2e-scout.status" >/dev/null || fail "the host close differs from the parent's, so the feed would mirror it twice: $(cat "$REMOTE_HOME/state/e2e-scout.status")"
pass "an_answer_given_with_resolve_key_closes_the_key_on_the_host_instead_of_only_in_the_parent_mirror"

out=$(remote_parent fm-person-hold.sh complete e2e-scout --none 2>&1) || fail "the supervising home could not attest the inventory: $out"
out=$(remote_parent fm-teardown.sh e2e-scout 2>&1) || fail "a remote scout whose inventory the supervising home verified was refused: $out"
[ ! -e "$REMOTE_HOME/state/e2e-scout.meta" ] || fail "the host kept the scout's task record"
[ ! -e "$PARENT/state/e2e-scout.meta" ] || fail "the parent kept the scout's task record"
FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state 'done' | grep -F e2e-scout >/dev/null || fail "the scout's backlog item did not move to Done"
pass "remote_scout_verified_in_the_supervising_home_cleans_up_instead_of_being_refused_by_the_empty_host_backlog"

ACCOUNT_DIR="$TMP_ROOT/claude-accounts/main"
mkdir -p "$ACCOUNT_DIR"
printf 'main %s\n' "$ACCOUNT_DIR" > "$REMOTE_HOME/config/claude-accounts"
remote_account_spawn() {  # <task-id> <account>
  tasks-axi add "$1" 'Research alpha' --kind scout --priority 2 --file "$PARENT/data/backlog.md" >/dev/null
  mkdir -p "$PARENT/data/$1"
  printf "# Task\n## Person's intent\nResearch the project.\n\n## Orchestrator spec\nReport evidence.\n" > "$PARENT/data/$1/brief.md"
  git -C "$REMOTE_HOME/projects/alpha" worktree add -q --detach "$TMP_ROOT/slot-$1"
  printf '%s' "$TMP_ROOT/slot-$1" > "$FAKE/slot"
  printf '%s' "$REMOTE_HOME/projects/alpha" > "$FAKE/cwd"
  printf '%s' "$REMOTE_HOME/projects/alpha" > "$FAKE/fg"
  rm -f "$FAKE/launch" "$FAKE/live"
  FM_HOME="$PARENT" FM_SPAWN_NO_GUARD=1 FM_SSH_BIN="$FAKE/ssh" FM_REMOTE_JOB_STATE_ROOT="$JOB_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$ROOT/bin/fm-spawn.sh" "$1" "$PARENT/projects/alpha" --scout --harness pi --model claude-bridge/claude-opus-5-5 --claude-account "$2" 2>&1
}
out=$(remote_account_spawn e2e-account main) || fail "remote launch on a mapped Claude account failed: $out"
printf '%s\n' "$out" | grep -F 'claude_account=main' >/dev/null || fail "spawned line did not print the account: $out"
grep -qx 'claude_account=main' "$PARENT/state/e2e-account.meta" || fail "main task record did not record the account: $(cat "$PARENT/state/e2e-account.meta")"
grep -qx 'claude_account=main' "$REMOTE_HOME/state/e2e-account.meta" || fail "host task record did not record the account: $(cat "$REMOTE_HOME/state/e2e-account.meta")"
assert_grep "CLAUDE_CONFIG_DIR='$ACCOUNT_DIR'" "$FAKE/launch" "the host's own account folder did not reach the launch command"
pass "remote launch applies --claude-account through the host's own account map instead of the host's ambient login"
out=$(remote_account_spawn e2e-unmapped second) && fail "remote launch accepted an account the host does not map: $out"
printf '%s\n' "$out" | grep -F -- '--claude-account second needs a login declared for it in config/claude-accounts' >/dev/null || fail "refusal did not name the missing account: $out"
[ ! -e "$PARENT/state/e2e-unmapped.meta" ] || fail "an unmapped account published a main task record"
[ ! -e "$REMOTE_HOME/state/e2e-unmapped.meta" ] && [ ! -e "$REMOTE_HOME/data/e2e-unmapped" ] || fail "an unmapped account reached the host's records"
[ ! -e "$FAKE/launch" ] || fail "an unmapped account launched a worker"
FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F e2e-unmapped >/dev/null || fail "an unmapped account moved its item out of Queued"
pass "remote launch on an account the host does not map refuses naming it instead of launching on another login"

remote_scout_spawn() {  # <task-id>
  if ! FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" show "$1" >/dev/null 2>&1; then
    tasks-axi add "$1" 'Research alpha' --kind scout --priority 2 --file "$PARENT/data/backlog.md" >/dev/null
    mkdir -p "$PARENT/data/$1"
    printf "# Task\n## Person's intent\nResearch the project.\n\n## Orchestrator spec\nReport evidence.\n" > "$PARENT/data/$1/brief.md"
  fi
  [ -d "$TMP_ROOT/slot-$1" ] || git -C "$REMOTE_HOME/projects/alpha" worktree add -q --detach "$TMP_ROOT/slot-$1"
  printf '%s' "$TMP_ROOT/slot-$1" > "$FAKE/slot"
  printf '%s' "$REMOTE_HOME/projects/alpha" > "$FAKE/cwd"
  printf '%s' "$REMOTE_HOME/projects/alpha" > "$FAKE/fg"
  rm -f "$FAKE/launch" "$FAKE/live"
  FM_HOME="$PARENT" FM_SPAWN_NO_GUARD=1 FM_SSH_BIN="$FAKE/ssh" FM_REMOTE_JOB_STATE_ROOT="$JOB_STATE" FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux "$ROOT/bin/fm-spawn.sh" "$1" "$PARENT/projects/alpha" --scout --harness pi 2>&1
}
assert_deferred_untouched() {  # <task-id> <rc> <output> <deferring-step-line-prefix>
  [ "$2" -eq 75 ] || fail "a host at its heavy limit answered exit $2 instead of 75: $3"
  printf '%s\n' "$3" | grep -E "^$4 " | grep -F 'heavy worker(s)' >/dev/null || fail "the host's $4 line was not passed through: $3"
  printf '%s\n' "$3" | grep -F 'unconfirmed' >/dev/null && fail "a known deferral was reported as an unconfirmed outcome: $3"
  [ ! -e "$PARENT/state/$1.meta" ] || fail "a deferral left a main task record: $(cat "$PARENT/state/$1.meta")"
  FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F "$1" >/dev/null || fail "a deferral moved the backlog item out of Queued"
  [ ! -e "$REMOTE_HOME/data/$1" ] || fail "a deferral left the task's data on the host: $(ls -A "$REMOTE_HOME/data/$1")"
  [ ! -e "$REMOTE_HOME/state/$1.meta" ] || fail "a deferral left a host task record"
  [ ! -e "$FAKE/launch" ] || fail "a deferral launched a worker"
}

refuse_remote_lease() {
  : > "$FAKE/lease-fails"
  local out
  out=$(remote_scout_spawn "$1") && fail "spawn launched despite the refused lease: $out"
  assert_contains "$out" 'injected lease refusal' "spawn did not reach the lease failure"
  [ ! -e "$FAKE/launch" ] || fail "the lease failure sent a worker launch"
  [ ! -e "$REMOTE_HOME/state/$1.meta" ] || fail "the lease failure reached host metadata publication"
  rm "$FAKE/lease-fails"
}

test_failed_remote_spawn_does_not_keep_host_briefs() {
  local id=e2e-leased-host
  mkdir -p "$REMOTE_HOME/data/$id"
  printf 'Keep this note.\n' > "$REMOTE_HOME/data/$id/note.md"
  refuse_remote_lease "$id"
  [ ! -e "$REMOTE_HOME/data/$id/brief.md" ] || fail "failed launch left the brief on the remote host"
  [ ! -e "$REMOTE_HOME/data/$id/launch-brief.md" ] || fail "failed launch left the launch brief on the remote host"
  assert_grep 'Keep this note.' "$REMOTE_HOME/data/$id/note.md" "rollback removed unrelated task data"
  pass "failed remote spawn removes its host briefs without removing existing task data"
}

test_failed_remote_spawn_does_not_leave_pending_meta_or_in_flight_row() {
  local id=e2e-leased-parent
  refuse_remote_lease "$id"
  [ ! -e "$PARENT/state/$id.meta" ] || fail "failed launch left pending metadata in the supervising home"
  FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state queued | grep -F "$id" >/dev/null \
    || fail "failed launch did not keep the backlog item queued"
  assert_grep 'Research the project.' "$PARENT/data/$id/brief.md" "rollback removed the original brief"
  pass "failed remote spawn removes pending metadata, keeps the original brief, and queues the item"
}

test_retry_does_not_refuse_an_existing_brief_or_pending_meta() {
  local id=e2e-leased-retry out
  refuse_remote_lease "$id"
  out=$(remote_scout_spawn "$id") || fail "retry with the original brief refused: $out"
  assert_grep 'remote_target=fm-lab-test:' "$PARENT/state/$id.meta" "retry did not record the remote endpoint"
  [ -f "$FAKE/launch" ] || fail "retry did not deliver a worker launch"
  FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state in_flight | grep -F "$id" >/dev/null \
    || fail "retry did not move the backlog item to In flight"
  out=$(remote_parent fm-teardown.sh "$id" --force 2>&1) || fail "fixture teardown after retry refused: $out"
  pass "retry after a failed lease launches on the remote host without manual cleanup"
}

lease_regressions_failed=0
(test_failed_remote_spawn_does_not_keep_host_briefs) || lease_regressions_failed=1
(test_failed_remote_spawn_does_not_leave_pending_meta_or_in_flight_row) || lease_regressions_failed=1
(test_retry_does_not_refuse_an_existing_brief_or_pending_meta) || lease_regressions_failed=1
[ "$lease_regressions_failed" -eq 0 ] || exit 1

: > "$FAKE/fail-launch"
rc=0
out=$(remote_scout_spawn e2e-uncertain) || rc=$?
[ "$rc" -eq 255 ] || fail "an interrupted launch did not report transport failure: $out"
assert_grep 'remote_pending_reason=launch-exit-255' "$PARENT/state/e2e-uncertain.meta" 'pending launch lost its failure reason'
assert_grep 'remote launch unconfirmed: launch-exit-255' "$PARENT/state/e2e-uncertain.status" 'pending launch did not report its failure reason'
rm "$FAKE/fail-launch"
pass 'interrupted launch records its cause rather than leaving silent pending metadata'

printf '@heavy-limit 1\n' > "$REMOTE_HOME/config/project-capacity"
rc=0
out=$(remote_scout_spawn e2e-heavy-full) || rc=$?
assert_deferred_untouched e2e-heavy-full "$rc" "$out" defer:
rm "$REMOTE_HOME/config/project-capacity"
out=$(remote_scout_spawn e2e-heavy-full) || fail "dispatching a deferred task again once the host had room failed: $out"
assert_grep 'remote_target=fm-lab-test:' "$PARENT/state/e2e-heavy-full.meta" "the redispatch did not record the host's endpoint"
FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state in_flight | grep -F e2e-heavy-full >/dev/null || fail "the redispatch did not move the backlog item"
pass "remote_launch_at_host_heavy_limit_exits_75_and_leaves_nothing_instead_of_an_unconfirmed_pending_record"

printf '@heavy-limit 50\n' > "$REMOTE_HOME/config/project-capacity"
mkdir -p "$FAKE/race"
for n in $(seq 1 50); do
  printf 'kind=scout\nharness=pi\nproject=%s/projects/alpha\n' "$REMOTE_HOME" > "$FAKE/race/race-$n.meta"
done
rc=0
out=$(remote_scout_spawn e2e-heavy-race) || rc=$?
assert_deferred_untouched e2e-heavy-race "$rc" "$out" deferred:
rm -rf "$FAKE/race" "$REMOTE_HOME"/state/race-*.meta "$REMOTE_HOME/config/project-capacity"
out=$(remote_scout_spawn e2e-heavy-race) || fail "dispatching a launch-deferred task again once the host had room failed: $out"
FM_HOME="$PARENT" "$ROOT/bin/fm-tasks-axi.sh" list --state in_flight | grep -F e2e-heavy-race >/dev/null || fail "the redispatch after a launch deferral did not move the backlog item"
pass "host_filling_between_admit_and_launch_exits_75_and_leaves_nothing_instead_of_a_half_made_task"
