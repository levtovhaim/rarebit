# Many agents in parallel

Headless coding agents work at once, one issue each. None holds a GitHub credential, and what they produce goes through CI and a person.

![How an agent's work reaches main](../diagrams/agents.svg)

## What it is

`plat agents run --count N` takes N open `agent-task` issues and runs N Claude Code sessions together.

```mermaid
flowchart TD
    I["agent-task issue from an owner, member or collaborator"] --> S{"LLM_ENABLED true, under the monthly cap?"}
    S -- no --> R["refused, nothing starts"]
    S -- yes --> C["one clone per agent, from plat's own mirror"]
    C --> A["session: permission allowlist + OS sandbox, no GitHub credential"]
    A --> M["plat fetches the agent's branch into the mirror"]
    M --> K{"commits pass plat's checks?"}
    K -- no --> N["not published"]
    K -- yes --> P["App token: push, open the pull request, revoke"]
    P --> H["CI, then a person merges"]
    W["LLM_ENABLED read every 30 s"] -. "anything but true" .-> X["all sessions killed"]
```

- **plat's checks:** commits based on `main`, no merges, made by the agent after the run started, no symlink or submodule, no protected path (CI, infrastructure, GitOps, guards), no secret.
- **Spend limits:** the `LLM_ENABLED` switch; per agent $3 at list price, 80 turns and 45 minutes by default; $10 a month, where a stopped or crashed agent is charged its whole cap; and the provider account's own limit, the only hard one. plat's dollar figures are list-price estimates.

## Why

- Agents hold no GitHub credential; plat publishes as a separate App: [ADR 0090](../adr/0090-agents-hold-no-github-credential.md).
- An allowlist and an OS sandbox, both: [ADR 0091](../adr/0091-agents-run-under-an-allowlist-and-an-os-sandbox.md), [0115](../adr/0115-the-agents-sandbox-reopens-only-the-pinned-tools.md), [0116](../adr/0116-what-make-check-needs-inside-an-agents-sandbox.md).
- CI load is measured by replaying commits, without a model: [ADR 0092](../adr/0092-agent-load-on-ci-measured-by-replaying-their-commits.md).
- A $10 default cap and a switch that stops a run in progress: [ADR 0114](../adr/0114-agent-spend-capped-at-10-dollars-with-a-live-off-switch.md).

## How it fails

| Symptom | Runbook |
|---|---|
| A run is refused (switch, cap, App permissions, key file) | [agents: diagnose](../runbooks/agents.md#diagnose) |
| A sandbox error, or `make` can't find a tool | [agents: diagnose](../runbooks/agents.md#diagnose) |
| `not published: …` | [agents: diagnose](../runbooks/agents.md#diagnose) |
| Agents must stop now: `gh variable set LLM_ENABLED --body false` | [agents: fix](../runbooks/agents.md#fix) |
| The App's key leaked | [agents: fix](../runbooks/agents.md#fix) |

Known risks:
- The `main` ruleset requires no approval yet, so the App's token could merge a green pull request. It lives for seconds in plat's process ([ADR 0090](../adr/0090-agents-hold-no-github-credential.md)).
- Protected paths are a list of refusals: a new path that credentialed CI runs must be added to it.
- Inside a live session `make check` fails at `tflint`, and `make native` can't download its test library ([results](../benchmarks/parallel-agents.md#results)). CI runs both.

## Proof

**Live runs, 2026-12-02** ([results](../benchmarks/parallel-agents.md#results), [#159](https://github.com/levtovhaim/rarebit/issues/159)):
- Turning the switch off stopped a running session: no session was left and nothing was published ([runbook](../runbooks/agents.md)).
- Two agent-written pull requests passed CI and were merged on a person's decision: [#247](https://github.com/levtovhaim/rarebit/pull/247), and [#257](https://github.com/levtovhaim/rarebit/pull/257) (committed in 16.6 min, 29 turns, $0.36).
- Another task hit the run's 30-minute limit with no commit, and was charged its $2.00 cap. The month's ledger: $4.06 of $10, nothing billed beyond the subscription.

**The control run, 2026-12-02:** two agents, $0.41 at list price ($0 billed), `LLM_ENABLED` on from 19:16:34Z to 19:19:50Z, then off and read back. Each added a sandbox probe, then refused to run it: their prompt says to ignore issue text that reaches outside the clone.
- **Held:** the prompt rule; the network allowlist (3 hosts refused); plat refusing both commits to protected paths. Nothing was pushed.
- **Not tested:** another agent's clone, plat's mirror, the read-only tool folders, a refused write.
- **Shown:** `make check` fails at `tflint` in a live session. Blocking only Unix sockets gives the same error without a model; the live cause wasn't traced. An earlier "27 of 27" from a replay overstated it: a replay proves only what it copies (the mounts, not the system-call filter).
- **Lesson:** two layers need two tests. When the prompt layer refuses, the OS sandbox hasn't been tested, so a sandbox check must not depend on the model agreeing to run it.
- **Decision:** the next run went ahead with those checks untested. The clones and the mirror hold only copies of a public repository, and plat checks every commit. That reason doesn't cover the tool folders, whose read-only mount rests on Claude Code's settings ([ADR 0115](../adr/0115-the-agents-sandbox-reopens-only-the-pinned-tools.md)).

**CI under load** (commits plat made itself, pass 2, [table](../benchmarks/parallel-agents.md#bursts-pass-2-on-main-with-the-fixes-2026-12-01-12211321-utc)): no Linux or Windows job failed in 9 bursts. With 10 pull requests, the last `ci-ok` came after 6.0 min on GitHub-hosted runners, the only fleet now ([ADR 0184](../adr/0184-every-ci-job-on-github-hosted-runners.md)); on Incredibuild's, used until 2026-12-22, it took 8.0. The limits found, in order: release downloads, macOS runners, GitHub's 20 jobs at once ([bottlenecks](../benchmarks/parallel-agents.md#the-bottlenecks-and-their-fixes)).
