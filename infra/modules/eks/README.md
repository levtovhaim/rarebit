# eks

An environment's EKS cluster (ADR 0047), wrapping [terraform-aws-modules/eks](https://github.com/terraform-aws-modules/terraform-aws-eks) 21.30.2:

- **Kubernetes 1.37** in the given private subnets.
- **The API endpoint** is public but answers only `admin_cidrs`, the operators' own addresses (a `/24` or smaller; never `0.0.0.0/0`). Private access is on for the nodes.
- **Access entries.** Whoever runs the apply becomes the cluster's admin, so no IAM user name is written in git.
- **One managed node group:** `node_count` on-demand nodes (default 2 × c7i-flex.large, AL2023: the AWS Free plan refuses t3.medium). Karpenter replaces it later.
- **Add-ons, each pinned:** the VPC CNI with prefix delegation, the Pod Identity agent, kube-proxy, CoreDNS and the EBS CSI driver.
- **Pod Identity roles** ([eks-pod-identity](https://github.com/terraform-aws-modules/terraform-aws-eks-pod-identity) 2.11.0) for the EBS CSI driver and for the AWS Load Balancer Controller (`kube-system/aws-load-balancer-controller`).
- **Left out on purpose:** control-plane logs, a customer-managed KMS key and an IRSA OIDC provider (cost), and deletion protection (the environment is destroyed every night, by a person).

What runs in the cluster is installed by hand for now (`docs/runbooks/eks.md`, ADR 0048). It's applied from `infra/live/prod/eks`.

## Usage

```hcl
module "eks" {
  source = "../../modules/eks"

  name               = "rarebit-prod"
  kubernetes_version = "1.37"
  vpc_id             = module.network.vpc_id
  subnet_ids         = module.network.private_subnet_ids
  admin_cidrs        = ["192.0.2.10/32"]
}
```

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| terraform | ~> 1.17 |
| aws | 6.73.0 |
| cloudinit | 2.4.1 |
| null | 3.3.2 |
| time | 0.14.2 |
| tls | 4.4.2 |

## Providers

| Name | Version |
| ---- | ------- |
| aws | 6.73.0 |

## Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| ebs\_csi\_pod\_identity | terraform-aws-modules/eks-pod-identity/aws | 2.11.0 |
| eks | terraform-aws-modules/eks/aws | 21.30.2 |
| external\_secrets\_pod\_identity | terraform-aws-modules/eks-pod-identity/aws | 2.11.0 |
| karpenter | terraform-aws-modules/eks/aws//modules/karpenter | 21.30.2 |
| lb\_controller\_pod\_identity | terraform-aws-modules/eks-pod-identity/aws | 2.11.0 |
| postgres\_pod\_identity | terraform-aws-modules/eks-pod-identity/aws | 2.11.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/caller_identity) | data source |
| [aws_default_tags.current](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/default_tags) | data source |
| [aws_region.current](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/region) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| admin\_cidrs | The addresses allowed to reach the cluster's public API endpoint: the operators' own IPs (/32). CI never talks to the cluster. Personal data: the unit that sets it is a private state unit (ADR 0042). | `list(string)` | n/a | yes |
| backup\_bucket\_arn | The bucket Postgres's backups go to (infra/modules/backup-bucket, ADR 0073). | `string` | n/a | yes |
| backup\_prefix | This environment's folder in the backup bucket, e.g. prod: the Postgres role reads and writes only under it. | `string` | n/a | yes |
| kubernetes\_version | The EKS Kubernetes version: the newest in standard support (CLAUDE.md rule 6: never one in extended support). | `string` | n/a | yes |
| name | The cluster's name, e.g. rarebit-prod. It also prefixes its IAM roles. | `string` | n/a | yes |
| parameter\_path | This environment's path in SSM Parameter Store, e.g. /rarebit/prod: External Secrets reads only the parameters under it (ADR 0071). | `string` | n/a | yes |
| subnet\_ids | The private subnets for the nodes, the pods and the control plane's network interfaces, in at least two zones. | `list(string)` | n/a | yes |
| vpc\_id | The VPC (infra/modules/network). | `string` | n/a | yes |
| node\_count | How many nodes the managed node group runs (it can grow by one during a rolling update). They hold Karpenter and the system pods; Karpenter adds the nodes everything else needs (ADR 0072). | `number` | `1` | no |
| node\_instance\_types | The managed node group's instance types, on-demand. c7i-flex.large (2 vCPU, 4 GiB): the smallest the AWS Free plan launches with a t3.medium's memory (the plan refuses t3.medium). | `list(string)` | ```[ "c7i-flex.large" ]``` | no |
| postgres\_cluster | The CloudNativePG cluster's name: CloudNativePG names its pods' service account after it (deploy/platform/postgres). | `string` | `"rarebit-pg"` | no |
| postgres\_namespace | The namespace of the CloudNativePG cluster whose pods write the backups. | `string` | `"rarebit"` | no |
| shared\_parameter\_arns | Parameters outside parameter\_path that External Secrets may read too, each by its exact ARN (no wildcard): ones no environment owns, like Alertmanager's destinations in \_global (ADR 0110). | `list(string)` | `[]` | no |
| teardown\_role\_arn | The nightly teardown's CI role (infra/modules/github-oidc, ADR 0075), given the Kubernetes group rarebit-teardown through an access entry (its rights: deploy/platform/teardown-access, ADR 0151), or null for none. | `string` | `null` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| cluster\_endpoint | The Kubernetes API's URL. |
| cluster\_name | The cluster's name, for `aws eks update-kubeconfig --name`. |
| karpenter\_node\_role\_name | The IAM role Karpenter's nodes run with (spec.role in deploy/platform/karpenter-nodes). |
| karpenter\_queue\_name | The SQS queue Karpenter reads interruptions from (settings.interruptionQueue in deploy/platform/karpenter). |
| lb\_controller\_role\_arn | The AWS Load Balancer Controller's IAM role, assumed through Pod Identity by aws-load-balancer-controller/aws-load-balancer-controller. |
| node\_security\_group\_id | The nodes' security group. |
<!-- END_TF_DOCS -->
