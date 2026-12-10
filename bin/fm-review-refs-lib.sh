#!/usr/bin/env bash
# Shared task review ref resolution. Source this library and call
# fm_review_resolve_refs <task-id> [--require-checkout] with STATE, CONFIG and SCRIPT_DIR set.
# Outputs WT, BASE (display ref), BASE_SHA, HEAD_SHA and MERGE_BASE_SHA.
# Call fm_review_require_checkout before reading files at HEAD_SHA.

fm_review_resolve_refs() {
  ID=$1
  local require_checkout=${2:-}
  case "$require_checkout" in ""|--require-checkout) ;; *) echo "error: invalid review refs option: $require_checkout" >&2; return 1 ;; esac
# shellcheck disable=SC2153 # STATE is supplied by the caller.
META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; return 1; }

WT=$(grep '^worktree=' "$META" | cut -d= -f2-)
PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
[ -n "$WT" ] || { echo "error: meta for task $ID is missing worktree=" >&2; return 1; }
[ -n "$PROJ" ] || { echo "error: meta for task $ID is missing project=" >&2; return 1; }
[ -d "$WT" ] || { echo "error: worktree for task $ID is missing: $WT" >&2; return 1; }
[ -d "$PROJ" ] || { echo "error: project for task $ID is missing: $PROJ" >&2; return 1; }

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

RECORDED_BASE=$(grep '^base_branch=' "$META" | cut -d= -f2- || true)
DEFAULT=$RECORDED_BASE
[ -n "$DEFAULT" ] || DEFAULT=$(default_branch) || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; return 1; }

BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
[ -n "$BRANCH" ] || BRANCH="fm/$ID"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: task $ID has an invalid recorded worker branch '$BRANCH'" >&2
  return 1
fi
if ! git -C "$WT" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null; then
  WANT=$BRANCH
  if [ "$require_checkout" = --require-checkout ]; then
    echo "error: worker branch $WANT does not exist in $WT" >&2
    return 1
  fi
  BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  [ -n "$BRANCH" ] || { echo "error: worker branch $WANT does not exist and worktree $WT is detached" >&2; return 1; }
  git -C "$WT" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null || { echo "error: branch $BRANCH does not exist in $WT" >&2; return 1; }
fi

pr_number_from_target() {
  local target=$1 n
  case "$target" in
    '' ) return 1 ;;
    *"/pull/"*)
      n=${target##*/pull/}
      n=${n%%[!0-9]*}
      ;;
    *"/pulls/"*)  # Forgejo addresses pulls as /pulls/<n>.
      n=${target##*/pulls/}
      n=${n%%[!0-9]*}
      ;;
    [0-9]*)
      n=${target%%[!0-9]*}
      ;;
    *) return 1 ;;
  esac
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

fetch_pull_head() {
  local n=$1 resolved
  git -C "$WT" remote get-url origin >/dev/null 2>&1 || return 1
  # Fetch into a private ref so a later base-branch fetch cannot clobber the
  # compare tip via FETCH_HEAD, and so we never review a stale local object.
  git -C "$WT" fetch --quiet origin \
    "+refs/pull/$n/head:refs/fm-review/pull/$n/head" >/dev/null 2>&1 || return 1
  resolved=$(git -C "$WT" rev-parse --verify "refs/fm-review/pull/$n/head^{commit}" 2>/dev/null) || return 1
  [ -n "$resolved" ] || return 1
  printf '%s' "$resolved"
}

resolve_pr_head() {
  local pr_url=$1 recorded_head=$2 n resolved
  n=$(pr_number_from_target "$pr_url") || true
  if [ -n "$n" ]; then
    if resolved=$(fetch_pull_head "$n"); then
      printf '%s' "$resolved"
      return 0
    fi
  fi
  # Offline / unreachable remote: recorded pr_head is better than the local
  # branch, but never preferred over a successful pull-head fetch above.
  if [ -n "$recorded_head" ] \
    && git -C "$WT" cat-file -e "$recorded_head^{commit}" 2>/dev/null; then
    printf '%s' "$recorded_head"
    return 0
  fi
  return 1
}

PR_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
PR_HEAD_RECORDED=$(grep '^pr_head=' "$META" | tail -1 | cut -d= -f2- || true)
COMPARE_REF=$BRANCH
if [ -n "$PR_URL" ]; then
  if PR_HEAD=$(resolve_pr_head "$PR_URL" "$PR_HEAD_RECORDED"); then
    COMPARE_REF=$PR_HEAD
  else
    echo "warning: PR head unavailable; diff may lag the open PR (using local branch $BRANCH)" >&2
  fi
fi

