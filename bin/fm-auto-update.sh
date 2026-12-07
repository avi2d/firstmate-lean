#!/usr/bin/env bash
# Usage: fm-auto-update.sh
set -u

case "${1:-}" in
  --help|-h) printf '%s\n' 'Usage: fm-auto-update.sh'; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
START_HOME="${FM_HOME:-$FM_ROOT}"
[ -z "${FM_TASK_ID:-}" ] && [ "${FM_REMOTE_JOB_ACTIVE:-}" != 1 ] || exit 0

# shellcheck source=bin/fm-project-owner-lib.sh
. "$SCRIPT_DIR/fm-project-owner-lib.sh"
# shellcheck source=bin/fm-remote-registry-lib.sh
. "$SCRIPT_DIR/fm-remote-registry-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

export GIT_TERMINAL_PROMPT=0 SSH_ASKPASS_REQUIRE=never

update_notice() {
  local message=$1 request notice_home=${FM_HOME:-$START_HOME}
  request="automatic-update-$(date -u +%Y%m%d)-$(printf '%s' "$message" | cksum | tr ' ' '-')"
  update_info "$message"
  if ! FM_HOME="$notice_home" FM_ROOT_OVERRIDE="${SCRIPT_DIR%/bin}" "$SCRIPT_DIR/fm-inbox.sh" note \
      --request-id "$request" -- "$message" >/dev/null; then
    printf 'SELF_UPDATE: Could not announce the result in %s.\n' "$notice_home" >&2
  fi
}

update_info() {
  printf '%s\n' "$1" | sed 's/^/BOOTSTRAP_INFO: /'
}

update_checkout() {
  local out rc=0
  out=$(fm_run_timed 45 "$SCRIPT_DIR/fm-update.sh" --automatic </dev/null 2>&1) || rc=$?
  case "$rc" in
    0)
      update_info "$FM_HOME: $out"
      if grep -qx 'restart-firstmate: yes' <<< "$out"; then
        update_notice "Firstmate updated in $FM_HOME. Restart the supervisor session when idle to reload its hooks, extensions, and skills; leave workers running. $out"
      elif grep -qx 'reread-firstmate: yes' <<< "$out"; then
        update_notice "Firstmate instructions changed in $FM_HOME. Read AGENTS.md again before continuing. $out"
      fi
      ;;
    124) update_notice "Firstmate update timed out in $FM_HOME. The next heartbeat will check the checkout again." ;;
    *) update_notice "Firstmate update did not complete in $FM_HOME: $out" ;;
  esac
}

update_routes() {
  local registry="${FM_DATA_OVERRIDE:-$FM_HOME/data}/remote-homes.md" route out rc
  [ -e "$registry" ] || [ -L "$registry" ] || return 0
  if ! fm_remote_registry_validate_bindings "$registry"; then
    update_notice "Firstmate cannot update execution homes registered in $FM_HOME: $(fm_remote_registry_error)"
    return 0
  fi
  while IFS= read -r route; do
    rc=0
    out=$(fm_run_timed 45 "$SCRIPT_DIR/fm-update.sh" --remote "$route" 2>&1) || rc=$?
    case "$rc" in
      0) update_info "$FM_HOME: $out" ;;
      124|255) update_notice "Firstmate update completion is unknown for route $route in $FM_HOME. The next heartbeat will retry." ;;
      *) update_notice "Firstmate update did not complete for route $route in $FM_HOME: $out" ;;
    esac
  done < <(awk '/^- / { print $2 }' "$registry")
}

is_checkout_root() {
  local top
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && [ "$top" -ef "$1" ]
}

update_home() (
  local local_home=$1 update_lock update_local=no registry
  if [ "$local_home" != "$self" ]; then
    if ! is_checkout_root "$local_home" || ! fm_role_self_repo "$local_home" "$FM_ROOT"; then
      update_notice "Firstmate update refused: $local_home in the project ownership record is not a Firstmate checkout."
      return
    fi
    unset FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
    FM_ROOT=$local_home
  fi
  local FM_HOME=$local_home
  export FM_HOME FM_ROOT_OVERRIDE="$FM_ROOT"
  export FM_STATE_OVERRIDE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

  if [ "$FM_HOME" -ef "$FM_ROOT" ] && is_checkout_root "$FM_ROOT"; then
    update_local=yes
  fi
  registry="${FM_DATA_OVERRIDE:-$FM_HOME/data}/remote-homes.md"
  [ "$update_local" = yes ] || [ -e "$registry" ] || [ -L "$registry" ] || return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  update_lock="$STATE/.automatic-update.lock"
  fm_lock_try_acquire "$update_lock" || return 0
  trap 'fm_lock_release "$update_lock"' EXIT
  trap 'exit 1' HUP INT TERM

  if [ "$update_local" = yes ]; then
    update_checkout
  fi
  update_routes
)

main() {
  local self entry home seen
  self=$(fm_project_owner_home_identity "$START_HOME")
  seen="$self"$'\n'
  if ! fm_project_owners_read; then
    update_notice "Firstmate cannot find its other homes: $FM_PROJECT_OWNERS_ERROR"
  fi
  update_home "$self"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    home=$(fm_project_owner_home_identity "${entry#*$'\034'}")
    case $'\n'"$seen" in *$'\n'"$home"$'\n'*) continue ;; esac
    seen="$seen$home"$'\n'
    update_home "$home"
  done <<EOF
$FM_PROJECT_OWNERS
EOF
}

main
