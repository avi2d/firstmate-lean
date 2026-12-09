# shellcheck shell=bash
# Needs SCRIPT_DIR set by the caller.

# shellcheck source=bin/fm-brief-heading-lib.sh
. "$SCRIPT_DIR/fm-brief-heading-lib.sh"

FM_REMOTE_SYNC_MAX_BYTES=${FM_REMOTE_JOB_MAX_BYTES:-1048576}

fm_remote_sync_rewrite() {  # <parent-task-dir> <host-task-dir>; brief on stdin, rewritten brief on stdout
  FM_RSYNC_FROM=$1 FM_RSYNC_TO=$2 awk '
    BEGIN { from = ENVIRON["FM_RSYNC_FROM"]; to = ENVIRON["FM_RSYNC_TO"] }
    {
      out = ""
      rest = $0
      while ((i = index(rest, from)) > 0) {
        before = i > 1 ? substr(rest, i - 1, 1) : (out == "" ? "" : substr(out, length(out), 1))
        after = substr(rest, i + length(from), 1)
        if (before ~ /[A-Za-z0-9._\/-]/ || after ~ /[A-Za-z0-9._-]/) {
          out = out substr(rest, 1, i + length(from) - 1)
        } else {
          out = out substr(rest, 1, i - 1) to
        }
        rest = substr(rest, i + length(from))
      }
      print out rest
    }'
}

fm_remote_sync_warn_unstaged() {  # <brief> <parent-task-dir> <task-id>
  local brief=$1 dir=$2 id=$3 path
  {
    fm_brief_task_heading_body "$brief" "## Captain's intent"
    fm_brief_task_heading_body "$brief" '## Firstmate spec'
  } | { grep -oE '/[A-Za-z0-9._~+@%-]+(/[A-Za-z0-9._~+@%-]+)*' || true; } | sort -u | while IFS= read -r path; do
    while [ "${path%.}" != "$path" ]; do path=${path%.}; done
    case "$path" in "$dir"|"$dir"/*) continue ;; "$HOME"/*) ;; *) continue ;; esac
    [ -e "$path" ] || continue
    printf 'warning: the brief names %s, which the execution host cannot read; copy it into %s/inputs/, name it from there, and run bin/fm-remote-sync.sh %s\n' "$path" "$dir" "$id" >&2
  done
}

fm_remote_sync_inputs() {  # <route> <task-id> <parent-task-dir>
  local route=$1 id=$2 dir=$3 archive rc=0
  [ -d "$dir/inputs" ] && [ ! -L "$dir/inputs" ] || return 0
  archive=$(mktemp "${TMPDIR:-/tmp}/fm-remote-inputs.XXXXXX") || return 1
  COPYFILE_DISABLE=1 tar -cf "$archive" -C "$dir" inputs || { rm -f -- "$archive"; echo "error: cannot archive $dir/inputs" >&2; return 1; }
  if [ "$(wc -c < "$archive")" -gt "$FM_REMOTE_SYNC_MAX_BYTES" ]; then
    rm -f -- "$archive"
    echo "error: $dir/inputs exceeds the $FM_REMOTE_SYNC_MAX_BYTES-byte transfer bound; keep inputs smaller or place the large files on the host" >&2
    return 1
  fi
  "$SCRIPT_DIR/fm-on.sh" --stdin "$route" fm-remote-worker-control.sh stage-inputs "$id" < "$archive" >/dev/null || rc=$?
  rm -f -- "$archive"
  return "$rc"
}

fm_remote_sync_brief() {  # <route> <task-id> <parent-task-dir> <host-task-dir>
  local rewritten rc=0
  rewritten=$(mktemp "${TMPDIR:-/tmp}/fm-remote-brief.XXXXXX") || return 1
  fm_remote_sync_rewrite "$3" "$4" < "$3/brief.md" > "$rewritten" || rc=$?
  if [ "$rc" -eq 0 ]; then
    "$SCRIPT_DIR/fm-on.sh" --stdin "$1" fm-remote-worker-control.sh update-brief "$2" < "$rewritten" >/dev/null || rc=$?
  fi
  rm -f -- "$rewritten"
  return "$rc"
}

fm_remote_sync_task() {  # <route> <task-id> <parent-task-dir> <host-home>
  fm_remote_sync_warn_unstaged "$3/brief.md" "$3" "$2"
  fm_remote_sync_inputs "$1" "$2" "$3" || return 1
  fm_remote_sync_brief "$1" "$2" "$3" "$4/data/$2"
}
