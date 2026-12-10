# 0151. The teardown role needs the environment's tag on every delete but two named exceptions, and gets only the RBAC its cluster cleanup uses

- **Status:** accepted
- **Date:** 2026-12-10
- **Deciders:** platform owner

Supersedes in part [0109](0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md): "everything else keeps `IfExists`". Supersedes in part [0075](0075-nightly-teardown-from-ci.md): the teardown role's access entry with the cluster admin access policy.

## Context

- **Outside IAM and the network's own resources, the teardown role's deletes passed any resource with no `Env` tag** (`StringEqualsIfExists`, ADRs 0075, 0109). In the region that means security groups, route tables, launch templates, network interfaces, Auto Scaling groups, EventBridge rules, SQS queues, SSM parameters, and every EKS cluster's objects that anyone made by hand or that AWS made without tags.
- **ADR 0109 kept `IfExists` for "parts that carry no tag of their own"** (a route table association, a rule inside a security group). IAM doesn't check those parts, though. AWS's Service Authorization Reference shows that `ec2:DisassociateRouteTable` is checked against the route table and the subnet, and `ec2:RevokeSecurityGroupIngress`/`Egress` against the security group. Every resource type the remaining 24 verbs act on supports `aws:ResourceTag/${TagKey}`.
- **What the environment deletes without the tag.** The provider's `default_tags` tag everything the units make, with three exceptions:
  - **the NAT instance's Auto Scaling group.** `default_tags` don't reach an `aws_autoscaling_group`, and fck-nat tags its group only from its `tags` input, which was empty. Its launch template, instance, volume and network interface do carry the tags;
  - **network interfaces the VPC CNI made for pods.** They carry the CNI's own tags. When one is still there as Terraform deletes its subnet or security group, the AWS provider deletes it first;
  - **the EBS CSI add-on's Pod Identity association.** EKS creates it from the add-on's settings and deletes it with the add-on, under the caller's own rights (postmortem 2026-12-01). Terraform doesn't tag it.
