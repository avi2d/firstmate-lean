#!/usr/bin/env bash
# fm-captain-check.sh - refuse data/captain.md lines that belong in Backlog.md.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export FM_HOME
exec python3 - "$@" <<'PY'
import argparse
import os
import re
import sys

TASK_RE = re.compile(r"[A-Za-z][A-Za-z0-9_]*-\d+")
PRIORITY_RE = re.compile(r"\b[Pp][0-4]\b")
WORD_RE = re.compile(r"\bpriority\b", re.IGNORECASE)


def parse_args():
    home = os.environ.get("FM_HOME", "")
    data = os.environ.get("FM_DATA_OVERRIDE", os.path.join(home, "data"))
    parser = argparse.ArgumentParser(
        prog="fm-captain-check.sh",
        description="Refuse data/captain.md lines that belong in Backlog.md.",
        epilog=(
            "A line is refused when it names a task id like orc-12 or a "
            "priority like p0 or the word priority. "
            "A task id belongs in the Backlog.md task body. "
            "A priority belongs in that task's Backlog.md priority field. "
            "Reads only and prints one refused line per offending captain.md line."
        ),
    )
    parser.add_argument("--captain", default=os.path.join(data, "captain.md"))
    return parser.parse_args()


def main():
    args = parse_args()
    path = args.captain
    if not path or (not os.path.exists(path) and not os.path.islink(path)):
        return 0
    if os.path.islink(path) or not os.path.isfile(path):
        sys.stderr.write("fm-captain-check: captain file is not an ordinary regular file\n")
        return 2
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except OSError:
        sys.stderr.write("fm-captain-check: captain file could not be read\n")
        return 2
    refused = 0
    for number, line in enumerate(lines, start=1):
        task = TASK_RE.search(line)
        priority = PRIORITY_RE.search(line) or WORD_RE.search(line)
        if not task and not priority:
            continue
        refused += 1
        text = line.strip()
        if task and priority:
            sys.stdout.write(
                "refused: data/captain.md line %d: %s belongs in the Backlog.md task %s priority field, not in data/captain.md\n"
                % (number, text, task.group(0))
            )
        elif task:
            sys.stdout.write(
                "refused: data/captain.md line %d: %s belongs in the Backlog.md task %s body, not in data/captain.md\n"
                % (number, text, task.group(0))
            )
        else:
            sys.stdout.write(
                "refused: data/captain.md line %d: %s belongs in that task's Backlog.md priority field, not in data/captain.md\n"
                % (number, text)
            )
    return 1 if refused else 0


sys.exit(main())
PY
