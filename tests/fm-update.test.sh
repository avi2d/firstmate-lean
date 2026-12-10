#!/usr/bin/env bash
# Tests for bin/fm-update.sh: fast-forward-only self-update of the running
# firstmate repo, which skips a dirty, wrong-branch, detached, or diverged
# checkout instead of forcing it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

UPDATE="$ROOT/bin/fm-update.sh"

fm_git_identity fmtest fmtest@example.com

TMP_ROOT=$(fm_test_tmproot fm-update-tests)

# Build a fresh world: a bare origin seeded with one commit, a firstmate repo
# clone checked out on main, and a home dir with state/ and data/. Echoes the
# world dir. Files seeded: AGENTS.md, README.md, bin/tool.sh, and an internal skill note.
new_world() {
  local name=$1 w
  w="$TMP_ROOT/$name"
  mkdir -p "$w/home/state" "$w/home/data" "$w/fakebin"
  # Fresh watcher beacon keeps fm-guard quiet.
  touch "$w/home/state/.last-watcher-beat"

  git init -q --bare "$w/origin.git"
  git -C "$w/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$w/origin.git" "$w/seed" 2>/dev/null

  printf 'v1\n' > "$w/seed/AGENTS.md"
  printf 'r1\n' > "$w/seed/README.md"
  mkdir -p "$w/seed/bin" "$w/seed/.agents/skills"
  printf 'echo a\n' > "$w/seed/bin/tool.sh"
  printf 's1\n' > "$w/seed/.agents/skills/note.md"
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm c1
  git -C "$w/seed" push -q origin main

  git clone -q "$w/origin.git" "$w/main"
  git -C "$w/main" remote set-head origin main >/dev/null 2>&1 || true

  printf '%s\n' "$w"
}

bump_origin() {
  local w=$1 mode=$2
  git -C "$w/seed" pull -q origin main >/dev/null 2>&1 || true
  printf 'r-%s\n' "$mode" >> "$w/seed/README.md"
  if [ "$mode" = instr ]; then
    printf 'v2\n' > "$w/seed/AGENTS.md"
    printf 'echo b\n' > "$w/seed/bin/tool.sh"
    printf 's2\n' > "$w/seed/.agents/skills/note.md"
  fi
  if [ "$mode" = bin ]; then
    printf 'echo b-%s\n' "$RANDOM" > "$w/seed/bin/tool.sh"
  fi
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm "bump-$mode"
  git -C "$w/seed" push -q origin main
}

run_update() {
  local w=$1
  shift
  PATH="$w/fakebin:$PATH" FM_ROOT_OVERRIDE="$w/main" FM_HOME="$w/home" "$UPDATE" "$@" 2>/dev/null
}

test_updates_main_by_single_parent_fast_forward() {
  local w out
  w=$(new_world t1)
  bump_origin "$w" instr

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: updated " "firstmate fast-forwarded"
  assert_contains "$out" "reread-firstmate: yes" "instruction change triggers reread"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$(git -C "$w/main" rev-parse origin/main)" ] \
    || fail "firstmate HEAD not at origin/main"
  [ "$(git -C "$w/main" symbolic-ref --short HEAD 2>/dev/null)" = "main" ] \
    || fail "firstmate left its default branch"
  [ "$(git -C "$w/main" rev-list --parents -n1 HEAD | wc -w | tr -d ' ')" -eq 2 ] \
    || fail "firstmate tip is not a single-parent fast-forward"
  pass "T1 main fast-forwards (single-parent) and signals a reread"
}

test_reread_gate_is_instruction_only() {
  local w out
  w=$(new_world t3)
  bump_origin "$w" readme

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: updated " "firstmate still advanced"
  assert_contains "$out" "reread-firstmate: no" "non-instruction change skips reread"
  pass "T3 a README-only advance skips the reread"
}

test_bin_only_advance_rereads() {
  local w out
  w=$(new_world t3b)
  bump_origin "$w" bin

  out=$(run_update "$w")

  assert_contains "$out" "reread-firstmate: yes" "a bin/ change is still an instruction-surface advance"
  pass "T3b a bin/-only advance signals a reread"
}

