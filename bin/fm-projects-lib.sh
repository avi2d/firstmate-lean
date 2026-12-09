#!/usr/bin/env bash
# The one reader for the project registry. docs/configuration.md "Project registry" owns the format.
# Absent data/projects.json falls back to legacy data/projects.md heads, parsed as before.

[ -n "${FM_PROJECTS_LIB_SOURCED:-}" ] && return 0
FM_PROJECTS_LIB_SOURCED=1
FM_PROJECTS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck source=bin/fm-project-origin-lib.sh
. "$FM_PROJECTS_LIB_DIR/fm-project-origin-lib.sh"

# Prints the effective registry path.
fm_projects_file() {
  local dir=${1:?usage: fm_projects_file <data-dir>}
  if [ -f "$dir/projects.json" ]; then
    printf '%s\n' "$dir/projects.json"
  elif [ -f "$dir/projects.md" ]; then
    printf '%s\n' "$dir/projects.md"
  else
    printf '%s\n' "$dir/projects.json"
  fi
}

# Strict whole-file check for the JSON registry; the legacy file always passes.
fm_projects_validate() {
  local reg=${1:?usage: fm_projects_validate <registry-file>}
  local jq_err name rectype key missing mode yolo_type has_own own_type
  local repo_type repo branch branch_type forge pr
  case "$reg" in *.json) ;; *) return 0 ;; esac
  [ -e "$reg" ] || [ -L "$reg" ] || return 0
  if [ ! -f "$reg" ]; then
    echo "refused: $reg is not a regular file" >&2
    return 3
  fi
  if ! jq_err=$(jq empty "$reg" 2>&1); then
    echo "refused: $reg is not valid JSON: $jq_err" >&2
    return 3
  fi
  if [ "$(jq -r 'type' "$reg")" != object ]; then
    echo "refused: $reg must hold one object per project, keyed by project name" >&2
    return 3
  fi
  if jq -e '[keys[] | select(test("[[:cntrl:]/]"))] | length > 0' "$reg" >/dev/null; then
    echo "refused: $reg holds a project name with a slash or control character" >&2
    return 3
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || {
      echo "refused: $reg holds an empty project name" >&2
      return 3
    }
    rectype=$(jq -r --arg n "$name" '.[$n] | type' "$reg")
    if [ "$rectype" != object ]; then
      echo "refused: $reg: project \"$name\" must hold an object" >&2
      return 3
    fi
    while IFS= read -r key; do
      case "$key" in mode|yolo|repo|own|branch|forge|pr|hosts) ;; *)
        echo "refused: $reg: project \"$name\" holds unknown key \"$key\"" >&2
        return 3 ;;
      esac
    done < <(jq -r --arg n "$name" '.[$n] | keys[]' "$reg")
    missing=$(jq -r --arg n "$name" '.[$n] | ["mode","yolo","repo"] - keys | join(" ")' "$reg")
    if [ -n "$missing" ]; then
      echo "refused: $reg: project \"$name\" is missing required key $missing" >&2
      return 3
    fi
    mode=$(jq -r --arg n "$name" '.[$n].mode' "$reg")
    case "$mode" in no-mistakes|direct-PR|local-only|no-mistakes-prod-only) ;; *)
      echo "refused: $reg: project \"$name\" holds unknown mode \"$mode\"" >&2
      return 3 ;;
    esac
    yolo_type=$(jq -r --arg n "$name" '.[$n].yolo | type' "$reg")
    if [ "$yolo_type" != boolean ]; then
      echo "refused: $reg: project \"$name\" holds a non-boolean yolo" >&2
      return 3
    fi
    has_own=$(jq -r --arg n "$name" '.[$n] | has("own")' "$reg")
    if [ "$has_own" = true ]; then
      own_type=$(jq -r --arg n "$name" '.[$n].own | type' "$reg")
      if [ "$own_type" != boolean ]; then
        echo "refused: $reg: project \"$name\" holds a non-boolean own" >&2
        return 3
      fi
    fi
    repo_type=$(jq -r --arg n "$name" '.[$n].repo | type' "$reg")
    repo=$(jq -r --arg n "$name" '.[$n] | if .repo == null then "" else .repo end' "$reg")
    case "$repo_type" in
      null) : ;;
      string)
        [ -n "$repo" ] || {
          echo "refused: $reg: project \"$name\" holds an empty repo" >&2
          return 3
        }
        fm_project_origin_safe "$repo" || {
          echo "refused: $reg: project \"$name\" holds a repo that is not an accepted clone URL: $repo" >&2
          return 3
        } ;;
      *)
        echo "refused: $reg: project \"$name\" holds a repo that is neither a URL nor null" >&2
        return 3 ;;
    esac
    if [ "$mode" = local-only ]; then
      if [ "$repo_type" != null ]; then
        echo "refused: $reg: project \"$name\" is local-only, so its repo must be null" >&2
        return 3
      fi
    elif [ "$repo_type" = null ]; then
      echo "refused: $reg: project \"$name\" is $mode, so only a local-only project may carry a null repo" >&2
      return 3
    fi
    if jq -e --arg n "$name" '.[$n] | has("branch")' "$reg" >/dev/null; then
      branch_type=$(jq -r --arg n "$name" '.[$n].branch | type' "$reg")
      branch=$(jq -r --arg n "$name" '.[$n].branch' "$reg")
      if [ "$branch_type" != string ]; then
        echo "refused: $reg: project \"$name\" holds a non-string branch" >&2
        return 3
      fi
      case "$branch" in
        *' '*|*$'\t'*|*$'\n'*)
          echo "refused: $reg: project \"$name\" holds a branch with whitespace" >&2
          return 3 ;;
      esac
    fi
    if jq -e --arg n "$name" '.[$n] | has("forge")' "$reg" >/dev/null; then
      forge=$(jq -r --arg n "$name" '.[$n].forge' "$reg")
      case "$forge" in none|gerrit|forgejo|external) ;; *)
        echo "refused: $reg: project \"$name\" holds unknown forge \"$forge\"" >&2
        return 3 ;;
      esac
    fi
    if jq -e --arg n "$name" '.[$n] | has("pr")' "$reg" >/dev/null; then
      pr=$(jq -r --arg n "$name" '.[$n].pr' "$reg")
      if [ "$pr" != manual ]; then
        echo "refused: $reg: project \"$name\" holds unknown pr binding \"$pr\"" >&2
        return 3
      fi
    fi
    if jq -e --arg n "$name" '.[$n] | has("hosts")' "$reg" >/dev/null; then
      hosts_bad=$(jq -r --arg n "$name" '.[$n].hosts | if type != "array" or length == 0 then "bad" elif ([.[] | type] | unique | join(",")) != "string" then "bad" elif ([.[] | select(test("^[A-Za-z0-9._-]+$"))] | length) != length then "bad" elif (unique | length) != length then "bad" else "" end' "$reg")
      if [ -n "$hosts_bad" ]; then
        echo "refused: $reg: project \"$name\" holds a hosts list that is not a unique non-empty list of route ids" >&2
        return 3
      fi
    fi
  done < <(jq -r 'keys[]' "$reg")
  return 0
}

