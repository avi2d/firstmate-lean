# Architecture

How firstmate works, in depth.

The [README](../README.md) carries the high-level diagram and a short synopsis.
This document expands every part of it.
firstmate's supervisor contract and routing index for conditional procedures is [`AGENTS.md`](../AGENTS.md); this is the human-facing companion.

## Event-driven supervision

The declared-wait vocabulary, including the legacy "external wait" label, is owned by [`bin/fm-classify-lib.sh`](../bin/fm-classify-lib.sh); worker declaration instructions and the ship's scratch-location and clean-worktree contract are owned by [`bin/fm-brief.sh`](../bin/fm-brief.sh).

A zero-token bash watcher (`bin/fm-watch.sh`) sleeps on the workers, classifies detected wakes in bash, and wakes the supervisor only when something is actionable.
Actionable wakes include person-relevant status signals, no-verb signals without positive evidence that their worker is still executing, authenticated check output such as PR merge polling with a timeout reported after any output, stale panes whose worker is not provably working whether their status log looks terminal or non-terminal, provably-working stale panes that persist past `FM_STALE_ESCALATE_SECS` with no wait their own worker declared, no backlog person hold on their task, no writes to their own task worktree, and in an instance that armed `config/wedge-defer-worker-wait`, `config/wedge-defer-parked-gate`, or `config/wedge-defer-validating`, no still-open `blocked:` or `needs-decision:` line of their own worker's newest, no validation gate of their own awaiting an unanswered supervisor decision, no attributed validation run that is running or fixing, declared external waits and attended person-held transfers that remain declared past `FM_PAUSE_RESURFACE_SECS`, busy-state-unknown panes whose endpoint remains proven alive and whose own status log or task worktree was written within `FM_STALE_ESCALATE_SECS`, after their first alarm and bounded recheck, without that progress evidence each new hash still surfaces immediately, and heartbeat backstop hits.
For an ordinary worker task, a wait is read from both of its records: the status line a worker declared, and the backlog hold `bin/fm-person-hold.sh` recorded once firstmate handed the work to the person.
So a delivered ordinary worker task whose last line stays a `done` PR-ready line bounds repeated alarms from new pane hashes to the `FM_PAUSE_RESURFACE_SECS` cadence for the length of the user's decision.
The first hash still alarms, each new hash inside that window is absorbed, and a new hash after the window re-surfaces the hold; a terminal pane hash that never changes stays inert after its first alarm exactly as it did before this bound.
The throttle is scoped to both the current person-call lifecycle and the status-log state, so releasing and re-holding the same task without a status append starts a fresh window whose first new hash alarms.
Repeated provably-working stale escalations on the same unchanged pane add an escalation count to the wake reason and, at `FM_WEDGE_DEMAND_INSPECT_COUNT`, a `demand-deep-inspection` marker.
A plain stale wake, or the final wedge escalation, for a pane that shows a recognised dialog also ends its reason with `blocked-on-prompt:` and the dialog's name, on the unchanged triage and schedule; `bin/fm-watch.sh`'s header owns the wording.
The deferral, dead-record, and declared-wait recheck reasons described below do not carry the name.
In the same branch that is about to escalate, the pane's own account of its quiet is consulted first: the worker's declared `paused:` or verified `captain-held` status line.
That declaration defers the escalation to the `FM_PAUSE_RESURFACE_SECS` recheck cadence instead, because a lane waiting on something it named is silent for a reason the escalation would misreport, and the ladder would otherwise climb for as long as the wait lasts.
A declared clearing time (`paused: ... until <UTC ISO 8601>`) that has already passed stops counting as that account, so a lane whose own wait is over is judged by the records below exactly as a lane that never declared one, and either keeps the unchanged escalation schedule, reason and `demand-deep-inspection` wording unless one of them holds.
When the status line accounts for nothing, the task's backlog person hold recorded by `bin/fm-person-hold.sh` is read next, because the worker's line never shows that hold; it defers to the same recheck naming the person, and publishes no wait age because the line predates the hold.
In an instance that armed the default-off `config/wedge-defer-worker-wait` flag, the worker's own still-open newest `blocked:` or `needs-decision:` line is also that account, because that line already woke firstmate and the lane is owed firstmate's answer; its recheck names the verb's clearing action, and any newer status line or a newer acknowledged inbox record ends it (`status_worker_wait_verb` in `bin/fm-classify-lib.sh` owns which lines count).
When none of those accounts for anything and this instance armed the default-off `config/wedge-defer-parked-gate` flag, one further record is read: whether the worker's own current state is a validation gate whose answer is owed to the supervisor, who has actually been asked and has not answered.
That record exists because the quiet of a parked lane is the pipeline's doing rather than anything the worker wrote down, so no status-line predicate can see it: the signal naming who owes that answer and what clears it lives here rather than in any line the worker could write.
Arming it is a per-home choice because every other wait here is a written record of the lane's silence - the worker's own declaration or firstmate's person hold - while this one is derived from a pipeline's gate state, so which lanes give up the escalation ladder is a decision each instance makes for itself.
An instance that has not armed it reads no further record at all: the flag is tested before the fold, so no fold or current-state read is spent, no wait record exists to defer on, and every parked lane not held for the user keeps the unchanged escalation schedule, reason and `demand-deep-inspection` wording.
Its first half is minted only from the gate's own findings table, by a row whose `action` column is exactly `ask-user`, read by position out of the table header rather than searched for over the run payload, where a finding's free-text description or a branch name would satisfy a search just as well.
Because the row is then split on raw commas and the producer does not quote commas inside free text, the derivation refuses outright - keeping the ladder - unless every column the header places before `action` is one of the short comma-free scalars this table is known to carry (`id`, `severity`, `file`, `line`), so a header that grows an unrecognised or free-text column ahead of `action` reads as unsafe rather than as safe.
That precision is what keeps the distinction the ladder depends on: the gate's shape - `awaiting_approval`, `fix_review`, `awaiting_agent` - is reported parked in every case and does not by itself say who owes the answer, only a findings row whose `action` column is exactly `ask-user` does, and a worker that goes quiet before answering its own gate is exactly the wedge this ladder exists to catch, so a gate with no such row keeps the unchanged escalation schedule, reason and `demand-deep-inspection` wording.
Its second half is the task's own decision fold still holding an open `needs-decision` record whose key is `nm-<run>-<step>` for the run the current state reports, which is the positive evidence that firstmate was told about this gate rather than merely that someone owes it an answer.
An open decision under any other key, such as an unrelated question left open earlier in the same task, is not that evidence, and neither is a current state that names no run, so both keep the unchanged ladder.
That half is what keeps the ladder in the two cases where a parked supervisor-owed gate is really the worker's move: a decision that has already been answered, where `fm-send --resolve-key` closed it at answer time while the gate stays parked until the worker relays it, and a worker that parked at such a gate and went quiet before escalating it at all, where nobody was ever told.
A `blocked` record is not that evidence, since a blocker is an obstacle the worker reported rather than an unanswered question, and a different action clears it.
Every way the fold can come back empty, including an unreadable status file, leaves the unchanged escalation schedule in place rather than taking the ladder away.
Each kind of wait carries its dependency or decision owner and the action that clears it as data alongside the verdict, rather than as wording chosen per branch where the recheck is written, so a new kind of evidence cannot reach the deferral without deciding both.
The deferral refuses a record that does not carry all of them and escalates as it would have, because deferring on a half-filled record is what would name the wrong dependency or decision owner, or an action that clears nothing.
The three have different clearing conditions: a `paused:` declaration names the work or condition the worker is awaiting and asks the reader to confirm the wait still holds, a hold is owed by the person reading the recheck and asks them to answer the held decision or release the hold, and a parked gate is owed firstmate's `ask-person` decision and asks for that finding to be decided and relayed to the worker, because ask-person findings are routed to firstmate, which decides most of them itself, and one it escalates becomes a person-held transfer that the hold record already covers.
Wording any of them as another would point the reader away from the one action that clears it.
A wait with a written record is aged from the status file, since that is when the worker wrote the line; anchoring on a per-window marker instead would let a churning display reset the cadence.
A parked gate has no such record - the worker never wrote the wait down - so its recheck publishes no wait age at all rather than one read from the quiet window, which this deferral resets on every pass and which would therefore report the same small number for a gate of any age.
The consult costs one status-line read, plus - only in an armed instance - a status-log fold and then one current-state read for the lanes whose status line explained nothing and whose fold holds some open `needs-decision`, all taken in the same at-threshold branch as the worktree walk, so it is bounded to at most once per window per `FM_STALE_ESCALATE_SECS` and never runs on an ordinary poll.
The fold is read before the current state so a lane with no open decision never pays for the costlier read at all.
A known bound: the recheck throttle is scoped to the endpoint capture hash, so the long cadence holds for a lane whose capture is genuinely static, while a lane whose display churns (a ticking clock, a token counter) drops the throttle with each new hash and is rechecked once per idle window instead.
That lane still loses the escalation ladder and the `demand-deep-inspection` wording, which is the defect being fixed, but it is not the full delivery of a long cadence; the alternative, letting the throttle outlive the hash, trades this for a stale throttle surviving into an unrelated later episode and suppressing that episode's first recheck, which is the worse failure.
An endpoint whose task holds a file newer than the start of its own quiet window, anywhere in the recorded worktree, is deferred instead of escalated, because a worker writing source, then tests, then documentation behind a static capture is liveness that neither capture quietness nor the run step can show.
That deferral re-surfaces on the same `FM_PAUSE_RESURFACE_SECS` cadence as a declared wait, with a reason naming the write evidence rather than a wedge, and it is bounded to one pruned, depth-bounded, wall-clock-bounded walk (`FM_WORKTREE_WRITE_PRUNE`, `FM_WORKTREE_WRITE_MAXDEPTH`, `FM_WORKTREE_WRITE_TIMEOUT`) taken only in the branch that was about to escalate, never on every poll.
Every absence of write evidence, including a missing worktree record, a torn-down worktree, a walk that outlives its wall-clock bound on a hung mount, and a failed walk, leaves the existing escalation schedule untouched, so a worker that writes nothing still escalates exactly as before.
An endpoint that holds no agent at all is not a wedge suspect: a wedge is something stuck that might recover, while an agent that is gone never moves again, so its capture never churns, the idle timer never resets, and the escalation ladder had no ceiling at all by default - two finished lanes on one live workers reached 226 and 203 consecutive escalations, roughly one every `FM_STALE_ESCALATE_SECS`, which is what drowns the alarms that matter.
In the same branch that was about to escalate, `bin/fm-backend.sh`'s recovery-grade `fm_backend_agent_state` is read once, and only its `dead` and `missing` verdicts - an endpoint still present with no agent running in it, and an endpoint authoritatively absent - report that record once and then stop re-escalating it while it stays that way.
Every other verdict, including `alive`, `ambiguous`, `unreadable`, `unverified`, and a read that failed outright, leaves dead-record suppression inactive; the rest of the wedge ladder still decides whether to escalate.
The report decides nothing about the record's fate, because such a lane routinely still holds unlanded work that teardown is right to refuse; retiring, relaunching, or cleaning it up stays with the supervisor.
The once-marker records the agent incarnation it was reported for - the task's per-incarnation busy gen (`state/<id>.busy-gen`, minted by `bin/fm-busy-event.sh arm`, which changes exactly when the agent is replaced) - together with the verdict, so it re-arms when that endpoint reads live again and when the agent is replaced: a successor dying in the same window is reported again even when no threshold probe reads it alive in between and its dead display hashes identically to the one already reported.
When no busy incarnation token is readable for the task (it was never armed, or its sidecar is unreadable), the marker falls back to keying on the pane hash: that keeps the once-per-display absorb for a record-less task rather than re-reporting on every threshold, at the residual cost that such a successor dying into a byte-identical dead display stays absorbed.
In an instance that armed the default-off `config/wedge-defer-validating` flag, a pane whose worker's attributed no-mistakes run step is running or fixing is not a wedge candidate either: the worker is correctly idle behind its own blocking drive call while the pipeline executes the round, and the current-state reader already reports that run step as positive liveness.
After the dead-record report in the branch that was about to escalate, one current-state read looks for the whole `validating (running)` or `validating (fixing)` component together with a `run: <id>` component, and defers the escalation on the `FM_PAUSE_RESURFACE_SECS` cadence with a reason naming that run rather than a wedge.
The deferral chain is aged from a per-window marker bound to that run id, so a run record that keeps saying running with nothing executing it is still rechecked once per cadence, and a replacement run starts its own chain.
A parked gate, a terminal run, a ci monitor, a coarse ledger row, a verdict naming no run, no attributed run, and an unreadable verdict all keep the unchanged escalation schedule, reason, and `demand-deep-inspection` wording, and an instance without the flag spends no read for it.
Only a pane that every check above lets escalate reaches the opt-in operator guards: a `CRITICAL` answer defers it for at most `FM_WEDGE_GUARD_DEFER_MAX` consecutive windows, so a dead or missing endpoint is never deferred and a guard that is wrong forever cannot silence a lane; [`configuration.md`](configuration.md#wedge-evidence-guards-configwedge-evidence-guards) owns that opt-in.
The ladder itself carries one opt-in ceiling for an operator who wants a bound rather than a report: `FM_WEDGE_MAX_ESCALATIONS` (0, the default, leaves it off) publishes a single terminal `PERMANENTLY-WEDGED` wake at that many consecutive escalations of one worker window, carrying the same evidence the escalation it replaces carried, and writes the window-scoped `state/.wedge-permanent-<key>`, which silences that window's further wedge escalations whatever hash its pane renders, bounded in time by `FM_CAP_HORIZON_SECS` and released structurally by the one reset every episode-ending route runs, which drops that window's wedge timer with them and, under a configured cap, the escalation count the ceiling was counting, so a fresh wedge escalates normally again; that count is the cap's own state, and [`configuration.md`](configuration.md#environment-variables) owns the release boundary, that opt-in count reset, and the one first-sight route that releases those markers without ending the episode.
The terminal row is durable, so it is written before those markers and a marker write that fails rolls the cap state back, which lets the cap re-accumulate and re-fire; the wedge path therefore publishes no second terminal row while the row that episode queued is still unacknowledged, which scopes the suppression to the episode rather than the window so an earlier episode's unconsumed row cannot silence a later episode's and a rollback that also fails silences the wedge path through a transient `state/.wedge-rollback-failed-<key>` for `FM_ROLLBACK_SENTINEL_TTL_SECS`.
The consecutive-escalation count that ceiling is computed from is persisted the same way it is consumed: a count the state dir will not take is rolled back and silenced through that same sentinel rather than left to restart at 1 on every poll, since a ceiling that cannot record the count it bounds is no ceiling, while the default uncapped path only reports the failure, because it has no ceiling to enforce.
That ceiling bounds escalations, not detection: while its markers stand - the window-scoped cap marker, its terminal-row marker, and the rollback-failure sentinel alike - the dead-record report is still consulted ahead of the short-circuit and reports a proven-gone endpoint exactly once per incarnation, so an agent that exits while its pane keeps rendering the identical frame is never silenced for the rest of the horizon.
A busy pane is otherwise exempt from staleness, but only until its last completed turn, explicit native-harness progress, or, in an instance that opted into model-stream observation, its latest model progress reaches `FM_BUSY_TURN_MAX_SECS`.
`bin/fm-watch.sh` owns marker selection.
An opted-in foreground Pi stream that goes silent past `FM_STREAM_SILENT_MAX_SECS` crosses the same bound early and names that silence in the escalation reason.
Past that bound the pane is routed through the same wedge escalation, with the same reason form, naming model-stream silence where that is what crossed the bound, the same escalation count, worktree-write and validating-run deferrals, and `demand-deep-inspection` marker for a live agent and the same dead-record report when the endpoint is proven gone, for inspection only, never an automatic interrupt, signal, or restart.
A stream-observation escalation is additionally authorized only by a re-read of that same observation under the publication lock, so a close, fresh progress, or a replacement request during the lock wait withdraws the escalation and its episode instead of publishing an obsolete one.
A worker that declared an external wait (`paused:`) or a verified person-held transfer is the first exception to that bound: its busy verdict supplies liveness while identifying the long-running foreground call as the declared wait, so it takes the bounded `FM_PAUSE_RESURFACE_SECS` recheck instead of a wedge escalation.
In an instance that armed `config/wedge-defer-parked-gate`, a worker whose own validation gate awaits the supervisor's still-open decision for that run is the second, reached through the shared wedge timer rather than the declaration branch, because who owes that answer does not depend on what the endpoint is rendering; it takes the same bounded recheck.
A worker's own still-open newest `blocked:` or `needs-decision:` line, in an instance that armed `config/wedge-defer-worker-wait`, takes the same bounded recheck through that shared wedge timer.
A worker whose task is held for the user in the backlog takes the same bounded recheck through the shared wedge timer, because the worker's own line never shows that hold.
Lifting the declaration restores the unchanged busy-pane wedge path, while a pane that is no longer busy returns to the existing idle declared-wait classification.
While the legacy daemon flag is active, a busy pane that crosses the bound under a declared external wait is handed to the daemon as the plain wake identity instead of taking that recheck in the watcher, because the daemon owns triage there and a wake already decorated as a possible wedge would override the daemon's own declared-wait verdict; an undeclared busy pane past the bound still takes the wedge escalation.
That handoff is keyed on the declaration itself (the status log's signature) rather than on the pane capture, so a harness footer that ticks on every poll wakes the daemon once per declaration instead of once per poll, and it clears the wedge timer, escalation count, and worktree-write and validating-run deferrals exactly as the normal-mode absorber does, so an undeclared busy phase's timer does not resume when the declaration lifts.
Those actionable wakes are written to a durable local queue (`state/.wake-queue`) only after generation-bound recovery evidence is published, so an interrupted watcher or handling turn can be recovered without losing the queue record.
When a canonical validated task PR poll returns exactly `merged`, the watcher routes it through the shared merge-outcome emitter before retiring the poll.
A repository template update or a control relaunch leaves an armed poll valid, and the watcher runs the current repository poll with that validated registration rather than state-file code; [`bin/fm-pr-lib.sh`](../bin/fm-pr-lib.sh)'s header owns the authentication mechanics.
[`bin/fm-merge-outcome-lib.sh`](../bin/fm-merge-outcome-lib.sh)'s header owns role routing, PR-specific wake identity, marker-locked normal deduplication, and the at-least-once ordering that prefers a rare duplicate over silence.
After successful outcome publication, the watcher immediately delivers the emitter's local actionable poll row and publishes a private retirement receipt bound to the poll's registration, bytes, file identities, metadata, provider, URL, and task ID.
The retirement receipt makes poll cleanup safely retryable across restarts: fixed-path recovery revalidates the same evidence, removes the runnable check first, removes its registration and data sidecars, removes the receipt last, and preserves task metadata including `pr=` and `pr_head=`.
A concurrent replacement remains armed, every non-merged or invalid observation remains unchanged, and retirement never cleans up the task.
`bin/fm-pr-lib.sh` owns the notification-marker and retirement-receipt formats plus their strict identity mechanics, [`bin/fm-merge-outcome-lib.sh`](../bin/fm-merge-outcome-lib.sh) owns role-routed publication, the local durable row, and marker ordering, and `bin/fm-watch.sh` owns immediate poll-result delivery and retirement.
No-verb wakes, such as `working:` notes and bare turn-ended signals, are benign only when every referenced task independently has positive evidence that its worker is still working: a currently attributed active no-mistakes step, or an exact busy verdict from the semantic busy-state contract, both read through `bin/fm-worker-state.sh`.
An instance that creates `config/turnend-churn-absorb` lets each eligible bare turn-ended task that lacks either authoritative proof use a third form: pane content that changed since the previous poll, compared against the same `state/.hash-*` marker the staleness backbone records, which claims no harness semantics and needs no adapter cooperation.
That form stays opt-in because it infers execution from rendered bytes rather than from a verdict the harness vouches for, so with the flag absent triage behaves exactly as it did before ([`configuration.md`](configuration.md) "Turn-end pane-churn absorb").
That evidence clears the pane's prior stale classification and the wedge episode it was in - the idle timer and the escalation count, plus the cap markers a configured cap had left standing for that window - then defers such a wake rather than swallowing it, since a worker that has stopped renders nothing further and its now-static pane surfaces through the staleness backbone within a poll or two, even if its final bytes match an earlier stale render.
A wake naming any status file remains governed solely by the strict authoritative proof.
An unresolvable endpoint, an ambiguous marker key, a missing or malformed prior hash, a capture that fails or returns empty, an invalid deferral bound or deadline, or an unwritable deferral marker surfaces without clearing prior stale classification.
The deferral is bounded per endpoint by `FM_TURNEND_CHURN_ABSORB_SECS`, tracked in `state/.churn-since-*`, after which the turn-end surfaces and the window restarts.
That bound is load-bearing rather than cosmetic: churn and staleness read the same pane, so a pane that renders continuously - a clock, a spinner, a shell heartbeat, or a harness that leaves a background renderer alive after its agent yields - never reaches the staleness backbone's two-identical-hashes test either, and an unbounded churn absorb would leave a genuinely stopped worker behind such a renderer with no path left to surface it.
[`bin/fm-watch-key-lib.sh`'s header](../bin/fm-watch-key-lib.sh) owns per-window marker identity and legacy-marker handling for the watcher.
If two metadata records name the same endpoint, its marker is not attributable churn evidence for either task, so the bare turn-ended wake surfaces without changing or migrating existing marker state.
A worker that declares `paused:` for a known external wait, or carries a verified `captain-held` transfer, is separately absorbed while idle and re-surfaced only on the longer pause cadence, rather than being treated as a possible wedge.
For an ordinary worker that has stopped, the normal-mode watcher first surfaces one stale wake, then applies that same cadence to an unchanged `paused:` or durable `captain-held` endpoint while attended; the pause classification itself is recovered only when the backend confidently reports its agent dead.
Live or inconclusive liveness remains fail-open at that initial surface, so a worker genuinely waiting on a decision is never silenced.
Its later sights are still held to that same bounded cadence rather than re-alarming on every pane-hash change, because the throttle is keyed to the declaration and not to the pane an idle parked worker keeps ticking.
Its initial status signal still surfaces through the no-verb path.
Fresh stale panes use the same current-state read before trusting the status log, so an active run or a proven busy worker outranks an old person-relevant status-log line left behind before validation.
No-change heartbeats are also benign.
Separately from heartbeat backoff and wedge handling, the watcher poll runs `bin/fm-inactive-reconcile.sh` on its own bounded cadence, while locked session start sends the same bounded local scan through `bin/fm-startup-network.sh`'s deferred worker so current-state reads never block the digest.
In each instance the scan considers only that instance's long-inactive direct ordinary workers, excludes person-held work, and accepts only `done` or `failed` from `bin/fm-worker-state.sh`.
The scan runs at most once per `FM_INACTIVE_RECONCILE_SECS` per instance, and `--startup` runs it at once.
Each scan shares one `FM_INACTIVE_RECONCILE_BUDGET_SECS` deadline, always visits its first due child with at least a one-second state-read bound, and resumes after its last visited child on the next scan.
A child is due when its newest meta, status, or turn-ended mtime is older than the cadence.
The scan withholds the verdict while the task's endpoint carries a live busy agent, or an agent whose `spawn_gen` epoch is later than the last status line's `[at=]` epoch.
An unreadable endpoint read leaves the verdict unchanged.
Because a terminal outcome is a person-facing claim, two rules bound what may be built from that read, and which one applies depends on where the reader sourced the state. A state sourced from the pipeline's own RUN STEP is authoritative: the worker's last self-declared word never vetoes it, so a run that failed after the worker wrote `done:` still reaches the person instead of reaching nobody. A state sourced from the STATUS LOG is built only when that same self-declared word does not contradict it, because there the two records are genuinely comparable and a disagreement is left to ordinary supervision. Either way its pull-request identity comes from the same record as the state rather than from a separately recorded task PR, and a scout, which delivers no pull request, carries none on either path.
A done or failed verdict writes a `state/terminal-outcomes/<fingerprint>.pending` receipt and queues an `inactive-outcome` check wake.
The fingerprint binds the spawn incarnation, task id, terminal state, and PR text, never the last status line.
`bin/fm-wake-drain.sh` runs `acknowledge` once that wake is handled, and the receipt becomes presented.
The scan performs no forge or PR check.
Absorbed wakes advance their suppression markers, log to `state/.watch-triage.log`, and keep the watcher blocking without a queue record or LLM turn.
Each `fm-wake-drain.sh` presentation runs the same liveness guard as the supervision scripts, so a lapsed watcher chain surfaces even on a turn that only handles queued wakes.
Routine watcher polling, supervision no-ops, and absorbed benign wakes stay silent.
Elapsed waiting time can trigger the optional [open-decision reminders](configuration.md#open-decision-reminders-configopen-decision-reminders).
A declared external wait or a verified person-held transfer trades that silence for one bounded recheck per pause window, naming the dependency or decision owner.
Worker status files are append-only wake-event logs, not current-state fields.
Because of that, a per-wake read of only the latest line can bury an earlier still-open `needs-decision`/`blocked` under later unrelated appends; `fm-wake-drain.sh` prints a separate, home-wide OPEN DECISIONS section on every presentation (including the empty-queue path session-start relies on), built through `fm-classify-lib.sh`'s cursor-backed incremental scan using the authoritative `status_open_decisions` fold semantics so the buried decision keeps surfacing until that fold closes it while each presentation folds only new status-log appends.
The drain coordinates that fold and its annotations through a locked home-wide snapshot whose `.status-presentation-cursor` manifest records each status file's identity plus independent annotation and outcome-backstop byte offsets.
[`pi-supervision-branch.md`](pi-supervision-branch.md#lost-wake-outcome-backstop) owns the bounded lost-wake backstop that uses the latter offset.
A queued signal annotation prints every status line still unread at that cursor, while the home-wide UNREAD STATUS section prints `note:` and `followup:` lines once even on an empty-queue drain because those verbs never enter the OPEN DECISIONS fold.
The drain files each `followup:` line as a backlog item before it prints the line, as [Every task has a backlog item](configuration.md#every-task-has-a-backlog-item) describes.
A third bounded section, RECORD DIVERGENCE, prints on the same drains for the opposite failure: the status fold went quiet on a key that the durable person-held task still shows as open, so the status side reads as complete while the two records contradict each other; `bin/fm-person-hold.sh diverged` decides what counts and closes nothing, and `docs/person-hold-lifecycle.md` owns the mechanism.
A failed read, output, or concurrent-replacement check prevents the snapshot cursor from advancing across uncertain bytes, and teardown retires a task's manifest row before that task ID can be reused.
The person or agent who answers a decision closes it with `fm-send --resolve-key` in the supervising instance's ledger.
This instance's answerer close and person-held transfer use the provenance-guarded append owned by `bin/fm-wake-lib.sh`, which records the exact byte range it appended so a later wake scan can tell this instance's own growth from a foreign write instead of waking on it.
The watcher marker advances past those bytes only when every earlier byte was already classified by the watcher or listed as an open decision by the OPEN DECISIONS fold; any other earlier line, including a worker line the fold read but never listed, and any interleaved foreign write, fails toward an ordinary wake.
A turn-ended-only queue row omits its historical status annotation when that status file exactly matches the same seen marker.
Any direct or remaining historical annotation prints every status line unread at the presentation cursor instead of replaying only the latest line.
The owned-append ledger only decides whether growth wakes this instance; it never removes a line from presentation, so both that annotation and the UNREAD STATUS section still print this instance's own bookkeeping closes.
`bin/fm-worker-state.sh <id>` is the cheap current-state read for an actionable heartbeat review: it attributes an active or terminal no-mistakes run under the shared run-attribution contract, then keeps that run-step authoritative even if the pane has closed, except that a `blocked:` event reporting a refused or missing daemon socket outranks any attributed run record, active or terminal, and every terminal-precedence answer built from it, only while that socket-down declaration is itself the log's latest recognized event, since any later event, including another `blocked:` one, means the worker moved on.
For other daemon, timeout, or unreachability claims, a running or fixing run with recent pipeline-reported activity supersedes the event and names reattachment as the recovery instead of surfacing a false block.
[`bin/fm-nm-run-lib.sh`](../bin/fm-nm-run-lib.sh) owns branch, head, and pipeline-custody attribution, plus complete same-branch run selection, optional inventory lookup, ambiguity reporting, and the single structural validity rule for a runs-ledger row, so a row one ledger reader rejects is never evidence for another.
When `axi status` names the worker's own branch as its current branch and reports `runs_on_current_branch: 0`, that explicit absent verdict is authoritative and no inventory is read: the bare overview is capped, so a branch with no run could otherwise be reported as an unreadable runs table instead of the worker's actual state, and crew-state instead falls through to its ordinary pane and status-log sources.
A branch mismatch, or a missing field from an older CLI, keeps the inventory path unchanged.
A run executing on the worker's own branch is current regardless of head, because the pipeline rebases that branch and commits its fix rounds in its own checkout, so reading an older run that still matches the local head would report a working worker as failed; every other run, parked or terminal, still binds on head equality or ancestry, or on the pipeline's own custody attribution while it owns the branch, and that head-free live bind is withdrawn once an explicit `daemon status` probe answers that the daemon is down.
A bare `axi status` run that is live on the worker's branch replaces a terminal (completed, cancelled, or failed) overview-selected run only when it is a same-branch candidate and its ULID creation timestamp (same head) or the creation-ordered `no-mistakes runs` ledger (different heads) uniquely proves it newer than every other same-branch candidate; another live candidate reports competing live runs, same-head ULIDs that share a timestamp report unknown, a selection proven older while another candidate is not reports unknown, and otherwise the overview's selection stands, so a stale terminal row never hides a newer live run and an older live run never hides a newer terminal one.
[`bin/fm-worker-state.sh`](../bin/fm-worker-state.sh)'s header also owns the exact terminal-reading precedence and pull-request attribution rules.
The stable safety boundary is that a stale terminal reading - a failure or a success - cannot outrank newer authoritative evidence, uncertain later history reads unknown, and a terminal run publishes no pull request while a ledger row that exists contradicts it, though an absent row - routine for a long-inactive worker whose run has left the listing window - leaves the run's own pull request publishable.
[`tests/fm-crew-state.test.sh`](../tests/fm-crew-state.test.sh) covers run selection; its [capture provenance and live-evidence limits](../tests/captures/no-mistakes-v1.70.1/README.md) distinguish recorded inputs from composed scenarios.
During no-mistakes' `ci` monitor phase, it also reads the full ci step log because `axi status` reports both "still waiting on checks" and "checks green, waiting on merge" as `ci,running`.
The most recent recognized ci log marker wins, so checks-green monitoring reports done while a later failed-check, checks-running, or issue marker returns the worker to working, and a marker reporting no CI checks reads working as well because nothing has verified the PR; a base-branch timeout re-arm is not a marker because it leaves readiness unchanged.
`bin/fm-worker-state.sh` owns the evidence guard that recognizes ended CI monitors after green checks, including cancelled runs and skipped rebase steps; a passed run alone never proves a forge merge.
In the coarse runs-ledger fallback, which has no steps table and no ci log, a terminal failed record whose daemon an explicit `daemon status` probe proves down reports unknown as unverified instead: an instrument failure must never read as work failure.
The same instrument rule covers the ledger-anchored continuation of a selected run whose head this copy cannot resolve: once the probe answers down, that still-executing record reports unknown as unverified, while a run parked at a gate keeps its gate and findings because an open decision stays open when the instrument dies, and a `needs-decision` or `blocked` event the worker observed first hand stays open with the unverified record named as the reason rather than superseded by it.
Only when no matching run exists does it consult semantic busy state; exact busy reports working, exact idle permits fallback to the log's resolved current declaration - the newest decision the fold still holds open, otherwise a declared wait still standing after later resolved lines for other keys, otherwise the latest recognized event - when its verb maps to a recognized run-state, and unknown or a dead pane stays unknown instead of trusting a stale log.
Decision-only events such as `resolved` never become current state or leak their prose into the current-state detail.
In that status-log fallback, a declared external wait reports the distinct `paused` state with its reason.
The semantic branch reports working only on an exact busy verdict and names the source that produced it; an unknown verdict never becomes working, never permits the status-log fallback, and never becomes a silent idle.

The workers snapshot uses the concurrent remote-ledger collection, cache, unreadable-instance disclosure, and remote-liveness boundary owned by `bin/fm-fleet-snapshot.sh`'s header.
The script header owns the exact JSON schema.

On a Pi primary, supervision is default-on: the watcher extension can hand eligible task-local rows from an ordinary actionable wake, plus selected home-wide heartbeat reviews, to a persistent in-process supervision conversation while main-only rows remain on the person-facing path.
The branch handles those rows, stores the outcome durably, and merges it back into main.
A person-facing outcome persists as one exact, sequence-keyed visible transcript entry and then opens one sequence-keyed processing turn on main, which only main's sequence-bound acknowledgement closes.
[docs/pi-supervision-branch.md](pi-supervision-branch.md) owns row eligibility, dispatch architecture, deterministic outcome delivery, and processing re-presentation, while the generated [Pi supervision protocol](supervision-protocols/pi.md) owns MAIN's merged-event handling and acknowledgement duty.

### Task status archives

When [status archival is enabled](configuration.md#task-status-archive-configstatus-archive), teardown preserves the complete status stream in `data/<task>/status.log`, using a separate `status.<N>.log` for reused IDs without overwriting earlier histories.
These archives are cold evidence: presentation, wake classification, and workers snapshots consume live `state/` records and never read archived logs.
[`bin/fm-teardown.sh`](../bin/fm-teardown.sh) owns publication, retirement, path safety, and retention mechanics.
[`tests/fm-teardown.test.sh`](../tests/fm-teardown.test.sh) covers task cleanup.

### Read-only record exports

The [record export reference](configuration.md#record-export-configrecord-export-root) owns the operator contract, allowlist, publication mechanics, and teardown boundary.
The export root remains cold output; no operational reader consumes it.

## Busy state is semantic, per adapter

`bin/fm-busy-lib.sh` is the single owner of what "this worker is busy" means, and `bin/fm-busy-event.sh` is the only writer of the per-task records it reads.
Every classification returns a verdict of busy, idle, unknown, or dead together with the source that produced it, so a consumer or a diagnostic can never confuse semantic state with a fallback.

Pi and Pi-signed report their turn lifecycle through `agent_start` and `agent_settled`.
The worker extension checks `ctx.isIdle()` before recording that a turn settled.
The one case where the contract reads rendered text for a converted adapter is the launch-prompt backstop (`fm_busy_launch_prompt_parked` in `bin/fm-busy-lib.sh`): when a record is still the untouched `fm-spawn` seed and the caller supplied a captured pane matching that harness's own recognized interactive launch prompt - a workspace-trust dialog, sign-in screen, or first-run menu - `fm_busy_classify` reports `unknown launch-prompt` instead of `busy fm-spawn`.
That keeps a launch that never began its brief from holding the busy-age exemption for the whole `FM_BUSY_TURN_MAX_SECS` bound and surfaces it through the ordinary not-provably-working path instead.
A record any real hook event has advanced is never reclassified this way however its pane looks, no captured tail means the record's own state stands, and the general busy bound is unchanged.
The per-harness signature table lives in `bin/fm-busy-lib.sh`'s header, and [runtime backend verification](verification/runtime-backends.md#launch-prompt-backstop-signatures) owns the live evidence.

Missing, malformed, stale, untrusted, or unverified semantic state is unknown, never idle, and unknown is never promoted to busy either.
Consumers deciding whether work resumed act only on an exact busy verdict, so an unreadable worker surfaces for a closer look instead of being absorbed as still-working or written off as finished.
Endpoint death is the only process-level override and yields dead; child processes, CPU, process sleep state, and marker modification times are not state signals.
`state/<id>.turn-ended` files remain wake notifications, not current state.

Each record is bound to an incarnation token minted when the task's wiring is armed, so an event from a superseded incarnation is rejected rather than applied, and a record left behind by one classifies unknown.
Rendered pane text can confirm delivery, but does not set a worker's busy state.
Rendered delivery guards are harness-scoped rather than a global pattern union, and none is a recorded worker state source.

## Runtime session backends

The runtime backend is the session-provider layer below firstmate's scripts.
It owns task endpoint creation, bounded capture, text/key sends, current-path reads for pane-backed spawn-time worktree discovery when the backend does not create the worktree itself, live-window fallback lookup, agent liveness probes where verified, and endpoint teardown.
`bin/fm-backend.sh` centralizes backend selection, `state/<id>.meta` helpers, metadata-only cleanup identity validation, selector resolution, and operation dispatch; `bin/backends/herdr.sh` is the only adapter and has its own required CI lane ([`docs/herdr-backend.md`](herdr-backend.md)).
The root package exports read-only schemas and decoders as `@avi2d/firstmate-runtime/records` for Orc and other Effect consumers.
The decoders cover task metadata, status logs, PR poll sidecars, project and execution-home registries, and worker dispatch configuration.
The schemas describe record contents only.
The shell commands still own file safety, authorization, and state writes.
`@avi2d/firstmate-runtime/status` classifies status text without reading the filesystem.
The CI replay compares its event, wait, and current-status verdicts with the shell classifier on the same records.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns new-spawn backend selection precedence and authorization.
[Backend selection order](configuration.md#backend-selection-order) owns runtime marker precedence, explicit-only backends, and detection notices.
Unknown backend names fail loudly.
A record with no `backend=` field reads as the removed `tmux` backend, so every reader refuses it as unknown.
`fm-watch.sh` decides each window's busy state through the semantic contract above rather than by polling the backend for rendered text.
Herdr's native `agent.get` verdict still participates, but only as evidence of activity: a native `busy` is accepted when the task has no record of its own, while a native `idle` is not, because `agent.get` reports generation state and reads idle while a worker blocks on its own long-running foreground tool call.
That poll loop is still the fallback event source when Herdr push events are unavailable.
For capable Herdr sessions, the same watcher replaces its terminal sleep with a bounded native event wait that immediately surfaces `blocked`; [Herdr's push events](herdr-backend.md#push-events-and-polling-fallback) own the mechanism and capability gate, and [runtime backend verification](verification/runtime-backends.md#native-blocked-event) owns the active evidence.
Herdr can be selected explicitly or by runtime auto-detection: Treehouse remains its worktree provider, [`herdr-backend.md`](herdr-backend.md) owns current setup, CI coverage, and safety limits, and [`verification/runtime-backends.md`](verification/runtime-backends.md#herdr) owns active empirical evidence.
Herdr uses one tab per task; [Watching and task containers](herdr-backend.md#watching-and-task-containers) owns launcher-bound workspace placement, the label-only fallback, and recovery scope.
Its default-on presentation projection may place one clean new task in a disposable workspace without changing endpoint authority or lifecycle ownership; [Presentation spaces](herdr-backend.md#presentation-spaces) owns that conditional design, the Herdr version floor its unconfigured default is gated behind, and its narrow home-local restored-shell cleanup at locked session start.

## Worktrees, not branches in your checkout

Workers never intentionally touch your project clone; [treehouse](https://github.com/kunchenguid/treehouse) pools clean worktrees for every task.
The [`fm-spawn.sh` header](../bin/fm-spawn.sh) owns ship/scout worktree isolation and fresh-base refusal rules, including spawns from linked instances.
An instance can opt in to starting a local-only ship or a scout from the primary checkout's default branch instead of origin's tip ([`configuration.md`](configuration.md#spawn-base-from-the-primary-checkout-configspawn-base-primary-checkout)).
Portable regressions live in [`tests/fm-spawn-pool-base-freshen.test.sh`](../tests/fm-spawn-pool-base-freshen.test.sh) for spawn isolation and base freshness, and [`tests/fm-control-relaunch.test.sh`](../tests/fm-control-relaunch.test.sh) for preserving the recorded copy on relaunch.

The firstmate repo has one extra exposure because it can dispatch workers to work on itself.
Its operating checkout (`FM_ROOT`) and the disposable worker worktrees are all linked git worktrees of the same repository, so the valid discriminator is branch state, not whether the checkout is linked.
Only a named non-default branch checked out in `FM_ROOT` is a worktree tangle.

`fm-tangle-lib.sh` resolves the default branch from `origin/HEAD`, then local `main` or `master`, and classifies that named non-default primary branch as the tangle.
`fm-guard.sh` prints the repair command on the next mutable workers action, while `bin/fm-session-start.sh` reports the same condition through bootstrap as a `TANGLE:` line at session start.
If another live session holds the workers lock, both surfaces keep the alarm but switch to read-only wording with no repair command.
Ship briefs also tell the worker to verify `pwd -P` and `git rev-parse --show-toplevel` before creating its ship branch (`fm/<id>` by default, or the project's registered prefix), then stop with a blocked status if it landed in the primary checkout.
Placement is proven only at launch, so `bin/fm-spawn.sh` also delivers the task id as `FM_TASK_ID` to every ship and scout through its backend-specific environment channel, and `bin/fm-test-run.sh` refuses to execute the behavior suite from the primary checkout while that marker is set; the runner's header owns the predicate and [`tests/fm-test-run.test.sh`](../tests/fm-test-run.test.sh) pins it.

## No-mistakes gate authority boundary

Firstmate's own no-mistakes gate runs agents inside a checkout that also contains the orchestrator identity in `AGENTS.md`, so gate execution needs an authority boundary separate from ordinary worker worktree isolation.
The tracked `.no-mistakes.yaml` sets `disable_project_settings: true`; no-mistakes honors that setting only from the trusted default-branch copy, so a pushed branch cannot enable its own project instructions during validation.
Independently, the workers lifecycle entrypoints use `bin/fm-gate-refuse-lib.sh` to refuse gate calls against the real workers, while permitting validation against a disposable lab instance minted by `bin/fm-lab-home.sh`.
A normal primary checkout or worker worktree remains unaffected.
The refusal library's header owns the gate detection, lab-home exception, test-harness bypass, and relationship to no-mistakes' HEAD-continuity guard; the lab helper's header owns its usage.

## Two task shapes

ship tasks change projects and ship by project mode (`no-mistakes`, `direct-PR`, or `local-only`); scout tasks leave standalone investigation reports at `data/<id>/report.md` and never push.
The intake and authority contract in `AGENTS.md` owns when separate scout research is warranted.

## Dispatch profiles

Worker and scout dispatch can stay on the static worker harness resolved by `config/worker-harness`, or it can use local dispatch profiles in `config/worker-dispatch.json`.
[`AGENTS.md` section 4](../AGENTS.md) owns firstmate's dispatch decision boundary, and [`quota-array-dispatch`](../.agents/skills/quota-array-dispatch/SKILL.md) owns its profile-array selection procedure.
The optional typed resolver's rule matching and deterministic profile selection are owned by [configuration.md](configuration.md#typed-dispatch-resolution-env-fm_dispatch_provider-fm_dispatch_model).
The session-start bootstrap step keeps valid dispatch configuration silent unless verbose facts are enabled and surfaces a concise invalid-config line when validation fails.
When the file exists, `fm-spawn.sh` refuses worker and scout launches without an explicit harness, so `config/worker-harness` is only automatic when no dispatch profile file is active.
[`configuration.md`](configuration.md#worker-dispatch-profiles-configworker-dispatchjson) owns model and effort defaults and backend-specific refusal or omission behavior.

## Delivery modes are explicit per task

`no-mistakes` tasks run the full validation pipeline, `direct-PR` tasks open PRs without that pipeline, and `local-only` tasks stay local until firstmate performs an approved fast-forward merge.
Each task's mode and `yolo` merge posture are firstmate's decision at intake.
The mode is passed explicitly to `bin/fm-brief.sh`, and both values are passed explicitly to `bin/fm-spawn.sh` and `bin/fm-promote.sh`; each command refuses to guess the values it consumes.
A ship brief records its mode as a fixed machine-readable line and the spawn refuses to launch on a different one, so the worker's instructions and the recorded task delivery cannot diverge.
`bin/fm-dod-lib.sh` is the one owner of that mode's definition of done, rendered into a generated ship brief, the ship instructions a promoted scout receives, and that scout's own `brief.md` so a later relaunch reads the same contract, so a promoted worker cannot be handed a weaker contract than a briefed one.
It also owns the named-head reachability gate that refuses a ship `done:` while that head exists only in the worker's disposable copy, testing the named head rather than whether some branch moved.
Its header owns local-only readiness pinning, and the [`fm-merge-local.sh` header](../bin/fm-merge-local.sh) owns landing checks and recovery.
`bin/fm-worker-state.sh` and `bin/fm-pr-check.sh` call that same gate before treating a ship `done:` as ready.
It is also the one owner of the no-mistakes `--intent` contract those workers follow.
`data/projects.json` records each project's standing posture and optional `+yolo` merge flag as the user's default and as context for that decision, including the conditional `no-mistakes-prod-only` policy.
A ship spawn that drops below the registered rigor prints a deviation notice and continues.
The registry's optional `forge=` token is different in kind: it is the user's confirmed project fact rather than a standing default, orthogonal to both the mode and `+yolo`, and it changes what a publishing mode publishes rather than firstmate's latitude over it ([gerrit-forge-integration.md](gerrit-forge-integration.md) is the design).
On a `forge=gerrit` project both `no-mistakes` and `direct-PR` end with the worker publishing one squashed change through `gerrit-axi` and reporting `done: PR <change url> published for review`, which `bin/fm-pr-check.sh` registers like any PR URL, `no-mistakes` first running the pipeline with its push, PR, and CI steps skipped, recovering the pipeline's fix commits, and listing each finding and its fix in a `note:` line so firstmate can relay what the squash's description hides; `local-only` refuses a forge because it publishes nothing, and `yolo` is refused because a Code-Review+2 is a positive attributed claim that a named human approved.
Firstmate passes the binding unchanged to `bin/fm-brief.sh --forge` and never infers one from a remote, host, or protocol; a ship spawn reads it from the registry through `bin/fm-project-mode.sh --forge` and refuses a brief that disagrees with it, and a promotion reads it the same way for the binding alone.
`bin/fm-forge-detect.sh` only proposes a binding at project-add intake; nothing re-derives one from a clone at use time.
`bin/fm-project-mode.sh` remains the one registry parser for the mechanical consumers that have no task in hand: project sync's `local-only` skip and instance seeding's refusal and no-mistakes initialization.
The registry's optional `branch=<prefix>` annotation overrides a project's worker-branch prefix (default `fm/`) the same way: firstmate resolves it via `bin/fm-project-mode.sh --branch-prefix` at intake and passes it explicitly to `bin/fm-brief.sh --branch-prefix`, which never reads the registry itself; each script's own header owns its side of that contract.
A task's base branch is a per-task choice with no registry entry: `bin/fm-brief.sh --base-branch` records it in the brief, a fresh spawn passed the same `--base-branch` resets the task's copy to `origin/<base>` and records `base_branch=` in task meta, and the worker's pull request targets that branch; review, cleanup, and promotion read the recorded value instead of the default branch.
When a selected delivery path calls for a diff, `bin/fm-review-diff.sh` refreshes the authoritative base and, when task meta records a GitHub pull-request `pr=`, always fetches and compares against `refs/pull/<n>/head` by default (recorded `pr_head=` is only an offline fallback) before falling back to the local branch with a warning.
A GitLab merge request and a Gerrit change expose no such ref, so a task recording one of those diffs the local branch under that same warning, which is its current content.
Where a no-mistakes pipeline stores evidence in the repo, it publishes that PR-viewable validation evidence to an orphan evidence branch that shares no history with code branches, so it never enters the worker branch or the default branch.
This repo uses that setting, and its own `.no-mistakes/` directory remains local state that stays gitignored and is rejected by CI if tracked; [`configuration.md`](configuration.md) owns the setting.
PR-based task merges go through `bin/fm-pr-merge.sh`, which records `pr=` and any available `pr_head=` through `bin/fm-pr-check.sh` before calling the forge CLI.
The helper requires a full canonical URL and rejects malformed URLs or repo override flags before recording merge state.
A `https://<host>/<owner>/<repo>/pull/<n>` URL on an [accepted GitHub host](configuration.md#github-enterprise-hosts-configgithub-hosts) requires `gh` and `jq`, and is merged only after live reads confirm the pull request is open, not a draft, mergeable, conflict-free, every unwaived check is green at the current head, every unwaived check the base branch requires has reported at that head, and the forge's comparison confirms that head contains the current tip of the base branch, which no check waiver lifts, then `gh pr merge` binds that verified head with `--match-head-commit`.
[`bin/fm-pr-merge.sh`](../bin/fm-pr-merge.sh)'s header owns reviewed-head pinning and explicit consent for updating a behind GitHub source branch.
A required check that never reported is absent from the checks list rather than red; [`bin/fm-pr-merge.sh`](../bin/fm-pr-merge.sh)'s header owns required-context sources, producer identity, partial-read refusals, and attended check waivers.
A check run is green when its current run is green, because GitHub leaves a cancelled run in the rollup beside the passing re-run it triggered when the base branch advanced; `bin/fm-pr-merge.sh`'s `github_checks_not_green` owns the rule, which uses `startedAt` to clear only an older completed check run that a passing run with the same name provably replaced, while unfinished check runs and non-green status contexts stay red.
`--auto`, `--admin`, and branch-deletion flags are refused unless `--attended-override` is passed for an explicit user instruction; that override never skips the live green check or a user hold.
A `https://<host>/<path>/-/merge_requests/<n>` URL (see [docs/gitlab-merge-watch.md](gitlab-merge-watch.md)) invokes `glab mr merge <n> -R https://<host>/<path>`, so the instance comes from the URL, and adds no merge-method flag because the project's own merge method applies.
That path merges only after one live read of the merge request confirms it is open, mergeable, conflict-free, with blocking discussions resolved and a successful pipeline at the current head, and it binds the merge to that verified head; recorded metadata is never the authority for those conditions because a rebase leaves it stale.
A `https://<host>/c/<project>/+/<n>` Gerrit change URL (see [docs/gerrit-change-watch.md](gerrit-change-watch.md)) is recorded, watched, and read back like any other, but never merged: firstmate never submits a Gerrit change, so `bin/fm-pr-merge.sh` refuses such a URL non-zero before any metadata read, forge read, or recorded state.
Submitting a change means first recording a Code-Review+2, a positive attributed claim that a named human approved it; the server permitting self-approval is what makes that a policy boundary rather than a capability limit, so the refusal is stated in the code rather than left as an absent provider branch.
A `https://<host>/<owner>/<repo>/pulls/<n>` URL (see [docs/forgejo-tea-integration.md](forgejo-tea-integration.md)) addresses the repository through a `tea login` resolved fresh from the host on every run, because `tea` takes a repository slug rather than a URL; the merge itself calls Forgejo/Gitea's REST API directly (`tea api ... pulls/<n>/merge` with `head_commit_id`) rather than `tea pulls merge`, which exposes no head-binding flag, and that call's own exit status is never trusted because it reports an HTTP-level failure as success, so a follow-up read of `merged` is the only accepted evidence of a landed merge.
That path merges only after one live read confirms the pull request is open, not a draft, mergeable, and has a successful combined commit status across every status page at the current head; an absent status is read as failing, not as nothing to check.
After either forge command returns, the script confirms the PR or MR actually landed, and only a confirmed landing records a landed outcome; a queued or unconfirmed request records none and leaves its poll armed.
On GitLab an auto-merge-queued or unconfirmed request is reported without failing the run.
On GitHub an outcome that is neither merged nor queued is refused loudly and non-zero, naming the observed state, and in attended posture a base branch that requires the merge queue is refused with the concrete `--attended-override -- --auto --<method>` retry flags its configured method requires rather than having a merge method chosen on the caller's behalf.
When the forge already accepted exactly those flags and the pull request still has not entered the queue, that refusal points at the queue state to re-check instead of echoing back the flags the caller just ran.
An auto-merge request is held to the same standard: `--auto` that leaves the pull request neither merged nor queued is refused rather than reported as success.
Every GitHub refusal states what it could not observe as plainly as what it did, so an unreadable branch-rule response, an unrecognised queue method, and a merge queue no available read can see are each named rather than left to look like a base branch with no queue at all.
A confirmed merge leaves a durable role-routed outcome instead of living only in the merging agent's memory, and [`bin/fm-merge-outcome-lib.sh`](../bin/fm-merge-outcome-lib.sh)'s header owns its destination, shape, identity, normal-case deduplication, and at-least-once recovery.
The same emitter handles a merge firstmate performed and one its poll detected, while the watcher immediately delivers the emitter's local actionable poll row.
After the forge accepts firstmate's merge request, the merge path persists the attended authority bound to the task's canonical PR identity.
A later merged poll consumes only that matching persisted value; with no match it records the landing as external.
[`bin/fm-merge-authority-lib.sh`](../bin/fm-merge-authority-lib.sh)'s header owns resolution, private atomic persistence, identity-checked consumption, and retirement, while only the merge path gates on the answer.
Teardown is fail-closed for ship worktrees: dirty worktrees refuse, and committed work must be landed before the worktree is returned.
A pool worktree is only returned after teardown passes the slot-ownership proof: a contradictory task record or a supported live endpoint refuses without touching either task, and no discard authority relaxes that.
A slot's own owner claim, written by the spawn that takes it under the allocation lock and owned by [`bin/fm-wake-lib.sh`](../bin/fm-wake-lib.sh), covers a slot reassigned to another task, including one that left no record the scan could reach: a claim naming a different task releases nothing, even alongside that task's contradictory record - teardown warns, names the claimant, and finishes only the task's own cleanup - because Treehouse's own live process lease cannot answer ownership once the worker's exit releases it.
A copy any live task record names stays that task's while its agent is stopped and Treehouse sees nothing running there.
Before asking Treehouse for a slot, spawn leases every pool slot a local record names, and a spawn that commits leases its own, so a later get skips them until teardown returns them.
After the get, spawn refuses any copy another task's record still names, and a relaunch refuses a copy two task records name, naming both tasks.
Allocation and return serialize on one project lock per machine-local Firstmate tree: every instance reachable through local parent links shares that lock, and an instance seeded from another machine anchors its own, because a lock taken on this filesystem is neither held nor observable across that boundary.
Fresh spawns started together wait their turn on that lock and on the instance's task-set lock, each for up to `FM_SPAWN_LOCK_WAIT_SECONDS` (default 300), and refuse only after that wait, so a batch of parallel spawns launches every task instead of leaving the supervisor to retry the refused ones.
Before the worktree is returned, teardown concludes the task's own no-mistakes run when it is parked at a gate, including a run whose head the task copy cannot resolve - the shared runs-ledger continuation proof is the only recognition for that case, so cleanup never orphans a parked run the pipeline advanced past the submitted head.

## Project memory belongs to projects

Project-memory ownership and the worker corrections-only boundary are defined in [`AGENTS.md` section 6](../AGENTS.md#6-projects-and-knowledge).
`data/projects.json` stays a thin private registry.
For manual project initialization, [`bin/fm-ensure-agents-md.sh`](../bin/fm-ensure-agents-md.sh) owns the `CLAUDE.md` pointer, self-governance insertion, and case-variant file refusal; its header and help document the explicit mark for equivalent project-owned guidance.

## Operational memory routing

`/stow` sweeps the current session for durable knowledge that only exists in conversation and routes each finding to the most specific instance.
The destination for each kind of knowledge, including project-intrinsic knowledge, is owned by [`AGENTS.md` section 6](../AGENTS.md#6-projects-and-knowledge).
Memory writes use inspect-then-update rather than blind append; the internal [`stow` skill](../.agents/skills/stow/SKILL.md) owns tier markers, decay, cold archival, and offload.
The same pass also persists open-work record state the session is holding - filing a thread that was never recorded and correcting one the session knows went stale - bounded to the open work that session is actually holding.
It is deliberately not a reconciliation of durable records against repository or PR reality: its input is the volatile context, so it can only preserve what the session still knows, and no reconciliation that outlives a session exists today.
Task-scoped notes that only add to a body use `bin/fm-tasks-axi.sh update <id> --note <text>`, which keeps the rest of the body.
A note that replaces the body uses `bin/fm-tasks-axi.sh show <id> --full` followed by `bin/fm-tasks-axi.sh update <id> --body-file <path>`, adding `--archive-body` when the prior body should remain recoverable.
The stow pass never writes a skill, but a separately executed, person-approved migration may move conditional knowledge into a person-owned local skill excluded from the Firstmate clone; changes to Firstmate's tracked skills remain deliberate repository work through the normal PR pipeline.

## Local clones stay fresh

The locked session-start deferred network stage, PR-based teardown, and merged-PR wake handling refresh remote-backed project clones when the clone is safe to move.
Wake-time refreshes can target a single clone by project name.
Clean default-branch clones fast-forward to `origin/<default>`, and a clean detached HEAD that holds no unique commits is re-attached to the default branch before the same fast-forward path runs.
Dirty clones, non-default branches, detached HEADs with unique commits, diverged defaults, and default branches checked out in another worktree are reported as `STUCK:` with their behind count and left untouched.
Fetches blocked by an orphaned `.git/packed-refs.lock` use bounded retries and remove the lock only when the shared staleness proof can prove it abandoned; [configuration.md](configuration.md#toolchain) owns the recovery details and tuning knobs.
Local-only projects, clones without an origin remote, and fetch failures remain benign skips.
The refresh also prunes local branches whose remote is gone and that no worktree still needs.

## Self-updates stay safe

The local checkout updates by fast-forward only.
The update also refreshes registered remote runners without restarting their workers.
The procedure and outcome vocabulary are owned by the [`/updatefirstmate` skill](../.agents/skills/updatefirstmate/SKILL.md); the relevant script headers own the mechanics.

## Restart-proof

For herdr, respawning after a server-restored layout closes and replaces confirmed no-agent or dead task-tab husks instead of requiring manual tab cleanup.
Use `/stow` before an intentional reset when the conversation may hold durable knowledge that has not yet been written to disk; after that, the next firstmate session can reconcile and carry on.

## Development notes

The current watcher reliability work combines always-on bash triage with a durable queue for actionable wakes, generation-bound post-handling acknowledgement, deterministic re-arm recovery after watcher downtime, a race-proof singleton lock, duplicate self-eviction, drain-time liveness assertion, and a self-verifying tracked-child arm wrapper.