test_dirty_firstmate_skipped() {
  local w out before
  w=$(new_world t4)
  bump_origin "$w" instr
  printf 'uncommitted local edit\n' >> "$w/main/AGENTS.md"
  before=$(git -C "$w/main" rev-parse HEAD)

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: skipped: dirty working tree" "dirty checkout skipped"
  assert_contains "$out" "reread-firstmate: no" "no reread when firstmate was skipped"
  grep -q 'uncommitted local edit' "$w/main/AGENTS.md" \
    || fail "dirty edit was discarded"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$before" ] || fail "dirty firstmate HEAD moved"
  pass "T4 dirty firstmate skipped, local edit preserved"
}

test_seeded_marker_does_not_block_fast_forward() {
  local w out
  w=$(new_world marker)
  printf 'execution-route\n' > "$w/main/.fm-exec-home"
  bump_origin "$w" instr

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: updated " "the seeded marker must not block the update"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$(git -C "$w/seed" rev-parse HEAD)" \
    "the execution checkout did not reach the published commit"
  assert_equals "$(cat "$w/main/.fm-exec-home")" execution-route "the update changed the marker"
  pass "a seeded execution marker does not block a fast-forward"
}

test_marker_does_not_hide_other_untracked_work() {
  local w out before
  w=$(new_world marker-with-work)
  printf 'execution-route\n' > "$w/main/.fm-exec-home"
  mkdir "$w/main/aside-scratch"
  printf 'uncommitted work\n' > "$w/main/aside-scratch/notes"
  git -C "$w/main" config status.showUntrackedFiles no
  before=$(git -C "$w/main" rev-parse HEAD)
  bump_origin "$w" instr

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: skipped: dirty working tree" "untracked work must block the update"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$before" "the dirty execution checkout moved"
  assert_equals "$(cat "$w/main/aside-scratch/notes")" "uncommitted work" "the update changed the scratch file"
  pass "an execution marker cannot hide other untracked work"
}

test_diverged_firstmate_skipped() {
  local w out before
  w=$(new_world t5)
  printf 'fork work\n' > "$w/main/AGENTS.md"
  git -C "$w/main" add -A
  git -C "$w/main" commit -qm local-work
  before=$(git -C "$w/main" rev-parse HEAD)
  bump_origin "$w" instr

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: skipped: diverged from origin/main" "diverged checkout skipped"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$before" ] \
    || fail "diverged firstmate HEAD moved (unlanded work at risk)"
  pass "T5 diverged firstmate is skipped and its commit preserved"
}

seed_ten_line_agents() {
  local w=$1
  printf 'L%s\n' 1 2 3 4 5 6 7 8 9 10 > "$w/seed/AGENTS.md"
  git -C "$w/seed" add AGENTS.md
  git -C "$w/seed" commit -qm ten-lines
  git -C "$w/seed" push -q origin main
  git -C "$w/main" pull -q --ff-only origin main
}

commit_line_edits() {
  local dir=$1 msg=$2 edit line text
  shift 2
  for edit in "$@"; do
    line=${edit%%=*}
    text=${edit#*=}
    sed -i.bak "${line}s/.*/${text}/" "$dir/AGENTS.md"
    rm -f "$dir/AGENTS.md.bak"
  done
  git -C "$dir" add AGENTS.md
  git -C "$dir" commit -qm "$msg"
}

push_rewritten_upstream() {
  local w=$1
  commit_line_edits "$w/seed" rewritten-upstream 2=L2-local 9=L9-upstream
  git -C "$w/seed" push -q origin main
}

test_missing_write_tree_refuses() {
  local w out before real_git
  w=$(new_world t5e)
  seed_ten_line_agents "$w"
  commit_line_edits "$w/main" local-line 2=L2-local
  before=$(git -C "$w/main" rev-parse HEAD)
  push_rewritten_upstream "$w"
  real_git=$(command -v git)
  cat > "$w/fakebin/git" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = merge-tree ]; then
    echo "usage: git merge-tree <base-tree> <branch1> <branch2>" >&2
    exit 129
  fi
done
exec "$real_git" "\$@"
SH
  chmod +x "$w/fakebin/git"

  out=$(run_update "$w" --reconcile-redundant-root) || fail "the update crashed without merge-tree --write-tree: $out"

  assert_contains "$out" "firstmate: skipped: diverged from origin/main" \
    "a git lacking merge-tree --write-tree did not refuse"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$before" ] \
    || fail "the code root moved without a content proof"
  pass "T5e a git lacking merge-tree --write-tree refuses the divergence"
}