# Prints posture, host, own, own_misplaced, and repo lines for one project.
# Exit status is 1 for an unknown project and 3 for a refused registry.
fm_projects_lookup() {
  local reg=${1:?usage: fm_projects_lookup <registry-file> <project-name>}
  local name=${2:?usage: fm_projects_lookup <registry-file> <project-name>}
  local parsed mode yolo own repo branch forge_v forge pr_v pr hosts_csv
  case "$reg" in
    *.json)
      fm_projects_validate "$reg" || return 3
      if [ "$(jq -r --arg n "$name" 'has($n)' "$reg")" != true ]; then
        return 1
      fi
      mode=$(jq -r --arg n "$name" '.[$n].mode' "$reg")
      if [ "$(jq -r --arg n "$name" '.[$n].yolo' "$reg")" = true ]; then
        yolo=on
      else
        yolo=off
      fi
      if [ "$(jq -r --arg n "$name" '.[$n] | if has("own") and .own then "yes" else "no" end' "$reg")" = yes ]; then
        own=yes
      else
        own=no
      fi
      repo=$(jq -r --arg n "$name" '.[$n] | if .repo == null then "" else .repo end' "$reg")
      branch=$(jq -r --arg n "$name" '.[$n].branch // "fm/"' "$reg")
      forge_v=$(jq -r --arg n "$name" '.[$n].forge // "none"' "$reg")
      case "$forge_v" in none) forge=none ;; *) forge="forge=$forge_v" ;; esac
      pr_v=$(jq -r --arg n "$name" '.[$n].pr // "auto"' "$reg")
      case "$pr_v" in auto) pr=auto ;; *) pr="pr=$pr_v" ;; esac
      printf 'posture %s %s %s %s %s\n' "$mode" "$yolo" "$forge" "$pr" "$branch"
      printf 'host\n'
      printf 'own %s\n' "$own"
      printf 'own_misplaced no\n'
      hosts_csv=$(jq -r --arg n "$name" '.[$n] | if has("hosts") then .hosts | join(",") else "" end' "$reg")
      if [ -n "$hosts_csv" ]; then printf 'hosts %s\n' "$hosts_csv"; else printf 'hosts\n'; fi
      if [ -z "$repo" ]; then printf 'repo\n'; else printf 'repo %s\n' "$repo"; fi
      return 0 ;;
  esac
  parsed=$(awk -v n="$name" '
    function dist(x, y,   i, j, lx, ly, d, c, v) {
      lx = length(x); ly = length(y);
      for (i=0; i<=lx; i++) d[i,0] = i;
      for (j=0; j<=ly; j++) d[0,j] = j;
      for (i=1; i<=lx; i++) for (j=1; j<=ly; j++) {
        c = (substr(x,i,1) == substr(y,j,1)) ? 0 : 1;
        v = d[i-1,j] + 1;
        if (d[i,j-1] + 1 < v) v = d[i,j-1] + 1;
        if (d[i-1,j-1] + c < v) v = d[i-1,j-1] + c;
        d[i,j] = v;
      }
      return d[lx,ly];
    }
    {
      prefix = "- " n; plen = length(prefix);
      if (substr($0, 1, plen) != prefix) next
      after = substr($0, plen + 1);
      if (after != "" && substr(after, 1, 2) != " [" && substr(after, 1, 3) != " - ") next
      mode="no-mistakes"; yolo="off"; branch="fm/"; forge="none"; pr="auto"; host="";
      own="no"; misplaced="no"; mode_set=0;
      if (substr(after, 1, 2) == " [") {
        s="";
        nk = split(after, rest, " ");
        for (i=1; i<=nk; i++) { s = s (s==""?"":" ") rest[i]; if (rest[i] ~ /\]$/) break }
        gsub(/^\[|\]$/, "", s);
        k = split(s, a, " ");
        for (j=1; j<=k; j++) {
          if (a[j]=="+yolo") { yolo="on"; continue }
          if (a[j]=="+own") { own="yes"; if (!mode_set) { misplaced="yes"; mode=a[j]; mode_set=1 } continue }
          if (a[j] ~ /^branch=/) { branch = substr(a[j], 8); continue }
          if (a[j] ~ /^forge=/) { forge = a[j]; continue }
          if (a[j] ~ /^pr=/) { pr = a[j]; continue }
          if (a[j] ~ /^host=/) { host = substr(a[j], 6); continue }
          if (a[j] ~ /^[^=]+=/) {
            key = substr(a[j], 1, index(a[j], "=") - 1);
            e = dist(key, "forge");
            if (e >= 1 && e <= 2) print "near", a[j];
            if (mode_set == 0) { mode = a[j]; mode_set = 1 }
            continue
          }
          if (a[j] != "" && mode_set == 0) { mode = a[j]; mode_set = 1 }
        }
      }
      repo = "";
      nt = split($0, wt, /[ \t,;()]+/);
      for (i=1; i<=nt; i++) {
        t = wt[i];
        sub(/[.,;:!?)\]]+$/, "", t);
        if (t ~ /^(https?|ssh|git):\/\// || t ~ /^git@/ || t ~ /^file:\/\//) { repo = t; break }
        if (t ~ /^[A-Za-z0-9.-]+\.[A-Za-z][A-Za-z][A-Za-z0-9.-]*\//) { repo = t; break }
      }
      print "host", host;
      print "posture", mode, yolo, forge, pr, branch;
      print "own", own;
      print "own_misplaced", misplaced;
      if (repo == "") print "repo"; else print "repo", repo;
      exit;
    }
  ' "$reg")
  [ -n "$parsed" ] || return 1
  printf '%s\n' "$parsed"
}

