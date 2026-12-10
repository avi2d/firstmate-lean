---
name: session-start-recovery
description: Load when the session-start digest reports unfinished checks, actionable diagnostics, recovery inputs, or output requiring interpretation.
user-invocable: false
metadata:
  internal: true
---

# Session-start recovery

The digest itself makes no external-network call and never waits for one.
The locked startup inactive-outcome scan joins that worker so a slow local current-state read cannot block the digest; its findings use the ordinary durable wake queue.

1. **Lock** - acquires the per-home session lock first, before anything mutates shared state, then starts the deferred startup stage above.
2. **Bootstrap** - detect-only checks (tool/version problems, the worktree-tangle check, harness override, dispatch-profile validation, backlog-backend status) always run, but routine confirmations stay silent by default.
   When the lock could not be acquired, the worktree-tangle check uses read-only advisory wording without a checkout repair command.
3. **Wake queue** - when locked, drains and presents the durable wake queue without running the inactive-outcome scan inline, and prints the raw records prominently as this turn's first work queue; a clearly labeled status-event annotation may follow a valid `signal` record and includes every status line still unread at the presentation cursor, but never replaces the raw record or current-state reconciliation, and a lapsed watcher chain still surfaces here via the same guard alarm.
   Presented records remain durable until the handling turn runs the generation-bound acknowledgement printed by the drain.
   Every locked drain also prints a bounded home-wide `OPEN DECISIONS` section when durable decision records remain open, including when the queue itself is empty; reconcile those entries before continuing.
   A main drain may also print a bounded, one-shot `STATUS OUTCOME BACKSTOP` when a task's newest person-facing status event has no covering supervision-branch outcome; handle it as a recovered wake even when no queue row remains.
   The same drain prints every still-unread `note:` line since the last presentation in an unbounded `UNREAD STATUS` section, so an answer buried under a later routine line is not dropped; those lines are not re-printed after that presentation.
   It also prints a bounded `RECORD DIVERGENCE` section naming every person call the status log reads as resolved while its backlog task is still held; nothing is closed for you, and `person-hold-lifecycle` owns the reconciliation.
   When the lock could not be acquired and verified, the queue is left untouched because no session mutation is authorized, and the guard's tangle/watcher-liveness alarms still print in read-only advisory mode without drain, supervision repair, or checkout repair commands.
4. **Supervision operating instructions** - after the wake queue and before both digests, the digest emits exactly one operating block for the detected primary harness, followed by the read-once contract that governs them.
   The script itself never starts supervision; the emitted harness protocol owns the exact wait or wake mechanism.
5. **Fleet-state digest** - after that read-once contract and ahead of the context digest, the backlog summary owned by `bin/fm-session-start.sh` (counts, held rows, bounded blocked and ready queues, and a separate Backlog.md draft list), then one line per `state/<id>.meta` task with its kind, mode, one cheap alive/dead read of its recorded backend endpoint, and its latest `state/<id>.status` line (a wake event, not current state).
   Read `state/<id>.meta` or `state/<id>.status` for one task only when this turn needs its worktree, branch, harness, or older status lines.
   That liveness line is a fast presence check only, not a full state read - when you need a worker's actual current state (a run-step, not just "is the pane there"), read it with `bin/fm-worker-state.sh <id>` as before; the digest deliberately skips that deeper, slower read for every task so it stays fast and bounded.
6. **Network checks** - after the fleet-state digest, the deferred stage's result, or an explicit statement of what it has not confirmed yet.
   A read-only session runs no network checks at all and says so.
7. **Context digest and next step** - last of the bulk sections, the project registry from `data/projects.json` as one line per project, and the full contents of `data/person.md` and `data/learnings.md`, each clearly delimited, followed by the closing reminder.
   A file that does not exist prints an explicit `ABSENT` marker, never confused with an empty-but-present file.
   Absence is meaningful (`person.md` absent means use the firstmate repo's built-in defaults, a missing registry means rebuild it from the clones under `projects/`, and similar rules for the rest).
   The closing reminder points back to the emitted supervision block and preserves only the lock and read-once reminders.

Runtime bounds - Pi caps one tool call at 90 seconds whatever the caller asks for, and the digest budgets 65 seconds by default so the truncation banner still fits inside the call.
Never set FM_SESSION_START_TIMEOUT above 90 on a Pi primary: the script clamps it back to 65.
Lock acquisition is bounded (20 seconds by default via FM_SESSION_START_LOCK_TIMEOUT); when the bound fires the digest goes read-only and names the resume.
A truncation banner means rerun bin/fm-session-start.sh, which resumes completed stages under the same lock owner instead of repeating their mutating work.
Never sleep, poll, or wait inside a tool call to outlast a bound: end the turn and let the next wake resume the work.

Bootstrap detects first, asks for consent, and installs or upgrades only after the user approves in the current session.
Do not dispatch until the essential launch tools are present and GitHub authentication is good; a missing presentation tool does not block nonvisual work.
Use `gh-axi` for GitHub, `chrome-devtools-axi` for browser work, and compatible `lavish-axi` for visual decisions or reports; consult current help rather than memorizing flags.
A silent bootstrap section needs no action; for any printed actionable diagnostic line, act on what that line names.
`BOOTSTRAP_INFO:` lines are completed no-action facts and do not require loading a skill.
