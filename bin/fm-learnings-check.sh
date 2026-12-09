#!/usr/bin/env bash
# fm-learnings-check.sh - refuse data/learnings.md entries that pollute startup memory.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export FM_HOME
exec python3 - "$@" <<'PY'
import argparse
import os
import re
import sys

PERISHABLE_RE = re.compile(r"<!--p:\d{4}-\d{2}-\d{2}(?:/\d+)?-->")
MARKER_RE = re.compile(r"<!--(?:[ap]:\d{4}-\d{2}-\d{2}(?:/\d+)?|P|g|t:[^>]*)-->")
COMMENT_LINE_RE = re.compile(r"^\s*<!--.*-->\s*$")
BULLET_RE = re.compile(r"^(?:[-*+]|\d+[.)])\s+")
OCTET = r"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)"
IPV4_RE = re.compile(r"(?<![\w.])" + OCTET + r"(?:\." + OCTET + r"){3}(?!\w)(?!\.\d)")
UUID_RE = re.compile(
    r"(?<![\w-])[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}(?![\w-])"
)
TOKEN_RE = re.compile(
    r"(?<![\w-])(?:gh[opsur]_[A-Za-z0-9]{20,}|github_pat_\w{20,}|glpat-[\w-]{20,}"
    r"|sk-[\w-]{20,}|xox[abposr]-[\w-]{10,}|AKIA[0-9A-Z]{16})"
)
PATH_RE = re.compile(r"(?:~|\$\{?\w+\}?|\.{1,2})?/[^\s\x60'\"<>()\[\],;]+")
SECRET_COMPONENT_RE = re.compile(
    r"token|secret|credential|passw|api[-_]?key|private[-_]?key|^\.netrc$|^\.env(?:\.|$)"
    r"|^id_(?:rsa|dsa|ecdsa|ed25519)$|\.(?:pem|p12|pfx|key)$",
    re.IGNORECASE,
)
SOURCE_SUFFIX_RE = re.compile(r"\.(?:sh|md|py|js|cjs|mjs|ts|go|rs|rb|java|c|h)$", re.IGNORECASE)
TASK_RE = re.compile(r"(?<![\w.-])([A-Za-z][A-Za-z0-9_]*(?:-[A-Za-z][A-Za-z0-9_]*)*)-(\d+)(?![\w-])")
NOT_TASK_PREFIXES = {"utf", "sha", "iso", "rfc", "x86", "ucs", "latin"}
BUG_RE = re.compile(r"\bbug(?:s|gy)?\b", re.IGNORECASE)


def parse_args():
    home = os.environ.get("FM_HOME", "")
    data = os.environ.get("FM_DATA_OVERRIDE", os.path.join(home, "data"))
    parser = argparse.ArgumentParser(
        prog="fm-learnings-check.sh",
        description="Refuse data/learnings.md entries that pollute startup memory.",
        epilog=(
            "An entry is one top-level list item with its continuation lines, or one "
            "plain paragraph. "
            "Refused kinds: an IPv4 address; a secret identifier, which is a "
            "Bitwarden-style item id (a UUID), a path to a token, secret, key, or "
            "credential file, or a token itself; a task id like orc-12 in an entry "
            "without a perishable <!--p:YYYY-MM-DD--> marker; a note about a tool bug "
            "that is not perishable or does not name the fixing task's id; and a "
            "duplicate of an earlier entry. "
            "Names like utf-8, sha-256, iso-8601, rfc-3339, and x86-64 are not task ids. "
            "A refusal names the line and the kind and never prints a matched "
            "address or secret. "
            "Reads only. Exit 0 when the file is clean or absent, 1 when an entry is "
            "refused, 2 when the file is unreadable."
        ),
    )
    parser.add_argument("--learnings", default=os.path.join(data, "learnings.md"))
    return parser.parse_args()


def entries_of(lines):
    current = None
    fenced = False
    for number, line in enumerate(lines, start=1):
        stripped = line.strip()
        if stripped.startswith("\x60\x60\x60") or stripped.startswith("~~~"):
            fenced = not fenced
            if current is not None:
                current[1].append((number, line))
            continue
        if fenced:
            if current is not None:
                current[1].append((number, line))
            continue
        if not stripped or stripped.startswith("#") or COMMENT_LINE_RE.match(line):
            if current is not None:
                yield current
                current = None
            continue
        if BULLET_RE.match(line):
            if current is not None:
                yield current
            current = (number, [(number, line)])
            continue
        if current is None:
            current = (number, [(number, line)])
        else:
            current[1].append((number, line))
    if current is not None:
        yield current


def secret_kind(line):
    if UUID_RE.search(line):
        return "a secret identifier (a Bitwarden-style item id)"
    if TOKEN_RE.search(line):
        return "a secret identifier (a token)"
    for match in PATH_RE.finditer(line):
        parts = [part for part in match.group(0).rstrip(".:").split("/") if part]
        if not parts or SOURCE_SUFFIX_RE.search(parts[-1]):
            continue
        if any(SECRET_COMPONENT_RE.search(part) for part in parts):
            return "a secret identifier (a token or credential file path)"
    return None


def task_ids(text):
    found = []
    for match in TASK_RE.finditer(MARKER_RE.sub(" ", text)):
        if match.group(1).lower() in NOT_TASK_PREFIXES:
            continue
        found.append(match.group(0))
    return found


def normalize(text):
    text = MARKER_RE.sub(" ", text)
    text = BULLET_RE.sub("", text.strip())
    text = re.sub(r"\s+", " ", text).strip().lower()
    return text.rstrip(" .;:")


def main():
    args = parse_args()
    path = args.learnings
    if not path or (not os.path.exists(path) and not os.path.islink(path)):
        return 0
    if os.path.islink(path) or not os.path.isfile(path):
        sys.stderr.write("fm-learnings-check: learnings file is not an ordinary regular file\n")
        return 2
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except (OSError, UnicodeDecodeError):
        sys.stderr.write("fm-learnings-check: learnings file could not be read\n")
        return 2

    refusals = []
    for number, line in enumerate(lines, start=1):
        if IPV4_RE.search(line):
            refusals.append((number, "holds an IPv4 address; name the host by its route or alias instead"))
        kind = secret_kind(line)
        if kind:
            refusals.append((number, "holds %s; keep it in the secret store and name only what it is" % kind))

    seen = {}
    for first, body in entries_of(lines):
        text = " ".join(line for _, line in body)
        perishable = bool(PERISHABLE_RE.search(text))
        ids = task_ids(text)
        if BUG_RE.search(text):
            if not perishable or not ids:
                refusals.append((
                    first,
                    "notes a tool bug; keep it only as a perishable <!--p:YYYY-MM-DD--> entry "
                    "that names the fixing task's id, or move it to that task",
                ))
        elif ids and not perishable:
            refusals.append((
                first,
                "names task %s without a perishable <!--p:YYYY-MM-DD--> marker; "
                "mark it perishable or move it to that task's backlog item" % ids[0],
            ))
        key = normalize(text)
        if not key:
            continue
        if key in seen:
            refusals.append((first, "duplicates the entry at line %d; keep one" % seen[key]))
        else:
            seen[key] = first

    for number, message in sorted(refusals, key=lambda item: item[0]):
        sys.stdout.write("refused: data/learnings.md line %d: %s\n" % (number, message))
    return 1 if refusals else 0


sys.exit(main())
PY
