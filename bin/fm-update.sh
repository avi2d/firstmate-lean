#!/usr/bin/env bash
# Usage: fm-update.sh [--automatic | --reconcile-redundant-root] | --remote <route-id> | --help
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"

usage() {
  cat >&2 <<'EOF'
usage: fm-update.sh [--automatic | --reconcile-redundant-root | --migrate-only] | --remote <route-id> | --help
  --automatic                  local fast-forward only; a refusal exits 1
  --remote <route-id>          fast-forward the route's code root from origin,
                              then fast-forward the seeded execution home
                              from that root; leave this checkout alone
  --migrate-only               copy renamed instance state (data/person.md,
                              config/worker-*) from old captain/crew names once
  --reconcile-redundant-root  move this firstmate repo off a diverged line with
                              reset --keep when a content merge into origin's
                              default branch is clean and equals its tree, as on
                              a remote code root whose mirror was rewritten
EOF
}

die() { printf '%s\n' "$1" >&2; exit 1; }

# One-time rename migration: person-facing names moved away from the
# captain/crew theme (person, worker). Copies old instance state to the new
# name when the new name is absent and never overwrites the new name. A copy
# that leaves both names byte identical removes the old name. Two names that
# differ are both kept, with one warning naming the pair. Old names are read
# only here and in new-first fallbacks at each reader; nothing else keeps them.
fm_rename_migrate_pair() {  # <old> <new>
  local old=$1 new=$2
  if [ ! -f "$new" ] && [ -f "$old" ]; then
    cp "$old" "$new" 2>/dev/null || return 0
  fi
  [ -f "$old" ] && [ -f "$new" ] || return 0
  if cmp -s "$old" "$new"; then
    rm -f "$old"
  else
    printf 'warning: rename left two different files, keeping both %s and %s\n' "$old" "$new" >&2
  fi
}

fm_rename_migrate() {
  local home=${1:-$FM_HOME} data config
  data="${FM_DATA_OVERRIDE:-$home/data}"
  config="${FM_CONFIG_OVERRIDE:-$home/config}"
  fm_rename_migrate_pair "$data/captain.md" "$data/person.md"
  fm_rename_migrate_pair "$config/crew-dispatch.json" "$config/worker-dispatch.json"
  fm_rename_migrate_pair "$config/crew-harness" "$config/worker-harness"
  fm_rename_migrate_pair "$config/crew-exclude-tools" "$config/worker-exclude-tools"
}

remote_update_call() {
  local route=$1 rc=0
  shift
  REMOTE_OUT=$(FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" \
    "$SCRIPT_DIR/fm-on.sh" "$route" fm-update.sh "$@" 2>&1) || rc=$?
  if [ -n "$REMOTE_OUT" ]; then
    printf '%s\n' "$REMOTE_OUT" | sed "s/^/$route: /"
  fi
  case "$rc" in
    0) ;;
    124|255) printf '%s\n' "$route: update completion unknown; rerun fm-update.sh --remote $route" >&2 ;;
    *) printf '%s\n' "$route: remote update refused (exit $rc)" >&2 ;;
  esac
  return "$rc"
}

update_remote_route() {
  local route=$1
  [ "${FM_REMOTE_JOB_ACTIVE:-}" != 1 ] || die "cannot route an update from a remote job"
  # shellcheck source=bin/fm-remote-registry-lib.sh
  . "$SCRIPT_DIR/fm-remote-registry-lib.sh"
  fm_remote_registry_line_for_id "${FM_DATA_OVERRIDE:-$FM_HOME/data}/remote-homes.md" "$route" \
    || die "no unique execution-home route id: $route"

  # Older remote roots only understand the no-argument updater.
  remote_update_call "$route" || return "$?"
  if ! grep -Eq '^firstmate: (already current$|updated )' <<< "$REMOTE_OUT"; then
    die "$route: execution home not updated because its code root did not reach origin"
  fi
  remote_update_call "$route" --execution-home "$route"
}

check_remote_root() {
  [ "$FM_ROOT" != "$FM_HOME" ] \
    && [ "$(git -C "$FM_ROOT" rev-parse --show-toplevel 2>/dev/null)" = "$FM_ROOT" ] \
    || die "remote update: expected a separate code root checkout"
}

