---
name: quota-array-dispatch
description: >-
  Load when a worker-dispatch rule or default resolves to more than one profile candidate.
user-invocable: false
metadata:
  internal: true
---

# quota-array-dispatch

Resolve the candidates in the matched rule or default.
`AGENTS.md` section 4 owns dispatch and escalation.
`harness-adapters` owns verified harnesses, model catalogs, and authentication.

## 1. Eligibility

- Confirm each candidate's harness, model support, reasoning class, and actual provider through its catalog.
- Verify credentials through the candidate's own login surface.
  A missing model or unusable login is a blocker, not permission to switch backends.
- Run `bin/fm-quota-read.sh` once and reuse its decoded subquo snapshot.
  If `shared_quota: true`, skip the quota read and all quota checks.
- Match the provider and exact account.
  A Pi model prefix identifies the login lane, except `codex-native/`, which uses the `codex` account.
  A named Claude account matches its profile name.
  Without an explicit lane, use `default` or the provider-named account.
  Never borrow quota from another account.
- Check every applicable window, including account-wide and exact model or product scopes.
  Zero in any applicable window makes the candidate ineligible.
  Apply declared quota floors and the reset exception documented under [typed dispatch resolution](../../../docs/configuration.md#typed-dispatch-resolution-env-fm_dispatch_provider-fm_dispatch_model).
- Name unavailable, stale, missing, or unmeasurable quota as uncertainty.
  A named Claude account with no current reading is unverified.
  Subquo reports remaining quota and reset timestamps, not projected runway or a score for comparing providers.

## 2. Selection

Keep the strongest reasoning class the task needs.
If no candidate in that class can dispatch on quota, escalate instead of silently choosing a weaker one.
If `preferred_provider` applies and any candidate in that family remains eligible, keep the pool within that family.
Only proven ineligibility of the entire family permits quota-based fallback outside it.

With `array_order: preference`, walk the pool in its declared order.
Pick the first eligible candidate.
Disclose unknown quota on that candidate.
Escalate if its declared floor cannot be verified, rather than skipping it.
With `shared_quota: true`, use declared order without quota checks.

Without either setting, select the sole eligible candidate with measured applicable quota if there is one.
If none or several remain measured, escalate rather than treating unlike allowances as a rank.
Account for every candidate with its catalog and login evidence, quota or the reason it is unavailable, and its eligibility.

## Worker-side quota helper

When a brief fixes candidate order and all candidates use the same provider, capture `subquo read --json` once.
Pass the raw snapshot to `bin/fm-quota-choose.sh` on stdin or with `--snapshot`, and specify `--provider` and each `harness:model` candidate.
The helper returns the first candidate with measurable positive applicable quota.
It does not read quota again or check catalog support, reasoning class, or authentication.