test_code_root_redundant_divergence() {
  local w out before
  w=$(new_world t5f)
  seed_ten_line_agents "$w"
  commit_line_edits "$w/main" local-line 2=L2-local
  before=$(git -C "$w/main" rev-parse HEAD)
  push_rewritten_upstream "$w"

  out=$(run_update "$w")
  assert_contains "$out" "firstmate: skipped: diverged from origin/main" \
    "an ordinary update moved a diverged code root"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$before" ] \
    || fail "an ordinary update moved a diverged code root"

  out=$(run_update "$w" --reconcile-redundant-root)
  assert_contains "$out" "firstmate: reconciled redundant divergence" \
    "the code root did not reconcile a divergence its target fully contains"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$(git -C "$w/main" rev-parse origin/main)" ] \
    || fail "the reconciled code root did not reach origin/main"
  [ "$(git -C "$w/main" symbolic-ref --short HEAD)" = main ] \
    || fail "the reconciled code root left its default branch"
  pass "T5f the code root reconciles a contained divergence only when asked"
}

test_code_root_unique_change_refused() {
  local w out before
  w=$(new_world t5g)
  seed_ten_line_agents "$w"
  commit_line_edits "$w/main" local-line 2=L2-local 5=L5-only-here
  before=$(git -C "$w/main" rev-parse HEAD)
  push_rewritten_upstream "$w"

  out=$(run_update "$w" --reconcile-redundant-root)

  assert_contains "$out" "firstmate: skipped: diverged from origin/main" \
    "a code root holding unique content was not refused"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$before" ] \
    || fail "a code root holding unique content was moved"
  pass "T5g a code root holding content the target lacks stays refused"
}

test_already_current_firstmate_is_idempotent() {
  local w out
  w=$(new_world t6)
  bump_origin "$w" instr
  run_update "$w" >/dev/null

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: already current" "firstmate already current"
  assert_contains "$out" "reread-firstmate: no" "no reread when nothing changed"
  pass "T6 a second update finds firstmate already current"
}

test_firstmate_wrong_branch_skipped() {
  local w out before
  w=$(new_world t9)
  bump_origin "$w" instr
  # Simulate firstmate mid-shipping its own change: not on the default branch.
  git -C "$w/main" checkout -q -b feature/wip
  before=$(git -C "$w/main" rev-parse HEAD)

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: skipped: on feature/wip, expected main" "off-default firstmate skipped"
  assert_contains "$out" "reread-firstmate: no" "no reread when firstmate was skipped"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$before" ] \
    || fail "skipped firstmate HEAD moved"
  pass "T9 firstmate off its default branch is skipped, not forced"
}

test_firstmate_detached_head_skipped() {
  local w out before
  w=$(new_world t10)
  bump_origin "$w" instr
  git -C "$w/main" checkout -q --detach HEAD
  before=$(git -C "$w/main" rev-parse HEAD)

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: skipped: detached HEAD, expected main" "detached firstmate skipped"
  assert_contains "$out" "reread-firstmate: no" "no reread when detached firstmate was skipped"
  [ "$(git -C "$w/main" rev-parse HEAD)" = "$before" ] \
    || fail "detached firstmate HEAD moved"
  pass "T10 firstmate detached HEAD is skipped"
}

