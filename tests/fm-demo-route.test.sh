#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

export FM_HOME
FM_HOME=$(fm_test_tmproot demo-route)
mkdir -p "$FM_HOME/state" "$FM_HOME/tools"
printf 'kind=ship\n' > "$FM_HOME/state/task.meta"
status="$FM_HOME/state/task.status"

cat > "$FM_HOME/tools/local-apps" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" >> "$FM_HOME/registration"
[ "$#" -eq 6 ]
[ "$1" = register ] && [ "$3" = --port ] && [ "$5" = --pid ]
printf 'registered %s on worker port %s: http://%s.localhost:8090/\n' "$2" "$4" "$2"
if [ "${DEMO_TEST_WARN:-0}" = 1 ]; then
  printf 'route failed to start\n' >&2
fi
SH
chmod +x "$FM_HOME/tools/local-apps"

route() {
  PATH="$FM_HOME/tools:$PATH" "$ROOT/bin/fm-demo-route.sh" task
}

write_handoff() {
  printf 'working [at=42]: demo name=%s port=%s pid=%s path=%s\n' "$1" "$2" "$$" "$3"
}

test_uses_latest_handoff_instead_of_old_port_or_root_path() {
  {
    write_handoff stale 3100 /
    write_handoff current 3200 /preview/demo%20page/
    printf 'working [at=43]: unrelated work\n'
  } > "$status"
  [ "$(route)" = http://current.localhost:8090/preview/demo%20page/ ] || fail "wrong demo URL"
  printf '%s\n' register current --port 3200 --pid "$$" | cmp - "$FM_HOME/registration" \
    || fail "wrong registration arguments"
  pass "registers only the latest handoff and preserves its path"
}

test_rejects_invalid_latest_port_instead_of_registering_stale_demo() {
  {
    write_handoff stale 3100 /
    write_handoff current 65536 /
  } > "$status"
  : > "$FM_HOME/registration"
  if route > "$FM_HOME/out" 2> "$FM_HOME/err"; then fail "out-of-range port accepted"; fi
  [ ! -s "$FM_HOME/out" ] && [ ! -s "$FM_HOME/registration" ] || fail "invalid handoff caused a registration"
  grep -Fq 'outside 1-65535' "$FM_HOME/err" || fail "missing port diagnostic"
  pass "refuses an out-of-range latest handoff without using the old demo"
}

test_rejects_registration_warning_instead_of_printing_a_link() {
  write_handoff current 3200 /preview/ > "$status"
  if DEMO_TEST_WARN=1 route > "$FM_HOME/out" 2> "$FM_HOME/err"; then fail "route warning accepted"; fi
  [ ! -s "$FM_HOME/out" ] || fail "printed a URL for a failed route"
  grep -Fq 'route failed to start' "$FM_HOME/err" || fail "dropped the gateway warning"
  pass "does not print a URL when the tool warns despite exiting zero"
}

test_reports_missing_local_apps_instead_of_emitting_a_link() {
  local bin="$FM_HOME/empty-path" bash_bin
  bash_bin=$(command -v bash)
  mkdir -p "$bin"
  ln -s "$(command -v dirname)" "$bin/dirname"
  ln -s "$(command -v awk)" "$bin/awk"
  write_handoff current 3200 / > "$status"
  if PATH="$bin" "$bash_bin" "$ROOT/bin/fm-demo-route.sh" task > "$FM_HOME/out" 2> "$FM_HOME/err"; then
    fail "missing local-apps accepted"
  fi
  [ ! -s "$FM_HOME/out" ] || fail "printed a URL without local-apps"
  grep -Fq 'local-apps is missing on the worker machine' "$FM_HOME/err" || fail "missing local-apps diagnostic"
  pass "refuses clearly when local-apps is not installed"
}

fm_test_run test_uses_latest_handoff_instead_of_old_port_or_root_path \
  test_rejects_invalid_latest_port_instead_of_registering_stale_demo \
  test_rejects_registration_warning_instead_of_printing_a_link \
  test_reports_missing_local_apps_instead_of_emitting_a_link
