# 0109. The teardown role removes IAM only by the environment's name and tag, and the VPC, subnets and internet gateway only when they're tagged

- **Status:** accepted
- **Date:** 2026-12-02
- **Deciders:** platform owner

Supersedes in part [0075](0075-nightly-teardown-from-ci.md): its `IfExists` on the `Env` tag, for IAM and for the network's own resources.

## Context

- **The teardown role allowed its removal verbs on any resource whose `Env` tag is `prod`, or that has none** (ADR 0075, `StringEqualsIfExists`). `IfExists` was there for parts that carry no tag of their own (a route table association, a rule inside a security group, a network interface the VPC CNI made).
- **So it could also delete what nobody tagged:** any untagged IAM role, policy or instance profile in the account (IAM is global, so no region check applied either), and any untagged VPC, subnet or internet gateway in the region, the default VPC among them. Nothing in the account is untagged on purpose, but AWS's own resources and anything made by hand in the console are.
- **What the teardown really removes** (CloudTrail, the green run of 2026-12-02, session `gha-46823809141-teardown`, 346 events in eu-central-1 and us-east-1, 98 of them writes, none refused):
  - **IAM:** 9 roles, 5 customer-managed policies, 1 inline policy, 1 instance profile, every one named `rarebit-prod-…` at IAM's root path, plus detaching AWS-managed policies from those roles;
  - **the network:** 1 VPC, 4 subnets, 1 internet gateway, all made by `prod/network` with `Env=prod` in their create calls (CloudTrail, the same morning's `up`);
  - **the rest:** route tables and their associations, routes, security groups and their rules, launch templates, a VPC endpoint, an Elastic IP, a network interface, the NAT instance's Auto Scaling group, EventBridge rules, an SQS queue, SSM parameters and EKS's own objects.
- **Karpenter makes its own instance profile,** named `rarebit-prod_<hash>` under the path `/karpenter/eu-central-1/rarebit-prod/<node class uid>/`, tagged `Env=prod` (CloudTrail, every `up` since 2026-11-30). Karpenter removes it itself, and the runbook removes a leftover by hand, but the role could remove it until now and still can.

## Decision

- **IAM removals name their resources and need the tag** (`RemoveItsEnvironmentsRoles`):
  - `role/<name>-*`, `policy/<name>-*` and `instance-profile/<name>-*` at the root path, and `instance-profile/karpenter/<region>/<name>/*` for Karpenter's, where `<name>` is the environment's name (`rarebit-prod`, the module's `teardown_name`);
  - and `StringEquals` on `aws:ResourceTag/Env` = `prod`, not `IfExists`: every one of them is tagged.
- **The network's own deletes need the tag** (`RemoveItsEnvironmentsNetwork`): `ec2:DeleteVpc`, `ec2:DeleteSubnet`, `ec2:DeleteInternetGateway` and `ec2:DetachInternetGateway` with `StringEquals` on `Env` = `prod` and on the region.
- **Everything else keeps `IfExists`,** for the untagged parts inside tagged resources.
- **`teardown_name` must be `<project>-<teardown_env>`** (a validation): letters, digits and dashes only, so no wildcard or path can widen the ARNs.
- **The proof is the run itself:** every write call of run `46823809141`, replayed with `aws iam simulate-custom-policy` against the new policy, with each resource's real name and tag, is allowed; the same calls on another environment's or an untagged resource are denied (the pull request records the results).

## Alternatives considered

| Option | Why not |
|---|---|
| Keep `IfExists` everywhere (ADR 0075) | The untagged roles and VPCs it reaches are exactly what the tag can't protect |
| `StringEquals` on the tag for every verb | Route table associations, security group rules and the VPC CNI's network interfaces have no tag of their own: the destroy would stop half way, with prod partly up and billing |
| Name scoping alone in IAM, no tag | A role named `rarebit-prod-…` by another environment (`rarebit-prod-eu`, say) would match the wildcard; the tag tells them apart |
| An IAM path per environment (`/rarebit/prod/`) | Every role and policy would be replaced, and AWS's module defaults (EKS, Karpenter, Pod Identity) put them at the root; the name already is a prefix of its own |

## Consequences

- **Good:** the teardown can't remove the account's other roles (the CI roles, AWS's service roles, anything made by hand) or the region's default VPC, tagged or not.
- **Bad / risks:**
  - **a new IAM role, policy or instance profile for prod must be named `<name>-…` at the root path** (`infra/modules/eks` names them all so): one that isn't stops the destroy with `AccessDenied` on its delete, with prod partly down. The runbook's CloudTrail step finds it;
  - **a VPC, subnet or internet gateway made without the tag** (outside the provider's `default_tags`) can't be removed by the teardown; a person removes it;
  - **the rest still reaches untagged resources in the region** (security groups, route tables, network interfaces, launch templates): only removal verbs, and narrowing those needs each resource's tags first.
- **Follow-ups:** tag-required deletes for security groups, route tables and launch templates, once each is shown tagged in CloudTrail.

## How we'll know it was right

- The next teardown run (nightly or by hand) ends with the leak check clean and no `AccessDenied` in its session's CloudTrail events.
- `aws iam simulate-principal-policy` for `gha-teardown` denies `iam:DeleteRole` on a CI role and `ec2:DeleteVpc` on an untagged VPC.