test_primary_update_rebinds_local_watch() {
  local w before_hash after_hash out spec
  w=$(new_world t12)
  mkdir -p "$w/seed/bin"
  printf "#!/usr/bin/env bash\necho v1 >> \"\$1\"\n" > "$w/seed/bin/watched-action.sh"
  chmod +x "$w/seed/bin/watched-action.sh"
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm add-watched-action
  git -C "$w/seed" push -q origin main
  git -C "$w/main" pull -q origin main

  FM_ROOT_OVERRIDE="$w/main" FM_HOME="$w/home" "$ROOT/bin/fm-procevent-when.sh" \
    arm rebind-primary --interval 60 --stable 1 \
    --condition true --action "$w/main/bin/watched-action.sh" "$w/rebind.log" >/dev/null
  spec="$w/home/state/when/when-rebind-primary.spec"
  before_hash=$(grep '^action_sha256=' "$spec")

  printf "#!/usr/bin/env bash\necho v2 >> \"\$1\"\n" > "$w/seed/bin/watched-action.sh"
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm bump-watched-action
  git -C "$w/seed" push -q origin main

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: updated " "the primary still advanced"
  assert_contains "$out" "rebound: when-rebind-primary" "the primary self-update rebound its own locally armed watch"
  after_hash=$(grep '^action_sha256=' "$spec")
  [ "$before_hash" != "$after_hash" ] \
    || fail "the watch's trust binding was not refreshed to match the updated action bytes"
  pass "T12 a self-update rebinds a locally armed watch on the primary"
}

add_fork_carry() {
  local w=$1 carry
  git init -q --bare "$w/fork.git"
  git -C "$w/seed" pull -q origin main >/dev/null 2>&1 || true
  git -C "$w/seed" checkout -q -b carry-work
  printf 'carried\n' >> "$w/seed/AGENTS.md"
  printf 'echo carried\n' > "$w/seed/bin/tool.sh"
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm carried-fix
  git -C "$w/seed" push -q "$w/fork.git" carry-work:carry
  carry=$(git -C "$w/seed" rev-parse HEAD)
  git -C "$w/seed" checkout -q main
  git -C "$w/main" remote add fork "$w/fork.git"
  printf '%s\n' "$carry"
}

write_source() {
  mkdir -p "$1/home/config"
  printf '%s\n' "$2" > "$1/home/config/self-update-source"
}

test_self_update_source_follows_branch() {
  local w out carry
  w=$(new_world t13)
  carry=$(add_fork_carry "$w")
  # origin also moves, and that commit is NOT in the carry branch, so landing
  # on it would prove origin was used.
  bump_origin "$w" readme
  write_source "$w" "fork carry"

  out=$(run_update "$w")

  assert_contains "$out" "self-update source: fork carry" "the configured source is announced"
  assert_contains "$out" "firstmate: updated " "the primary advanced"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$carry" "the primary did not land on the configured branch"
  [ "$(git -C "$w/main" symbolic-ref --short HEAD 2>/dev/null)" = "main" ] \
    || fail "the primary left its default branch"
  assert_contains "$out" "reread-firstmate: yes" "the carried instruction change triggers a reread"

  # Removing the file returns to origin; the carried commit is not in origin, so
  # that path now reports divergence and moves nothing.
  rm "$w/home/config/self-update-source"
  out=$(run_update "$w")
  assert_not_contains "$out" "self-update source:" "an absent file must not announce a source"
  assert_contains "$out" "firstmate: skipped: diverged from origin/main" "without the file the origin path is used"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$carry" "the origin path moved a diverged primary"
  pass "T13 config/self-update-source moves the primary to that branch"
}

test_self_update_source_refuses_unusable_config() {
  local w before value rc err
  w=$(new_world t14)
  add_fork_carry "$w" >/dev/null
  bump_origin "$w" instr
  before=$(git -C "$w/main" rev-parse HEAD)

  for value in "nosuchremote carry" "fork" "fork carry extra" "fork bad..branch" $'fork carry\nfork other'; do
    write_source "$w" "$value"
    err=$(PATH="$w/fakebin:$PATH" \
      FM_ROOT_OVERRIDE="$w/main" FM_HOME="$w/home" "$UPDATE" 2>&1 >/dev/null)
    rc=$?
    [ "$rc" -ne 0 ] || fail "an unusable self-update source ($value) did not refuse"
    assert_contains "$err" "config/self-update-source" "the refusal ($value) must name the file"
    assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$before" "the primary moved despite an unusable source ($value)"
  done
  pass "T14 an unusable config/self-update-source refuses without falling back to origin"
}

