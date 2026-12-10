#!/usr/bin/env bash
# Run the installed orc-review tool for one task on an isolated clone at its resolved head.
# A checkout away from the head exits 1; it is never reviewed as the local head.
set -eu
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  echo "usage: fm-review-run.sh <task-id> [--review-bin <path>]" >&2
  echo "The tool path comes from --review-bin, then ORC_REVIEW_BIN, then orc-review on PATH." >&2
  echo "For example: fm-review-run.sh task-1 --review-bin /opt/orc/bin/orc-review" >&2
}

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  usage
  exit 0
fi
"$FM_ROOT/bin/fm-guard.sh" || true

ID=
REVIEW_BIN_FLAG=
while [ $# -gt 0 ]; do
  case "$1" in
    --review-bin)
      [ $# -ge 2 ] || { usage; exit 1; }
      REVIEW_BIN_FLAG=$2
      shift 2
      ;;
    --review-bin=*)
      REVIEW_BIN_FLAG="${1#--review-bin=}"
      [ -n "$REVIEW_BIN_FLAG" ] || { usage; exit 1; }
      shift
      ;;
    -*)
      usage
      exit 1
      ;;
    *)
      if [ -n "$ID" ]; then
        usage
        exit 1
      fi
      ID=$1
      shift
      ;;
  esac
done
[ -n "$ID" ] || { usage; exit 1; }

ORC_REVIEW="${REVIEW_BIN_FLAG:-${ORC_REVIEW_BIN:-orc-review}}"
if ! command -v "$ORC_REVIEW" >/dev/null 2>&1; then
  echo "error: orc-review is not installed" >&2
  echo "Install an Orc release that ships orc-review, or point ORC_REVIEW_BIN" >&2
  echo "or --review-bin at a built binary, for example /opt/orc/bin/orc-review." >&2
  exit 1
fi

# shellcheck source=bin/fm-review-refs-lib.sh
. "$SCRIPT_DIR/fm-review-refs-lib.sh"
fm_review_resolve_refs "$ID" --require-checkout

OUT_DIR="$DATA/$ID"
mkdir -p "$OUT_DIR"
OUT_FILE="$OUT_DIR/review-result.json"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fm-review-run.XXXXXX")"
COPY="$WORK/copy"
TMP_OUT="$WORK/review-result.json"
TMP_ERR="$WORK/review-stderr.txt"
# shellcheck disable=SC2329 # Registered by the EXIT trap below.
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT

git clone -q "$WT" "$COPY"
git -C "$COPY" checkout -q --detach "$HEAD_SHA"

echo "review base: $BASE ($BASE_SHA)"
echo "review head: $HEAD_SHA"

set +e
"$ORC_REVIEW" run --repo "$COPY" --base "$BASE_SHA" --head "$HEAD_SHA" >"$TMP_OUT" 2>"$TMP_ERR"
STATUS=$?
set -e
if [ ! -s "$TMP_OUT" ]; then
  echo "error: orc-review wrote no JSON result (exit $STATUS)" >&2
  cat "$TMP_ERR" >&2
  if [ "$STATUS" -eq 0 ]; then
    exit 4
  fi
  exit "$STATUS"
fi
mv "$TMP_OUT" "$OUT_FILE"
echo "review result: $OUT_FILE"
exit "$STATUS"
