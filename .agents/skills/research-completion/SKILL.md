---
name: research-completion
description: Load when a research worker reports a demo or completion, presents a visual artifact for iteration, or is being considered for promotion to implementation.
user-invocable: false
metadata:
  internal: true
---

# Research worker outcome and promotion

On a demo handoff, run `bin/fm-demo-route.sh <task-id>` and share its printed URL, or report the error rather than substituting a tunnel.

A completed research worker must leave a self-contained report before its scratch worktree can be discarded; read and relay its findings, record the report as the Done artifact, and re-evaluate the queue.
A report may recommend implementation but does not authorize it.
Before treating the investigation or any visual review as complete, load `person-hold-lifecycle`; teardown enforces that shared completion gate.
When a research worker's deliverable is a visual artifact the person will iterate on, keep it alive and follow the worker-hosted Lavish board contract in `docs/configuration.md` rather than arming or polling the board from the orchestrator.
A board a sandboxed worker declared with `needs-decision [key=board-handoff]` but never opened is the exception: open and arm it with `bin/fm-lavish-board-handoff.sh <board> --for <task-id>`.
When implementation is separately authorized, promote the existing research worker through `bin/fm-promote.sh` rather than creating a duplicate task.
The promoted worker must inventory scratch state, return to a clean copy of the task's base (its recorded base branch, else the default branch), carry over only intended fix changes, create the PR worker branch, and follow the project's selected delivery path while leaving scratch commits and debug edits behind and turning a reproduced bug into the regression test.