test_self_update_source_rewrite_is_skipped() {
  local w out carry other
  w=$(new_world t15)
  carry=$(add_fork_carry "$w")
  write_source "$w" "fork carry"
  out=$(run_update "$w")
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$carry" "setup: the primary did not reach the branch"

  # Replace the branch with an unrelated line of history.
  git -C "$w/seed" checkout -q -b rewritten "$carry~1"
  printf 'other\n' >> "$w/seed/README.md"
  git -C "$w/seed" add -A
  git -C "$w/seed" commit -qm rewritten
  git -C "$w/seed" push -q -f "$w/fork.git" rewritten:carry
  other=$(git -C "$w/seed" rev-parse HEAD)

  out=$(run_update "$w")

  assert_contains "$out" "firstmate: skipped: diverged from refs/remotes/fork/carry" "a rewritten branch must be skipped"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$carry" "the primary was moved off its commit"
  assert_not_equals "$(git -C "$w/main" rev-parse HEAD)" "$other" "the primary was forced to the rewritten branch"
  pass "T15 a non-fast-forward self-update source is skipped, never forced"
}

new_remote_update_world() {
  local w
  w=$(new_world "$1")
  cp "$ROOT/.gitignore" "$w/seed/.gitignore"
  cp "$ROOT/bin/fm-update.sh" "$ROOT/bin/fm-ff-lib.sh" "$ROOT/bin/fm-exec-home-dirs.py" "$w/seed/bin/"
  printf '#!/bin/bash\nexit 0\n' > "$w/seed/bin/fm-procevent-when.sh"
  chmod +x "$w/seed/bin/fm-procevent-when.sh"
  bump_origin "$w" updater
  git -C "$w/main" pull -q --ff-only origin main
  git clone -q --no-local "$w/main" "$w/exec"
  printf 'exec-route\n' > "$w/exec/.fm-exec-home"
  mkdir -p "$w/exec/config" "$w/exec/worktrees"
  printf 'local settings\n' > "$w/exec/config/preferences"
  ln -s "$w/task-slot" "$w/exec/worktrees/task-name"
  printf -- '- exec-route - Fixture (host: fixture-ssh; root: %s; home: %s; scope: test; projects: none; added 2000-01-01)\n' \
    "$w/main" "$w/exec" > "$w/home/data/remote-homes.md"

  cat > "$w/fakebin/ssh" <<'PY'
#!/usr/bin/env python3
import base64
import os
import sys

args = sys.argv[1:]
while args[0] == "-o":
    args = args[2:]
sep, host, _, version, root, home, encoded = args
assert (sep, host, version) == ("--", "fixture-ssh", "1")
root, home = [os.fsdecode(base64.b64decode(path)) for path in (root, home)]
argv = [os.fsdecode(arg) for arg in base64.b64decode(encoded).split(b"\0")[:-1]]
assert argv[0] == "fm-update.sh"
env = dict(os.environ, FM_HOME=home, FM_ROOT_OVERRIDE=root, FM_REMOTE_JOB_ACTIVE="1")
os.execve(f"{root}/bin/{argv[0]}", argv, env)
PY
  chmod +x "$w/fakebin/ssh"
  printf '%s\n' "$w"
}

run_remote_update() {
  local w=$1
  FM_HOME="$w/home" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$w/home/data" \
    FM_SSH_BIN="$w/fakebin/ssh" "$UPDATE" --remote exec-route 2>&1
}

