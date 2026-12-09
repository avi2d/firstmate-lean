# shellcheck shell=bash
# Brief heading reader.
# Usage: . bin/fm-brief-heading-lib.sh
#
# This file is the single owner of how a brief's sections are read: the
# `# Task` subsections bin/fm-brief.sh scaffolds feed the no-mistakes
# `--intent` contract in bin/fm-dod-lib.sh, spawn and promotion validation,
# and the task text bin/fm-dispatch-resolve.sh sends to the router, so every
# consumer sees the same section bodies.

# Scaffolded Task text can contain headings, so its boundary is the scaffold's next section.
FM_BRIEF_TASK_END_HEADINGS=$'# Herdr isolation - HARD SAFETY CONTRACT\n# Herdr lifecycle declaration - NOT ENABLED\n# Setup'
FM_BRIEF_TASK_SUBSECTIONS=$'## Person\'s intent\n## Captain\'s intent\n## Orchestrator spec\n## Orchestrator spec'

# Parse an exact ATX heading outside fenced blocks. Body mode prints through
# the next unfenced heading at the same or a higher level; present mode reports
# whether the heading exists. A newline-separated stops list, when given, makes
# those exact lines the only boundaries. The titled modes take a bare title
# instead and match it case-insensitively at any heading level.
fm_brief_heading_parse() {  # <file|-> <heading|title> <body|present|omit-lines|titled-present|omit-titled-section|omit-titled-headings> [omit-lines] [stops]
  local file=$1 heading=$2 mode=$3 input=$1 lines=${4:-} stops=${5:-}
  if [ "$file" = - ]; then
    input=/dev/stdin
  else
    [ -f "$file" ] || { [ "$mode" = body ]; return; }
  fi
  FM_BRIEF_OMIT_LINES="$lines" FM_BRIEF_STOPS="$stops" awk -v heading="$heading" -v mode="$mode" '
    BEGIN {
      if (mode == "omit-lines") split(ENVIRON["FM_BRIEF_OMIT_LINES"], omit_lines, "\n")
      if (ENVIRON["FM_BRIEF_STOPS"] != "") {
        split(ENVIRON["FM_BRIEF_STOPS"], stop_lines, "\n")
        for (n in stop_lines) is_stop[stop_lines[n]] = 1
      }
      want = tolower(heading)
      target_level = 0
      while (substr(heading, target_level + 1, 1) == "#") target_level++
    }
    {
      line = $0
      scan = line
      spaces = 0
      while (spaces < 3 && substr(scan, 1, 1) == " ") {
        scan = substr(scan, 2)
        spaces++
      }
      marker = substr(scan, 1, 1)
      marker_len = 0
      if (marker == "`" || marker == "~") {
        while (substr(scan, marker_len + 1, 1) == marker) marker_len++
      }
      is_fence = marker_len >= 3
      was_fenced = fenced

      if (is_fence) {
        rest = substr(scan, marker_len + 1)
        if (!fenced) {
          fenced = 1
          fence_marker = marker
          fence_len = marker_len
        } else if (marker == fence_marker && marker_len >= fence_len && rest ~ /^[[:space:]]*$/) {
          fenced = 0
        }
      }

      if (mode == "omit-lines") {
        keep = 1
        if (!is_fence && !was_fenced && line != "")
          for (n in omit_lines)
            if (line == omit_lines[n]) { keep = 0; break }
        if (keep) print line
        next
      }

      heading_level = 0
      heading_title = ""
      if (!is_fence && !was_fenced) {
        while (substr(scan, heading_level + 1, 1) == "#") heading_level++
        if (heading_level >= 1 && heading_level <= 6 && substr(scan, heading_level + 1, 1) ~ /^[[:space:]]?$/) {
          heading_title = tolower(substr(scan, heading_level + 1))
          sub(/^[[:space:]]+/, "", heading_title)
          sub(/[[:space:]]+#*[[:space:]]*$/, "", heading_title)
        } else {
          heading_level = 0
        }
      }
      titled = heading_level && heading_title == want
      if (mode == "titled-present") {
        if (titled) found = 1
        next
      }
      if (mode == "omit-titled-section") {
        if (heading_level && omit_level && heading_level <= omit_level) omit_level = 0
        if (titled && !omit_level) omit_level = heading_level
        if (!omit_level) print line
        next
      }
      if (mode == "omit-titled-headings") {
        if (!titled) print line
        next
      }

      if (!found && !was_fenced && line == heading) {
        found = 1
        if (mode == "present") next
        grab = 1
        next
      }
      boundary = 0
      if (!is_fence && !was_fenced) {
        level = 0
        while (substr(scan, level + 1, 1) == "#") level++
        boundary = level > 0 && level <= target_level && substr(scan, level + 1, 1) ~ /^[[:space:]]?$/
        if (ENVIRON["FM_BRIEF_STOPS"] != "") boundary = (line in is_stop)
      }

      if (mode == "present" || !grab) next
      if (boundary) exit
      print line
    }
    END {
      if ((mode == "present" || mode == "titled-present") && !found) exit 1
    }
  ' "$input"
}

fm_brief_titled_present() {  # <file> <title>
  fm_brief_heading_parse "$1" "$2" titled-present >/dev/null
}

fm_brief_omit_titled_section() {  # <file> <title>
  fm_brief_heading_parse "$1" "$2" omit-titled-section
}

fm_brief_omit_titled_headings() {  # <file> <title>
  fm_brief_heading_parse "$1" "$2" omit-titled-headings
}

fm_brief_omit_lines() {
  fm_brief_heading_parse "$1" '' omit-lines "$2"
}

fm_brief_has_task_boundary() {
  local boundary task
  task=$(fm_brief_heading_parse "$1" '# Task' body)
  { fm_brief_heading_parse - "## Person's intent" present >/dev/null <<< "$task" || fm_brief_heading_parse - "## Captain's intent" present >/dev/null <<< "$task"; } || return 1
  while IFS= read -r boundary; do
    fm_brief_heading_parse "$1" "$boundary" present >/dev/null && return 0
  done <<< "$FM_BRIEF_TASK_END_HEADINGS"
  return 1
}

fm_brief_heading_body() {  # <file> <heading>
  if [ "$2" = "# Task" ] && fm_brief_has_task_boundary "$1"; then
    fm_brief_heading_parse "$1" "$2" body '' "$FM_BRIEF_TASK_END_HEADINGS"
  else
    fm_brief_heading_parse "$1" "$2" body
  fi
}

fm_brief_heading_present() {  # <file> <heading>
  fm_brief_heading_parse "$1" "$2" present >/dev/null
}

fm_brief_task_intent_body() {  # <file>; the Person's intent body, else the legacy Captain's intent body
  local body
  body=$(fm_brief_task_heading_body "$1" "## Person's intent")
  [ -n "$body" ] || body=$(fm_brief_task_heading_body "$1" "## Captain's intent")
  printf '%s' "$body"
}

fm_brief_task_spec_body() {  # <file>; the Orchestrator spec body, else the legacy Firstmate spec body
  local body
  body=$(fm_brief_task_heading_body "$1" "## Orchestrator spec")
  [ -n "$body" ] || body=$(fm_brief_task_heading_body "$1" "## Orchestrator spec")
  printf '%s' "$body"
}

fm_brief_task_intent_present() {  # <file>
  fm_brief_task_heading_present "$1" "## Person's intent" || fm_brief_task_heading_present "$1" "## Captain's intent"
}

fm_brief_task_spec_present() {  # <file>
  fm_brief_task_heading_present "$1" "## Orchestrator spec" || fm_brief_task_heading_present "$1" "## Orchestrator spec"
}

fm_brief_task_heading_body() {  # <file> <heading>
  local task
  task=$(fm_brief_heading_body "$1" "# Task")
  fm_brief_heading_parse - "$2" body '' "$FM_BRIEF_TASK_SUBSECTIONS" <<<"$task"
}

fm_brief_task_heading_present() {  # <file> <heading>
  local task
  task=$(fm_brief_heading_body "$1" "# Task")
  fm_brief_heading_parse - "$2" present >/dev/null <<<"$task"
}

