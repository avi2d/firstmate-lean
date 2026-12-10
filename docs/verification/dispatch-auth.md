# Dispatch authentication verification

Audience: maintainer verification.

This record supports the dispatch judgment rules in `.agents/skills/quota-array-dispatch/SKILL.md`.
It records only facts that must be re-established when a producer or vendor version changes.
Task chronology, incident transcripts, and credential metadata stay in private reports or PR evidence.

Firstmate resolves a candidate's provider family, credential surface, and applicable quota by reading the evidence below and reasoning in the open.
The [worker helper](../../bin/fm-quota-choose.sh) and [typed resolver](../configuration.md#typed-dispatch-resolution-env-fm_dispatch_provider-fm_dispatch_model) document their deterministic mapping boundaries; the [eligibility procedure](../../.agents/skills/quota-array-dispatch/SKILL.md#1-eligibility) owns the remaining catalog and credential judgments.
Credential paths below are shown with the home directory replaced by `<instance>`.

## Account and scope evidence

The snapshot identifies a provider and account for each reading.
Pi's `codex-native/` profiles use the `codex` account.
Pi's other authenticated lanes keep their own labels.
An account-wide window applies to every model on that account.
A model-specific window applies only to the matching model.
Subquo's unavailable and stale readings supply no current quota number.

## Regression coverage

`tests/fm-quota-choose.test.sh` checks that one exhausted account or model does not block a different one.
`tests/fm-dispatch-resolve.test.sh` checks that typed dispatch uses the same account matching and refuses to invent a ranking.