test_remote_update_refreshes_stale_code_root_before_execution_home() {
  local w out before tip
  w=$(new_remote_update_world route-update)
  before=$(git -C "$w/main" rev-parse HEAD)
  bump_origin "$w" instr
  tip=$(git -C "$w/seed" rev-parse HEAD)

  printf 'uncommitted code root work\n' > "$w/main/aside-work"
  if out=$(run_remote_update "$w"); then fail "dirty code root was accepted"; fi
  assert_contains "$out" "firstmate: skipped: dirty working tree" "expected the root's dirty verdict"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$before" "dirty code root moved"
  assert_equals "$(git -C "$w/exec" rev-parse HEAD)" "$before" "home moved despite root refusal"
  assert_equals "$(cat "$w/main/aside-work")" "uncommitted code root work" "root work was lost"
  mv "$w/main/aside-work" "$w/preserved-work"

  out=$(run_remote_update "$w") || fail "$out"
  assert_contains "$out" "exec-route: firstmate: updated " "stale code root was not refreshed"
  assert_contains "$out" "exec-route: execution home: updated " "execution home did not follow the code root"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$tip" "code root did not reach the published tip"
  assert_equals "$(git -C "$w/exec" rev-parse HEAD)" "$tip" "execution home did not reach the published tip"
  assert_equals "$(cat "$w/exec/AGENTS.md")" v2 "the merged content did not reach the execution home"
  assert_equals "$(cat "$w/exec/.fm-exec-home")" exec-route "the marker changed"
  assert_equals "$(cat "$w/exec/config/preferences")" "local settings" "the settings changed"
  [ -L "$w/exec/worktrees/task-name" ] || fail "the update removed a worktree link"

  chmod 775 "$w/exec/state"
  out=$(run_remote_update "$w") || fail "$out"
  assert_equals "$(perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$w/exec/state")" 700 \
    "an already-current update left the state directory group-writable"
  assert_contains "$out" "execution home: already current" "the same command did not converge"
  pass "a routed update refreshes the stale origin before advancing its seeded home"
}

test_remote_update_refuses_a_diverged_home_and_mismatched_origin() {
  local w out before tip
  w=$(new_remote_update_world route-refuse)
  printf 'unlanded home work\n' > "$w/exec/local-work"
  git -C "$w/exec" add local-work
  git -C "$w/exec" commit -qm local-work
  before=$(git -C "$w/exec" rev-parse HEAD)
  bump_origin "$w" readme
  tip=$(git -C "$w/seed" rev-parse HEAD)

  if out=$(run_remote_update "$w"); then fail "the diverged execution checkout was accepted"; fi
  assert_contains "$out" "execution home: skipped: diverged" "expected a divergence refusal"
  assert_equals "$(git -C "$w/main" rev-parse HEAD)" "$tip" "the clean code root did not advance"
  assert_equals "$(git -C "$w/exec" rev-parse HEAD)" "$before" "the unlanded commit was discarded"
  assert_equals "$(cat "$w/exec/local-work")" "unlanded home work" "the unlanded content was discarded"

  git -C "$w/exec" remote set-url origin "$w/origin.git"
  if out=$(run_remote_update "$w"); then fail "the mismatched origin was accepted"; fi
  assert_contains "$out" "origin does not match the route's code root" "expected an origin refusal"
  assert_equals "$(git -C "$w/exec" rev-parse HEAD)" "$before" "the mismatched origin moved the execution checkout"
  pass "a routed update refuses unlanded commits and origins outside the selected route"
}

prepare_local_updates() {
  local w=$1
  cp "$ROOT/.gitignore" "$w/seed/.gitignore"
  bump_origin "$w" seed
  git -C "$w/main" pull -q --ff-only origin main
  git clone -q "$w/origin.git" "$w/owner home"
  git clone -q "$w/origin.git" "$w/unlisted"
  mkdir -p "$w/main/state" "$w/owner home/state"
  printf 'one %s\ntwo %s\n' "$w/owner home" "$w/owner home" > "$w/owners"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$w/fakebin/gh"
  chmod +x "$w/fakebin/gh"
}

run_update_bootstrap() {
  local w=$1
  printf '%s\n' "$$" > "$w/main/state/.lock"
  PATH="$w/fakebin:$PATH" FM_BOOTSTRAP_NETWORK=only FM_BOOTSTRAP_NETWORK_LOCK_PID=$$ \
    FM_HOME="$w/main" FM_ROOT_OVERRIDE="$w/main" FM_PROJECT_OWNERS_FILE="$w/owners" \
    "$ROOT/bin/fm-bootstrap.sh"
}

