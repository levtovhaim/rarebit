# Postmortem: after an up, the game never reaches the ALB

- **Date and duration:** 2026-12-08, 10:39 to 11:02 UTC (23 minutes)
- **Type:** incident
- **Authors:** platform
- **Status:** draft

Blameless: describe what the system and the process allowed, not who made a mistake.

## Summary

After `plat env up`, the web page loaded through the ALB, but the game stayed on "connecting" (מתחברים…) for everyone. The AWS Load Balancer Controller couldn't register the game's pods with the ALB: its admission webhook's CA and its serving certificate came from two different renders of its chart, and the API server refused every call to that webhook. The fix makes Argo CD create that pair once and leave it alone (ADR 0124). The runbook has the repair for a pair that is already split.

## Impact

- **Players:** nobody could start or join a game on prod from the up until the repair. The page loaded, so it looked like a slow connection rather than an outage.
- **A link shared from the lobby** led to the same "connecting" screen.
- **No alert fired:** the game's pods were ready, and nothing watched the ALB's targets.
- **Cost:** prod's hourly rate while it couldn't serve a game.

## Timeline (UTC)

| Time | Event |
|---|---|
| 10:36:18 | Argo CD's first sync of `aws-load-balancer-controller` starts (`plat env up`). |
| 10:36:24 | Its render makes CA 1 and a serving certificate signed by it. |
| 10:36:25 | The Secret `aws-load-balancer-tls` (CA 1, its certificate and key) is applied. The controller's pods start with it at 10:36:28. |
| 10:36:30 | The sync ends; the web UI's target group gets its pods. |
| 10:37:28 | A new render makes CA 2. |
| 10:37:31 | A sync applies both webhook configurations from that render: their `caBundle` is now CA 2. The Secret isn't applied again. |
| 10:39:23 | The first refused update to the game's TargetGroupBinding: `failed calling webhook "mtargetgroupbinding.elbv2.k8s.aws": … x509: certificate signed by unknown authority`. It repeats on every retry. |
| about 10:50 | Reported: prod is up and the game is stuck on "connecting". |
| 10:55 | Diagnosis: the ALB answers `/socket.io` with 503, the game's target group has no targets, the controller's log shows the `x509` error, and the Secret's CA and the webhooks' `caBundle` have different fingerprints (CA 1 and CA 2). |
| 11:02:06 | Repair: the three objects deleted in one command; Argo CD recreates them from one render (the Secret at 11:02:06). |
| 11:02:36 | The controller restarted on the new pair. Read back: the Secret's CA and both webhooks' `caBundle` have the same fingerprint, no `x509` error in the controller's log since, the game's target group has 2 healthy targets, and `/socket.io` answers the WebSocket handshake with 101. |

## Root cause and trigger

- **Root cause: the chart makes certificates at render time, and Argo CD renders more than once.** The AWS Load Balancer Controller's chart makes a CA and a serving certificate with Helm's `genCA` in every render. It puts them in a Secret, and the CA in its two webhook configurations. The pair only works when both halves come from the same render. Argo CD renders again whenever its manifest cache misses (a new commit, a refresh, a retry: ours refresh, ADR 0060). Each render has a new CA, and nothing made Argo CD apply both halves together.
- **Trigger:** a sync 3 seconds after a new render applied the webhook configurations and left the Secret. Why it applied one and not the other isn't established: the Application keeps only its last operation.
- **Why the game and not the web page:** the web UI's TargetGroupBinding was registered in the first two minutes, before the webhooks changed. The game's needed an update after that, and the update goes through the controller's own webhook.
- **Why it hadn't happened before:** the chart and values are the same as on every earlier up. It's a race, and earlier ups won it.

## What went well, what went badly, where we got lucky

- **Well:** each layer said what it saw: the ALB's 503, the empty target group, and an exact error in the controller's log. Comparing the two certificates' fingerprints settled it in minutes.
- **Badly:**
  - nothing checked, at the end of `up`, that a game connects through the ALB;
  - no alert watches the ALB's targets or the controller's errors;
  - the outage was reported by a person, about 10 minutes after it began.
- **Lucky:** it happened on a quiet prod, before a demo or a shared game.

## Action items

| Action | Type (prevent / detect / mitigate) | Owner | Issue |
|---|---|---|---|
| The ALB controller's generated Secret and webhook CAs: in `ignoreDifferences`, kept on every sync (ADR 0124) | prevent | platform | this PR |
| `make deploy` fails for any add-on whose chart renders a webhook CA or a TLS key it doesn't keep | prevent | platform | this PR |
| Runbook: how to recognise the split and repair it | mitigate | platform | this PR |
| `plat env up` ends with a WebSocket handshake to the game through the ALB, and fails without a `101` | detect | platform | to file |
| An alert when a TargetGroupBinding can't be reconciled, or the game's target group has no healthy target | detect | platform | to file |
