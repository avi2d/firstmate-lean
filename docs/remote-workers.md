# Remote workers

A remote worker is an individual ship or scout worker that runs on another host while this home keeps supervising it.
Operators who place projects on an execution home use this reference, and so does anyone checking the remote worker lifecycle.

An execution home is an agentless Firstmate home on an SSH-reachable host.
It holds project clones, worker worktrees, and the Herdr panes the workers run in.
This home keeps the backlog, the task records, the status stream, and every decision for the user.

## Set up an execution home

1. Configure an SSH alias with public-key authentication and strict host-key verification.
   Do not enable agent forwarding.
2. Clone Firstmate on the execution host.
   Use the clone's canonical absolute path as the route's code root.
   `fm-on.sh` invokes `bin/fm-remote-entrypoint.sh` in that clone without relying on the account's SSH `PATH`.
   The entrypoint accepts encoded arguments for tracked Firstmate commands, not shell command strings.
   The host needs Herdr, the selected worker tool, and access to the project origins.
3. Seed the route with `bin/fm-remote-home-seed.sh --exec`.
   The seed checks the host for the Herdr session that `--session` names, `fm-remote` when it is left out.
   Run the seed from the home that keeps the route, with `FM_HOME` unset or naming that home.
   When the seed runs from a home's own checkout and `FM_HOME` names a different home's checkout, it refuses before it writes or dials anything.
   [Execution home routes](configuration.md#execution-home-routes) describes the record and its markers.
4. Give a platform pinned project a `hosts` pin in `data/projects.json`.
   `fm-project-mode.sh --placement <project>` reads the pin, and every other project rides the machine order.
5. If workers on the host will open Lavish boards, make the host's Lavish server reachable from this machine, for example through a forwarded port.
   Record that address with `--lavish-address HOST:PORT` on the seed.
   Without it, a board URL a remote worker hands back names the host's own Lavish address, which this machine may not open.
   [Supervisor Lavish address](configuration.md#supervisor-lavish-address-configlavish-axi-supervisor-address) describes the file and what it changes.

## Update an execution home

[Automatic checkout updates](configuration.md#firstmate-checkout-updates) include each registered route.
To check a route on demand, run `bin/fm-update.sh --remote <route-id>` from the supervisor's home.
The route's code root must point its `origin` at the published Firstmate repository it follows.
The command fast-forwards that root from its origin, then fast-forwards the seeded execution home from the root.
Even when the checkout is current, the update sets the execution home's `data/`, `state/`, `config/`, and `projects/` directories to mode `0700`.
It does not change permissions on their contents.
It leaves the supervisor's checkout, project clones, task worktrees, and local settings alone.

A dirty checkout, a checkout off its default branch, or a history that cannot fast-forward stops the update at that checkout.
The seed marker alone does not count as local work.
If the code root advances but the execution home refuses, keep its work and rerun the same command when the home is ready.
An exit of 124 or 255 means completion is unknown, so rerun the same command to reconcile.

The restricted agents key below cannot update code.
To run the remote update, the registered route must use an SSH alias with write access to both checkouts.

## Restrict the agents route's SSH key

On the execution host, use a dedicated unprivileged account and a separate key for the supervisor.
Keep the code checkout, wrapper, and their parent directories owned by root and unwritable by the worker account.
Keep the execution home separate from the code checkout.

Install the wrapper as root from the protected checkout:

```sh
install -d -o root -g root -m 0755 /usr/local/libexec
install -o root -g root -m 0755 /opt/firstmate-agents/bin/fm-agents-ssh.sh /usr/local/libexec/fm-agents-ssh
git config --system --add safe.directory /opt/firstmate-agents
```

The wrapper needs `/bin/bash` and `/usr/bin/python3`.
Use a shell for the account that does not read worker-writable startup files during a forced command.
Do not let SSH clients supply environment variables that affect shell startup or program loading.

If the server uses `/etc/ssh/authorized_keys/agent` for this account, add this line to that root-owned file:

```text
restrict,command="/usr/local/libexec/fm-agents-ssh /opt/firstmate-agents /home/agent/firstmate-exec" ssh-ed25519 <supervisor-public-key>
```

Use the same canonical code root and execution home in the supervisor's route.
The execution home's parent must exist, but provisioning can create the home itself.
The wrapper accepts doctor, provisioning, worker control, status polling, and task report reads.
It rejects interactive SSH, other Firstmate commands, and arguments outside the route's allowlist.
This restricts the SSH key, not the worker's access to files or credentials within its own account.

## Share an execution account

Each code root has its own remote job queue, worker lock, and log.
Linux runs a detached supervisor per root, and macOS loads a separate Aqua LaunchAgent per root.
A different route that uses the same code root uses the same runner.

Run `bin/fm-on.sh <route> fm-remote-doctor.sh --fix` to check the runner and install the root's `~/.local/bin/fm-remote-entrypoint-<key>.sh` link.
Add `--session NAME` when the route's Herdr session is not `fm-remote`.
The key is the SHA-256 digest of the canonical code root.
Doctor does not replace an existing entrypoint link or modify the shared `~/.local/bin/fm-remote-entrypoint.sh` link that older callers use.

If the shared runner belongs to the same root, Firstmate retires it once the new runner is ready and the shared queue is idle.
Later calls retry retirement if the queue was busy.
Firstmate leaves a shared runner owned by a different root alone.

## Lifecycle

| Step | Command | What happens on the host |
| --- | --- | --- |
| Launch | `fm-spawn.sh` for a placed project | The host admits the task, creates its worktree, and opens one pane in the execution home's Herdr session |
| Status | Automatic | One feed per execution home mirrors every task's status lines into this home's `state/<task>.status`, and copies the reports and review-question files those lines name into this home's `data/<task>/` |
| Inputs and brief | `fm-spawn.sh` before launch and relaunch, or `fm-remote-sync.sh <task>` | This home's `data/<task>/inputs/` and the brief's intent and spec are copied to the host's `data/<task>/`, as [Inputs and brief updates](#inputs-and-brief-updates) describes |
| Steer | `fm-send.sh <task> ...`, with `--resolve-key` when it answers a decision | The steer lands in the task's durable inbox on the host and rings the pane. An answered key closes in the host's status stream as well as this home's |
| Lifecycle | `fm-control.sh <task> interrupt\|exit\|relaunch` | The host acts on its own pane and reports the endpoint back |
| Current state | `fm-crew-state.sh <task>` | The host classifies its own pane |
| PR ready | The worker's `done:` line | The host runs the done gate against its own worktree |
| Cleanup | `fm-teardown.sh <task>` | The host runs the landed-work test, returns the worktree slot, and closes only that pane |
| Post-merge sync | `fm-fleet-sync.sh --remote <route> <project>` | The host fast-forwards its own clone of the project |

When a remote worker pauses and names its GitHub Actions run, Firstmate checks that run against the project origin on the execution home.
For example, a worker can report `paused: CI run 123456 | owner=GitHub CI | recheck=2030-01-01`.
Firstmate puts the result in the worker's inbox when the run finishes.
If the doorbell is deferred or fails, the watcher retries it and names the task in a wake if the retries run out.
Update both homes to use this notification.

A project with `host=<route>` starts on that execution home, even when a local clone exists.
When the host has no clone of the project yet, `fm-spawn.sh` has the host clone it from this home's clone origin and register it before anything is published, so a project newly annotated with `host=<route>` needs no seed or manual clone first.
The launch is refused, with nothing published, when the host cannot do that, such as a local clone with no `origin` remote.
A project with `host=<first>,<second>,local` tries `first`, then `second`, then the local machine.
`fm-spawn.sh` records the entry that takes the task.
When an entry defers the launch or the transport to it fails, `fm-spawn.sh` passes the task to the next entry.
A refusal that publishes a task record stops the spawn with that refusal.
Omit a route from the list to keep the project off that route.
Pass `--local` to `fm-spawn.sh` to start a fresh worker on the local machine instead.
A project without `host=` starts locally.

A home can declare its route order once in `config/host-order` and mark the user's own machines there.
`fm-spawn.sh` then refuses a project whose `host=` list differs from that order.
A project tagged `+own` must list the order without its rented routes.
[Machine order](configuration.md#machine-order) owns the file format, the `+own` tag, and the refusals.

The execution host rebuilds the scaffold with its own home, code root, and project clone.
It carries over the captain's intent and Firstmate spec as written, so paths in either section must already refer to the execution host.

A host at capacity answers a launch with exit 75.
The host can read only its own files.
Put files the worker needs in `data/<task>/inputs/` and name them in the brief by their path under `data/<task>/`.

## Inputs and brief updates

`fm-spawn.sh` copies `data/<task>/inputs/` to the same directory on the host before it launches, and again before a relaunch.
It also rewrites each path under this home's `data/<task>/` in the brief to the host's `data/<task>/`.
The copy travels as one archive of at most 1 MiB, holding only regular files and directories.
A larger or unsafe archive refuses the launch before anything is published, so place a large file on the host and name its host path in the brief.

When the brief's intent or spec names a path under this machine's home that is not under `data/<task>/`, the host cannot read it.
`fm-spawn.sh` and `fm-remote-sync.sh` warn and name the path.
Copy the file into `data/<task>/inputs/` and name it from there.

After you edit `data/<task>/brief.md` or its inputs, run `bin/fm-remote-sync.sh <task>` to copy them to the host.
The host brief's intent and spec become this home's text, and the delivery mode cannot change.
A running worker rereads its brief only when steered, so follow the sync with `fm-send.sh <task> ...`.
The item then stays queued and is dispatched again at the next queue review.
A route error does not start a local worker.
An ordered list falls through to its next entry instead.
Only a trailing `local` entry starts a local worker.

## Cleanup

`fm-teardown.sh <task>` on a remote worker first asks the execution home to clean up its side.
That host-side teardown applies the ordinary landed-work test, so unlanded work is refused there exactly as it is for a local worker.
Only after the host confirms does this home archive the status stream, clear its task records, and retire the task's feed cursor.
Teardown moves a task with a confirmed launch to Done with its PR link or scout report, unless it is still held for a decision.
If the launch was never confirmed and its target is still `pending`, teardown returns the item to Queued instead.
A scout with a confirmed launch must have sent its report through the status feed and passed this home's waiting-on-you gate, `fm-captain-hold.sh verify`, before the host is asked to clean up.
The execution home holds no backlog or decision inventory, so it skips that gate and relies on this home's verdict.

An SSH exit 255 or a budget timeout means the host's completion is unknown.
Every local record then stays as it was, and running the same teardown again reconciles it.
A host whose record is already gone answers `teardown=absent`, so the rerun finishes the local side.
A host refusal is relayed with its reason, and nothing local changes.

### After a host reboot

A reboot takes the execution home's Herdr session with it while the task records survive.
Each poll asks the host whether that session still exists.
When it is gone, the watcher wakes once naming the host, the session, and the live tasks that still record a remote target in it.
Relaunch each one into its recorded worktree with an explicit note.

```sh
bin/fm-control.sh <id> relaunch --note reboot-recovery
```

The relaunch owner keeps uncommitted work in place.
Finished or closed work never joins the list, so close it through ordinary teardown instead.
An unreadable session probe stays silent, exactly as every other unknown does.

## Exit codes across the transport

If the remote launch command exits nonzero, `fm-spawn.sh` prints its stderr, exit code, and a report path on the calling machine.
Each failed attempt has its own private `data/<id>/remote-launch.XXXXXX/` directory with the original `stderr` and `exit-code` files.
The exit code belongs to the launch command or its transport, not necessarily the worker process.

| Exit | Meaning | What to do |
| --- | --- | --- |
| 0 | The host finished the command | Nothing |
| 75 | The host deferred the launch because it is at capacity, and nothing was published on either side | Leave the item queued |
| 76 with `launch=rolled-back` | The host confirmed that the worker did not start and removed the failed attempt's files | Retry with the original brief, which this home keeps with the queued item |
| 124 | The local budget expired, so the host's completion is unknown | Rerun the same command to reconcile |
| 255 | The transport was unavailable, so the host's completion is unknown | Rerun the same command to reconcile, never a different one |

## Verification

CI runs the local-transport end-to-end test, [`tests/fm-remote-worker-local-e2e.test.sh`](../tests/fm-remote-worker-local-e2e.test.sh), which drives the whole lifecycle through the real entrypoint without a second host.
Cleanup and post-merge sync have their own test, [`tests/fm-remote-worker-teardown.test.sh`](../tests/fm-remote-worker-teardown.test.sh).

A real-host proof runs its panes in a named `fm-lab-` Herdr session that only the host's own `bin/fm-herdr-lab.sh` creates and removes, so the execution home's fleet session is never touched.
