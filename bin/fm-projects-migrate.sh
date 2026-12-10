#!/usr/bin/env bash
# Convert one home data/projects.md to data/projects.json. Usage: fm-projects-migrate.sh [--home <dir>].
# Refuses to overwrite. docs/configuration.md "Project registry" owns the format.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
# shellcheck source=bin/fm-projects-lib.sh
. "$SCRIPT_DIR/fm-projects-lib.sh"

usage() {
  cat <<'EOF'
usage: fm-projects-migrate.sh [--home <dir>]
Converts one home registry from the legacy head lines to the JSON registry.
Refuses when the JSON file already exists, when a head is malformed, when a
token would be dropped, and when the legacy file holds no project heads.
Prints the dropped prose per project, warns on projects whose repo is
unknown, and prints a host-order proposal when the home has no order file.
A head list matching the union of all lists is dropped in favor of the
machine order; any other list is kept as a hosts pin.
EOF
  exit 2
}

HOME_DIR=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --home) [ "$#" -ge 2 ] || usage; HOME_DIR=$2; shift 2 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done
[ -n "$HOME_DIR" ] || HOME_DIR="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="$HOME_DIR/data"
CONFIG="${FM_CONFIG_OVERRIDE:-$HOME_DIR/config}"
MD="$DATA/projects.md"
JSON="$DATA/projects.json"
[ -f "$MD" ] && [ ! -L "$MD" ] || { echo "refused: no readable registry at $MD" >&2; exit 3; }
if [ -e "$JSON" ] || [ -L "$JSON" ]; then
  echo "refused: $JSON already exists; migration refuses to overwrite" >&2
  exit 3
fi
md_text=$(cat -- "$MD") || exit 3
line_no=0
count=0
all='{}'
seen="|"
union="|"
prose_report=
notes=
pin_names=
while IFS= read -r line || [ -n "$line" ]; do
  line_no=$((line_no + 1))
  case "$line" in ''|'#'*) continue ;; esac
  case "$line" in '- '*) ;; *)
    echo "refused: $MD line $line_no is not a project head: $line" >&2
    exit 3 ;;
  esac
  rest=${line#'- '}
  head_end=
  case "$rest" in
    *' ['*) head_end=' [' ;;
    *' - '*) head_end=' - ' ;;
  esac
  if [ -n "$head_end" ]; then
    name=${rest%%"$head_end"*}
    tail=${rest#*"$head_end"}
  else
    name=$rest
    tail=
  fi
  [ -n "$name" ] || { echo "refused: $MD line $line_no holds an empty project name" >&2; exit 3; }
  case "$name" in *$'\n'*|*$'\t'*|*'/'*)
    echo "refused: $MD line $line_no holds an unsafe project name" >&2
    exit 3 ;;
  esac
  case "$seen" in *"|$name|"*)
    echo "refused: $MD names project \"$name\" twice" >&2
    exit 3 ;;
  esac
  seen="$seen$name|"
  tokens=
  prose=
  if [ "$head_end" = ' [' ]; then
    acc=
    closed=0
    token_tail=$tail
    while [ -n "$token_tail" ]; do
      IFS=' ' read -r word token_tail <<< "$token_tail"
      [ -n "$word" ] || continue
      acc="${acc:+$acc }$word"
      case "$word" in *']') closed=1; break ;; esac
    done
    [ "$closed" = 1 ] || { echo "refused: $MD line $line_no never closes its bracket list" >&2; exit 3; }
    tokens=${acc%']'}
    rest_after=${tail#*']'}
    case "$rest_after" in
      '') prose= ;;
      ' - '*) prose=${rest_after#' - '} ;;
      *) echo "refused: $MD line $line_no has text after its bracket list without ' - ': $rest_after" >&2; exit 3 ;;
    esac
  elif [ "$head_end" = ' - ' ]; then
    prose=$tail
  fi
  has_host=0
  token_tail=$tokens
  while [ -n "$token_tail" ]; do
    IFS=' ' read -r token token_tail <<< "$token_tail"
    [ -n "$token" ] || continue
    case "$token" in
      no-mistakes|direct-PR|local-only|no-mistakes-prod-only|+yolo|+own|branch=*|forge=*|pr=*|host=*) : ;;
      *=*) echo "refused: $MD line $line_no (project \"$name\") holds a token migration would drop: $token" >&2; exit 3 ;;
    esac
    case "$token" in host=*) has_host=1; union="$union${token#host=}|" ;; esac
  done
  rec=$(fm_projects_record_json "$MD" "$name") || exit 3
  all=$(jq -c --arg n "$name" --argjson rec "$rec" '. + $rec' <<< "$all") || exit 3
  if jq -e --arg n "$name" '.[$n] | has("hosts")' <<< "$rec" >/dev/null; then
    pin_names="$pin_names$name"$'\n'
  fi
  count=$((count + 1))
  if [ -n "$prose" ]; then prose_report="$prose_report$name: dropped $prose"; else prose_report="$prose_report$name: dropped (no prose)"; fi
  prose_report="$prose_report"$'\n'
  repo_null=$(jq -r --arg n "$name" '.[$n] | if .repo == null then "yes" else "no" end' <<< "$all")
  mode=$(jq -r --arg n "$name" '.[$n].mode' <<< "$all")
  if [ "$repo_null" = yes ] && [ "$mode" != local-only ]; then
    notes="$notes$name: no origin found in its prose, so repo is null; correct the record before dispatching it"$'\n'
  fi
  if [ "$has_host" = 0 ]; then
    notes="$notes$name: had no host= list; its placement now comes from config/host-order"$'\n'
  fi
