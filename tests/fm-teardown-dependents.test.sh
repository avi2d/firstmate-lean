#!/usr/bin/env bash
# Teardown refuses while a running container mounts the worktree or tasktmp,
# or a local-apps registration names a pid it would reap.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
fm_git_identity fmtest fmtest@example.invalid
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-dependents)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
SHARED_BASE=$(fm_test_base_path_sans "$BASE_PATH" docker local-apps)

make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data" "$fakebin" "$case_dir/tasktmp"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  fm_test_fake_herdr_teardown "$fakebin"
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
echo "error: pull request not found" >&2
exit 1
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/lsof" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" -d cwd "*)
    [ -n "${FM_FAKE_LSOF_CWD_FILE:-}" ] && [ -f "$FM_FAKE_LSOF_CWD_FILE" ] || exit 0
    while IFS=: read -r pid dir || [ -n "${pid:-}" ]; do
      [ -n "${pid:-}" ] && [ -n "${dir:-}" ] || continue
      kill -0 "$pid" 2>/dev/null || continue
      printf 'p%s\nfcwd\nn%s\n' "$pid" "$dir"
    done < "$FM_FAKE_LSOF_CWD_FILE"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/treehouse" "$fakebin/herdr" "$fakebin/gh-axi" "$fakebin/gh" "$fakebin/no-mistakes" "$fakebin/lsof"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main
  touch "$case_dir/state/.last-watcher-beat"
  printf '%s\n' "$case_dir"
}

write_meta() {
  local case_dir=$1
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=teardown-fixture:w1:task-x1" "backend=herdr" "herdr_session=teardown-fixture" \
    "herdr_workspace_id=w1" "herdr_tab_id=w1:task-x1" "herdr_pane_id=w1:task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only" \
    "spawn_gen=teardown-test-task-x1" \
    "tasktmp=$case_dir/tasktmp"
}

add_fake_docker() {
  local case_dir=$1
  cat > "$case_dir/fakebin/docker" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  ps)
    [ -n "${FM_FAKE_DOCKER_PS:-}" ] || exit 0
    # shellcheck disable=SC2086
    printf '%s\n' $FM_FAKE_DOCKER_PS
    ;;
  inspect)
    last=
    for arg in "$@"; do last=$arg; done
    [ -n "${last:-}" ] && [ -n "${FM_FAKE_DOCKER_MOUNTS:-}" ] \
      && [ -f "$FM_FAKE_DOCKER_MOUNTS/$last" ] || exit 1
    cat "$FM_FAKE_DOCKER_MOUNTS/$last"
    ;;
  *)
    exit 1 ;;
esac
SH
  chmod +x "$case_dir/fakebin/docker"
}

record_container_mounts() {
  local case_dir=$1 id=$2 src
  shift 2
  mkdir -p "$case_dir/docker-mounts"
  : > "$case_dir/docker-mounts/$id"
  for src in "$@"; do
    printf '%s\n' "$src" >> "$case_dir/docker-mounts/$id"
  done
}

add_fake_local_apps() {
  local case_dir=$1
  cat > "$case_dir/fakebin/local-apps" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list)
    [ "${FM_FAKE_LOCAL_APPS_LIST_FAIL:-0}" = 1 ] && exit 1
    [ -n "${FM_FAKE_LOCAL_APPS_LIST_FILE:-}" ] && cat "$FM_FAKE_LOCAL_APPS_LIST_FILE"
    exit 0
    ;;
  *)
    exit 1 ;;
esac
SH
  chmod +x "$case_dir/fakebin/local-apps"
}

run_teardown() {
  local case_dir=$1; shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$case_dir/fakebin:$SHARED_BASE" \
    "$TEARDOWN" task-x1 "$@"
}

test_docker_mount_under_tasktmp_refuses() {
  local case_dir rc
  case_dir=$(make_case docker-tasktmp-refuses)
  write_meta "$case_dir"
  mkdir -p "$case_dir/tasktmp/compose-cache"
  add_fake_docker "$case_dir"
  record_container_mounts "$case_dir" stand-1 "$case_dir/tasktmp/compose-cache"
  set +e
  FM_FAKE_DOCKER_PS="stand-1" FM_FAKE_DOCKER_MOUNTS="$case_dir/docker-mounts" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "docker-mount-under-tasktmp: teardown should refuse while a running container mounts the tasktmp"
  assert_grep "REFUSED" "$case_dir/stderr" "docker-mount-under-tasktmp: refusal is not labeled REFUSED"
  assert_grep "stand-1" "$case_dir/stderr" "docker-mount-under-tasktmp: refusal does not name the dependent container"
  assert_grep "--force" "$case_dir/stderr" "docker-mount-under-tasktmp: refusal names no --force escape hatch"
  assert_present "$case_dir/tasktmp" "docker-mount-under-tasktmp: teardown removed the tasktmp it refused to guard"
  assert_present "$case_dir/wt" "docker-mount-under-tasktmp: teardown removed the worktree it refused to guard"
  assert_present "$case_dir/state/task-x1.meta" "docker-mount-under-tasktmp: teardown removed the task record it refused to guard"
  pass "teardown refuses while a running container mounts the tasktmp and deletes nothing"
}