# Prints project names, one per line.
fm_projects_names() {
  local reg=${1:?usage: fm_projects_names <registry-file>}
  case "$reg" in
    *.json)
      [ -f "$reg" ] || return 0
      fm_projects_validate "$reg" || return 3
      jq -r 'keys[]' "$reg" ;;
    *)
      [ -f "$reg" ] || return 0
      awk '
        substr($0, 1, 2) != "- " { next }
        {
          rest = substr($0, 3);
          cut = length(rest) + 1;
          i = index(rest, " ["); if (i && i < cut) cut = i;
          i = index(rest, " - "); if (i && i < cut) cut = i;
          name = substr(rest, 1, cut - 1);
          if (name != "") print name;
        }
      ' "$reg" ;;
  esac
}

# Prints the canonical {"name":{...}} record for shipping to another home.
fm_projects_record_json() {
  local reg=${1:?usage: fm_projects_record_json <registry-file> <project-name>}
  local name=${2:?usage: fm_projects_record_json <registry-file> <project-name>}
  local parsed posture_line mode yolo forge_shape pr_shape branch own repo
  local forge_v forge_present pr_v pr_present branch_present yolo_json rec
  local host_csv hosts_csv hosts_src hosts_present hosts_entry hosts_rest hosts_seen
  parsed=$(fm_projects_lookup "$reg" "$name") || return $?
  while IFS=" " read -r kind rest; do
    case "$kind" in
      posture) posture_line=$rest ;;
      own) own=$rest ;;
      repo) repo=$rest ;;
      host) host_csv=$rest ;;
      hosts) hosts_csv=$rest ;;
    esac
  done <<< "$parsed"
  read -r mode yolo forge_shape pr_shape branch <<< "$posture_line"
  case "$mode" in no-mistakes|direct-PR|local-only|no-mistakes-prod-only) ;; *)
    echo "refused: $reg: project \"$name\" holds unknown mode \"$mode\"" >&2
    return 3 ;;
  esac
  case "$yolo" in on) yolo_json=true ;; off) yolo_json=false ;; *)
    echo "refused: $reg: project \"$name\" holds unknown yolo binding" >&2
    return 3 ;;
  esac
  case "$own" in yes|no) ;; *)
    echo "refused: $reg: project \"$name\" holds unknown ownership binding" >&2
    return 3 ;;
  esac
  case "$forge_shape" in
    none) forge_v=none; forge_present=0 ;;
    forge=*) forge_v=${forge_shape#forge=}; forge_present=1 ;;
    *) echo "refused: $reg: project \"$name\" holds unknown forge binding \"$forge_shape\"" >&2; return 3 ;;
  esac
  if [ "$forge_present" = 1 ]; then
    case "$forge_v" in none|gerrit|forgejo|external) ;; *)
      echo "refused: $reg: project \"$name\" holds unknown forge \"$forge_v\"" >&2
      return 3 ;;
    esac
  fi
  case "$pr_shape" in
    auto) pr_v=auto; pr_present=0 ;;
    pr=*) pr_v=${pr_shape#pr=}; pr_present=1 ;;
    *) echo "refused: $reg: project \"$name\" holds unknown pr binding \"$pr_shape\"" >&2; return 3 ;;
  esac
  if [ "$pr_present" = 1 ] && [ "$pr_v" != manual ]; then
    echo "refused: $reg: project \"$name\" holds unknown pr binding \"pr=$pr_v\"" >&2
    return 3
  fi
  case "$branch" in fm/) branch_present=0 ;; *) branch_present=1 ;; esac
  if [ -n "$repo" ]; then
    repo=${repo%/}
    repo=${repo%.git}
    case "$repo" in
      /*|file://*|git@*|*'://'*) : ;;
      *) repo="https://$repo" ;;
    esac
  fi
  hosts_present=0
  hosts_src=${hosts_csv:-${host_csv:-}}
  if [ -n "$hosts_src" ]; then
    hosts_present=1
    hosts_seen="|"
    hosts_rest=$hosts_src
    while [ -n "$hosts_rest" ]; do
      case "$hosts_rest" in *,*) hosts_entry=${hosts_rest%%,*}; hosts_rest=${hosts_rest#*,} ;; *) hosts_entry=$hosts_rest; hosts_rest= ;; esac
      case "$hosts_entry" in ''|*[!A-Za-z0-9._-]*) echo "refused: $reg: project \"$name\" holds a host list that is not a list of route ids" >&2; return 3 ;; esac
      case "$hosts_seen" in *"|$hosts_entry|"*) echo "refused: $reg: project \"$name\" holds a host list with a repeated route \"$hosts_entry\"" >&2; return 3 ;; esac
      hosts_seen="$hosts_seen$hosts_entry|"
    done
  fi
  rec=$(jq -c -n \
    --arg rname "$name" \
    --arg mode "$mode" \
    --argjson yolo "$yolo_json" \
    --arg repo "$repo" \
    --arg own "$own" \
    --arg branch "$branch" \
    --arg branch_present "$branch_present" \
    --arg forge "$forge_v" \
    --arg forge_present "$forge_present" \
    --arg prv "$pr_v" \
    --arg pr_present "$pr_present" \
    --arg hosts_src "${hosts_csv:-${host_csv:-}}" \
    --argjson hosts_present "$hosts_present" \
    '{($rname): ({mode: $mode, yolo: $yolo}
      + if $repo == "" then {repo: null} else {repo: $repo} end
      + if $own == "yes" then {own: true} else {} end
      + if $branch_present == "1" then {branch: $branch} else {} end
      + if $forge_present == "1" then {forge: $forge} else {} end
      + if $pr_present == "1" then {pr: $prv} else {} end
      + if $hosts_present == 1 then {hosts: ($hosts_src | split(","))} else {} end)}') || return 3
  printf '%s\n' "$rec"
}

# Prints a legacy head line for a canonical record, for homes still on the old file.
fm_projects_record_to_mdline() {
  local name=${1:?usage: fm_projects_record_to_mdline <project-name> <record-json>}
  local rec=${2:?usage: fm_projects_record_to_mdline <project-name> <record-json>}
  local mode yolo own repo branch forge pr tokens prose stamp
  mode=$(jq -r '.mode // empty' <<< "$rec")
  case "$mode" in no-mistakes|direct-PR|local-only|no-mistakes-prod-only) ;; *)
    echo "refused: shipped record for project \"$name\" holds unknown mode" >&2
    return 3 ;;
  esac
  tokens=$mode
  yolo=$(jq -r 'if .yolo == true then "on" elif .yolo == false then "off" else "" end' <<< "$rec")
  [ "$yolo" = on ] && tokens="$tokens +yolo"
  own=$(jq -r 'if .own == true then "yes" else "no" end' <<< "$rec")
  [ "$own" = yes ] && tokens="$tokens +own"
  if jq -e 'has("branch")' <<< "$rec" >/dev/null; then
    branch=$(jq -r '.branch' <<< "$rec")
    tokens="$tokens branch=$branch"
  fi
  forge=$(jq -r '.forge // "none"' <<< "$rec")
  [ "$forge" != none ] && tokens="$tokens forge=$forge"
  pr=$(jq -r '.pr // "auto"' <<< "$rec")
  [ "$pr" != auto ] && tokens="$tokens pr=$pr"
  hosts_csv=$(jq -r 'if has("hosts") then .hosts | join(",") else "" end' <<< "$rec")
  [ -n "$hosts_csv" ] && tokens="$tokens host=$hosts_csv"
  repo=$(jq -r 'if .repo == null then "" else .repo end' <<< "$rec")
  stamp=$(date +%F)
  if [ -z "$repo" ]; then
    prose="seeded $stamp; local-only project"
  else
    prose="seeded $stamp: $repo"
  fi
  printf -- '- %s [%s] - %s\n' "$name" "$tokens" "$prose"
}

# Merges a shipped record into this home registry: the JSON file when the
# home has one, a legacy head line otherwise. Skips a project already recorded.
fm_projects_receive_record() {
  local dir=${1:?usage: fm_projects_receive_record <data-dir> <project-name> <record-json>}
  local name=${2:?usage: fm_projects_receive_record <data-dir> <project-name> <record-json>}
  local rec=${3:?usage: fm_projects_receive_record <data-dir> <project-name> <record-json>}
  local reg backup line
  [ -d "$dir" ] || mkdir -p "$dir" || return 3
  if ! jq -e --arg n "$name" 'has($n) and (.[$n] | type == "object")' <<< "$rec" >/dev/null 2>&1; then
    echo "refused: shipped record for project \"$name\" is not a project record" >&2
    return 3
  fi
  reg=$(fm_projects_file "$dir")
  case "$reg" in
    *.json)
      if [ -f "$reg" ] && jq -e --arg n "$name" 'has($n)' "$reg" >/dev/null 2>&1; then
        return 0
      fi
      if [ -f "$reg" ]; then
        backup=$(mktemp "${TMPDIR:-/tmp}/fm-projects-backup.XXXXXX") || return 3
        cp -- "$reg" "$backup" || { rm -f -- "$backup"; return 3; }
      else
        backup=
        printf '{}\n' > "$reg" || return 3
      fi
      if ! python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); r = json.loads(sys.argv[3]); d[sys.argv[2]] = r[sys.argv[2]]; json.dump(d, open(sys.argv[1], "w"), indent=2); open(sys.argv[1], "a").write(chr(10))' "$reg" "$name" "$rec"; then
        if [ -n "$backup" ]; then cp -- "$backup" "$reg"; else rm -f -- "$reg"; fi
        echo "refused: could not merge the shipped record for project \"$name\" into $reg" >&2
        [ -n "$backup" ] && rm -f -- "$backup"
        return 3
      fi
      if ! fm_projects_validate "$reg"; then
        if [ -n "$backup" ]; then cp -- "$backup" "$reg"; else rm -f -- "$reg"; fi
        [ -n "$backup" ] && rm -f -- "$backup"
        return 3
      fi
      [ -n "$backup" ] && rm -f -- "$backup"
      return 0 ;;
  esac
  if [ -f "$reg" ] && fm_projects_lookup "$reg" "$name" >/dev/null 2>&1; then
    return 0
  fi
  line=$(fm_projects_record_to_mdline "$name" "$rec") || return 3
  printf '%s\n' "$line" >> "$reg" || return 3
}

# Prints unit-separator rows: name, host, own, own_as_mode. The legacy file
# keeps its exact match and token rules; the JSON file derives host as empty
# and own_as_mode as no, since placement comes from the machine order.
fm_projects_registry_rows() {
  local reg=${1:?usage: fm_projects_registry_rows <registry-file> [project-name]}
  local want=${2:-} entry name own
  case "$reg" in
    *.json)
      [ -f "$reg" ] || return 0
      fm_projects_validate "$reg" || return 3
      jq -r 'to_entries[] | "\(.key)\u001f\(if (.value.own // false) then "yes" else "no" end)"' "$reg" |
      while IFS= read -r entry; do
        own=${entry##*$'\037'}
        name=${entry%$'\037'*}
        if [ -n "$want" ] && [ "$name" != "$want" ]; then continue; fi
        printf '%s\037%s\037%s\037%s\n' "$name" "" "$own" no
      done ;;
    *)
      [ -f "$reg" ] || return 0
      awk -v want="$want" '
        substr($0, 1, 2) != "- " { next }
        {
          rest = substr($0, 3)
          if (want != "") {
            if (substr(rest, 1, length(want)) != want) next
            after = substr(rest, length(want) + 1)
            if (after != "" && substr(after, 1, 2) != " [" && substr(after, 1, 3) != " - ") next
            name = want
          } else {
            cut = length(rest) + 1
            i = index(rest, " ["); if (i && i < cut) cut = i
            i = index(rest, " - "); if (i && i < cut) cut = i
            name = substr(rest, 1, cut - 1)
            after = substr(rest, cut)
          }
          host = ""; own = "no"; own_as_mode = "no"; mode_seen = 0
          if (substr(after, 1, 2) == " [") {
            s = ""
            nk = split(after, parts, " ")
            for (i = 1; i <= nk; i++) { s = s (s == "" ? "" : " ") parts[i]; if (parts[i] ~ /\]$/) break }
            gsub(/^\[|\]$/, "", s)
            k = split(s, tok, " ")
            for (j = 1; j <= k; j++) {
              if (tok[j] == "+own") { own = "yes"; if (!mode_seen) own_as_mode = "yes"; continue }
              if (tok[j] == "+yolo" || tok[j] ~ /^(branch|forge|pr)=/) continue
              if (tok[j] ~ /^host=/) { host = substr(tok[j], 6); continue }
              if (tok[j] != "") mode_seen = 1
            }
          }
          printf "%s\037%s\037%s\037%s\n", name, host, own, own_as_mode
          if (want != "") exit
        }
      ' "$reg" ;;
  esac
}

# Prints one unit-separator row per pinned project in a JSON registry:
# name, hosts as comma-joined routes, own as yes/no. A legacy file prints
# nothing, since its pins stay in host= and the rows check covers them.
fm_projects_pins() {
  local reg=${1:?usage: fm_projects_pins <registry-file>}
  case "$reg" in
    *.json)
      fm_projects_validate "$reg" || return 3
      jq -r 'to_entries[] | "\(.key)\u001f\(if (.value | has("hosts")) then (.value.hosts | join(",")) else "" end)\u001f\(if (.value.own // false) then "yes" else "no" end)"' "$reg" ;;
    *) [ -f "$reg" ] || return 0 ;;
  esac
}

