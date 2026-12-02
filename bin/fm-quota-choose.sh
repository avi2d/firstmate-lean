#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=bin/fm-subquo-lib.sh
. "$SCRIPT_DIR/fm-subquo-lib.sh"
# shellcheck source=bin/fm-quota-assessment-lib.sh
. "$SCRIPT_DIR/fm-quota-assessment-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"

die() { printf 'error: %s\n' "$1" >&2; exit 2; }
usage() {
  cat <<'USAGE'
Usage: fm-quota-choose.sh [--snapshot <path>] --provider <family> [--candidate <harness:model>]...

Reads a captured subquo.v1 JSON snapshot from stdin or --snapshot.
Every candidate must use the declared provider.
Prints the first viable "<harness> <model>", or "none" and exits 1.
USAGE
  exit 2
}

CANDIDATES=()
SNAPSHOT_SOURCE=
PROVIDER=

while [ "$#" -gt 0 ]; do
  case "$1" in
    --snapshot)
      [ -n "${2-}" ] || die "--snapshot needs a path"
      SNAPSHOT_SOURCE=$2
      shift 2
      ;;
    --provider)
      [[ "${2:-}" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || die "--provider needs a provider family"
      PROVIDER=$2
      shift 2
      ;;
    --candidate)
      [ -n "${2-}" ] || die "--candidate needs a value"
      CANDIDATES+=("$2")
      shift 2
      ;;
    -h|--help|help) usage ;;
    --) shift; break ;;
    -*) die "unknown option: $1" ;;
    *) CANDIDATES+=("$1") ; shift ;;
  esac
done

while [ "$#" -gt 0 ]; do
  CANDIDATES+=("$1"); shift
done

[ "${#CANDIDATES[@]}" -gt 0 ] || die "no candidates supplied"
[ -n "$PROVIDER" ] || die "subquo input needs the candidates' common --provider"

for c in "${CANDIDATES[@]}"; do
  case "$c" in
    ''|:*|*[!A-Za-z0-9._/:-]*) die "invalid candidate: $c" ;;
  esac
done

if [ -n "$SNAPSHOT_SOURCE" ]; then
  [ -f "$SNAPSHOT_SOURCE" ] && [ ! -L "$SNAPSHOT_SOURCE" ] || die "snapshot is not a regular file: $SNAPSHOT_SOURCE"
  QUOTA_SNAPSHOT=$(cat -- "$SNAPSHOT_SOURCE") || die "cannot read snapshot: $SNAPSHOT_SOURCE"
else
  [ ! -t 0 ] || die "quota snapshot is required on stdin or with --snapshot"
  QUOTA_SNAPSHOT=$(cat) || die "cannot read quota snapshot from stdin"
fi
[ -n "$QUOTA_SNAPSHOT" ] || die "empty quota snapshot"

QUOTA_JSON=$(fm_subquo_decode <<< "$QUOTA_SNAPSHOT") || die "invalid subquo.v1 snapshot"

for c in "${CANDIDATES[@]}"; do
  harness=${c%%:*}
  fm_control_harness_supported "$harness" || die "unknown harness: $harness"
  [[ "$c" != *: ]] || die "invalid candidate: $c"
done

for c in "${CANDIDATES[@]}"; do
  harness=${c%%:*}
  model=${c#*:}
  [ "$model" != "$c" ] || model=default
  decision=$(jq -cr --arg provider "$PROVIDER" --arg harness "$harness" --arg model "$model" \
    "$(fm_subquo_row_jq)$(fm_quota_assessment_jq)"'
    subquo_lookup(.; $provider; subquo_lane($harness; $model)) as $row |
    if $row.unavailable then $row.unavailable
    else quota_applicable_rows($row; $model) |
      if any(.[]; .runway.status == "exhausted_now") then "exhausted"
      elif length == 0 or any(.[]; .status != "known") then "no known applicable quota"
      else "viable" end
    end
  ' <<< "$QUOTA_JSON") || die "could not assess subquo quota"
  case "$decision" in
    viable) printf '%s %s\n' "$harness" "$model"; exit 0 ;;
    exhausted) ;;
    *) printf '%s: %s\n' "$c" "$decision" >&2 ;;
  esac
done

printf '%s\n' none
exit 1
