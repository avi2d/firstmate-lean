#!/usr/bin/env bash
# Review a crewmate branch against the authoritative base.
#
# Pooled project clones do not keep their local default branch current, so this
# helper compares remote-backed projects against origin/<default> after fetching
# the default branch, and projects with no origin remote against the local
# default branch.
# A task whose meta records base_branch= (bin/fm-spawn.sh) compares against
# origin/<base_branch> instead of the default branch.
# A home that creates config/spawn-base-primary-checkout, where bin/fm-spawn.sh
# can start a local-only ship or a scout from the primary checkout's <default>,
# instead anchors a remote-backed task without base_branch= on the branch it
# delivers to. A publishing mode (bin/fm-dod-lib.sh fm_mode_publishes) keeps
# origin/<default>, which its pull request targets, so everything that pull
# request would carry stays in the review. A local-only ship or a scout is
# compared against whichever of the local <default> and origin/<default> meets
# the branch later, the one whose merge base with it descends from the other's:
# that follows a branch planted on, or rebased onto, the local <default> without
# listing other tasks' local landings as its own, and keeps origin/<default> for
# a branch planted there because the local <default> trailed or diverged from
# it. Equal merge bases anchor on the local <default>, as does a local <default>
# that already contains the branch, whose empty review says why; two unrelated
# merge bases are reported and anchor there too.
# When state/<id>.meta records pr= as a GitHub pull-request URL, a Forgejo
# pull-request URL (addressed /pulls/<n> but served by the instance as the
# same refs/pull/<n>/head ref), or a bare number for an open PR, the compare
# side is ALWAYS a freshly fetched
# refs/pull/<n>/head by default so review stays current after no-mistakes fix
# rounds push to the PR. A recorded pr_head= is only a fallback when fetch fails
# (stale recorded SHAs must never win over a reachable remote PR head). If
# neither PR head can be resolved, fall back to the local branch with a warning.
# A GitLab merge request and a Gerrit change expose no comparable ref and record
# no pr_head, so a task recording one always takes that warning path;
# docs/architecture.md owns that fallback. Without pr=, compare the task's
# immutable ship branch recorded in state/<id>.meta ("fm/<id>" for records
# created before that field existed), or the worktree's checked-out branch when
# that branch does not exist in the worktree. A recorded branch that is not a
# valid git branch name is refused instead of taking that fallback, the same
# refusal fm-merge-local.sh applies, so a corrupt meta record can never turn a
# review into a diff of the wrong content.
# Usage: fm-review-diff.sh <task-id> [--stat]
#   --stat prints only the stat summary; default prints stat summary plus full diff.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

usage() {
  echo "usage: fm-review-diff.sh <task-id> [--stat]" >&2
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
  exit 0
fi
"$FM_ROOT/bin/fm-guard.sh" || true

ID=${1:-}
[ -n "$ID" ] || { usage; exit 1; }
STAT_ONLY=false
case "${2:-}" in
  '') ;;
  --stat) STAT_ONLY=true ;;
  *) usage; exit 1 ;;
esac
[ $# -le 2 ] || { usage; exit 1; }

# shellcheck source=bin/fm-review-refs-lib.sh
. "$SCRIPT_DIR/fm-review-refs-lib.sh"
fm_review_resolve_refs "$ID"

echo "diff base: $BASE"
if git -C "$WT" diff --quiet "$BASE_SHA...$HEAD_SHA" --; then
  echo "no changes vs $BASE"
  exit 0
fi

git -C "$WT" diff --stat "$BASE_SHA...$HEAD_SHA" --
if ! "$STAT_ONLY"; then
  echo
  git -C "$WT" diff "$BASE_SHA...$HEAD_SHA" --
fi