# The commit `git diff <anchor>...<compare>` starts from: the anchor's merge base
# with the compare ref, empty when the two histories are unrelated.
merge_base_with_compare() { # <rev>
  git -C "$WT" merge-base "$1" "$COMPARE_REF" 2>/dev/null || true
}

# The anchor a home with config/spawn-base-primary-checkout reviews a
# remote-backed task against; the header owns the rule.
resolve_review_base() {
  local local_rev origin_rev compare_rev mb_local mb_origin
  if fm_mode_publishes "$MODE"; then
    printf '%s' "origin/$DEFAULT"
    return 0
  fi
  local_rev=$(git -C "$WT" rev-parse --verify --quiet "refs/heads/$DEFAULT^{commit}" 2>/dev/null || true)
  if [ -z "$local_rev" ]; then
    printf '%s' "origin/$DEFAULT"
    return 0
  fi
  origin_rev=$(git -C "$WT" rev-parse --verify --quiet "refs/remotes/origin/$DEFAULT^{commit}" 2>/dev/null || true)
  compare_rev=$(git -C "$WT" rev-parse --verify --quiet "$COMPARE_REF^{commit}" 2>/dev/null || true)
  mb_local=$(merge_base_with_compare "$local_rev")
  mb_origin=
  [ -z "$origin_rev" ] || mb_origin=$(merge_base_with_compare "$origin_rev")
  if [ -n "$mb_local" ] && [ "$mb_local" = "$compare_rev" ]; then
    echo "note: $DEFAULT already contains $COMPARE_REF, so there is nothing left to review against it" >&2
  fi
  if [ -z "$mb_origin" ] || [ "$mb_local" = "$mb_origin" ] \
    || { [ -n "$mb_local" ] && git -C "$WT" merge-base --is-ancestor "$mb_origin" "$mb_local" 2>/dev/null; }; then
    printf '%s' "$DEFAULT"
    return 0
  fi
  if [ -z "$mb_local" ] || git -C "$WT" merge-base --is-ancestor "$mb_local" "$mb_origin" 2>/dev/null; then
    printf '%s' "origin/$DEFAULT"
    return 0
  fi
  echo "note: $DEFAULT and origin/$DEFAULT meet $COMPARE_REF at unrelated commits, so neither is the tighter anchor; anchoring on $DEFAULT" >&2
  printf '%s' "$DEFAULT"
}

if git -C "$PROJ" remote get-url origin >/dev/null 2>&1; then
  # Update the remote-tracking ref itself; a bare single-branch fetch can leave
  # origin/<default> stale on some Git versions and only refresh FETCH_HEAD.
  git -C "$WT" fetch origin "+refs/heads/$DEFAULT:refs/remotes/origin/$DEFAULT" --quiet || return 1
  BASE="origin/$DEFAULT"
  if [ -z "$RECORDED_BASE" ] && [ -e "$CONFIG/spawn-base-primary-checkout" ]; then
    # shellcheck source=bin/fm-dod-lib.sh disable=SC2153 # SCRIPT_DIR is supplied by the caller.
    . "$SCRIPT_DIR/fm-dod-lib.sh"
    MODE=$(grep '^mode=' "$META" | tail -1 | cut -d= -f2- || true)
    BASE=$(resolve_review_base)
  fi
else
  BASE="$DEFAULT"
fi

git -C "$WT" rev-parse --verify --quiet "$BASE^{commit}" >/dev/null || { echo "error: base $BASE does not exist in $WT" >&2; return 1; }
git -C "$WT" rev-parse --verify --quiet "$COMPARE_REF^{commit}" >/dev/null || { echo "error: compare ref $COMPARE_REF does not resolve in $WT" >&2; return 1; }

BASE_SHA=$(git -C "$WT" rev-parse --verify "$BASE^{commit}")
HEAD_SHA=$(git -C "$WT" rev-parse --verify "$COMPARE_REF^{commit}")
# shellcheck disable=SC2034 # Public output for sourced callers.
MERGE_BASE_SHA=$(git -C "$WT" merge-base "$BASE_SHA" "$HEAD_SHA" 2>/dev/null || true)
if [ "$require_checkout" = --require-checkout ]; then
  fm_review_require_checkout "$WT" "$HEAD_SHA" || return 1
fi
}

fm_review_require_checkout() { # <worktree> <expected-head>
  local actual expected
  actual=$(git -C "$1" rev-parse --verify 'HEAD^{commit}') || return 1
  expected=$(git -C "$1" rev-parse --verify "$2^{commit}") || return 1
  if [ "$actual" != "$expected" ]; then
    echo "error: checkout HEAD $actual does not match review head $expected" >&2
    return 1
  fi
}
