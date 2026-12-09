# 0023: Supervision lease contract and its time limit

Status: accepted.

## Context

The text below is the lease contract that stood as the header of bin/fm-lease-lib.sh, moved here whole.

```text
fm-lease-lib.sh - the per-task supervision lease contract (one owner).

WHY. A supervision branch (docs/pi-supervision-branch.md) is a second LLM
actor beside MAIN (the user's chat) in one firstmate instance: a persistent
conversation inside the same pi process. Most records have exactly one natural owner, but the
overlap set - steering or stopping a worker, post-landing cleanup, backlog
status for a task, stuck-worker recovery - could otherwise be mutated by both
actors at once. The lease is the
merge-conflict analog: a small per-task file saying which actor is changing
that task right now, and the mutating entrypoints refuse the other actor
while it exists.

CONTRACT.
  - Lease file: $STATE/.lease-<task>, one line "<actor>\t<pid>\t<epoch>".
    Written atomically (temp + ln for claim, temp + mv for a same-actor
    refresh), with inspection and mutation serialized by the home-local
    lease-command lock; leases never coordinate across firstmate instances.
  - Actors: exactly "main" and "branch". The current actor is
    $FM_SUPERVISION_ACTOR when set, else "main". The branch's shell gets
    FM_SUPERVISION_ACTOR=branch injected deterministically by the process
    hosting it (the Pi branch extension's bash tool), not by agent memory. Any other
    value is refused loudly - an unknown actor is a wiring bug, not a third
    role.
  - Staleness: the recorded pid is the long-lived supervising process (the
    session-lock holder, or FM_LEASE_HOLDER_PID - see bin/fm-lease.sh), so a
    dead recorded pid means the supervising session died; the lease is
    cleared at the next claim, guard, or sweep. Liveness is the pure record
    test, identical in every calling context: the recorded pid is alive and
    IS the current state/.lock holder. So a lease left by an exited session
    goes stale for every reader, whichever harness now owns the instance, and an
    unmarked main honors a live branch lease exactly as a Pi main does. A
    same-session re-anchor that moves lock line 1 off a live pid
    (bin/fm-lock.sh) moves the leases recorded against that pid with it
    (fm_lease_rekey_holder), so they stay live. The one residual is a
    recorded pid recycled onto the next session-lock holder itself; the
    host that owns a branch conversation releases that actor's leases when
    it activates a new one (the Pi branch extension's
    generation-activation cleanup), which also recovers a lease held by the live
    session but an abandoned branch conversation.

THREAT MODEL (deliberate, person-decided): these guards are
CONFUSED-AGENT-GRADE, the same grade bin/fm-gate-refuse-lib.sh documents
for the gate refusal. They stop non-deliberate misuse - the injected actor
identity, the loud refusals, and the session-bound staleness make every
accidental cross-actor mutation fail loudly. A deliberately forging shell
running as the same uid inside the same pi process can evade any in-process
discriminator (it can rewrite env, spawn fresh shells, and edit state
files), so adversarial-grade separation is explicitly out of scope here and
tracked as separate follow-up design work. The branch's shell prelude makes
the actor variables readonly (see the Pi branch extension), so an
ACCIDENTAL override fails loudly inside the branch's own shell as well.
  - Guard semantics (fm_lease_guard): no lease, a same-actor lease, or a
    provably stale lease passes; a live lease held by the OTHER actor
    refuses with exit FM_LEASE_REFUSE_EXIT. Whenever the guard engages - a
    supervision context (Pi, or an explicit actor) or any lease file for
    the task - it retains the
    lease-command lock until fm_lease_guard_release, so the other actor
    cannot claim between the check and the guarded mutation, including the
    first claim of a task no one has leased. An unmarked caller in any other
    instance with no lease file for the task returns before taking any lock, so a
    instance that never runs a branch is unchanged byte for byte.
MAIN alone may merge, land local work, start new tasks, and answer decisions.
    confused-agent-grade, like the merge residuals fm-pr-merge.sh documents).
  - "backlog" is a reserved claimable resource name used by the branch
    prompt around its own data/backlog.md writes. This is deliberately
    branch-side containment only; main's tasks-axi path has no executable
    backlog lease guard in this scope.
```

A holder that claims a lease and never releases it, because its tool call hit the time cap or its turn was aborted, kept the lease for as long as its supervising session lived: the recorded pid stayed alive and stayed the session-lock holder, so the lease never went stale and the other actor was refused with exit 6 until a new branch conversation activated.

## Decision

A lease is also stale once its recorded epoch is older than FM_LEASE_TTL_SECONDS, default 1800.
Every liveness reader shares the verdict through fm_lease_live, so a claim, a guard, a check, and the sweep all treat an expired lease as stale and clear it.
A holder still working renews the lease by claiming again, which is already an idempotent refresh for the holder.

## Consequences

The staleness test in the contract above gains a third condition, and the contract text stands as written otherwise.
A handling that outlasts the limit without renewing lets the other actor take the task; that matches the confused-agent-grade threat model, which targets accidental misuse and not a holder that stopped.
An epoch that is not a number never expires, so a torn record is still judged by its pid alone.
