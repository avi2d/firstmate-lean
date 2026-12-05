# 0001: Daily supervisor session reset

Date: 2026-10-10.
Status: retired. This repository no longer schedules supervisor replacements.

## Context

A quota review found supervisor sessions growing past 400k tokens with no reset path.
The main session runs on Pi.

## Decision

The proposal scheduled a daily supervisor reset at a configurable time.
## Consequences

The main session cannot replace itself by tool call: Pi grants session replacement to user-initiated commands only, and model-invoked tools receive a context without it.
The check stayed silent while an away or quiet record existed.
