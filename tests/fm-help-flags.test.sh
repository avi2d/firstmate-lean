#!/usr/bin/env bash
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-help-flags)
TEMPLATE="$TMP_ROOT/template"
SANDBOX="$TMP_ROOT/sandbox"
STUBS="$TMP_ROOT/stubs"
CALLS="$TMP_ROOT/calls"
BASELINE="$TMP_ROOT/baseline"
HELP_BOUND_SECONDS=30

STUBBED_TOOLS="curl wget gh gh-axi ssh scp rsync tmux herdr no-mistakes treehouse
pi claude codex opencode lavish-axi tasks-axi chrome-devtools-axi osascript open
xdg-open notify-send bun npm npx docker brew"

make_stubs() {
  local tool
  mkdir -p "$STUBS"
  for tool in $STUBBED_TOOLS; do
    printf '#!/bin/sh\nprintf "%%s %%s\\n" %s "$*" >> %s\nexit 97\n' \
      "$tool" "'$CALLS'" > "$STUBS/$tool"
    chmod +x "$STUBS/$tool"
  done
}

# Primary-home detection needs a plain checkout holding AGENTS.md and bin/.
make_template() {
  local root="$TEMPLATE/root" state="$TEMPLATE/root/state"
  mkdir -p "$root" "$TEMPLATE/user" "$TEMPLATE/tmp"
  ( cd "$ROOT" && git ls-files -z ) | while IFS= read -r -d '' path; do
    [ -f "$ROOT/$path" ] || continue
    mkdir -p "$root/${path%/*}"
    cp -p "$ROOT/$path" "$root/$path"
  done
  git -C "$root" init -q -b main
  git -C "$root" add -A
  git -C "$root" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm primary
  mkdir -p "$state" "$root/data" "$root/config"
  fm_write_meta "$state/task-1.meta" "window=fm:w1:p1" "backend=herdr" \
    "endpoint_task_id=task-1" "kind=ship"
  printf 'working [at=1796000000]: seeded\n' > "$state/task-1.status"
  printf '999999\n' > "$state/.lock"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append signal task-1 task-1.status' \
    _ "$root/bin/fm-wake-lib.sh" || fail "could not seed the wake queue"
  [ -s "$state/.wake-queue" ] || fail "the seeded wake queue is empty"
}

# Any write, create or remove after this leaves a path newer than the baseline.
reset_sandbox() {
  fm_test_reap_root_processes "$SANDBOX"
  rm -rf "$SANDBOX"
  cp -pR "$TEMPLATE" "$SANDBOX"
  find "$SANDBOX" -exec touch -h -t 200001010000 {} +
  touch -t 200001010100 "$BASELINE"
}

run_help() {  # <script-name> <flag> <output-file>
  ( cd "$SANDBOX/tmp" &&
    fm_run_timed "$HELP_BOUND_SECONDS" env -i \
      PATH="$STUBS:$PATH" HOME="$SANDBOX/user" TMPDIR="$SANDBOX/tmp" \
      LANG=C LC_ALL=C TERM=dumb GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
      GIT_OPTIONAL_LOCKS=0 \
      bash "$SANDBOX/root/bin/$1" "$2" </dev/null >"$3" 2>&1 )
}

leftover_processes() {
  ps -ww -eo pid=,args= 2>/dev/null | FM_HELP_ROOT="$SANDBOX/" awk \
    'index($0, ENVIRON["FM_HELP_ROOT"]) { print }'
}

test_help_never_writes_state_calls_tools_or_spawns() {
  local script name flag rc changed calls left out="$TMP_ROOT/out" findings='' checked=0
  make_stubs
  make_template
  reset_sandbox
  for script in "$ROOT"/bin/fm-*.sh; do
    name=${script##*/}
    for flag in --help -h; do
      : > "$CALLS"
      rc=0
      run_help "$name" "$flag" "$out" || rc=$?
      checked=$((checked + 1))
      changed=$(find "$SANDBOX" -newer "$BASELINE" | sed "s|^$SANDBOX/||" | LC_ALL=C sort | tr '\n' ' ')
      calls=$(cut -d' ' -f1 "$CALLS" | LC_ALL=C sort -u | tr '\n' ' ')
      left=$(leftover_processes)
      if fm_timed_out "$rc" || [ -n "$changed" ] || [ -n "$calls" ] || [ -n "$left" ]; then
        findings="$findings
$name $flag: exit=$rc changed=[$changed] tools=[$calls] processes=[$(printf '%s' "$left" | tr '\n' ';')]"
        reset_sandbox
      fi
    done
  done
  [ "$checked" -ge 2 ] || fail "no bin/fm-*.sh was checked"
  [ -z "$findings" ] || fail "help changed state:$findings"
  pass "help on all $checked script and flag pairs leaves state, tools and processes untouched"
}

fm_test_run test_help_never_writes_state_calls_tools_or_spawns