- **In the cluster, the role was cluster admin** (`AmazonEKSClusterAdminPolicy` at cluster scope, ADR 0075). That lets it read every Secret (Postgres's passwords, Grafana's admin, the alert webhooks, the teardown trigger App's key) and exec into any pod. What the teardown actually does in the cluster is a short list: `platform/env.sh down`'s kubectl calls (it stops Argo CD, deletes the services, takes Postgres's last backup, then deletes Postgres, the logs and Karpenter's nodes), then the gitops unit's destroy, which uninstalls the `argocd` and `rarebit-bootstrap` Helm releases.
- **Evidence.** This decision was made with the AWS console session expired. The CloudTrail history of past runs and an IAM simulation of the new policy weren't read. The pull request gives the exact replay for the owner, who runs it before the apply.

## Decision

- **Every delete needs `Env` = the environment (`StringEquals`) and the region,** except the two exceptions below:
  - `RemoveWhatItsEnvironmentTagsAsItsOwn`: the EC2, Auto Scaling, EventBridge, SQS and SSM deletes;
  - `EmptyItsEnvironmentsGroups`: `autoscaling:UpdateAutoScalingGroup`, still only with `MaxSize` 0.
- **EKS by the cluster's name as well as its tag** (`RemoveItsEnvironmentsCluster`): its resources are `cluster/<name>`, `nodegroup/<name>/*`, `addon/<name>/*`, `access-entry/<name>/*` and `podidentityassociation/<name>/*`, where `<name>` is `teardown_name`, the cluster's name. Nothing is allowed on `*`.
- **Two exceptions with `IfExists`, each in its own statement with its reason next to it.** They still refuse another environment's tag:
  - `RemoveNetworkInterfacesItsNodesLeft`: `ec2:DeleteNetworkInterface` and `ec2:DetachNetworkInterface`, on network interfaces in the region. A detach is also checked against the instance, which must carry the tag;
  - `RemoveItsClustersAddonAssociations`: `eks:DeleteAddon` and `eks:DeletePodIdentityAssociation`, on that cluster's Pod Identity associations only.
- **The NAT instance's group carries the tags:** `infra/modules/network` passes the provider's default tags to fck-nat's `tags` input, so the group is created with them.
- **The role's access entry puts it in the Kubernetes group `rarebit-teardown`, with no EKS access policy.** The group's rights are RBAC that Argo CD deploys: the add-on `teardown-access`, prod only, in its own project `teardown`, which may deploy only Roles, RoleBindings, a ClusterRole and a ClusterRoleBinding, and only into argocd, rarebit and logging. The rights:
  - **cluster-wide:** read three namespaces and four CRDs by name; list, wait on and set a PersistentVolume's reclaim policy; delete Karpenter's NodePools and EC2NodeClasses; delete Argo CD's two ClusterRoles and their bindings by name;
  - **rarebit:** delete the kinds `env.sh` deletes (the `rarebit` project's list), clear a ScaledObject's finalizers, create a Postgres `Backup`, delete the Postgres cluster, read claims;
  - **logging:** delete Loki's StatefulSet and its claims;
  - **argocd:** scale the two controllers it stops, watch their pods, and delete by name every object of the two Helm releases. It also lists, updates and deletes Secrets, because Helm keeps each release's record in one.
- **`deploy/test/render.sh` holds the RBAC to what it must cover and to nothing else.** It checks that:
  - the group matches the access entry's;
  - every kind `env.sh` deletes, and every name it scales or reads, is granted;
  - every object of the two releases, from the Argo CD chart as rendered and from `root.yaml`, can be deleted and waited for, and every name the RBAC deletes is one of those objects;
  - there are no Secrets outside argocd, and no wildcard, exec, attach, port-forward, proxy, impersonation, escalation, bind, token or node rights. The only `create` is a Postgres `Backup`.
- **`env.sh down` skips the logs when the logging namespace doesn't exist.** The teardown has rights only in a namespace that exists, so the delete would be refused. Any other error reading the namespace stops the teardown.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep `IfExists` for the remaining verbs (ADR 0109) | Every untagged security group, route table, launch template, group, queue, rule or parameter in the region, and every other cluster's EKS objects, stay in reach, for no reason IAM needs |
| The network interface exception keyed on the CNI's own tag (`cluster.k8s.amazonaws.com/name` = the cluster) | Narrower, but no live interface has shown that tag here yet, and a wrong guess stops the network's destroy half way. Follow-up |
| Tag the NAT group with `aws_autoscaling_group_tag` resources | Destroy removes those tags one by one before the group. Once `Env` is gone, the remaining tag deletes and the group's own delete are refused |
| An EKS access policy instead of RBAC | None fits. The cluster admin policy reads every Secret. The admin and edit policies read Secrets in their namespaces and reach nothing cluster-wide (volumes, NodePools, ClusterRoles). The view policy deletes nothing |
| RBAC from Terraform (the gitops unit, or the eks unit's Kubernetes provider) | What runs in the cluster comes from git through Argo CD (ADR 0070). In the gitops unit, the destroy that needs the bindings would delete them |
| Helm's release records in ConfigMaps (the provider's `helm_driver`) | It would remove the one Secret right, but it changes how every `up` installs Argo CD and where the record of every release lives. It's a change of its own. Follow-up |

## Consequences

- **Good:**
  - in AWS, the teardown role can delete only what is tagged as its environment's, and in EKS only its own cluster's objects. The two exceptions are written down, named, and pinned by tests;
  - in the cluster, it can no longer read the app's Secrets, exec into a pod, or change anything outside its cleanup.
- **Bad / risks:**
  - **a resource the destroy deletes must carry `Env`.** One that doesn't (a new resource type `default_tags` doesn't reach, a module that tags only from its own input) stops the destroy with `AccessDenied` and leaves prod partly down. The runbook's CloudTrail step finds it;
  - **apply `_global/github-oidc` while prod is down.** A NAT group created before the network change has no tags, so the new policy would refuse to delete it. The next `up` creates the tagged group;
  - **if the `teardown-access` add-on never synced** (Argo CD broken during an `up`), the role gets `Forbidden` and the nightly run fails like any other: the failure issue opens, and a person runs `plat env down` with their own admin entry;
  - **an Argo CD chart upgrade that adds an object** fails `make deploy` until the Role names it. This is on purpose: the alternative is a nightly teardown that stops at Helm's uninstall;
  - **the role can read Argo CD's own Secrets** (Helm's records, `argocd-secret`, the initial admin password). Argo CD's API isn't reachable from outside the cluster, and the role has no port-forward, proxy or exec to reach it. The follow-up above removes this too.
- **Follow-ups:** the network interface exception keyed on the CNI's tag, once a live interface shows it; Helm's records in ConfigMaps.

## How we'll know it was right

- The owner's replay, before the apply: every write of the last green teardown runs, simulated against the new policy with each resource's real tags, is allowed, and the same calls on untagged resources outside the two exceptions are denied.
- The next teardown run (nightly or by hand) ends with the leak check clean, no `AccessDenied` in its session's CloudTrail events, and no `Forbidden` in its log.
