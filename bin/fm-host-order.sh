#!/usr/bin/env bash
# Usage: fm-host-order.sh check <project-name> | audit | expected [--own]
# docs/configuration.md "Machine order" owns the rule, the file, and the exit codes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
ORDER_FILE="$CONFIG/host-order"
# shellcheck source=bin/fm-projects-lib.sh
. "$SCRIPT_DIR/fm-projects-lib.sh"
REG=$(fm_projects_file "$DATA")
ROUTES="$DATA/remote-homes.md"

# shellcheck source=bin/fm-remote-registry-lib.sh
. "$SCRIPT_DIR/fm-remote-registry-lib.sh"

usage() { sed -n '2,/^set -u$/p' "$SCRIPT_DIR/fm-host-order.sh" | sed 's/^# \{0,1\}//; $d'; }

FULL_ORDER=
OWN_ORDER=
RENTED_ROUTES=
ORDER_ERROR=

load_order() {
  local line route kind extra lineno=0 seen='|' local_seen=0
  if [ -L "$ORDER_FILE" ] || [ ! -f "$ORDER_FILE" ] || [ ! -r "$ORDER_FILE" ]; then
    ORDER_ERROR="$ORDER_FILE is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    route='' kind='' extra=''
    read -r route kind extra <<EOF
$line
EOF
    case "$route" in ''|'#'*) continue ;; esac
    if [ "$local_seen" -eq 1 ]; then
      ORDER_ERROR="$ORDER_FILE line $lineno: local must be the last route"
      return 1
    fi
    if [ -n "$extra" ] || [ -z "$kind" ]; then
      ORDER_ERROR="$ORDER_FILE line $lineno: write one route per line as '<route> own' or '<route> rented'"
      return 1
    fi
    case "$route" in -*|*[!A-Za-z0-9._-]*)
      ORDER_ERROR="$ORDER_FILE line $lineno: invalid route \"$route\""
      return 1
      ;;
    esac
    case "$kind" in own|rented) ;; *)
      ORDER_ERROR="$ORDER_FILE line $lineno: \"$kind\" is neither own nor rented"
      return 1
      ;;
    esac
    case "$seen" in *"|$route|"*)
      ORDER_ERROR="$ORDER_FILE line $lineno: route $route is listed twice"
      return 1
      ;;
    esac
    seen="$seen$route|"
    if [ "$route" = local ]; then
      if [ "$kind" != own ]; then
        ORDER_ERROR="$ORDER_FILE line $lineno: local is the user's own machine and must be marked own"
        return 1
      fi
      local_seen=1
      continue
    fi
    [ "$kind" = own ] || RENTED_ROUTES="$RENTED_ROUTES$route|"
    fm_remote_registry_line_for_id "$ROUTES" "$route" 2>/dev/null || continue
    FULL_ORDER="${FULL_ORDER:+$FULL_ORDER,}$route"
    [ "$kind" != own ] || OWN_ORDER="${OWN_ORDER:+$OWN_ORDER,}$route"
  done < "$ORDER_FILE"
  FULL_ORDER="${FULL_ORDER:+$FULL_ORDER,}local"
  OWN_ORDER="${OWN_ORDER:+$OWN_ORDER,}local"
  RENTED_ROUTES="|$RENTED_ROUTES"
}

# Rows are "name host own own_as_mode" split by \037, which read never merges
# the way it merges empty tab fields; a name argument matches
# that project's line exactly as fm-project-mode.sh does.
registry_rows() {
  fm_projects_registry_rows "$REG" "$1"
}
row_refusal() {
  local name=$1 host=$2 own=$3 own_as_mode=$4 expected registered rest route rented=
  if [ "$own_as_mode" = yes ]; then
    printf '%s in %s puts +own before its delivery mode, where fm-project-mode.sh reads it as the mode; move +own after the mode\n' "$name" "$REG"
    return 0
  fi
  if [ "$own" = yes ]; then expected=$OWN_ORDER; else expected=$FULL_ORDER; fi
  [ "$host" != "$expected" ] || return 0
  if [ -z "$host" ] && [ "$own" = yes ] && [ "$expected" = local ]; then return 0; fi
  if [ -z "$host" ]; then registered="has no host="; else registered="has host=$host"; fi
  if [ "$own" = yes ]; then
    rest=$host
    while [ -n "$rest" ]; do
      route=${rest%%,*}
      case "$rest" in *,*) rest=${rest#*,} ;; *) rest= ;; esac
      case "$RENTED_ROUTES" in *"|$route|"*) rented="${rented:+$rented, }$route" ;; esac
    done
    if [ -n "$rented" ]; then
      printf '%s in %s is +own but %s, which names rented route %s; set host=%s, the order in %s without its rented routes\n' \
        "$name" "$REG" "$registered" "$rented" "$expected" "$ORDER_FILE"
    else
      printf '%s in %s is +own but %s; set host=%s, the order in %s without its rented routes\n' \
        "$name" "$REG" "$registered" "$expected" "$ORDER_FILE"
    fi
  else
    printf '%s in %s %s; set host=%s, the order in %s, or add +own after its mode to keep it on the own machines only\n' \
      "$name" "$REG" "$registered" "$expected" "$ORDER_FILE"
  fi
}

