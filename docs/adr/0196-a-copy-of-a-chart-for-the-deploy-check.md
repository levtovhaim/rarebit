# 0196. The deploy check keeps a copy of a chart whose registry limits by address

- **Status:** accepted
- **Date:** 2026-12-24
- **Deciders:** platform owner

## Context

- **`make deploy` downloads what it checks:** every add-on's chart from its repository, and the Kubernetes schemas from GitHub (ADR 0045). It runs for every change under `deploy/`, so for every promotion too (ADR 0084).
- **GitHub's runners share their addresses** with everyone else's jobs, and public.ecr.aws, where Karpenter's chart is published, limits anonymous downloads by address. On 2026-12-24 it refused two runs with "Data limit exceeded", on changes that had nothing to do with it.
- **Another try doesn't help there:** the same machine gets the same answer. The check already tried three times.
- **A promotion that fails this way waits** until a person runs it again, and the server stays on the old version.
- Karpenter runs only in the environment `prod` on AWS, which is off (ADR 0186), but its files are checked in every run so that it keeps working.

## Decision

**The repository keeps a copy of Karpenter's chart, at the version prod pins, in `deploy/test/charts`. The deploy check uses it only when the registry answers "too many requests".**

- **Not for any other error.** A chart, a version or a repository that doesn't exist fails the check, since a cluster would fail on it.
- **It can't drift unseen.** In every run in which the registry answers, the check compares the two byte for byte. A copy of a version that no add-on pins fails the check.
- **Only the check uses it.** Clusters get the chart from its registry, as before.
- **Fewer downloads:** each chart is downloaded once per run, instead of once for each render.
- **The other downloads are tried again,** the schemas included. Their sites blink rather than count, and another try gets what the first didn't.

## Alternatives considered

| Option | Why not |
|---|---|
| More tries, further apart | The limit counts what everyone behind that address downloaded, so waiting a minute changes nothing |
| Run the failed job again by hand | It works, on another machine, but someone has to see it, and a promotion waits until then |
| Skip an add-on whose chart can't be downloaded | A check that doesn't run looks like one that passed |
| Copies of every chart | The other repositories don't limit by address, and each copy is one more file to replace at an update |
| A mirror in our own container registry | One more thing that pushes with a credential, for one chart in one check |
| GitHub's Actions cache | CI restores nothing from it (ADR 0044): any job can write what a later one would trust |

## Consequences

- **Good:** a busy public registry no longer fails a change or holds a promotion up; the check makes fewer downloads.
- **Bad / risks:**
  - An update of Karpenter's version needs the copy replaced in the same pull request, one command (`deploy/test/charts/README.md`). Renovate's pull request for it is red until then.
  - A run that used the copy hasn't seen the registry. The next one that reaches it compares them.
- **Follow-ups:** none.

## How we'll know it was right

No run of the deploy check fails on "too many requests", and its output says when it used the copy (`note: karpenter …`). If other repositories start refusing, they need a copy too, or the charts a mirror of their own.
