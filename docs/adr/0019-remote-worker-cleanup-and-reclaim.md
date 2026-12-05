# 0019: Remote worker cleanup and backlog reclaim

Date: 2026-11-09.
Status: accepted.

## Context

A remote worker's worktree, pane, and treehouse slot live on the execution home, while its task record, status stream, and backlog item live in this home.
Only the host can run the landed-work test against the worktree, and only this home can close the backlog item.
The transport answers 255 or times out without saying whether the host finished, so any cleanup that removes local records first can strand a live pane with nothing left naming it.

## Decision

Cleanup runs the ordinary host-side teardown inside the execution home first, through one control verb.
This home changes nothing until that verb confirms.
A host record that is already gone answers absent, so a rerun after a lost reply converges instead of refusing.
After confirmation this home archives the status stream, removes the task records, retires the task's feed cursor, and closes the backlog item through the same atomic transition a local teardown uses.

The post-merge refresh of the execution home's clone is a single-project fleet sync run on the host, reported under the route.

## Consequences

Unlanded work on the host refuses cleanup there, with the host's reason relayed, and every local record stays.
An unanswered transport during cleanup never removes or duplicates anything, and the same command reconciles it later.
A scout's report has to reach this home through the status feed before its cleanup can close the item with that report.
An unanswered post-merge sync is a skip, because the host's own next sync catches the clone up.