update_execution_home() {
  local route=$1 marker="$FM_HOME/.fm-exec-home" branch root_tip home_ref
  [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ] || die "execution home update requires a routed job"
  check_remote_root
  [ -f "$marker" ] && [ ! -L "$marker" ] && [ "$(cat "$marker")" = "$route" ] \
    || die "execution home: seeded marker does not match the route"
  [ "$(git -C "$FM_HOME" rev-parse --show-toplevel 2>/dev/null)" = "$FM_HOME" ] \
    || die "execution home: not a checkout root"
  [ "$(git -C "$FM_HOME" remote get-url --all origin 2>/dev/null)" = "$FM_ROOT" ] \
    || die "execution home: origin does not match the route's code root"
  branch=$(default_branch "$FM_ROOT") || die "code root: cannot determine default branch"
  [ "$(default_branch "$FM_HOME")" = "$branch" ] || die "execution home: default branch does not match the code root"
  [ "$(git -C "$FM_ROOT" symbolic-ref --quiet HEAD)" = "refs/heads/$branch" ] \
    || die "code root: not on its default branch"
  root_tip=$(git -C "$FM_ROOT" rev-parse --verify "refs/remotes/origin/$branch^{commit}") \
    || die "code root: cannot read the published tip"
  [ "$(git -C "$FM_ROOT" rev-parse HEAD)" = "$root_tip" ] \
    || die "code root: default branch does not match the published tip"

  home_ref="refs/remotes/origin/$branch"
  git -C "$FM_HOME" fetch --quiet --no-tags origin "+refs/heads/$branch:$home_ref" \
    || die "execution home: fetch of the code root failed"
  [ "$(git -C "$FM_HOME" rev-parse --verify "$home_ref")" = "$root_tip" ] \
    || die "code root changed during the update; rerun the same command"
  ff_target "$FM_HOME" "execution home" "$root_tip"
  [ "$FF_STATUS" != skipped ] || return 1
  python3 "$SCRIPT_DIR/fm-exec-home-dirs.py" "$FM_HOME" || return 1
  if ff_target_updated; then
    FM_ROOT_OVERRIDE="$FM_HOME" "$SCRIPT_DIR/fm-procevent-when.sh" rebind-all || true
  fi
}

reconcile_redundant_root=no
automatic=no
case "${1:-}" in
  --help|-h) usage; exit 0 ;;
  --remote)
    [ $# -eq 2 ] || { usage; exit 1; }
    update_remote_route "$2"
    exit 0
    ;;
  --execution-home)
    [ $# -eq 2 ] || { usage; exit 1; }
    update_execution_home "$2"
    exit 0
    ;;
  --migrate-only) fm_rename_migrate "$FM_HOME"; exit 0 ;;
  --automatic) automatic=yes; shift ;;
  --reconcile-redundant-root) reconcile_redundant_root=yes; shift ;;