test_docker_mount_under_worktree_refuses() {
  local case_dir rc
  case_dir=$(make_case docker-worktree-refuses)
  write_meta "$case_dir"
  mkdir -p "$case_dir/wt/stand-dist"
  add_fake_docker "$case_dir"
  record_container_mounts "$case_dir" stand-9 "$case_dir/wt/stand-dist"
  set +e
  FM_FAKE_DOCKER_PS="stand-9" FM_FAKE_DOCKER_MOUNTS="$case_dir/docker-mounts" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "docker-mount-under-worktree: teardown should refuse while a running container mounts the worktree"
  assert_grep "stand-9" "$case_dir/stderr" "docker-mount-under-worktree: refusal does not name the dependent container"
  assert_present "$case_dir/tasktmp" "docker-mount-under-worktree: teardown removed the tasktmp it refused to guard"
  assert_present "$case_dir/wt" "docker-mount-under-worktree: teardown removed the worktree it refused to guard"
  assert_present "$case_dir/state/task-x1.meta" "docker-mount-under-worktree: teardown removed the task record it refused to guard"
  pass "teardown refuses while a running container mounts the worktree and deletes nothing"
}

test_docker_mount_elsewhere_allows() {
  local case_dir rc
  case_dir=$(make_case docker-elsewhere-allows)
  write_meta "$case_dir"
  add_fake_docker "$case_dir"
  record_container_mounts "$case_dir" stand-1 "/var/lib/elsewhere"
  set +e
  FM_FAKE_DOCKER_PS="stand-1" FM_FAKE_DOCKER_MOUNTS="$case_dir/docker-mounts" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "docker-mount-elsewhere: teardown should succeed when no container mounts the task roots"
  assert_no_grep "REFUSED" "$case_dir/stderr" "docker-mount-elsewhere: teardown refused an unrelated mount"
  assert_absent "$case_dir/tasktmp" "docker-mount-elsewhere: teardown left the tasktmp behind"
  assert_absent "$case_dir/state/task-x1.meta" "docker-mount-elsewhere: teardown left the task record behind"
  pass "teardown proceeds when no running container mounts the task roots"
}

test_docker_inspect_failure_refuses() {
  local case_dir rc
  case_dir=$(make_case docker-inspect-fails)
  write_meta "$case_dir"
  add_fake_docker "$case_dir"
  mkdir -p "$case_dir/docker-mounts"
  set +e
  FM_FAKE_DOCKER_PS="stand-1" FM_FAKE_DOCKER_MOUNTS="$case_dir/docker-mounts" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "docker-inspect-failure: teardown should refuse when a container cannot be inspected"
  assert_grep "REFUSED" "$case_dir/stderr" "docker-inspect-failure: refusal is not labeled REFUSED"
  assert_present "$case_dir/tasktmp" "docker-inspect-failure: teardown removed the tasktmp it could not prove free"
  assert_present "$case_dir/state/task-x1.meta" "docker-inspect-failure: teardown removed the task record it could not prove free"
  pass "teardown refuses fail-closed when a running container cannot be inspected"
}

add_fake_unreachable_docker() {
  local case_dir=$1
  cat > "$case_dir/fakebin/docker" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  ps)
    printf '%s\n' "${FM_FAKE_DOCKER_PS_ERROR:-permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock: dial unix /var/run/docker.sock: connect: permission denied}" >&2
    exit 1
    ;;
  *)
    exit 1 ;;
esac
SH
  chmod +x "$case_dir/fakebin/docker"
}

test_docker_daemon_permission_denied_proceeds() {
  local case_dir rc
  case_dir=$(make_case docker-daemon-denied)
  write_meta "$case_dir"
  add_fake_unreachable_docker "$case_dir"
  set +e
  FM_FAKE_DOCKER_PS_ERROR="permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock: Get \"http://%2Fvar%2Frun%2Fdocker.sock/v1.51/containers/json\": dial unix /var/run/docker.sock: connect: permission denied" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "docker-daemon-denied: teardown should proceed when the account cannot reach the docker daemon"
  assert_no_grep "REFUSED" "$case_dir/stderr" "docker-daemon-denied: teardown refused an unreachable daemon"
  assert_grep "note:" "$case_dir/stderr" "docker-daemon-denied: teardown printed no note about the unreachable daemon"
  assert_grep "docker" "$case_dir/stderr" "docker-daemon-denied: the note does not name docker"
  assert_absent "$case_dir/tasktmp" "docker-daemon-denied: teardown left the tasktmp behind"
  assert_absent "$case_dir/state/task-x1.meta" "docker-daemon-denied: teardown left the task record behind"
  pass "teardown proceeds with one note when the account cannot reach the docker daemon"
}