test_startup_updates_all_listed_homes_but_does_not_replace_local_work() {
  local w out tip old pending diverged
  w=$(new_world auto-startup)
  prepare_local_updates "$w"
  old=$(git -C "$w/main" rev-parse HEAD)
  printf 'preserve this edit\n' >> "$w/owner home/AGENTS.md"
  git clone -q "$w/origin.git" "$w/diverged"
  git -C "$w/diverged" commit -q --allow-empty -m local
  diverged=$(git -C "$w/diverged" rev-parse HEAD)
  printf 'three %s\n' "$w/diverged" >> "$w/owners"
  bump_origin "$w" instr
  tip=$(git -C "$w/seed" rev-parse HEAD)
  out=$(PATH="$w/fakebin:$PATH" FM_BOOTSTRAP_NETWORK=only FM_HOME="$w/main" FM_ROOT_OVERRIDE="$w/main" \
    FM_PROJECT_OWNERS_FILE="$w/owners" "$ROOT/bin/fm-bootstrap.sh") || fail "$out"
  assert_equals "$old" "$(git -C "$w/main" rev-parse HEAD)" "unlocked bootstrap moved the checkout"
  out=$(run_update_bootstrap "$w") || fail "$out"
  assert_equals "$tip" "$(git -C "$w/main" rev-parse HEAD)" "startup did not update its own checkout"
  assert_equals "$old" "$(git -C "$w/owner home" rev-parse HEAD)" "startup moved a dirty owner checkout"
  assert_equals "$old" "$(git -C "$w/unlisted" rev-parse HEAD)" "startup moved an unlisted clone"
  assert_equals "$diverged" "$(git -C "$w/diverged" rev-parse HEAD)" "startup moved a diverged checkout"
  pending=$(FM_HOME="$w/diverged" "$ROOT/bin/fm-inbox.sh" list)
  assert_contains "$pending" "skipped: diverged from origin/main" "the diverged home received no refusal"
  assert_grep 'preserve this edit' "$w/owner home/AGENTS.md" "startup lost local instructions"
  pending=$(FM_HOME="$w/owner home" "$ROOT/bin/fm-inbox.sh" list)
  assert_contains "$pending" "skipped: dirty working tree" "the affected supervisor received no refusal"
  pending=$(FM_HOME="$w/main" "$ROOT/bin/fm-inbox.sh" list)
  assert_not_contains "$pending" "skipped: dirty working tree" "the refusal went to the wrong home"
  git -C "$w/owner home" restore AGENTS.md
  run_update_bootstrap "$w" >/dev/null || fail "the next update sweep failed"
  assert_equals "$tip" "$(git -C "$w/owner home" rev-parse HEAD)" "startup never caught up the listed owner"
  pass "the startup sweep advances registered clean checkouts and leaves local work alone"
}

test_idle_heartbeat_updates_a_home_without_a_supervisor_turn() {
  local w tip pid i=0
  w=$(new_world auto-heartbeat)
  prepare_local_updates "$w"
  fm_test_track_watcher_state "$w/main/state"
  cp "$w/fakebin/gh" "$w/fakebin/herdr"
  bump_origin "$w" readme
  tip=$(git -C "$w/seed" rev-parse HEAD)
  PATH="$w/fakebin:$PATH" FM_HOME="$w/main" FM_ROOT_OVERRIDE="$w/main" FM_STATE_OVERRIDE="$w/main/state" \
    FM_PROJECT_OWNERS_FILE="$w/owners" FM_BACKEND=herdr FM_POLL=1 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=1 FM_HEARTBEAT_MAX=1 "$ROOT/bin/fm-watch.sh" > "$w/heartbeat.out" 2>&1 &
  pid=$!
  while [ "$i" -lt 200 ]; do
    if [ -s "$w/main/state/.heartbeat-streak" ] \
      && [ "$(git -C "$w/owner home" rev-parse HEAD)" = "$tip" ] \
      && [ "$(git -C "$w/main" rev-parse HEAD)" = "$tip" ]; then
      break
    fi
    kill -0 "$pid" 2>/dev/null || fail "watcher exited: $(cat "$w/heartbeat.out")"
    sleep 0.1
    i=$((i + 1))
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  assert_equals "$tip" "$(git -C "$w/main" rev-parse HEAD)" "idle heartbeat left its own checkout behind"
  assert_equals "$tip" "$(git -C "$w/owner home" rev-parse HEAD)" "idle heartbeat left the owning home behind"
  [ -s "$w/main/state/.heartbeat-streak" ] || fail "the test did not observe an idle heartbeat"
  pass "the absorbed heartbeat still updates both home checkouts"
}