esac
[ $# -eq 0 ] || { usage; exit 1; }

if [ "${FM_REMOTE_JOB_ACTIVE:-}" = 1 ]; then
  check_remote_root
  ff_target "$FM_ROOT" "firstmate" origin "$reconcile_redundant_root"
  [ "$FF_STATUS" != skipped ]
  exit 0
fi

fm_rename_migrate "$FM_HOME"

before=
if [ "$automatic" = yes ]; then
  before=$(git -C "$FM_ROOT" rev-parse --verify HEAD) || exit 1
else
  "$SCRIPT_DIR/fm-guard.sh" || true
fi

# --- self-update source ----------------------------------------------------

SELF_UPDATE_SOURCE_FILE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/self-update-source"
SELF_UPDATE_REMOTE=""
SELF_UPDATE_BRANCH=""

self_update_source_refuse() {  # <reason>
  echo "error: $SELF_UPDATE_SOURCE_FILE: $1; fix it or remove it to update from origin" >&2
  exit 1
}

# Parse config/self-update-source into SELF_UPDATE_REMOTE and SELF_UPDATE_BRANCH.
# Absent leaves both empty (the origin path); anything present but unusable exits.
read_self_update_source() {
  local content remote branch extra lines
  [ -e "$SELF_UPDATE_SOURCE_FILE" ] || [ -L "$SELF_UPDATE_SOURCE_FILE" ] || return 0
  if [ -L "$SELF_UPDATE_SOURCE_FILE" ] || [ ! -f "$SELF_UPDATE_SOURCE_FILE" ] \
    || [ ! -r "$SELF_UPDATE_SOURCE_FILE" ]; then
    self_update_source_refuse "not a readable regular file"
  fi
  content=$(cat "$SELF_UPDATE_SOURCE_FILE") || self_update_source_refuse "cannot be read"
  lines=$(printf '%s\n' "$content" | grep -c '')
  [ "$lines" -eq 1 ] || self_update_source_refuse "expected exactly one line \"<remote> <branch>\""
  case "$content" in
    *[[:cntrl:]]*) self_update_source_refuse "contains a control character" ;;
  esac
  read -r remote branch extra <<EOF
$content
EOF
  if [ -z "$remote" ] || [ -z "$branch" ] || [ -n "$extra" ]; then
    self_update_source_refuse "expected exactly one line \"<remote> <branch>\""
  fi
  case "$remote" in
    -*|*/*) self_update_source_refuse "invalid remote name '$remote'" ;;
  esac
  git -C "$FM_ROOT" remote get-url "$remote" >/dev/null 2>&1 \
    || self_update_source_refuse "remote '$remote' does not exist in $FM_ROOT"
  case "$branch" in
    -*) self_update_source_refuse "invalid branch name '$branch'" ;;
  esac
  git check-ref-format "refs/heads/$branch" >/dev/null 2>&1 \
    || self_update_source_refuse "invalid branch name '$branch'"
  SELF_UPDATE_REMOTE=$remote
  SELF_UPDATE_BRANCH=$branch
}

read_self_update_source

# --- main firstmate repo ---------------------------------------------------

if [ -n "$SELF_UPDATE_REMOTE" ]; then
  echo "self-update source: $SELF_UPDATE_REMOTE $SELF_UPDATE_BRANCH (config/self-update-source)"
  primary_base="refs/remotes/$SELF_UPDATE_REMOTE/$SELF_UPDATE_BRANCH"
  if git -C "$FM_ROOT" fetch --quiet --no-tags "$SELF_UPDATE_REMOTE" \
    "+refs/heads/$SELF_UPDATE_BRANCH:$primary_base" 2>/dev/null; then
    ff_target "$FM_ROOT" "firstmate" "$primary_base" "$reconcile_redundant_root"
  else
    FF_STATUS="skipped"
    echo "firstmate: skipped: fetch of $SELF_UPDATE_REMOTE $SELF_UPDATE_BRANCH failed"
  fi
else
  ff_target "$FM_ROOT" "firstmate" origin "$reconcile_redundant_root"
fi
if ff_target_updated; then
  # A fast-forward changes bin/'s bytes out from under any locally armed
  # fm-procevent-when watch's trust binding, with no tampering involved; left
  # alone, the very next fire is refused and the watch dies silently. Refresh
  # every such watch now, right after the update that broke it. FM_ROOT_OVERRIDE
  # is passed explicitly rather than relying on the script's own location: this
  # process's own FM_ROOT is the repo that was just updated, which is not
  # always where this very script file happens to live (FM_ROOT_OVERRIDE, as
  # this test suite uses to point fm-update.sh at a fixture checkout).
  FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="$FM_ROOT" "$SCRIPT_DIR/fm-procevent-when.sh" rebind-all || true
fi

if ff_target_instructions_changed; then
  echo "reread-firstmate: yes"
else
  echo "reread-firstmate: no"
fi
if [ "$automatic" = yes ]; then
  [ "$FF_STATUS" != skipped ] || exit 1
  if ff_target_updated && ! git -C "$FM_ROOT" diff --quiet "$before" HEAD -- .pi/extensions .agents/skills runtime; then
    echo "restart-firstmate: yes"
  fi
fi