test_docker_daemon_not_running_proceeds() {
  local case_dir rc
  case_dir=$(make_case docker-daemon-stopped)
  write_meta "$case_dir"
  add_fake_unreachable_docker "$case_dir"
  set +e
  FM_FAKE_DOCKER_PS_ERROR="Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "docker-daemon-stopped: teardown should proceed when the docker daemon is not running"
  assert_no_grep "REFUSED" "$case_dir/stderr" "docker-daemon-stopped: teardown refused a stopped daemon"
  assert_grep "note:" "$case_dir/stderr" "docker-daemon-stopped: teardown printed no note about the stopped daemon"
  assert_absent "$case_dir/tasktmp" "docker-daemon-stopped: teardown left the tasktmp behind"
  assert_absent "$case_dir/state/task-x1.meta" "docker-daemon-stopped: teardown left the task record behind"
  pass "teardown proceeds with one note when the docker daemon is not running"
}

test_docker_daemon_api_unreachable_proceeds() {
  local case_dir rc
  case_dir=$(make_case docker-daemon-api-unreachable)
  write_meta "$case_dir"
  add_fake_unreachable_docker "$case_dir"
  set +e
  FM_FAKE_DOCKER_PS_ERROR="failed to connect to the docker API at unix:///var/run/docker.sock; check if the path is correct and if the daemon is running: dial unix /var/run/docker.sock: connect: no such file or directory" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "docker-daemon-api-unreachable: teardown should proceed when the docker API socket is missing"
  assert_no_grep "REFUSED" "$case_dir/stderr" "docker-daemon-api-unreachable: teardown refused a missing docker socket"
  assert_grep "note:" "$case_dir/stderr" "docker-daemon-api-unreachable: teardown printed no note about the unreachable daemon"
  assert_absent "$case_dir/tasktmp" "docker-daemon-api-unreachable: teardown left the tasktmp behind"
  assert_absent "$case_dir/state/task-x1.meta" "docker-daemon-api-unreachable: teardown left the task record behind"
  pass "teardown proceeds with one note when the docker API socket is missing"
}

test_docker_ps_unrelated_error_refuses() {
  local case_dir rc
  case_dir=$(make_case docker-ps-unrelated-refuses)
  write_meta "$case_dir"
  add_fake_unreachable_docker "$case_dir"
  set +e
  FM_FAKE_DOCKER_PS_ERROR="Error response from daemon: unexpected server failure while listing containers" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "docker-ps-unrelated: teardown should refuse when docker ps fails for another reason"
  assert_grep "REFUSED" "$case_dir/stderr" "docker-ps-unrelated: refusal is not labeled REFUSED"
  assert_grep "cannot be listed" "$case_dir/stderr" "docker-ps-unrelated: refusal does not say containers cannot be listed"
  assert_present "$case_dir/tasktmp" "docker-ps-unrelated: teardown removed the tasktmp it could not prove free"
  assert_present "$case_dir/wt" "docker-ps-unrelated: teardown removed the worktree it could not prove free"
  assert_present "$case_dir/state/task-x1.meta" "docker-ps-unrelated: teardown removed the task record it could not prove free"
  pass "teardown refuses fail-closed when docker ps fails for another reason"
}

test_local_apps_owner_pid_refuses() {
  local case_dir rc sleeper
  case_dir=$(make_case local-apps-refuses)
  write_meta "$case_dir"
  add_fake_local_apps "$case_dir"
  ( cd "$case_dir/tasktmp" && exec sleep 120 ) & sleeper=$!
  printf '%s:%s\n' "$sleeper" "$case_dir/tasktmp" > "$case_dir/lsof-cwd"
  printf '%s\n' "stand-demo port=3100 pid=$sleeper" > "$case_dir/registrations"
  set +e
  FM_FAKE_LSOF_CWD_FILE="$case_dir/lsof-cwd" \
  FM_FAKE_LOCAL_APPS_LIST_FILE="$case_dir/registrations" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  expect_code 1 "$rc" "local-apps-owner: teardown should refuse while a registration names a pid it would reap"
  assert_grep "REFUSED" "$case_dir/stderr" "local-apps-owner: refusal is not labeled REFUSED"
  assert_grep "$sleeper" "$case_dir/stderr" "local-apps-owner: refusal does not name the owner pid"
  assert_grep "--force" "$case_dir/stderr" "local-apps-owner: refusal names no --force escape hatch"
  assert_present "$case_dir/tasktmp" "local-apps-owner: teardown removed the tasktmp it refused to guard"
  assert_present "$case_dir/wt" "local-apps-owner: teardown removed the worktree it refused to guard"
  assert_present "$case_dir/state/task-x1.meta" "local-apps-owner: teardown removed the task record it refused to guard"
  pass "teardown refuses while a local-apps registration names a pid it would reap and deletes nothing"
}

