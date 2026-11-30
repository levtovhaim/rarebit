# 0060. A retried sync takes the latest commit (`retry.refresh`)

- **Status:** accepted
- **Date:** 2026-11-30
- **Deciders:** platform owner

## Context

- **Every Application retries a failed sync** 10 times, backing off from 10 s to 3 min, about 20 minutes in all (ADR 0051). The add-ons rely on it to converge in any order.
- **By default, each retry syncs the commit the first try had.** Automated sync starts nothing new while an operation runs, its retries included.
- **So a commit that fails at apply time holds back the commit that fixes or reverts it** for all 10 retries:
  - refused by the API server or by a webhook;
  - a kind its project doesn't allow;
  - a CRD that isn't there.
- **Argo CD v3.6 has `syncPolicy.retry.refresh`:** "Refresh indicates if the latest revision should be used on retry instead of the initial one" (its CRD).

## Decision

**Every Application retries with `refresh: true`:**
- the services' and the add-ons' Applications, through their ApplicationSets' templates;
- the root.

A fix pushed while a sync is retrying goes out on the next try. The render test checks the setting on every ApplicationSet and on the root (ADR 0045).

## Alternatives considered

| Option | Why not |
|---|---|
| Keep the default, and a runbook step to end a stuck sync | Puts a manual step on the revert path, where speed matters most |
| Fewer retries, or none | The add-ons converge by retrying (Postgres before its operator's CRD): fewer tries would leave them failed |

## Consequences

- **Good:** a fix to a commit that fails at apply time goes out on the next try, one backoff step away, not after all 10 tries.
- **Bad / risks:** a retry can sync a commit newer than the one that started the operation. Its history shows each try's revision, so reading which commit failed means reading the try, not only the first.
- **Follow-ups:** none.

## How we'll know it was right

- **On kind, 2026-11-30, with a throwaway branch:**
  - a commit set the game's memory request above its limit. The API server refused the Deployment, and the sync began to retry;
  - the revert was pushed. The same operation's second try logged `Retrying operation with latest revisions` and succeeded on the revert, 43 s after the push.