done <<< "$md_text"
[ "$count" -gt 0 ] || { echo "refused: $MD holds no project heads" >&2; exit 3; }
scan=$(awk '
  substr($0, 1, 2) != "- " { next }
  {
    rest = substr($0, 3)
    cut = length(rest) + 1
    i = index(rest, " ["); if (i && i < cut) cut = i
    i = index(rest, " - "); if (i && i < cut) cut = i
    name = substr(rest, 1, cut - 1)
    if (name == "") next
    bracket = ""
    b = index($0, " [")
    if (b) { e = index(substr($0, b + 2), "]"); if (e) bracket = substr($0, b + 2, e - 1) }
    host = ""
    if (bracket != "" && match(bracket, /host=[^ ]*/)) host = substr(bracket, RSTART + 5, RLENGTH - 5)
    print name "\037" host
  }
' "$MD")
routes_seen="|"
ordered=
scan_kept=
while IFS= read -r entry || [ -n "$entry" ]; do
  list=${entry#*$'\037'}
  hname=${entry%$'\037'*}
  [ -n "$hname" ] || continue
  scan_kept="$scan_kept$entry"$'\n'
  [ -n "$list" ] || continue
  list_rest=$list
  while [ -n "$list_rest" ]; do
    case "$list_rest" in *,*) route=${list_rest%%,*}; list_rest=${list_rest#*,} ;; *) route=$list_rest; list_rest= ;; esac
    case "$route" in ''|-*|*[!A-Za-z0-9._-]*) printf 'warning: %s: skipping invalid host list entry %s\n' "$hname" "$route" >&2; continue ;; esac
    case "$routes_seen" in *"|$route|"*) ;; *) routes_seen="$routes_seen$route|"; ordered="$ordered$route"$'\n' ;; esac
  done
done <<< "$scan"
norm_union=$(printf '%s' "$ordered" | sort -u | tr '\n' ',' )
norm_union=${norm_union%,}
while IFS= read -r pin_name || [ -n "$pin_name" ]; do
  [ -n "$pin_name" ] || continue
  host_list=$(jq -r --arg n "$pin_name" '.[$n].hosts | join(",")' <<< "$all")
  norm_list=$(tr ',' '\n' <<< "$host_list" | sort -u | tr '\n' ',' )
  norm_list=${norm_list%,}
  if [ "$norm_list" = "$norm_union" ]; then
    all=$(jq --arg n "$pin_name" 'del(.[$n].hosts)' <<< "$all") || exit 3
    notes="$notes$pin_name: had host=$host_list, the union of all lists; its placement now comes from config/host-order"$'\n'
  else
    notes="$notes$pin_name: keeps a hosts pin: $host_list"$'\n'
  fi
done <<< "$pin_names"
tmp=$(mktemp "${TMPDIR:-/tmp}/fm-projects-migrate.XXXXXX") || exit 3
jq '.' <<< "$all" > "$tmp" || { rm -f -- "$tmp"; exit 3; }
fm_projects_validate "$tmp" || { rm -f -- "$tmp"; exit 3; }
mv -f -- "$tmp" "$JSON" || { rm -f -- "$tmp"; exit 3; }
rm -f -- "$MD" || exit 3
printf 'migrated %s projects to %s\n' "$count" "$JSON"
printf 'removed %s; %s is now the registry\n' "$MD" "$JSON"
printf '%s' "$prose_report"
printf '%s' "$notes"
if [ ! -e "$CONFIG/host-order" ] && [ ! -L "$CONFIG/host-order" ]; then
  ordered_nolocal=
  while IFS= read -r route || [ -n "$route" ]; do
    [ -n "$route" ] || continue
    if [ "$route" = local ]; then continue; fi
    ordered_nolocal="$ordered_nolocal$route"$'\n'
  done <<< "$ordered"
  printf '# proposed %s: review every mark before saving\n' "$CONFIG/host-order"
  if [ -z "$ordered_nolocal" ]; then
    printf '# no host= lists found; declare every route and close with local own\n'
  else
    while IFS= read -r route || [ -n "$route" ]; do
      [ -n "$route" ] || continue
      printf '%s rented\n' "$route"
    done <<< "$ordered_nolocal"
    printf 'local own\n'
  fi
  while IFS= read -r entry || [ -n "$entry" ]; do
    list=${entry#*$'\037'}
    hname=${entry%$'\037'*}
    [ -n "$list" ] || continue
    norm_list=$(tr ',' '\n' <<< "$list" | sort -u | tr '\n' ',' )
    norm_list=${norm_list%,}
    if [ "$norm_list" != "$norm_union" ]; then
      printf '# %s: host=%s kept as a hosts pin\n' "$hname" "$list"
    fi
  done <<< "$scan_kept"
fi
