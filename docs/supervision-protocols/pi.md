Mode: Pi extension background wake.

When this session owns supervision, in either posture:
1. Drain first with `bin/fm-wake-drain.sh`.
   Read ACTIONABLE WAKES before acknowledging and record each listed disposition with proof.
   To steer as part of an actionable wake or heartbeat, use `bin/fm-wake-drain.sh --deliver ROW --recovery-generation GENERATION TASK TEXT` with the row and generation from the drain.
   After handling the wakes and reconciling open decisions and unread status, run the exact `--ack-through` command printed as `WAKE_ACK_REQUIRED`.
   Rows without their required receipt stay queued.
2. Confirm the Pi primary auto-loaded both project extensions (plain `pi` or `pi-signed`, after approving project trust once per clone); if not, restart the selected executable with `-e __FM_PI_TURNEND_EXT__ -e __FM_PI_EXT__` as a trust-free fallback.
3. Initial process cycle only: make the one required `fm_watch_arm_pi` call; if startup already owned the workers lock, this is an ownership-based no-op.
   Use `/fm-watch-arm-pi` only as a human-entered fallback.
   Never run `bin/fm-watch-arm.sh` through Pi's bash tool because that foreground arm can wedge the agent and bypasses extension-owned cleanup.
4. If the extension says no live session holds the lock, run `bin/fm-session-start.sh` to reclaim the session lock, then call `fm_watch_arm_pi` again.
5. The extension starts `bin/fm-watch-arm.sh --restart`, keeps the child attached to the live Pi process, and owns every later successor launch.
6. Ordinary same-process session replacement (`/new`, `/resume`, `/fork`, reload) retires only the prior generation; when the replacement owns the workers lock, its `session_start` arms the new generation without a model turn or another `fm_watch_arm_pi` call.
   The generation-owner contract and in-flight actionable-close handoff live in `.pi/extensions/fm-primary-pi-watch.ts`.
7. After an actionable child close, the extension rechecks session-lock ownership and verifies one successor before it delivers the follow-up wake; its bounded fallback is defined in `docs/watcher-continuity.md`.
8. Ordinary work, turn completion, and ordinary signal, stale, check, heartbeat, or other wake handling: do not call `fm_watch_arm_pi` again because continuity is extension-owned rather than model-memory-owned.
9. An unexpected child close enters bounded exponential retry, and an exhausted retry or lost session lock is surfaced as a watcher failure instead of disappearing.
10. Missing, failed, or unhealthy cycle only: if a later notification explicitly reports one of those repair conditions, drain queued wakes, inspect the failure text, call `fm_watch_arm_pi`, and restart the selected Pi-family executable with both extensions loaded if needed.
   A redundant call while the extension owns an arm child or scheduled retry is an ownership-based `watcher: unchanged` no-op, not an independent health claim.
11. Never use shell `&` for watcher supervision.
   The arm mechanism above is extension-owned, not a model tool call, but a manual recovery probe that backgrounds, pipes, or bundles the arm is denied automatically by the PreToolUse seatbelt (`bin/fm-arm-pretool-check.sh`, wired into the turn-end guard extension at `__FM_PI_TURNEND_EXT__`).

The supervision branch is default-on (docs/pi-supervision-branch.md): whenever this session owns the workers lock, the watcher extension hands eligible task-local rows from ordinary actionable wakes, plus selected home-wide heartbeat reviews, to the in-process supervision branch while main-only rows remain queued for this conversation.
Decision-owned signal and stale routing, including whole-batch precedence and the independent heartbeat exception, is owned by [docs/pi-supervision-branch.md](../pi-supervision-branch.md#components-and-their-owners).
A task-level routine outcome that says the worker is still busy, nothing new has happened since the last outcome, and no action was taken may use `silent=true`; an unchanged heartbeat may do the same with `task=fleet`.
Every routine outcome settles in the branch store with no message to this conversation, and user outcomes are never silent.
A person-facing outcome instead appears as one exact, sequence-keyed visible transcript entry, and while attended then arrives in this conversation as one hidden supervision processing request listing each `[seq N, recorded <age> ago] task: summary` it covers; outcomes recorded while away wait for that request until the record is archived.
MAIN processes the outcome in that turn.
Check the task's current state first, because the outcome records what was true when the branch wrote it.
Give the person a visible response where one is due, answer or escalate a decision, act on a blocker or failure, or record that no action remains.
Only mention outcomes that still need a response.
Then call `fm_branch_processed` with the highest sequence in the request, exactly once.
For each terminal outcome, give the tool a typed handoff with an exact excerpt of main's person-facing report.
If the result was already reported, quote that earlier report in the tool call without repeating it to the person.
Only that call closes the outcome; an unrelated, empty, or paraphrased answer leaves it open, and the current unprocessed sequence set is presented again at the next run boundary and at session start until it is acknowledged.
Where that persisted entry is in this transcript it is already the person-visible record, so MAIN must not re-emit it verbatim merely because it appeared (an outcome carried over from before a restart or a switch of primary may have no entry here); this prevents repetition but does not replace any person-facing outcome response required by `AGENTS.md` section 9.
Regression example - keep verbatim and never condense away: `[seq 41] claude-mod: implementation complete, ready for review` requires relaying a person-facing outcome response, not just `Nothing to report.`.
A merge ask with no URL that leans on the dim anchor violates `AGENTS.md` section 9.
Before MAIN steers, controls lifecycle, or cleans up a task, claim its lease with `bin/fm-lease.sh claim <task>` and release it afterwards; a refused claim means the branch is acting on that task right now.
A claim nobody released, such as one whose tool call timed out, goes stale after `FM_LEASE_TTL_SECONDS` and the next claim takes it, and the default is 1800 seconds.
Claim again to renew a lease for handling that runs longer.
This conversation still receives every other home-wide or unresolvable wake, the branch's wakes when it is unavailable, and every watcher-failure alarm regardless of posture, so the arm and repair contract above is unchanged.
Treat the merged workers event as already handled for workers operations: MAIN must not re-drain, re-run, or acknowledge it.
Separately, MAIN applies judgment about whether and how to surface, summarize, reference, or incorporate a settled routine outcome in the user conversation.
Event ownership does not decide the conversational treatment.
Read the durable outcome store with the fm_branch_outcomes tool when the user asks what happened.

The turn-end guard extension lives at `__FM_PI_TURNEND_EXT__`.
The watcher extension lives at `__FM_PI_EXT__`.
Both are tracked, project-local `.pi/extensions/*.ts` files that Pi auto-discovers once the project is trusted; `bin/fm-session-start.sh` reports when the running Pi session has not loaded both required extensions.
