# 0190. The docs describe the server the game runs on, and keep AWS as a legacy page

- **Status:** accepted; supersedes ADR 0143 in part (what the README says about when the game is up)
- **Date:** 2026-12-23
- **Deciders:** platform owner

## Context

- **The game moved on 2026-12-23** from EKS, brought up for a session at a time, to one rented server that's always on (ADRs 0187, 0188). The README, the architecture page, the tour and the diagrams still showed EKS as the runtime.
- **The AWS side is off, not gone** (ADR 0186): its Terraform, `env.sh`, the teardown and `deploy/envs/prod` are still tested in CI, its runbooks are kept, and a person can start it whenever they want.
- **So there are two truths to tell apart:** what runs now, and what can be started. A reader who mixes them up looks for a cluster that isn't there.
- **CI's second runner fleet set an example:** a page in `docs/legacy/` with its diagrams, how it worked and how to bring it back (ADR 0184).

## Decision

- **What runs now is what the README, the architecture page, the tour and `docs/diagrams/` describe.** The five diagrams keep their structure and names, so links and the export script don't change.
- **How it ran on AWS is one page, `docs/legacy/aws-eks.md`,** with that time's diagrams as they were, in `docs/legacy/diagrams/aws-eks/`. The README shows the new runtime picture and the old one, and says why it moved.
- **Live things stay where they are:** the runbooks (`eks.md`, `aws-on-demand.md` and the rest), `infra/`, `platform/env.sh`, `deploy/envs/prod`. They aren't history: they're what someone uses to start AWS again. Accepted ADRs aren't edited.
- **AWS's measurements stay, marked as AWS's.** A number without its place would be read as the server's.
- **In the docs, `prod` still names the environment on AWS,** as in the code. The server's environment is `ovh`, or "the server".

## Alternatives considered

| Option | Why not |
|---|---|
| Delete the AWS docs; git has them | Nobody finds a page that isn't there, and the code they explain is still used |
| Move the EKS runbooks to `docs/legacy/` too | Alerts, scripts and ADRs link them, and they're needed the day AWS is started |
| Describe both as equal options | A newcomer would have to work out which one is running |
| Rename `prod` to `aws`, and `ovh` to `prod` | It touches Terraform state, IAM policies, tags, Argo CD and every script, for a name |

## Consequences

- **Good:** the first page a reader opens is true, and the AWS work stays readable, runnable and one link away.
- **Bad / risks:** `prod` isn't the environment players use, which a newcomer has to be told once: the architecture page does. The legacy diagrams won't follow later changes to the AWS side.
- **Follow-ups:** none.

## How we'll know it was right

A reader can say where the game runs after the README's first screen. Revisit if AWS runs again for longer than a session.
