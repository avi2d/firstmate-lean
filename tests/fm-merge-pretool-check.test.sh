#!/usr/bin/env bash
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-merge-pretool-check)
CONFIG="$TMP_ROOT/config"
STATE="$TMP_ROOT/state"
REPO="$TMP_ROOT/project"
CHECKER="$ROOT/bin/fm-merge-pretool-check.sh"
mkdir -p "$CONFIG" "$STATE"
fm_git_identity fmtest fmtest@example.invalid
fm_git_init_commit "$REPO"
git -C "$REPO" remote add origin git@github.com:QutraDev/fixture.git
git -C "$REPO" remote add allowed https://github.com/TestAllowedOrg/fixture.git
git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
printf 'project=%s\nbase_branch=integration\n' "$REPO" > "$STATE/task.meta"

check() {
  local name=$1 expected=$2 command=$3 rc=0 out
  out=$(bash "$CHECKER" --command "$command" "$CONFIG" "$STATE" "$REPO" 2>&1) || rc=$?
  expect_code "$expected" "$rc" "$name: $out"
  if [ "$expected" = 2 ]; then
    [[ "$out" == *'permissionDecision":"deny"'* && "$out" == *'merge-denied-owners'* ]] ||
      fail "$name: missing refusal reason: $out"
  elif [ -n "$out" ]; then
    fail "$name: expected silent pass: $out"
  fi
  pass "$name"
}

check 'an absent list does not block a merge' 0 'gh pr merge 1'
printf '\n# next line is the owner\nQuTRaDeV\n' > "$CONFIG/merge-denied-owners"
check 'gh cannot merge by PR number in a denied checkout' 2 'gh pr merge 1'
check 'gh-axi cannot merge a denied owner with an explicit --repo' 2 'gh-axi pr merge --repo=github.com/qutradev/fixture 1'
check 'an explicit denied PR URL cannot be merged' 2 'gh pr merge https://github.com/QutraDev/fixture/pull/1'
check 'gh api cannot call the denied merge endpoint even with GET' 2 'gh api -XGET repos/qutraDev/fixture/pulls/1/merge'
check 'gh api cannot hide a denied owner in a route placeholder' 2 'gh api --method PUT repos/{owner}/{repo}/pulls/1/merge'
check 'curl cannot PUT to the denied merge endpoint' 2 'curl -XPUT --url=https://api.github.com/repos/qutraDev/fixture/pulls/1/merge'
check 'curl cannot use upload syntax to PUT to the denied merge endpoint' 2 'curl -T payload https://api.github.com/repos/qutraDev/fixture/pulls/1/merge'
check 'Wget cannot PUT to the denied merge endpoint' 2 'wget --method=PUT https://api.github.com/repos/qutraDev/fixture/pulls/1/merge'
check 'HTTPie cannot PUT to the denied merge endpoint' 2 'http PUT https://api.github.com/repos/qutraDev/fixture/pulls/1/merge'
check 'force cannot push HEAD to denied main' 2 'git push --force origin HEAD:main'
check 'a URL refspec cannot push to the recorded default branch' 2 'git push https://github.com/QutraDev/fixture.git +HEAD:refs/heads/trunk'
check 'an explicit refspec cannot push to the recorded task base' 2 'git push origin HEAD:integration'
check 'a matching push cannot update every denied branch' 2 'git push origin :'
check 'a Git config override still resolves the push owner' 2 'git -c remote.allowed.pushurl=git@github.com:qutraDev/fixture.git push allowed HEAD:main'
check 'a nested shell cannot merge a denied PR' 2 'bash -c "gh pr merge -R qutraDev/fixture 1"'
check 'an allowed owner can merge from a denied checkout' 0 'gh pr merge -R TestAllowedOrg/fixture 1'
check 'an allowed PR URL can merge from a denied checkout' 0 'gh pr merge https://github.com/TestAllowedOrg/fixture/pull/1'
check 'an allowed owner can push to main' 0 'git push allowed HEAD:main'
check 'a denied owner can still receive task branches' 0 'git push origin HEAD:fm/task'
check 'a denied owner can still use read-only HTTP outside gh api' 0 'curl https://api.github.com/repos/qutraDev/fixture/pulls/1/merge'

rc=0
out=$(FM_MERGE_POLICY_OWNERS=qutradev bash "$CHECKER" --worker-command \
  'git push origin HEAD:integration' "$CONFIG" "$REPO" "$REPO" integration 2>&1) || rc=$?
expect_code 2 "$rc" "worker task base was not protected: $out"
assert_contains "$out" 'push to protected branch integration' 'worker refusal must name the task base'
pass 'the worker cannot push to its task base without access to home state'

rc=0
out=$(FM_MERGE_POLICY_OWNERS=qutradev FM_MERGE_POLICY_DRAFT_BASE=integration bash "$CHECKER" --worker-command \
  'git push origin HEAD:integration' "$CONFIG" "$REPO" "$REPO" integration 2>&1) || rc=$?
expect_code 0 "$rc" "guard refuses a fast-forward push to the open draft PR head branch: $out"
[ -z "$out" ] || fail "guard refuses a fast-forward push to the open draft PR head branch: unexpected output: $out"
pass 'guard refuses a fast-forward push to the open draft PR head branch'

rc=0
out=$(FM_MERGE_POLICY_OWNERS=qutradev FM_MERGE_POLICY_DRAFT_BASE=integration bash "$CHECKER" --worker-command \
  'git push --force origin HEAD:integration' "$CONFIG" "$REPO" "$REPO" integration 2>&1) || rc=$?
expect_code 2 "$rc" "guard allows a force push to the open draft PR head branch: $out"
assert_contains "$out" 'push to protected branch integration' 'a force push refusal must name the branch'
pass 'guard allows a force push to the open draft PR head branch'

check 'guard allows undrafting a merge-denied pull request' 2 'gh pr ready 1'

printf 'project=%s\nbase_branch=integration\nbase_draft_pr_head=integration\n' "$REPO" > "$STATE/reels.meta"
check 'a fast forward push to the recorded draft pull request head is allowed' 0 'git push origin HEAD:integration'
