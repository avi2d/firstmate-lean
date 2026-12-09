# 0022: PR worker brief and completion contracts

Status: accepted.

## Decision

PR worker scaffolding and research worker promotion share one renderer so both paths give workers the same delivery and approval rules.
The renderer binds the mode, task branch, and forge to the brief that spawn verifies.
Local-only work also latches the first accepted commit so approving that work cannot land a replacement commit.

Judge a ready report against its named work, not a moving branch.
For a GitHub pull request, use the recorded forge head or merge when it proves the named work is published.
For Gerrit, use a recorded change or compare the worktree's tree to the live patch set.
A squash changes the commit identity, and a push to `refs/for/` leaves no fetchable branch.
Before accepting a newly published Gerrit patch set from a pipeline run, check that the worker copy received the run's fixes.
Otherwise the published tree can match the worker's unfixed copy even when the pipeline passed.
An armed report stays armed if the forge later rebases it or receives another patch set.
Teardown still owns the final check before a worktree is discarded.

A Gerrit task publishes one change because the merge poll watches one change.
A no-mistakes worker reports the pipeline findings and fixes separately because the squash no longer exposes the fix commits.
An external review tool publishes its own snapshot rather than pushing the task branch.
Where the task has a personal backup remote, its ready claim still requires that backup to hold the named head.

Do not hand a draft pull request to merge supervision.
The worker reads the PR back before reporting ready, and PR registration and merging judge draft status through the same rule.

Send validation only the person's intent and subsequent additions.
A heading supplies provenance without becoming part of the text sent to validation.
Skip fenced and indented examples when finding section boundaries so a quoted heading cannot change which text counts as intent.
Retain the examples the person actually wrote.
The text must stand alone, so relay the substance of a referenced decision rather than its address.
Place the worker role before other launch instructions so those instructions cannot grant access to another instance's endpoints.

## Consequence

Keep command substitutions away from the heredocs in the renderer because Bash 3.2 rejects the entire file when it parses that combination.
