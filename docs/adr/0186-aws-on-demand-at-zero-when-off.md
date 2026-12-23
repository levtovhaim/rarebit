# 0186. AWS on demand, at $0 when it's off: CI and the repo need no account, and one script empties it

- **Status:** accepted; supersedes in part ADRs 0037 (which `_global` units a destroy may reach), 0062 and 0173 (when the plan job runs), 0075 (when the nightly teardown runs), 0125 (which setting names prod's domain), 0143 and 0161 (what the domain shows while prod is down), and 0073 and 0158 (the backups and the audit trail outlive every prod)
- **Date:** 2026-12-23
- **Deciders:** platform owner

## Context

- **The game moves to one server outside AWS** (k3s with Argo CD), always on, at the same domain. EKS becomes something to turn on for a session, and the account must cost **$0 in between, with nothing billing in the background**, even if coming back takes some work first.
- **"Prod is down" was never $0.** The `_global` units stayed: the domain's hosted zone ($0.50 a month), the images, the backups, the audit trail's log files, the standby page's bucket. Cents, but they bill for as long as nobody looks.
- **CI needed the account.** Every infrastructure pull request took an AWS role for its plan, and the nightly teardown took one every night. With the account closed, both would go red for good, and a red check nobody can fix soon hides the ones that matter.
- **`env.sh` owned the domain's A record.** `down` deleted every A record of the domain but the standby page's, and `up` pointed the domain at its load balancer. Once a server outside AWS answers for the domain, a session on EKS would take the live game off the air.
- **The guards that protect the foundation also protect it from its owner:** Terragrunt skips a destroy in `_global` (ADR 0037), the modules set `prevent_destroy`, and the buckets and repositories refuse to go while they hold something.
- **The Terraform, the runbooks and their tests stay.** Being able to come back is the point of keeping them.

## Decision

**One switch for CI: the repository variable `AWS_ENABLED`.** Only the exact value `true` means on; unset is off.
- While it's off, the plan job and the nightly teardown start, say `AWS is off` as a notice, and end green, before any step that takes a role. `ci-ok` stays green, and `make infra` still validates and tests every module and unit against a mocked AWS.
- **A teardown that someone starts fails instead,** and opens its issue. Prod's own CronJob (ADR 0118) starts one every night it's up, so a start while the switch is off means it was turned off under a running prod. In an empty account nothing starts one.
- `ci/test-aws-off.sh` reads the workflows: every step that needs AWS must come after the switch and depend on it.
- **`env.sh up` refuses to start unless the variable is `true`.** With the switch off the nightly teardown does nothing, so a forgotten prod would bill until someone noticed. `down` never asks: taking prod down must always work. `plat status` says that the teardown is off.

**Prod's domain is a setting of its own,** `prod_domain` in `infra/live/_global/shared.hcl`, empty by default. `prod/gitops`, the teardown role and `env.sh` read it. Empty, prod answers on its load balancer's own address over HTTP, and `env.sh` neither reads nor changes a DNS record. With a domain, it only touches records it wrote itself (aliases to the project's own load balancer), and `up` stops if it finds any other.

**The domain moves at the registrar alone:** the server's A record goes in there, then the domain switches to the registrar's own name servers. Nothing is applied in AWS for it, and the server's address never enters this repository or its Terraform state. For up to 48 hours some resolvers still ask the old zone.

**`platform/aws-empty.sh` empties the account,** run by a person:
- `list` only reads. It looks in every enabled region for what bills, by service and by the project's tag, and ends with a verdict. A check that fails makes the verdict "unknown", never "nothing".
- `empty` destroys `standby-page`, `ecr`, `backups`, `audit` and `dns`, in that order, after showing what goes and one typed confirmation. It refuses while prod is up or a unit is locked.
- **The hosted zone goes only when nobody is sent to it:** the registry and two public resolvers must all name other name servers than AWS's. If one still names AWS, or doesn't answer, `empty` leaves the zone, says so, and ends with an exit code of its own. Running it again later takes the zone alone.
- Every step reads each unit's state from S3, so a run that was cut off goes on from there. After each destroy the state is read again, because Terragrunt ends with success when a guard made it do nothing.

**A deliberate destroy names its unit.** `RAREBIT_DESTROY_UNIT=_global/<unit>`, set for one command, does two things for that unit alone:
- the `exclude` block in `root.hcl` lets its destroy run;
- Terragrunt generates `destroy_override.tf` in the unit's working copy, which sets `prevent_destroy = false`, and `force_destroy` or `force_delete` where the unit holds data. For the zone that includes records Terraform doesn't know, which would otherwise keep it from going.

The modules keep every guard. Those five units can be named. The state bucket's unit can't, whatever the variable says. `infra/test-deliberate-destroy.sh` (in `make infra`) proves offline that each guard refuses without the variable and that only naming the unit lifts it.

**Four units and the state bucket stay,** because they cost nothing: `github-oidc`, `cost-alerts`, `alerting` and `teardown-trigger` (IAM, budgets and standard SSM parameters are free), and the bucket that remembers them (kilobytes, under a cent a month).

## Alternatives considered

| Option | Why not |
|---|---|
| Close the AWS account | $0 for certain, but it ends the budgets, the CI roles and the state too, and a new account starts with new quotas and none of its history. The free plan's account closes by itself anyway; until then the empty one costs nothing |
| Delete the AWS code with the resources | Coming back would mean writing it again. Kept, `make infra` proves on every change that it still validates |
| Remove the guards from the modules in a pull request, apply, destroy, put them back | Two reviewed changes for one command, and between them every other run is unguarded too. A forgotten second one leaves the foundation without its guards |
| Delete by hand in the console, or with `aws` commands | Nothing lists what was missed, and the state goes on describing resources that are gone |
| Point the old zone at the server too, so both sides give the same answer during the move | Two more applies in the account being emptied, Let's Encrypt in the zone's CAA record, and the server's address in Terraform, to spare a day or two of the old answer. The game isn't public yet, so nobody needs that |
| A second command for the zone, days after the first | One more thing to remember, and the zone bills until someone does. One command that finishes what it couldn't before needs no memory |
| `AWS_ENABLED` on by default | The account closes by itself on a date; the day it does, every infrastructure pull request would turn red |
| Skip the two jobs with a job-level `if` | `ci-ok` would have to tell a skip that's fine from one that isn't, and the log wouldn't say why |
| Lower the zone's 48-hour name server TTL before the move | It shortens the wait after the switch, but adds a change and its own 48-hour wait first |

## Consequences

- **Good:**
  - the account costs $0 with a script that says so, and pull requests to `infra/` stay green without it;
  - an EKS session can't touch the live domain, even by mistake;
  - the guards stay in the code, and a deliberate destroy leaves no change behind to undo.
- **Bad / risks:**
  - **`empty` can't be undone.** The backups held only data from test sessions; the audit trail's history goes with them, and until the trail is applied again the account has only CloudTrail's own 90 days of management events.
  - **While AWS is off nothing compares the code with the account.** The first plan after coming back may show drift, or find that a provider or a Kubernetes version has aged.
  - **`list` knows only what it's told to look for.** The tag check catches other things this project made, not something untagged made by hand in a service nobody listed. The bill has the last word.
  - **The registrar's DNS has no CAA records and no DNSSEC,** so after the move any certificate authority may issue for the domain. The domain had no DNSSEC before either.
  - **The switch saves noise and money; it isn't access control.** It decides what the workflows do, and a pull request from this repository can change a workflow. What a pull request can reach is still decided by the roles' trust and policies (ADRs 0038, 0042), which stay as they are.
  - **Two resolvers aren't all of them.** Another one may remember AWS for the rest of the 48 hours after the zone is gone, and answers with an error until then.
  - **The server can't have its certificate before the switch:** the old zone's CAA record allows only Amazon to issue.
  - **The variable that lifts the guards works for anyone with admin credentials.** It's as strong as the module guards were: against accidents, not against an admin.
- **Coming back** is in the runbook ([aws-on-demand.md](../runbooks/aws-on-demand.md) → Go back to AWS).

## How we'll know it was right

`bash platform/aws-empty.sh list` ends with "nothing can bill but the state bucket", and the account's bill for the first full month after is $0.00. An infrastructure pull request passes `ci-ok` with `AWS_ENABLED` unset. If EKS sessions become frequent again, the $0 between them is worth less than the time the foundation takes to come back, and the backups and the audit trail should stay.
