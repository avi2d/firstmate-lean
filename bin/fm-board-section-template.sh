#!/usr/bin/env bash
# Print the section template for one mandatory report type from presets.json.
set -u

usage() {
  cat <<'EOF'
Usage: fm-board-section-template.sh <type>

Print the section template for <type> from bin/board-sections/presets.json.
Refuses an unknown type and names the valid ones.
EOF
  exit 2
}

case "${1:-}" in
  -h|--help) usage ;;
esac

[ "$#" -eq 1 ] || { echo "error: takes exactly one report type" >&2; exit 2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export FM_BOARD_SECTION_TYPE=$1
export FM_BOARD_SECTION_PRESETS="$ROOT/bin/board-sections/presets.json"
exec python3 - <<'PY'
import json
import os
import sys
from pathlib import Path

rtype = os.environ["FM_BOARD_SECTION_TYPE"]
presets_path = Path(os.environ["FM_BOARD_SECTION_PRESETS"])
try:
    presets = json.loads(presets_path.read_text())
except (OSError, ValueError) as exc:
    sys.exit("error: cannot read section presets at %s: %s" % (presets_path, exc))
if rtype not in presets:
    sys.exit("error: unknown report type %r (want one of: %s)" % (rtype, ", ".join(sorted(presets))))
rows = presets[rtype]
forms = [row[1] for row in rows]
conditional = [row[0] for row in rows if len(row) == 3]
print("# Report sections (type: %s)" % rtype)
print("Build the board or report page with exactly these sections in this order.")
print("Write each section as <section data-section=\"<name>\" data-form=\"<form>\"> inside the report element.")
for row in rows:
    print("- %s (%s)" % (row[0], row[1]))
if conditional:
    print("Declare data-relationship=\"yes\" or \"no\" on the report element.")
    if len(conditional) == 1:
        print("Include the %s section only when the answer is yes." % conditional[0])
    else:
        print("Include the %s sections only when the answer is yes." % ", ".join(conditional))
if ("ask", "choice") not in [(row[0], row[1]) for row in rows]:
    print("When the page asks the person to choose, insert <section data-section=\"ask\" data-form=\"choice\"> before the last section and set data-captain-choice=\"yes\" on the report element.")
guide = {
    "theses": "Present each theses section as a list.",
    "table": "Present each table section as a table with headers.",
    "evidence": "Place each evidence section in a disclosure.",
    "choice": "Ask through exactly one keyed Lavish form.",
    "excalidraw": "Show each excalidraw section as one preview figure with alt text, one local diagram file, and editable shapes in the scene.",
}
for form in ("theses", "table", "evidence", "choice", "excalidraw"):
    if form in forms:
        print(guide[form])
print("Validate the page with python3 $FM_ROOT/bin/board-sections/check-sections.py <page> and fix every failure before declaring the board ready.")
print("the orchestrator refuses a page that fails that check, and the refusal returns to this task instead of reaching the person.")
PY
