#!/usr/bin/env bash
# The cap on live workers one home supervises, counted across every runner.
# Requires bin/fm-backend.sh for fm_meta_get.

FM_WORKER_LIMIT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
FM_WORKER_LIMIT_DEFAULT=8
# shellcheck disable=SC2034 # read by bin/fm-spawn.sh after sourcing.
FM_WORKER_LIMIT_DEFER_EXIT=75

fm_worker_limit_config() {  # <config-dir>
  local line lineno=0 value=
  FM_WORKER_LIMIT_FILE="$1/worker-limit"
  FM_WORKER_LIMIT=$FM_WORKER_LIMIT_DEFAULT
  FM_WORKER_LIMIT_ERROR=
  if [ ! -e "$FM_WORKER_LIMIT_FILE" ] && [ ! -L "$FM_WORKER_LIMIT_FILE" ]; then
    return 0
  fi
  if [ ! -f "$FM_WORKER_LIMIT_FILE" ] || [ ! -r "$FM_WORKER_LIMIT_FILE" ]; then
    FM_WORKER_LIMIT_ERROR="$FM_WORKER_LIMIT_FILE is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    line=${line%%#*}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [ -n "$line" ] || continue
    if [ -n "$value" ]; then
      FM_WORKER_LIMIT_ERROR="$FM_WORKER_LIMIT_FILE line $lineno gives a second value; the file holds one limit"
      return 1
    fi
    case "$line" in
      *[!0-9]* | 0*)
        FM_WORKER_LIMIT_ERROR="$FM_WORKER_LIMIT_FILE line $lineno is not a positive integer"
        return 1
        ;;
    esac
    if [ "${#line}" -gt 6 ]; then
      FM_WORKER_LIMIT_ERROR="$FM_WORKER_LIMIT_FILE line $lineno is longer than six digits"
      return 1
    fi
    value=$line
  done < "$FM_WORKER_LIMIT_FILE"
  if [ -z "$value" ]; then
    FM_WORKER_LIMIT_ERROR="$FM_WORKER_LIMIT_FILE holds no limit"
    return 1
  fi
  FM_WORKER_LIMIT=$value
}

# note, followup, and resolved lines leave the lifecycle state where it was.
fm_worker_stopped() {  # <status-file>
  local line wl_verb stopped=1
  if ! command -v status_line_verb >/dev/null 2>&1; then
    # shellcheck source=bin/fm-classify-lib.sh
    . "$FM_WORKER_LIMIT_LIB_DIR/fm-classify-lib.sh"
  fi
  [ -f "$1" ] && [ -r "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    status_line_verb "$line" wl_verb
    case "$wl_verb" in
      done | failed) stopped=0 ;;
      working | needs-decision | blocked | "${FM_CLASSIFY_PAUSED_VERB:-${FM_CLASSIFY_PAUSED_VERB_DEFAULT:-paused}}") stopped=1 ;;
    esac
  done < "$1"
  return "$stopped"
}

# An unreadable record fails the count, because skipping it would undercount.
# shellcheck disable=SC2034 # Output global, read by the sourcing caller.
fm_worker_live_count() {  # <state-dir> <own-id>
  local state=$1 self=$2 meta id
  FM_WORKER_LIVE_COUNT=0
  FM_WORKER_LIVE_IDS=
  FM_WORKER_LIMIT_ERROR=
  [ -e "$state" ] || return 0
  if [ ! -d "$state" ] || [ ! -r "$state" ] || [ ! -x "$state" ]; then
    FM_WORKER_LIMIT_ERROR="state directory $state cannot be read"
    return 1
  fi
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=$(basename "$meta" .meta)
    [ "$id" != "$self" ] || continue
    if [ ! -r "$meta" ]; then
      FM_WORKER_LIMIT_ERROR="task record $meta cannot be read"
      return 1
    fi
    [ -z "$(fm_meta_get "$meta" pr)" ] || continue
    fm_worker_stopped "$state/$id.status" && continue
    FM_WORKER_LIVE_COUNT=$((FM_WORKER_LIVE_COUNT + 1))
    FM_WORKER_LIVE_IDS="${FM_WORKER_LIVE_IDS:+$FM_WORKER_LIVE_IDS, }$id"
  done
}

# 0 admits, FM_WORKER_LIMIT_DEFER_EXIT is full, 1 is unreadable.
fm_worker_limit_admits() {  # <config-dir> <state-dir> <own-id>
  fm_worker_limit_config "$1" || return 1
  fm_worker_live_count "$2" "$3" || return 1
  [ "$FM_WORKER_LIVE_COUNT" -lt "$FM_WORKER_LIMIT" ] || return "$FM_WORKER_LIMIT_DEFER_EXIT"
}
