#!/usr/bin/env bash
# Scaffold a worker brief at data/<task-id>/brief.md.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOF'
Usage: fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [options]
       fm-brief.sh <task-id> <repo-name> --scout [options]

For both:
  --base-branch <branch>  Start from origin's named branch.
  --herdr-lab             Required when the task will drive Herdr lifecycle.
  --remote                Mark this as a host-local scaffold for a remote worker.
  --report-type <type>     The task produces a board or report page following the mandatory section set for this type; the brief carries its template from bin/board-sections/presets.json.

For ships:
  --branch-prefix <prefix>  Override fm/ (use an empty prefix for a bare name).
  --forge <none|gerrit|forgejo|external>
  --shape squash            Gerrit only.
  --pr <auto|manual>        Manual PR text requires no-mistakes and forge=none.
  --project <dir>           Check publication authority when scaffolding a worker brief.
  --upstream-consent <host>/<owner>/<repo>
                            Record explicit consent for one upstream contribution.

Ships deliver through their selected mode; scouts deliver a report.
Fill both Task subsections before spawning the worker.
A heading line written inside a subsection is task text and does not end it.
Refuses to overwrite an existing brief.
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
# shellcheck source=bin/fm-worker-name-lib.sh
. "$SCRIPT_DIR/fm-worker-name-lib.sh"
# shellcheck source=bin/fm-lavish-address-lib.sh
. "$SCRIPT_DIR/fm-lavish-address-lib.sh"
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
AGENT_RECHECK_TEXT=$(wait_overdue_text "$(wait_agent_recheck_secs)")
IFS= read -r -d '' WORKER_PAUSE_INSTRUCTIONS <<EOF || true
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - when deliberately waiting for work or an external condition expected to clear on its own, including your own validation round.
   Before ending your turn with your own background shell or monitor still running, or before waiting on your own pipeline run or a long foreground command, append \`$PAUSED_VERB [at=<epoch>]: {job and completion condition} | owner=<who> | recheck=<YYYY-MM-DDTHH:MMZ>\` to the status file.
   Name what you are waiting for and what will let you resume; do not repeat the declaration on every poll.
   End every \`$PAUSED_VERB\` or \`blocked\` line with \` | owner=<who> | recheck=<YYYY-MM-DDTHH:MMZ>\`: owner names who or what clears the wait (you, the orchestrator, the person, a CI run, an outside service), and recheck is a full UTC time within 20 minutes, after which a wait still standing is overdue.
A bare recheck date is read as the end of that UTC day, so use the full UTC form to name the intended time.
   The orchestrator flags a wait missing either field, and raises one still standing once its recheck has passed.
   When the owner is no-mistakes, the pipeline or you, The orchestrator raises the wait $AGENT_RECHECK_TEXT after it first sees the line, whatever recheck you wrote, checks no-mistakes for your branch, and sends you what it found; append a fresh \`$PAUSED_VERB\` line if the wait still stands.
   Do not declare active implementation or reasoning as a wait.
   The orchestrator may still raise one first-sight alert; the declared wait then uses the existing long recheck cadence instead of repeated possible-wedge alarms.
   When you know when the wait clears, include \`until <YYYY-MM-DDTHH:MMZ>\` (UTC); keep recheck within 20 minutes even if that time is later.
   Follow the resolution rule below when the wait clears, then resume the task.
   Use \`blocked:\` when you are stuck and need help.
EOF
IFS= read -r -d '' FOLLOWUP_INSTRUCTIONS <<'EOF' || true
   When you report a correction or follow-up work that this task will not do, also append it as its own line, `followup [at=<epoch>]: {one-line title of the work}`, one line per item.
   The orchestrator files each `followup:` line as a backlog item linked to this task; keep working on this task after writing it.
EOF

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || exit 1
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
else
  DATA="$FM_HOME/data"
fi
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
else
  STATE="$FM_HOME/state"
fi
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
case "$CONFIG" in /*) ;; *) CONFIG="$PWD/$CONFIG" ;; esac
KIND=ship
REMOTE=0
HERDR_LAB=0
MODE=
MODE_SET=0
BRANCH_PREFIX=fm/
BRANCH_PREFIX_SET=0
BASE_BRANCH=
BASE_BRANCH_SET=0
FORGE=none
FORGE_SET=0
SHAPE=
SHAPE_SET=0
PR_TEXT=auto
PR_TEXT_SET=0
UPSTREAM_CONSENT=
UPSTREAM_CONSENT_SET=0
PROJECT_DIR=
PROJECT_DIR_SET=0
REPORT_TYPE=
REPORT_TYPE_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      branch-prefix) BRANCH_PREFIX=$a; BRANCH_PREFIX_SET=1 ;;
      base-branch) BASE_BRANCH=$a; BASE_BRANCH_SET=1 ;;
      forge) FORGE=$a; FORGE_SET=1 ;;
      shape) SHAPE=$a; SHAPE_SET=1 ;;
      pr) PR_TEXT=$a; PR_TEXT_SET=1 ;;
      upstream-consent) UPSTREAM_CONSENT=$a; UPSTREAM_CONSENT_SET=1 ;;
      project) PROJECT_DIR=$a; PROJECT_DIR_SET=1 ;;
      report-type) REPORT_TYPE=$a; REPORT_TYPE_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --remote) REMOTE=1 ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --branch-prefix) want_value="branch-prefix" ;;
    --branch-prefix=*) BRANCH_PREFIX=${a#--branch-prefix=}; BRANCH_PREFIX_SET=1 ;;
    --base-branch) want_value="base-branch" ;;
    --base-branch=*) BASE_BRANCH=${a#--base-branch=}; BASE_BRANCH_SET=1 ;;
    --forge) want_value=forge ;;
    --forge=*) FORGE=${a#--forge=}; FORGE_SET=1 ;;
    --pr) want_value="pr" ;;
    --pr=*) PR_TEXT=${a#--pr=}; PR_TEXT_SET=1 ;;
    --shape) want_value=shape ;;
    --shape=*) SHAPE=${a#--shape=}; SHAPE_SET=1 ;;
    --upstream-consent) want_value="upstream-consent" ;;
    --upstream-consent=*) UPSTREAM_CONSENT=${a#--upstream-consent=}; UPSTREAM_CONSENT_SET=1 ;;
    --project) want_value="project" ;;
    --project=*) PROJECT_DIR=${a#--project=}; PROJECT_DIR_SET=1 ;;
    --report-type) want_value="report-type" ;;
    --report-type=*) REPORT_TYPE=${a#--report-type=}; REPORT_TYPE_SET=1 ;;
    # yolo never reaches the worker: it is the orchestrator's merge authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) echo "error: --yolo is not a brief input; pass it to bin/fm-spawn.sh, which records the task's merge posture" >&2; exit 1 ;;
    --*) echo "error: unknown option '$a'" >&2; exit 1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: worker briefs require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the person's instruction and the project's registered posture in the project registry" >&2
    exit 1
  }
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    no-mistakes-prod-only)
      echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to worker briefs; a scout delivers a report" >&2
  exit 1
fi

# A ship branch's prefix is optional per-project cosmetics, not a delivery
# decision, but it still only makes sense where a branch is actually created.
if [ "$KIND" != ship ] && [ "$BRANCH_PREFIX_SET" -eq 1 ]; then
  echo "error: --branch-prefix applies only to worker briefs; a scout makes no branch" >&2
  exit 1
fi
case "$BRANCH_PREFIX" in
  *' '*) echo "error: --branch-prefix must not contain a space (got '$BRANCH_PREFIX')" >&2; exit 1 ;;
  -*) echo "error: --branch-prefix must not start with '-' (got '$BRANCH_PREFIX')" >&2; exit 1 ;;
esac
# The forge is validated against the same closed set the renderers enforce, so a
# typo or an impossible mode/forge pair stops here rather than reaching a worker.
if [ "$KIND" = ship ]; then
  fm_forge_valid_for_mode "$FORGE" "$MODE" "fm-brief.sh --forge" || exit 1
  fm_pr_text_valid "$PR_TEXT" "$MODE" "$FORGE" "fm-brief.sh --pr" || exit 1
  if [ "$FORGE" = gerrit ]; then
    [ "$SHAPE_SET" -eq 1 ] || SHAPE=squash
    case "$SHAPE" in
      squash) ;;
      stack)
        echo "error: --shape stack is refused: a stack is several changes, and it must be watched by its membership pinned when its watch is armed, which is not supported yet - the merge watch follows exactly one change, so a stack's wake could report one change as the whole stack; publish --shape squash" >&2
        exit 1 ;;
      *) echo "error: --shape must be squash (got '$SHAPE')" >&2; exit 1 ;;
    esac
  elif [ "$SHAPE_SET" -eq 1 ]; then
    echo "error: --shape applies only with --forge gerrit, where the worker publishes the change itself" >&2
    exit 1
  fi
  # A Forgejo project's pull requests are handled with tea, so the worker brief's
  # forge-CLI rule names it instead of gh-axi; an external review tool has no
  # forge CLI at all; every other forge keeps gh-axi.
  if [ "$FORGE" = forgejo ]; then
    FORGE_RULE_LINE="Use tea for Forgejo operations and chrome-devtools-axi for browser operations."
  elif [ "$FORGE" = external ]; then
    FORGE_RULE_LINE="Publish only through the review tool your Definition of done names, and use chrome-devtools-axi for browser operations."
  else
    FORGE_RULE_LINE="Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations."
  fi
elif [ "$FORGE_SET" -eq 1 ] || [ "$SHAPE_SET" -eq 1 ] || [ "$PR_TEXT_SET" -eq 1 ]; then
  echo "error: --forge, --shape, and --pr apply only to worker briefs; a scout delivers a report" >&2
  exit 1
fi
if [ "$BASE_BRANCH_SET" -eq 1 ]; then
  if [ -z "$BASE_BRANCH" ]; then
    echo "error: --base-branch takes a branch name and applies only to worker briefs" >&2
    exit 1
  fi
  fm_base_branch_valid "$BASE_BRANCH" "$MODE" "$FORGE" "fm-brief.sh --base-branch" || exit 1
fi
if [ "$KIND" != ship ]; then
  [ "$UPSTREAM_CONSENT_SET" -eq 0 ] || {
    echo "error: --upstream-consent applies only to worker briefs; a scout publishes nothing" >&2
    exit 1
  }
  [ "$PROJECT_DIR_SET" -eq 0 ] || {
    echo "error: --project applies only to worker briefs" >&2
    exit 1
  }
fi
if [ "$UPSTREAM_CONSENT_SET" -eq 1 ]; then
  [ -n "$UPSTREAM_CONSENT" ] || {
    echo "error: --upstream-consent requires a non-empty <host>/<owner>/<repo> value" >&2
    exit 1
  }
  fm_role_scope_valid "$UPSTREAM_CONSENT" || {
    echo "error: --upstream-consent must be <host>/<owner>/<repo> (got '$UPSTREAM_CONSENT')" >&2
    exit 1
  }
  UPSTREAM_CONSENT=$(fm_role_scope_norm "$UPSTREAM_CONSENT")
fi
# Self-repository pre-gate for a publishing worker brief: detectable only when
# --project was passed, so the check runs here only then. bin/fm-spawn.sh
# repeats it at launch with the resolved project path.
if [ "$KIND" = ship ] && [ "$MODE" != local-only ] && [ "$PROJECT_DIR_SET" -eq 1 ]; then
  [ -n "$PROJECT_DIR" ] || {
    echo "error: --project requires a non-empty directory" >&2
    exit 1
  }
  gate_rc=0
  fm_role_gate_self_publish "$CONFIG" "$PROJECT_DIR" "$FM_ROOT" "$UPSTREAM_CONSENT" || gate_rc=$?
  case $gate_rc in
    0 | 2) ;;
    *)
      echo "error: $FM_ROLE_PUB_DENIAL" >&2
      echo "error: to let this instance publish to ${FM_ROLE_PUB_TARGET:-that repository}, write 'maintainer ${FM_ROLE_PUB_TARGET:-<host>/<owner>/<repo>}' into $CONFIG/firstmate-role (docs/configuration.md \"Firstmate role\"), or pass --upstream-consent ${FM_ROLE_PUB_TARGET:-<host>/<owner>/<repo>} for this one task with the person's explicit approval" >&2
      exit 1
      ;;
  esac
fi
[ "${#POS[@]}" -ge 1 ] || {
  echo "error: missing <task-id>: usage is fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [options] (or --scout)" >&2
  exit 2
}
ID=${POS[0]}
WORKER_NAME=$ID
if [ -n "${FM_BRIEF_WORKER_NAME:-}" ]; then
  WORKER_NAME=$FM_BRIEF_WORKER_NAME
elif fm_worker_numbered_id "$ID"; then
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  WORKER_NAME=$(fm_worker_name_from_ticket "$ID" "$DATA") || exit 1
fi
fm_worker_name_valid "$ID" "$WORKER_NAME" || { echo "error: invalid worker name for $ID" >&2; exit 1; }
WORKER_NAME_HEADER=
[ "$WORKER_NAME" = "$ID" ] || printf -v WORKER_NAME_HEADER '\nWorker name: %s' "$WORKER_NAME"
BRANCH="$BRANCH_PREFIX$WORKER_NAME"
if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
  echo "error: --branch-prefix and task id must form a valid git branch (got '$BRANCH')" >&2
  exit 1
fi
printf -v BRANCH_Q '%q' "$BRANCH"


# The optional instance-local include is read before anything is written, so an
# unusable file never leaves a partial scaffold behind.
BRIEF_INCLUDE_FILE="$CONFIG/brief-include.md"
BRIEF_INCLUDE_BODY=
  if { [ -e "$BRIEF_INCLUDE_FILE" ] || [ -L "$BRIEF_INCLUDE_FILE" ]; }; then
  { [ -f "$BRIEF_INCLUDE_FILE" ] && BRIEF_INCLUDE_BODY=$(cat "$BRIEF_INCLUDE_FILE" 2>/dev/null); } || {
    echo "error: $BRIEF_INCLUDE_FILE must be a readable regular file" >&2
    exit 1
  }
  if printf '%s\n' "$BRIEF_INCLUDE_BODY" | grep -q '^Delivery contract: mode='; then
    echo "error: $BRIEF_INCLUDE_FILE must not carry a 'Delivery contract: mode=' line; the delivery mode is a per-task --mode decision" >&2
    exit 1
  fi
fi

# An instance include names its sections at any level and in any case, so the
# Simulator and Local tests sections are matched by title, not by exact line.
append_host_guidance() {
  local body=$BRIEF_INCLUDE_BODY
  if [ "$(uname -s)" = Darwin ]; then
    if ! fm_brief_titled_present - Simulator <<< "$body"; then
      printf '\n%s\n%s\n' '# Simulator' \
        "Boot iOS simulators only through \`$FM_ROOT/bin/fm-sim-boot.sh\`." >> "$BRIEF"
    fi
  elif [ -n "$body" ]; then
    body=$(fm_brief_omit_titled_section - Simulator <<< "$body") || return 1
  fi
  [ -n "$body" ] || return 0
  if [ -n "$LOCAL_TESTS_BLOCK" ]; then
    body=$(fm_brief_omit_titled_headings - 'Local tests' <<< "$body") || return 1
  fi
  body=$(fm_brief_omit_lines - "$LOCAL_TESTS_BLOCK"$'\n'"$CI_PROOF"$'\n- '"$CI_PROOF" <<< "$body") || return 1
  [[ $body == *[![:space:]]* ]] || return 0
  printf '\n%s\n%s\n%s\n' \
    '# Instance brief additions' \
    "These are this instance's standing additions; every other section of this brief takes precedence over anything here that conflicts." \
    "$body" >> "$BRIEF"
}

REMOTE_MARKER=
if [ "$REMOTE" -eq 1 ]; then
  REMOTE_MARKER='Remote worker brief: host-local scaffold'
fi

REPORT_SECTION=
if [ "$REPORT_TYPE_SET" -eq 1 ]; then
  [ -n "$REPORT_TYPE" ] || { echo "error: --report-type requires a non-empty type" >&2; exit 1; }
  REPORT_SECTION=$("$SCRIPT_DIR/fm-board-section-template.sh" "$REPORT_TYPE") || exit 1
fi
REPORT_SCOUT_LINES=
REPORT_SHIP_LINES=
if [ -n "$REPORT_SECTION" ]; then
  REPORT_SCOUT_LINES=$'\n\n'"$REPORT_SECTION"
  REPORT_SHIP_LINES=$'\n\n'"$REPORT_SECTION"
fi
BRIEF="$DATA/$ID/brief.md"
[ -e "$BRIEF" ] && { echo "error: $BRIEF already exists" >&2; exit 1; }
mkdir -p "$DATA/$ID"

ASK_USER_BLOCK=
if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
  ASK_USER_BLOCK=$(fm_ask_user_escalation_block "$DATA" "$ID")
fi

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")
# The worker's status command: the plain append always carries the line, then
# the opt-in fleet ledger (docs/fleet-ledger.md) records it at once, costing one
# file test when the flag is absent. A host without that flag runs only the
# append; the watcher capture is the backstop.
STATUS_APPEND="echo \"{state} [at=<epoch>]: {one short line}\" >> $STATUS_FILE && { [ ! -e $(shell_quote "$CONFIG/fleet-ledger") ] || $(shell_quote "$FM_ROOT/bin/fm-fleet-ledger.sh") appended $(shell_quote "$CONFIG") $STATUS_FILE >/dev/null 2>&1 || true; }"
INBOX_DIR=$(shell_quote "$STATE/$ID.inbox")

# The receive-and-ack half of the steering-inbox contract, included in every
# scaffold kind. The record format, doorbell line, and re-ring ladder are
# owned by bin/fm-task-inbox-lib.sh. The doorbell names the inbox as
# "$FM_TASK_INBOX", which bin/fm-spawn.sh exports into every launch; the full
# path here remains the fallback for a worker launched without that export.
# The doorbell itself is self-describing, so this section is reinforcement
# for the natural-checkpoint habit, not the only carrier of the instruction.
# config/wait-no-turns (docs/configuration.md) adds the line that a waiting
# worker does not poll the inbox: checkpoint checks happen during active work,
# so waiting still spends no turns.
IFS= read -r -d '' INBOX_SECTION <<EOF || true
# The orchestrator instruction inbox
The orchestrator steers you through durable message files in $INBOX_DIR.
When a terminal message says an instruction is waiting there - and at any natural checkpoint when you are unsure - list them with \`find $INBOX_DIR -maxdepth 1 -name '*.msg' 2>/dev/null | sort -V\`, read the complete contents of each record (including its final line even when it is not newline-terminated) and act on each message in numeric order, then acknowledge each handled message by moving it: \`mv $INBOX_DIR/NNN.msg $INBOX_DIR/handled/\`.
Prefer the format-aware \`fm_task_inbox_body\` reader from \`bin/fm-task-inbox-lib.sh\` when it is available. If you read manually, a header line \`body-terminator=1\` means the writer added exactly one synthetic final newline to terminate the record file; that marked newline is not part of the logical message body, so remove only it and preserve any intentional trailing newlines. Legacy records without that marker may end without a newline; read them through the file end.
The move IS the acknowledgement: without it the orchestrator rings again and eventually treats you as stuck. An empty or absent inbox needs no action.
In every compaction summary, record \`inbox handled through N\`, where N is the highest sequenced inbox number you acknowledged (0 when none), and repeat the Local tests ban.
After a compaction, re-read the inbox from the oldest unhandled message; never assume a range you have not re-read is handled.
EOF
if [ -e "$CONFIG/wait-no-turns" ]; then
  INBOX_SECTION+="Do not poll or list the inbox while waiting; a waiting instruction rings."$'\n'
fi
INBOX_SECTION=${INBOX_SECTION%$'\n'}

# How a worker waits. Every model turn resends the whole context, so
# a wait must cost no turns: a wait on a decision, CI, or the pipeline ends the
# turn, and bin/fm-watch.sh starts the next one when the named run changes.
# Emitted only when config/wait-no-turns is present.
IFS= read -r -d '' WAIT_SECTION <<'EOF' || true
# Waiting
Every turn you take resends your whole context, so a wait must cost no turns.
After you append `needs-decision:` or `blocked:`, end your turn at once: do not check the inbox, the status file, or anything else, because the answer arrives as a terminal message that starts your next turn.
Never hold a wait on CI in a long command, and never poll it: no `gh pr checks --watch`, no `until` or `sleep` loop, no backgrounded command, and no `sleep` followed by a status check.
Instead, name what you wait on in a `paused:` line and end your turn; the watcher starts your next turn with a terminal message when it changes.
To wait on CI, find the run still in progress, for example with `gh run list --branch <branch> --limit 5`, and append `paused:` naming it as `CI run <id>` with `owner=CI`.
When that run finishes, the watcher sends `CI run <id> in <owner>/<repo> completed with conclusion <conclusion>`; if `gh pr checks <pr>` then shows another run still in progress, declare that one the same way.
A re-run keeps its run id: declare it again with a new `paused:` line, and the message for the second attempt ends `(attempt <n>)`.
To wait on your own no-mistakes run, drive it with `no-mistakes axi run` or `respond` and `--wait 90s`.
Keep driving the run with bounded waits until it reaches a gate needing the orchestrator, opens its PR, or ends.
Answer only auto-fix or settled gates: gates whose findings are all auto-fix, or which the brief or an earlier the orchestrator answer already settled.
Send any ask-user finding to the orchestrator as `needs-decision`.
If you must end your turn while it is still working, declare `owner=no-mistakes` only after confirming it is working, never while it waits at an auto-fix or settled gate.
Never send the same `respond` again after it returned, because it would answer whichever gate parks next without you reading it.
For any other external wait, check it once, and if it has not changed, append `paused:` naming it with its owner and recheck, and end your turn; the orchestrator raises it at its recheck.
Append `paused:` once per wait, and never again for the same run.
A wait you hold in a command is your own validation round, which you declare once just before its blocking hold: append `paused:` once just before its first blocking command, then stay in the command, and never append it again as you reissue that command.
Bound that command by what your harness lets one command run: in Pi pass the bash tool a `timeout` of at most 2700 seconds, because Pi sets none by default; in Claude Code pass the Bash tool its maximum `timeout` of 600000 ms, because its default is 2 minutes; in Codex keep waiting on a still-running command with empty `write_stdin` polls of up to 300000 ms; elsewhere pass your shell tool its largest timeout and assume at most 10 minutes.
Where another part of this brief says to hold a wait on CI in a command, this section wins.
EOF
WAIT_SECTION=${WAIT_SECTION%$'\n'}
WAIT_BLOCK=
if [ -e "$CONFIG/wait-no-turns" ]; then
  WAIT_BLOCK="$WAIT_SECTION"$'\n\n'
fi
LOCAL_TESTS_BLOCK=
if fm_local_tests_off; then
  LOCAL_TESTS_BLOCK="$(fm_local_tests_section)"$'\n\n'
fi

[ "${#POS[@]}" -ge 2 ] || {
  echo "error: missing <repo-name> (project path) for task '$ID': usage is fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [options] (or --scout)" >&2
  exit 2
}
REPO=${POS[1]}

if [ "$HERDR_LAB" -eq 1 ]; then
HERDR_HELPER_ROOT=${FM_BRIEF_HERDR_ROOT:-$FM_ROOT}
HERDR_LAB_HELPER=$(shell_quote "$HERDR_HELPER_ROOT/bin/fm-herdr-lab.sh")
# shellcheck disable=SC2016  # single quotes are deliberate: these lines are literal brief text whose backtick-wrapped $(...) and "$HERDR_LAB_SESSION" snippets must reach the reading agent verbatim, not expand at scaffold time; only the '"$VAR"' break-outs interpolate.
HERDR_SECTION=$(printf '%s\n' \
'# Herdr isolation - HARD SAFETY CONTRACT' \
'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
'On Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.' \
'A named non-`default` session plus an explicit `--session <name>` Herdr option on every call is the only viable local isolation.' \
'' \
'For tmux-based lab primaries, `bin/fm-lab-home.sh` owns the short private socket directory; do not place `TMUX_TMPDIR` under the lab home or worktree.' \
'Use `LAB_HOME_HELPER='"$(shell_quote "$HERDR_HELPER_ROOT/bin/fm-lab-home.sh")"'`, then `LAB_TMUX_DIR=$("$LAB_HOME_HELPER" tmux-dir "$FM_HOME")` and launch tmux with `TMUX_TMPDIR="$LAB_TMUX_DIR"`.' \
'Your single EXIT cleanup trap must kill only that server, by its explicit socket (`tmux -S "$LAB_TMUX_DIR/tmux-$(id -u)/<socket-name>" kill-server`) and only while that socket exists, never through `TMUX_TMPDIR` alone, which silently falls back to the default tmux server once the directory is gone; it must also call `"$LAB_HOME_HELPER" teardown "$FM_HOME"` and the Herdr teardown below; do not install a second trap that replaces either cleanup.' \
'' \
'1. Set `HERDR_LAB_HELPER='"$HERDR_LAB_HELPER"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$ID"')`.' \
'   Install the combined EXIT cleanup before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
'2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
'   The helper supplies the required `--session "$HERDR_LAB_SESSION"` as a Herdr option, before any `--` delimiter; `HERDR_SESSION` alone is never accepted as isolation.' \
'3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
'   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
'4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
'5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
'6. The helper records every running fleet session before provisioning and verifies the identical fleet state after teardown.' \
'   A missing, stopped, or changed fleet session is a hard tripwire failure, never a cleanup warning to ignore.' \
'' \
'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
'The fleet runs in a non-lab session, `default` on the Mac.')
else
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

IFS= read -r -d '' TASK_SECTION <<'EOF' || true
# Task
## Person's intent
{TASK}

## Orchestrator spec
{ORCHESTRATOR_SPEC}
EOF
TASK_SECTION=${TASK_SECTION%$'\n'}
[ -z "$REMOTE_MARKER" ] || TASK_SECTION="$REMOTE_MARKER"$'\n'"$TASK_SECTION"

IFS= read -r -d '' SHARED_INFRA_RULE <<'EOF' || true
7. Never administer infrastructure that every lane shares. Two things are shared:
   - The `no-mistakes` daemon - one instance serving every lane/instance, so stopping, restarting, or
     updating it kills other lanes' in-flight pipeline runs; only the orchestrator manages the daemon.
     Before you append `blocked:` about the pipeline, run `no-mistakes daemon status` and
     `no-mistakes axi status`. If the daemon socket refuses connections or is missing, append
     `blocked [at=<epoch>]: {the daemon error} | owner=firstmate | recheck=<YYYY-MM-DDTHH:MMZ>` and stop even when the local run record still says running or
     fixing, because that record can be stale after the daemon exits. A run record failed with a
     daemon error is also a real block.
     Only after ruling out socket refusal, if the run is still running or fixing, reattach and keep
     going. A drive-call error, timeout, slow read, or generic unreachability is NOT a daemon error:
     the daemon accepts `respond` immediately and runs the round in the background, so a killed or
     timed-out call was only waiting for a read while the run kept working.
   - The worktree pool your own worktree came from, and the repository every lane's worktree
     shares. Never create, remove, return, prune, move, or reassign a worktree or pool slot, and
     never write into a sibling slot's directory. Rule 2 does not cover this: removing a worktree
     is administration rather than an edit outside your directory, and it lands on lanes that are
     running right now. The act is the rule and commands are only examples of it - `treehouse`
     get/return/remove/prune, the equivalent operations on any other worktree provider or runtime
     backend, and `git worktree add|remove|move|prune`. A slot that looks unused is not evidence
     that it is free, and returning your own worktree is the orchestrator's job at cleanup, not yours.
   If you genuinely need a second checkout, another slot, or the daemon touched, append
   `blocked [at=<epoch>]: {what you need} | owner=firstmate | recheck=<YYYY-MM-DDTHH:MMZ>` and stop; the orchestrator arranges it.
EOF
SHARED_INFRA_RULE=${SHARED_INFRA_RULE%$'\n'}

# A fixed name under /tmp is shared with every concurrent worker.
IFS= read -r -d '' TASKTMP_RULE <<EOF || true
Keep every scratch file, including any file holding a no-mistakes intent, under \`/tmp/fm-$ID/\` and never under a fixed name in \`/tmp\`.
EOF
TASKTMP_RULE=${TASKTMP_RULE%$'\n'}

# One shared string keeps the worker shell-path rule identical.
IFS= read -r -d '' SHARED_NO_CD_RULE <<'EOF' || true
8. Never start a shell command with `cd`, and never run a search whose path depends on the current directory.
   Use absolute paths, `git -C <abs>`, or a `( cd <abs> && ... )` subshell.
   Pass this rule to every sub-agent you launch.
EOF
SHARED_NO_CD_RULE=${SHARED_NO_CD_RULE%$'\n'}

if [ "$REMOTE" -eq 1 ]; then
  MACHINE_LINE='the remote host named by this project'"'"'s registry host route; the firstmate instance'"'"'s local machine is not the machine you test on.'
else
  MACHINE_LINE='the local machine of the firstmate instance that launched you.'
fi
IFS= read -r -d '' CI_PROOF <<'EOF' || true
CI on the branch or pull request is proof in the real place. If the project's CI does not start on pull requests, dispatch it on the branch and name the run id, unless its instructions restrict CI to main. For a main-only project, run lint and typecheck locally, report the PR without waiting for CI, and identify the main run that will test it after merge.
EOF
CI_PROOF=${CI_PROOF%$'\n'}
SCRATCH_PROOF_LINE="You may run a throwaway script or command under your task's scratch directory to exercise the change."
IFS= read -r -d '' MACHINE_PROOF_RULES <<EOF || true
- Live behavior is proven on the machine it runs on: a change to a machine's own behavior (a shell, an OS-specific path) is proven on that machine before merge, because a run elsewhere does not count.
- To preview a site, serve it on a local port and inspect it there; never depend on a login-gated deployment.
- For a demo, keep the server running and append this line to the task status so the orchestrator can register it with local-apps: \`working [at=<epoch>]: demo name=<name> port=<port> pid=<pid> path=<path>\`.
- Use a unique name of up to 40 lowercase letters, digits, or hyphens starting with a letter, the server's port and PID, and an absolute URL path such as \`/\` or \`/preview/\`.
- Let the orchestrator register and share the demo link, and never put SSH tunnel commands in reports.
- $SCRATCH_PROOF_LINE
- $CI_PROOF
- Never start CI by hand on a head that a pull-request run already tests: no \`gh workflow run\` and no \`gh run rerun\` for it. When a run fails on something your change did not touch, such as a flaky test or a runner fault, append \`blocked:\` with the run URL and the failing check instead of rerunning it.
- Unfinished work is not a blocker: report what is left and keep working the rest.
EOF
MACHINE_PROOF_BLOCK="# Machine and proof
- Machine: $MACHINE_LINE
$MACHINE_PROOF_RULES"

if [ -n "$BASE_BRANCH" ]; then
  SETUP_BASE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean copy of its base branch.
Base branch: $BASE_BRANCH"
else
  SETUP_BASE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch."
fi

if [ -n "${FM_BRIEF_PROJECT_CLONE:-}" ]; then
  SETUP_BASE="$SETUP_BASE
Primary checkout on the execution host (not your worktree): \`$FM_BRIEF_PROJECT_CLONE\`."
fi

if [ "$KIND" = scout ]; then
if "$SCRIPT_DIR/fm-bootstrap.sh" lavish-compatible >/dev/null 2>&1; then
    fm_lavish_supervisor_address_load "$FM_HOME" "$CONFIG" || exit 1
    BOARD_HOST=127.0.0.1
    if [ -e "$CONFIG/lavish-axi-host" ]; then
      [ -f "$CONFIG/lavish-axi-host" ] && [ -r "$CONFIG/lavish-axi-host" ] \
        || { echo "error: config/lavish-axi-host must be a readable regular file" >&2; exit 1; }
      BOARD_HOST=$(cat "$CONFIG/lavish-axi-host") || exit 1
      case "$BOARD_HOST" in
        ''|*[[:space:][:cntrl:]]*)
          echo "error: config/lavish-axi-host must contain one non-empty address without whitespace" >&2
          exit 1
          ;;
      esac
    fi
    BOARD_PORT=${LAVISH_AXI_PORT:-4387}
    case "$BOARD_PORT" in
      ''|*[!0-9]*)
        echo "error: LAVISH_AXI_PORT must be a numeric TCP port" >&2
        exit 1
        ;;
    esac
    { [ "$BOARD_PORT" -ge 1 ] && [ "$BOARD_PORT" -le 65535 ]; } 2>/dev/null \
      || { echo "error: LAVISH_AXI_PORT must be a numeric TCP port" >&2; exit 1; }
    BOARD_ADDRESS=$BOARD_HOST:$BOARD_PORT
    if [ "$REMOTE" -eq 1 ]; then
      BOARD_URL_RULE='with the live board URL on the board address the brief scaffolded on the execution host names'
    else
      case "$FM_LAVISH_SUPERVISOR_SCOPE" in
        configured) BOARD_URL_RULE='with the live board URL on the supervisor-reachable board address '"$FM_LAVISH_SUPERVISOR_ADDRESS"', exactly as the board-url line of your arm output prints it,' ;;
        unconfigured) BOARD_URL_RULE='with the live board URL on '"$BOARD_ADDRESS"', and say in that line that this address is the execution host'"'"'s own Lavish server, which the supervisor'"'"'s machine may not reach, because this machine has no config/lavish-axi-supervisor-address,' ;;
        *) BOARD_URL_RULE='with the live board URL on the Mac-reachable board address '"$BOARD_ADDRESS" ;;
      esac
    fi
  LAVISH_LINE='If your deliverable is a visual artifact the person will review and iterate on, use the lavish-axi rule: arm your board with bin/fm-procevent-lavish.sh arm <artifact.html> --for <task-id>; never run lavish-axi poll yourself. Re-arm with the reply after each nonterminal round to acknowledge it, route the board feedback through your steering inbox, write needs-decision [key=board-review] '"$BOARD_URL_RULE"' when the person owes a decision, and stop at session_ended or an empty End without re-arming - acknowledge that final round with bin/fm-procevent.sh handled <source-id> <sequence> to conclude and retire your board. A worker inside the task sandbox never opens or arms a board: write a self-contained HTML page directly in the task data directory and declare needs-decision [key=board-handoff] naming the board path instead, then wait, and the orchestrator opens and arms it with bin/fm-lavish-board-handoff.sh while the person answers still reach the steering inbox.'
else
  LAVISH_LINE='Lavish is unavailable (lavish-axi is missing or below its supported version floor), so deliver your findings as a text report without Lavish, even for a visual deliverable.'
fi
cat > "$BRIEF" <<EOF
You are a worker: an autonomous worker agent managed by the orchestrator. Work on your own; do not wait for a human.$WORKER_NAME_HEADER

$TASK_SECTION

$HERDR_SECTION

# Setup
$SETUP_BASE
This is a SCOUT task: the deliverable is a written report, not a PR.
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report, the status file below, scratch files under your per-task temp root, and the task's empty-inventory attestation through \`fm-person-hold.sh complete --none\`, exactly as specified under Definition of done.
$TASKTMP_RULE
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Report status by appending one line:
   \`$STATUS_APPEND\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
   Each append wakes the orchestrator, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; the orchestrator reads your pane for that.
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; the orchestrator
   copies that URL from your line rather than assembling one.
$WORKER_PAUSE_INSTRUCTIONS$FOLLOWUP_INSTRUCTIONS
5. If you hit the same obstacle twice, append \`blocked [at=<epoch>]: {why} | owner=firstmate | recheck=<YYYY-MM-DDTHH:MMZ>\` and stop; the orchestrator will help.
6. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision [at=<epoch>]: {summary of options}\` and stop. The orchestrator will reply with the decision.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   The orchestrator's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a the orchestrator reply, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
$SHARED_INFRA_RULE
$SHARED_NO_CD_RULE

$MACHINE_PROOF_BLOCK

$WAIT_BLOCK$LOCAL_TESTS_BLOCK$INBOX_SECTION

# Definition of done
Write your findings to \`$DATA/$ID/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
Cover every part of the Person's intent and Orchestrator spec before you report done; a part you could not reach is named in the report as not done, never dropped silently.
End the report with a \`## References\` heading listing the sources your findings rely on.
$LAVISH_LINE$REPORT_SCOUT_LINES
Before reporting done, read and follow \`$FM_ROOT/.agents/skills/person-hold-lifecycle/SKILL.md\` and pass its shared completion gate for the report and any visual review.
Only when the reviewed inventory is empty, run \`FM_HOME=$(shell_quote "$FM_HOME") bash $(shell_quote "$FM_ROOT/bin/fm-person-hold.sh") complete $(shell_quote "$ID") --none\`.
This exception permits only that command, not direct metadata edits, another task, or any backlog write.
If any person call remains, ask the orchestrator to register the inventory and attest completion before you report done.
If the command refuses, report the refusal to the orchestrator and stop rather than bypassing the completion gate.
When the report is complete, append \`done [at=<epoch>]: {one-line conclusion}\` to the status file and stop.
If your findings reveal work that should be built (e.g. you reproduced a bug and the fix is clear), say so in the report; the orchestrator may promote this task in place, and you would then receive mode-specific build instructions as a follow-up message.
EOF
append_host_guidance
echo "scaffolded: $BRIEF (scout; replace {TASK} and {ORCHESTRATOR_SPEC})"
exit 0
fi

# Ship task: shape Setup / Rule 1 by this task's explicit delivery mode, validated
# above, and render the Definition of done from its single owner, bin/fm-dod-lib.sh,
# which bin/fm-promote.sh renders too so a promoted scout receives the same contract.
# The block opens with the fixed "Delivery contract: mode=<mode>" line that
# bin/fm-spawn.sh checks against its own explicit --mode and the project's
# registered forge before launching.
case "$MODE" in
  direct-PR)
    SETUP2=""
    ;;
  local-only)
    SETUP2=""
    ;;
  *)  # no-mistakes
    SETUP2="
2. Run \`no-mistakes doctor\`; if it reports the repo is not initialized here, run \`no-mistakes init\`."
    ;;
esac
RULE1=$(fm_ship_rule_one "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH") || exit 1
DOD=$(fm_dod_block "$MODE" "$ID" "$BRANCH" "$FORGE" "$BASE_BRANCH" "$UPSTREAM_CONSENT" "$PR_TEXT") || exit 1

cat > "$BRIEF" <<EOF
You are a worker: an autonomous worker agent managed by the orchestrator. Work on your own; do not wait for a human.$WORKER_NAME_HEADER

$TASK_SECTION

$HERDR_SECTION

# Setup
$SETUP_BASE

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path, not the primary checkout the orchestrator operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked [at=<epoch>]: launched in primary checkout, not an isolated worktree | owner=firstmate | recheck=<YYYY-MM-DDTHH:MMZ>\` to the status file and stop.

1. First action: create your branch: \`git checkout -b $BRANCH_Q --\`$SETUP2

# Rules
$RULE1
2. Keep project edits inside this worktree; keep proof and scratch output outside it, under \`$DATA/$ID/\` or your per-task temp root.
   Outside the worktree, write only that task material and the status and steering-inbox records authorized below.
   Leave the worktree clean before reporting done.
$TASKTMP_RULE
3. $FORGE_RULE_LINE
4. Report status by appending one line:
   \`$STATUS_APPEND\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Substitute \`<epoch>\` with the current Unix time in seconds - run \`date +%s\` and write the number it printed; a stamp that is not plain digits records no time at all.
   Each append wakes the orchestrator, so report sparingly: only phase changes a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   the orchestrator reads your pane for that.
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; the orchestrator
   copies that URL from your line rather than assembling one.
   A mid-task \`working:\` line (including setup complete) is nonterminal: do not end the
   turn after it; continue the same stage until a defined \`done:\` gate under Definition of done.
$WORKER_PAUSE_INSTRUCTIONS$FOLLOWUP_INSTRUCTIONS
5. If you hit the same obstacle twice, append \`blocked [at=<epoch>]: {why} | owner=firstmate | recheck=<YYYY-MM-DDTHH:MMZ>\` and stop; the orchestrator will help.
6. If a decision belongs above the implementation worker (product choices, destructive actions),
   append \`needs-decision [at=<epoch>]: {summary of options}\` and stop. The orchestrator will reply with the decision.
$ASK_USER_BLOCK
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   The orchestrator's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a the orchestrator reply, append \`resolved [at=<epoch>]: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
$SHARED_INFRA_RULE
$SHARED_NO_CD_RULE

$MACHINE_PROOF_BLOCK

$WAIT_BLOCK$LOCAL_TESTS_BLOCK$INBOX_SECTION$REPORT_SHIP_LINES

# Project memory
A project's \`AGENTS.md\` or \`CLAUDE.md\` is loaded into every agent session in that project, so edit it only to correct information that is factually wrong - including information your own change made wrong - and never to add knowledge because it is missing.
A correction edits only the wrong text: do not run \`$FM_ROOT/bin/fm-ensure-agents-md.sh\`, create either file, or add sections, headings, or pointers alongside it.

$DOD
EOF
append_host_guidance
if [ "$PR_TEXT" = manual ]; then
  echo "scaffolded: $BRIEF (worker, mode=$MODE pr=manual; replace {TASK} and {ORCHESTRATOR_SPEC})"
elif [ "$FORGE" = none ]; then
  echo "scaffolded: $BRIEF (worker, mode=$MODE; replace {TASK} and {ORCHESTRATOR_SPEC})"
elif [ "$FORGE" = gerrit ]; then
  echo "scaffolded: $BRIEF (worker, mode=$MODE forge=$FORGE shape=$SHAPE; replace {TASK} and {ORCHESTRATOR_SPEC})"
else
  echo "scaffolded: $BRIEF (worker, mode=$MODE forge=$FORGE; replace {TASK} and {ORCHESTRATOR_SPEC})"
fi