test_local_apps_unrelated_pid_allows() {
  local case_dir rc
  case_dir=$(make_case local-apps-allows)
  write_meta "$case_dir"
  add_fake_local_apps "$case_dir"
  printf '%s\n' "stand-demo port=3100 pid=1" > "$case_dir/registrations"
  set +e
  FM_FAKE_LOCAL_APPS_LIST_FILE="$case_dir/registrations" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "local-apps-unrelated: teardown should succeed when no registration names a pid it would reap"
  assert_no_grep "REFUSED" "$case_dir/stderr" "local-apps-unrelated: teardown refused an unrelated registration"
  assert_absent "$case_dir/tasktmp" "local-apps-unrelated: teardown left the tasktmp behind"
  assert_absent "$case_dir/state/task-x1.meta" "local-apps-unrelated: teardown left the task record behind"
  pass "teardown proceeds when no local-apps registration names a pid it would reap"
}

test_force_deletes_despite_live_dependent() {
  local case_dir rc sleeper
  case_dir=$(make_case force-deletes)
  write_meta "$case_dir"
  mkdir -p "$case_dir/tasktmp/compose-cache"
  add_fake_docker "$case_dir"
  record_container_mounts "$case_dir" stand-1 "$case_dir/tasktmp/compose-cache"
  add_fake_local_apps "$case_dir"
  ( ( cd "$case_dir/tasktmp" && printf '%s' "$BASHPID" > "$case_dir/sleeper.pid" && exec sleep 120 ) & )
  for _ in $(seq 1 100); do
    if [ -s "$case_dir/sleeper.pid" ] && [ "$(ps -p "$(cat "$case_dir/sleeper.pid")" -o comm= 2>/dev/null | tr -d '[:space:]')" = sleep ]; then
      break
    fi
    sleep 0.1
  done
  sleeper=$(cat "$case_dir/sleeper.pid" 2>/dev/null || true)
  [ -n "${sleeper:-}" ] || fail "force: the fixture sleeper never started"
  printf '%s:%s\n' "$sleeper" "$case_dir/tasktmp" > "$case_dir/lsof-cwd"
  printf '%s\n' "stand-demo port=3100 pid=$sleeper" > "$case_dir/registrations"
  set +e
  FM_FAKE_DOCKER_PS="stand-1" FM_FAKE_DOCKER_MOUNTS="$case_dir/docker-mounts" \
  FM_FAKE_LSOF_CWD_FILE="$case_dir/lsof-cwd" \
  FM_FAKE_LOCAL_APPS_LIST_FILE="$case_dir/registrations" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  kill -KILL "$sleeper" 2>/dev/null || true
  if [ "$rc" -ne 0 ]; then
    fail "force: teardown should delete despite live dependents with --force: expected exit 0, got $rc; teardown stderr was: $(cat "$case_dir/stderr")"
  fi
  assert_absent "$case_dir/tasktmp" "force: teardown left the tasktmp behind despite --force"
  assert_absent "$case_dir/state/task-x1.meta" "force: teardown left the task record behind despite --force"
  pass "teardown with --force deletes despite live container and registration dependents"
}

test_absent_tools_behave_as_before() {
  local case_dir rc
  case_dir=$(make_case absent-tools)
  write_meta "$case_dir"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "absent-tools: teardown should succeed with no docker or local-apps installed"
  assert_no_grep "REFUSED" "$case_dir/stderr" "absent-tools: teardown refused with no tools installed"
  assert_absent "$case_dir/tasktmp" "absent-tools: teardown left the tasktmp behind"
  assert_absent "$case_dir/state/task-x1.meta" "absent-tools: teardown left the task record behind"
  pass "teardown behaves as before with no docker or local-apps installed"
}

fm_test_run test_docker_mount_under_tasktmp_refuses \
  test_docker_mount_under_worktree_refuses \
  test_docker_mount_elsewhere_allows \
  test_docker_inspect_failure_refuses \
  test_docker_daemon_permission_denied_proceeds \
  test_docker_daemon_not_running_proceeds \
  test_docker_daemon_api_unreachable_proceeds \
  test_docker_ps_unrelated_error_refuses \
  test_local_apps_owner_pid_refuses \
  test_local_apps_unrelated_pid_allows \
  test_force_deletes_despite_live_dependent \
  test_absent_tools_behave_as_before
