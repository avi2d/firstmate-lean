---
name: updatefirstmate
description: Update Firstmate when the user invokes /updatefirstmate or asks to update this checkout or a registered runner.
user-invocable: true
metadata:
  internal: true
---

# Update Firstmate

For a named runner, follow [Update a runner](../../../docs/remote-workers.md#update-a-runner).
Otherwise run `bin/fm-update.sh` from this instance.
It fast-forwards the code from `origin` or from the branch named in `config/self-update-source`.
It does not update project clones or task worktrees.
It skips a dirty checkout, a different branch, or a divergence it cannot safely reconcile.

Read the result.
If the updater prints `reread-firstmate: yes`, read `AGENTS.md` again before continuing.
A re-read does not reload the current session's hooks or extensions.

Report what changed or why the update was skipped.
