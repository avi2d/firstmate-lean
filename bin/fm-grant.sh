#!/usr/bin/env bash
# Usage: fm-grant.sh <task> <command-pattern> [--uses N] [--ttl <seconds> | --expires <epoch>] [--tests] [--note <text>]
set -eu

usage() {
  echo "usage: fm-grant.sh <task> <command-pattern> [--uses N] [--ttl <seconds> | --expires <epoch>] [--tests] [--note <text>]" >&2
  echo "   or: fm-grant.sh <task> --list" >&2
}

if [ "$#" -eq 0 ]; then
  usage
  exit 2
fi
case "$1" in
  --help|-h)
    sed -n '2p' "$0" | sed 's/^# //'
    usage
    exit 0
    ;;
esac

set +u
if [ -z "$FM_HOME" ]; then
  echo "error: FM_HOME is not set; fm-grant refuses to record a grant without an explicit firstmate home" >&2
  exit 1
fi
set -u
STATE_DIR="$FM_HOME/state"
if [ ! -d "$STATE_DIR" ]; then
  echo "error: state dir is missing; fm-grant cannot record a grant for this home" >&2
  exit 1
fi

TASK_RAW="$1"
shift
case "$TASK_RAW" in
  fm-*) TASK_ID=$(printf '%s' "$TASK_RAW" | cut -c4-) ;;
  *) TASK_ID="$TASK_RAW" ;;
esac
if [ -z "$TASK_ID" ]; then
  echo "error: refusing an empty task id" >&2
  exit 2
fi

set +u
if [ -n "$FM_TASK_ID" ]; then
  if [ "$FM_TASK_ID" = "$TASK_ID" ] || [ "$FM_TASK_ID" = "fm-$TASK_ID" ]; then
    echo "error: refusing a self-grant: FM_TASK_ID names this task, so a worker reached fm-grant; only the orchestrator records grants" >&2
    exit 1
  fi
fi
set -u

if [ ! -e "$STATE_DIR/$TASK_ID.meta" ] && [ ! -e "$STATE_DIR/$TASK_ID.status" ] && [ ! -d "$STATE_DIR/$TASK_ID.inbox" ]; then
  echo "error: no task is recorded under that id; refusing a grant for an unknown task" >&2
  exit 1
fi
GRANT_FILE="$STATE_DIR/$TASK_ID.grants.json"

if [ "$#" -gt 0 ] && [ "$1" = "--list" ]; then
  if [ ! -e "$GRANT_FILE" ]; then
    echo "no grants recorded for this task"
    exit 0
  fi
  python3 - "$GRANT_FILE" <<'PYEOF'
import json, sys
with open(sys.argv[1], encoding='utf-8') as handle:
    filed = json.load(handle)
for index, grant in enumerate(filed.get('grants', []), 1):
    print('grant ' + str(index) + ': pattern=' + repr(grant.get('pattern')) + ' uses=' + str(grant.get('uses', 1)) + ' expires=' + str(grant.get('expires')) + ' tests=' + str(grant.get('tests', False)) + ' note=' + repr(grant.get('note', '')))
PYEOF
  exit 0
fi

if [ "$#" -eq 0 ]; then
  echo "error: a grant needs the approved command text as <command-pattern>" >&2
  usage
  exit 2
fi
PATTERN="$1"
shift
USES=1
EXPIRES=
TTL=
WITH_TESTS=0
NOTE=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --uses)
      if [ "$#" -lt 2 ]; then echo "error: --uses needs a count" >&2; exit 2; fi
      USES="$2"; shift 2;;
    --expires)
      if [ "$#" -lt 2 ]; then echo "error: --expires needs an epoch" >&2; exit 2; fi
      EXPIRES="$2"; shift 2;;
    --ttl)
      if [ "$#" -lt 2 ]; then echo "error: --ttl needs seconds" >&2; exit 2; fi
      TTL="$2"; shift 2;;
    --tests)
      WITH_TESTS=1; shift;;
    --note)
      if [ "$#" -lt 2 ]; then echo "error: --note needs text" >&2; exit 2; fi
      NOTE="$2"; shift 2;;
    --help|-h)
      usage; exit 0;;
    --*)
      echo "error: unknown flag" >&2; usage; exit 2;;
    *)
      echo "error: unexpected argument" >&2; usage; exit 2;;
  esac
done

if [ -z "$PATTERN" ]; then
  echo "error: refusing an empty command pattern" >&2
  exit 2
fi
LEN="$(printf "%s" "$PATTERN" | wc -c)"
if [ "$LEN" -gt 2048 ]; then
  echo "error: refusing a command pattern longer than 2048 bytes" >&2
  exit 2
fi
case "$USES" in
  ''|*[!0-9]*)
    echo "error: --uses needs a positive integer" >&2; exit 2;;
esac
if [ "$USES" -lt 1 ]; then
  echo "error: --uses needs a positive integer" >&2; exit 2
fi
if [ -n "$EXPIRES" ] && [ -n "$TTL" ]; then
  echo "error: --expires and --ttl never combine" >&2; exit 2
fi
NOW="$(date +%s)"
if [ -n "$TTL" ]; then
  case "$TTL" in
    ''|*[!0-9]*)
      echo "error: --ttl needs a positive integer number of seconds" >&2; exit 2;;
  esac
  if [ "$TTL" -lt 1 ]; then
    echo "error: --ttl needs a positive integer number of seconds" >&2; exit 2
  fi
  EXPIRES="$((NOW + TTL))"
fi
if [ -n "$EXPIRES" ]; then
  case "$EXPIRES" in
    ''|*[!0-9]*)
      echo "error: --expires needs an epoch in seconds" >&2; exit 2;;
  esac
  if [ "$EXPIRES" -le "$NOW" ]; then
    echo "error: refusing a grant that already expired" >&2; exit 2
  fi
fi
if [ -z "$EXPIRES" ]; then EXPIRES="null"; fi

python3 - "$GRANT_FILE" "$PATTERN" "$USES" "$EXPIRES" "$WITH_TESTS" "$NOTE" <<'PYEOF'
import json, os, sys
path, pattern, uses, expires, tests, note = sys.argv[1:7]
filed = {'version': 1, 'grants': []}
if os.path.exists(path):
    with open(path, encoding='utf-8') as handle:
        filed = json.load(handle)
grants = filed.get('grants')
if not isinstance(filed, dict) or not isinstance(grants, list):
    print('error: grant file exists but is not a grant record; inspect it before recording', file=sys.stderr)
    sys.exit(1)
grants.append({'pattern': pattern, 'uses': int(uses), 'expires': None if expires == 'null' else int(expires), 'tests': tests == '1', 'note': note})
tmp = path + '.tmp.' + str(os.getpid())
with open(tmp, 'w', encoding='utf-8') as handle:
    json.dump(filed, handle, indent=2)
    handle.write(chr(10))
os.replace(tmp, path)
PYEOF

echo "grant recorded for task $TASK_ID"