pin_refusal() {
  local name=$1 hosts=$2 own=$3 rest route unknown rented
  unknown=; rented=
  [ -n "$hosts" ] || return 0
  rest=$hosts
  while [ -n "$rest" ]; do
    route=${rest%%,*}
    case "$rest" in *,*) rest=${rest#*,} ;; *) rest= ;; esac
    case ",$FULL_ORDER," in *",$route,"*) ;; *) unknown="${unknown:+$unknown, }$route" ;; esac
  done
  if [ -n "$unknown" ]; then
    printf '%s in %s pins unknown route %s; list only routes from %s in its hosts pin\n' "$name" "$REG" "$unknown" "$ORDER_FILE"
    return 0
  fi
  if [ "$own" = yes ]; then
    rest=$hosts
    while [ -n "$rest" ]; do
      route=${rest%%,*}
      case "$rest" in *,*) rest=${rest#*,} ;; *) rest= ;; esac
      case "$RENTED_ROUTES" in *"|$route|"*) rented="${rented:+$rented, }$route" ;; esac
    done
    if [ -n "$rented" ]; then
      printf '%s in %s is +own but pins rented route %s; drop the rented routes from its hosts pin\n' "$name" "$REG" "$rented"
    fi
  fi
}

cmd=${1:-}
case "$cmd" in
  -h|--help) usage; exit 0 ;;
  check) [ "$#" -eq 2 ] && [ -n "$2" ] || { usage >&2; exit 2; } ;;
  audit) [ "$#" -eq 1 ] || { usage >&2; exit 2; } ;;
  expected)
    case "$#:${2:-}" in 1:|2:--own) ;; *) usage >&2; exit 2 ;; esac
    ;;
  *) usage >&2; exit 2 ;;
esac

[ -e "$ORDER_FILE" ] || [ -L "$ORDER_FILE" ] || exit 0
if ! load_order; then
  case "$cmd" in
    audit) printf 'refused: every project until the machine order is fixed: %s\n' "$ORDER_ERROR" ;;
    *) printf 'refused: the machine order is malformed: %s\n' "$ORDER_ERROR" >&2 ;;
  esac
  exit 3
fi

case "$REG" in
  *.json)
    case "$cmd" in
      check|audit)
        fm_projects_validate "$REG" || exit 3
        refused=0
        pins=$(fm_projects_pins "$REG") || exit 3
        while IFS=$'\037' read -r name hosts own; do
          case "$cmd" in check) [ "$name" = "$2" ] || continue ;; esac
          refusal=$(pin_refusal "$name" "$hosts" "$own")
          if [ -n "$refusal" ]; then printf 'refused: %s\n' "$refusal" >&2; refused=1; fi
        done <<< "$pins"
        [ "$refused" -eq 0 ] || exit 3
        exit 0 ;;
    esac ;;
esac

case "$cmd" in
  expected)
    if [ "${2:-}" = --own ]; then printf '%s\n' "$OWN_ORDER"; else printf '%s\n' "$FULL_ORDER"; fi
    ;;
  check)
    row=$(registry_rows "$2")
    [ -n "$row" ] || exit 0
    IFS=$'\037' read -r name host own own_as_mode <<EOF
$row
EOF
    refusal=$(row_refusal "$name" "$host" "$own" "$own_as_mode")
    [ -z "$refusal" ] || { printf 'refused: %s\n' "$refusal" >&2; exit 3; }
    ;;
  audit)
    refused=0
    rows=$(registry_rows "")
    while IFS=$'\037' read -r name host own own_as_mode; do
      [ -n "$name" ] || continue
      refusal=$(row_refusal "$name" "$host" "$own" "$own_as_mode")
      [ -n "$refusal" ] || continue
      printf 'refused: %s\n' "$refusal"
      refused=1
    done <<EOF
$rows
EOF
    [ "$refused" -eq 0 ] || exit 3
    ;;
esac
exit 0
