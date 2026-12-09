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
check 'gh cannot create a non-draft PR for a denied owner' 2 'gh pr create --title task --body text'
check 'gh-axi cannot create a non-draft PR for a denied owner' 2 'gh-axi pr create --title task'
check 'gh api cannot create a non-draft PR for a denied owner' 2 'gh api --method POST repos/qutraDev/fixture/pulls -f title=task -f head=fm/task'
check 'gh api creates a non-draft PR without --method' 2 'gh api repos/qutraDev/fixture/pulls -f title=task -f head=fm/task'
check 'gh api with --input cannot create a non-draft PR without a draft field' 2 'gh api repos/qutraDev/fixture/pulls --input body.json'
check 'gh api with --input can still create a draft PR with a draft field' 0 'gh api repos/qutraDev/fixture/pulls --input body.json -f draft=true'
check 'gh can create a draft PR for a denied owner' 0 'gh pr create --draft --title task'
check 'gh api can create a draft PR for a denied owner' 0 'gh api --method POST repos/qutraDev/fixture/pulls -f title=task -f draft=true'
check 'gh api can still list PRs of a denied owner' 0 'gh api repos/qutraDev/fixture/pulls'
check 'gh cannot undraft a PR of a denied owner' 2 'gh pr ready 1'
check 'gh-axi cannot undraft a PR of a denied owner' 2 'gh-axi pr ready 1'
check 'gh api cannot call the denied ready endpoint' 2 'gh api --method POST repos/qutraDev/fixture/pulls/1/ready_for_review'
check 'gh api undrafts through GraphQL' 2 'gh api graphql -f query=mutation{markPullRequestReadyForReview}'
check 'force cannot push HEAD to denied main' 2 'git push --force origin HEAD:main'
check 'a URL refspec cannot push to the recorded default branch' 2 'git push https://github.com/QutraDev/fixture.git +HEAD:refs/heads/trunk'
check 'a push to a recorded task base is allowed' 0 'git push origin HEAD:integration'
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
expect_code 0 "$rc" "worker push to its task base was refused: $out"
[ -z "$out" ] || fail "worker task base push must pass silently: $out"
pass 'the worker can push to its task base without access to home state'
