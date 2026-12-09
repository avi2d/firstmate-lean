#!/usr/bin/env bash
# fm-backlog-projects-sync.sh [--board-config <path>] - derive the Backlog.md board's projects list from the project ownership record.
set -eu

usage() {
  cat <<'EOF'
usage: fm-backlog-projects-sync.sh [--board-config <path>]

Sets the top-level "projects:" key of this home's Backlog.md board config to
exactly the projects the machine's project ownership record assigns to this
home, in the record's order. Every other line stays in place, so the board's
project filter cannot drift from the record (docs/configuration.md "Project
ownership").

Does nothing and exits 0 when the board config or the record is absent:
without a record every home owns every project, so no list can be derived.
Writes only when the list changes, through a same-directory rename, and then
prints one "synced:" line naming the new list.

Options:
  --board-config <path>  the board config to sync (default: <data>/backlog/config.yml,
                         where <data> is FM_DATA_OVERRIDE or $FM_HOME/data)
  -h, --help             print this help

Exit status: 0 synced or nothing to do; 1 the ownership record is unreadable
or malformed, and the board config is left unchanged; 2 a usage error, or a
board config that is not a regular file or cannot be written.
EOF
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
BOARD_CONFIG="$DATA/backlog/config.yml"

# shellcheck source=bin/fm-project-owner-lib.sh
. "$SCRIPT_DIR/fm-project-owner-lib.sh"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --board-config)
      [ "$#" -ge 2 ] || { printf 'fm-backlog-projects-sync: --board-config needs a path\n' >&2; exit 2; }
      BOARD_CONFIG=$2
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'fm-backlog-projects-sync: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[ -e "$BOARD_CONFIG" ] || [ -L "$BOARD_CONFIG" ] || exit 0
if [ -L "$BOARD_CONFIG" ] || [ ! -f "$BOARD_CONFIG" ]; then
  printf 'fm-backlog-projects-sync: %s is not a regular file\n' "$BOARD_CONFIG" >&2
  exit 2
fi

if ! fm_project_owners_read; then
  printf 'fm-backlog-projects-sync: board projects not synced: %s\n' "$FM_PROJECT_OWNERS_ERROR" >&2
  exit 1
fi
[ -e "$FM_PROJECT_OWNERS_FILE" ] || exit 0

self=$(fm_project_owner_home_identity "$FM_HOME")
list=
names=
while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  [ "$(fm_project_owner_home_identity "${entry#*$'\034'}")" = "$self" ] || continue
  name=${entry%%$'\034'*}
  quoted=${name//\\/\\\\}
  quoted=${quoted//\"/\\\"}
  list="${list:+$list, }\"$quoted\""
  names="${names:+$names, }$name"
done <<EOF
$FM_PROJECT_OWNERS
EOF
line="projects: [$list]"

# A block sequence or a wrapped flow list continues on indented or "- " lines,
# so those go with the key they follow.
next=$(LINE=$line awk '
  skipping && (/^[ \t]/ || /^-( |$)/) { next }
  { skipping = 0 }
  /^projects:/ {
    if (!done) print ENVIRON["LINE"]
    done = 1; skipping = 1; next
  }
  { print }
  END { if (!done) print ENVIRON["LINE"] }
' "$BOARD_CONFIG")

[ "$next" != "$(cat "$BOARD_CONFIG")" ] || exit 0

tmp=$(mktemp "$(dirname "$BOARD_CONFIG")/.config.yml.XXXXXX") || {
  printf 'fm-backlog-projects-sync: cannot write next to %s\n' "$BOARD_CONFIG" >&2
  exit 2
}
mode=$(stat -c %a "$BOARD_CONFIG" 2>/dev/null || stat -f %Lp "$BOARD_CONFIG")
if ! { printf '%s\n' "$next" > "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$BOARD_CONFIG"; }; then
  rm -f "$tmp"
  printf 'fm-backlog-projects-sync: cannot write %s\n' "$BOARD_CONFIG" >&2
  exit 2
fi
printf 'synced: %s projects from %s: %s\n' "$BOARD_CONFIG" "$FM_PROJECT_OWNERS_FILE" "${names:-(none)}"