test_migrate_refuses_silent_deletion_of_a_differing_old_file() {
  local home data config err old2 new2
  home="$TMP_ROOT/migrate-rename/home"
  data="$home/data"
  config="$home/config"
  mkdir -p "$data" "$config"

  # Old name only: the copy lands on the new name and the old name goes.
  printf 'same-person\n' > "$data/captain.md"
  # Same content on both names: the old name goes, the new name stays.
  printf 'same-harness\n' > "$config/crew-harness"
  printf 'same-harness\n' > "$config/worker-harness"
  # New name only: nothing happens and nothing warns.
  printf 'only-new\n' > "$config/worker-exclude-tools"
  # Different content on both names: both stay, the new name wins, and one
  # warning names the pair.
  old2="$config/crew-dispatch.json"
  new2="$config/worker-dispatch.json"
  printf '{"old":true}\n' > "$old2"
  printf '{"new":true}\n' > "$new2"

  err=$(FM_HOME="$home" "$UPDATE" --migrate-only 2>&1 >/dev/null) \
    || fail "migrate-only refused a plain home: $err"

  assert_equals 'same-person' "$(cat "$data/person.md")" "the old person file did not copy"
  assert_absent "$data/captain.md" "a copied old name survived beside its identical copy"
  assert_absent "$config/crew-harness" "an identical old name survived beside the new name"
  assert_equals 'same-harness' "$(cat "$config/worker-harness")" "the identical new name changed"
  assert_equals 'only-new' "$(cat "$config/worker-exclude-tools")" "the lone new name changed"
  assert_not_contains "$err" "crew-exclude-tools" "a quiet pair still warned"
  assert_equals '{"new":true}' "$(cat "$new2")" "the differing new name was overwritten"
  assert_present "$old2" "a differing old file was deleted silently"
  assert_contains "$err" "$old2" "the differing-pair warning omitted the old path"
  assert_contains "$err" "$new2" "the differing-pair warning omitted the new path"
  [ "$(printf '%s\n' "$err" | grep -c -- "$old2")" -eq 1 ] \
    || fail "the differing pair warned more than once: $err"
  pass "rename migration collapses identical names and keeps differing pairs with one warning"
}

test_automatic_update_visits_registered_execution_routes() {
  local w out tip
  w=$(new_remote_update_world route-auto)
  bump_origin "$w" instr
  tip=$(git -C "$w/seed" rev-parse HEAD)
  out=$(FM_HOME="$w/home" FM_ROOT_OVERRIDE="$ROOT" FM_PROJECT_OWNERS_FILE="$w/owners" \
    FM_SSH_BIN="$w/fakebin/ssh" "$ROOT/bin/fm-auto-update.sh") || fail "$out"
  assert_equals "$tip" "$(git -C "$w/main" rev-parse HEAD)" "the sweep left the code root behind"
  assert_equals "$tip" "$(git -C "$w/exec" rev-parse HEAD)" "the sweep left the seeded execution home behind"
  pass "the automatic sweep refreshes the registered remote root and execution checkout"
}

test_migrate_refuses_silent_deletion_of_a_differing_old_file
test_startup_updates_all_listed_homes_but_does_not_replace_local_work
test_idle_heartbeat_updates_a_home_without_a_supervisor_turn
test_automatic_update_visits_registered_execution_routes
test_updates_main_by_single_parent_fast_forward
test_reread_gate_is_instruction_only
test_bin_only_advance_rereads
test_dirty_firstmate_skipped
test_seeded_marker_does_not_block_fast_forward
test_marker_does_not_hide_other_untracked_work
test_diverged_firstmate_skipped
test_missing_write_tree_refuses
test_code_root_redundant_divergence
test_code_root_unique_change_refused
test_already_current_firstmate_is_idempotent
test_firstmate_wrong_branch_skipped
test_firstmate_detached_head_skipped
test_primary_update_rebinds_local_watch
test_self_update_source_follows_branch
test_self_update_source_refuses_unusable_config
test_self_update_source_rewrite_is_skipped
test_remote_update_refreshes_stale_code_root_before_execution_home
test_remote_update_refuses_a_diverged_home_and_mismatched_origin
