#!/usr/bin/env bash
# fm-auto-dispatch-lib.sh - the lowest task priority this home starts without
# the user's word (docs/configuration.md "Automatic dispatch threshold").

FM_AUTO_DISPATCH_DEFAULT=1

fm_auto_dispatch_refuse() {  # <problem>
  printf 'automatic dispatch threshold not read: %s\n' "$1" >&2
}

# Sets FM_AUTO_DISPATCH_FILE, and FM_AUTO_DISPATCH_MAX to a number from 0 to 4,
# 1 when the file is absent.
# Returns 1 and names the problem on stderr when the file cannot be read or does
# not hold one priority, because a guessed threshold could start work the user
# kept for themselves.
fm_auto_dispatch_read() {  # <config-dir>
  local value
  FM_AUTO_DISPATCH_FILE="$1/auto-dispatch-priority"
  FM_AUTO_DISPATCH_MAX=$FM_AUTO_DISPATCH_DEFAULT
  if [ ! -e "$FM_AUTO_DISPATCH_FILE" ] && [ ! -L "$FM_AUTO_DISPATCH_FILE" ]; then
    return 0
  fi
  if [ ! -f "$FM_AUTO_DISPATCH_FILE" ] || [ ! -r "$FM_AUTO_DISPATCH_FILE" ]; then
    fm_auto_dispatch_refuse "$FM_AUTO_DISPATCH_FILE is not a readable regular file"
    return 1
  fi
  value=$(sed -e 's/#.*//' "$FM_AUTO_DISPATCH_FILE" | tr -d '[:space:]')
  case "$value" in
    [pP][0-4]) FM_AUTO_DISPATCH_MAX=${value#?} ;;
    *)
      fm_auto_dispatch_refuse "$FM_AUTO_DISPATCH_FILE must hold one of p0, p1, p2, p3, or p4"
      return 1
      ;;
  esac
}

# Keeps the ready rows on stdin whose priority is at most FM_AUTO_DISPATCH_MAX
# and recounts them; every other line passes through in place.
# Precondition: fm_auto_dispatch_read succeeded in this shell.
fm_auto_dispatch_filter_ready() {  # <queued list with the priority field last>
  LC_ALL=C awk -v max="$FM_AUTO_DISPATCH_MAX" '
    function id(row) {
      sub(/^[[:space:]]+/, "", row)
      sub(/,.*/, "", row)
      return row
    }
    function print_ready(    i) {
      print "count: " n + 0
      if (n) {
        printf "ready[%d]%s\n", n, columns
        for (i = 1; i <= n; i++) print kept[i]
      } else {
        print "ready: 0 unblocked queued tasks at priority p" max " or higher"
      }
    }
    FILENAME != "-" {
      if ($0 ~ /^tasks\[[0-9]+\]\{id,.*,priority\}:$/) { task_rows = 1; next }
      if ($0 !~ /^[[:space:]]/) task_rows = 0
      if (task_rows && match($0, /,[0-4]$/)) priority[id($0)] = substr($0, RSTART + 1) + 0
      next
    }
    /^count: / { pending_count = $0; next }
    /^ready\[[0-9]+\]\{id,/ {
      columns = substr($0, index($0, "{"))
      ready_rows = 1
      pending_count = ""
      next
    }
    ready_rows && /^[[:space:]]/ {
      if ((id($0) in priority) && priority[id($0)] <= max) kept[++n] = $0
      next
    }
    ready_rows { print_ready(); ready_rows = 0 }
    {
      if (pending_count != "") print pending_count
      pending_count = ""
      print
    }
    END {
      if (ready_rows) print_ready()
      else if (pending_count != "") print pending_count
    }
  ' <(printf '%s\n' "$1") -
}
