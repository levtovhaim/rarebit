# gitops

The IaC/GitOps boundary for an environment's cluster (ADR 0070): Terraform installs Argo CD, writes the cluster's own settings, applies the root Application, and stops. From then on everything in the cluster comes from git through Argo CD (`deploy/argocd`, ADR 0051).

What it creates:

- **Argo CD:** the chart pinned in `deploy/argocd/chart.yaml`, with `deploy/argocd/values.yaml`: the same Argo CD kind runs. It waits until every component is ready.
- **The cluster Secret** `argocd/in-cluster`, which the ApplicationSets read (ADR 0051):
  - label `rarebit/env`: which `deploy/envs/<env>/` the cluster deploys;
  - `rarebit/revision`: the git branch (`main`; another one only to try a branch);
  - `rarebit/registry`: where our images come from (`image_registry`, ADR 0185);
  - `rarebit/values-postgres`: the Postgres add-on's backup and restore settings (below).
- **The root project and Application** from `deploy/argocd/root.yaml`, the file kind's bootstrap applies too, with the branch set.
- **The passwords** in `generated_secrets`: random, SecureString parameters under `parameter_path`, which External Secrets copies into the cluster (ADR 0071). Ephemeral and write-only, so no value reaches the state or a plan.

The cluster Secret and the root go in as one Helm release of `chart/`, a chart that renders the manifests it's given: `kubernetes_manifest` would need Argo CD's CRDs already at plan time.

## Postgres's backup generations

Each cluster is a generation, `pg-<creation time, 14 digits>`, from the EKS cluster's own creation time, so every run while it lives names the same one (ADR 0073). It writes its base backups and WAL to `s3://<backup_bucket>/<backup_prefix>/<generation>/`, and only there. When it's created, it restores from the newest older generation that holds a base backup (a `backup.info` under `base/`), or starts empty when there's none. `restore_from` overrides the choice: `none`, or a generation's name (`docs/runbooks/eks.md`).

## Usage

```hcl
include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//gitops"
}

dependency "eks" {
  config_path = "../eks"
}

inputs = {
  cluster_name      = dependency.eks.outputs.cluster_name
  env               = "prod"
  image_registry    = "ghcr.io/levtovhaim"
  argocd_chart      = yamldecode(file("${get_repo_root()}/deploy/argocd/chart.yaml"))
  argocd_values     = file("${get_repo_root()}/deploy/argocd/values.yaml")
  root_manifests    = file("${get_repo_root()}/deploy/argocd/root.yaml")
  backup_bucket     = include.root.locals.backup_bucket
  backup_prefix     = "prod"
  parameter_path    = "/rarebit/prod"
  generated_secrets = ["redis-password", "grafana-admin-password"]
}
```

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| terraform | ~> 1.17 |
| aws | 6.73.0 |
| helm | 3.3.0 |
| random | 3.9.1 |

## Providers

| Name | Version |
| ---- | ------- |
| aws | 6.73.0 |
| helm | 3.3.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_ssm_parameter.this](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/ssm_parameter) | resource |
| [helm_release.argocd](https://registry.terraform.io/providers/hashicorp/helm/3.3.0/docs/resources/release) | resource |
| [helm_release.bootstrap](https://registry.terraform.io/providers/hashicorp/helm/3.3.0/docs/resources/release) | resource |
| [aws_acm_certificate.domain](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/acm_certificate) | data source |
| [aws_eks_cluster.this](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/eks_cluster) | data source |
| [aws_eks_cluster_auth.this](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/eks_cluster_auth) | data source |
| [aws_s3_objects.base](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/s3_objects) | data source |
| [aws_s3_objects.generations](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/data-sources/s3_objects) | data source |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| argocd\_chart | The Argo CD chart: its Helm repository, name and exact version (deploy/argocd/chart.yaml, the same one kind installs). | ```object({ repository = string name = string version = string })``` | n/a | yes |
| argocd\_values | Argo CD's values, as YAML (deploy/argocd/values.yaml). | `string` | n/a | yes |
| backup\_bucket | The bucket Postgres's backups go to (infra/modules/backup-bucket). | `string` | n/a | yes |
| backup\_prefix | This environment's folder in the backup bucket, e.g. prod (the Postgres role may use only this one, infra/modules/eks). | `string` | n/a | yes |
| cluster\_name | The EKS cluster to bootstrap (infra/modules/eks). | `string` | n/a | yes |
| env | The environment's name: the cluster Secret's rarebit/env label, which picks deploy/envs/<env>/ (ADR 0051). | `string` | n/a | yes |
| image\_registry | Where the cluster pulls our images from, without a login: a registry and its owner, e.g. ghcr.io/levtovhaim for ghcr.io/levtovhaim/rarebit/<service> (ADR 0185). The shared chart accepts only the registries it names (deploy/charts/service). | `string` | n/a | yes |
| parameter\_path | This environment's path in SSM Parameter Store, e.g. /rarebit/prod (External Secrets' role reads only under it, infra/modules/eks). | `string` | n/a | yes |
| root\_manifests | The root project and Application, as YAML documents (deploy/argocd/root.yaml). Its Application's targetRevision is set to revision. | `string` | n/a | yes |
| domain | The domain players open the game at (ADR 0125), from infra/live/\_global/shared.hcl. Written on the cluster Secret as rarebit/domain, which the services' Ingresses take as their host, once its certificate (the \_global/dns unit's) is issued. Empty: no domain, and the game is on the load balancer's own address over HTTP. | `string` | `""` | no |
| generated\_secrets | The parameters to create under parameter\_path, each a random 32-character password (deploy/platform/external-secrets-config reads them). | `list(string)` | `[]` | no |
| restore\_from | Which backup generation a new Postgres cluster restores from: empty for the newest with a base backup, none to start empty, or a generation's name (pg-<14 digits>) to choose one (docs/runbooks/eks.md). Used only when the cluster is created. | `string` | `""` | no |
| revision | The git branch Argo CD deploys: main for prod; another branch only to try a change before it merges (docs/runbooks/eks.md). | `string` | `"main"` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| parameters | The SSM parameters made for the cluster, by name (values are never in state). |
| postgres\_generation | The backup generation this cluster's Postgres writes to (ADR 0073). |
| postgres\_restored\_from | The generation this cluster's Postgres restores from when it's created, or null for a new, empty one. |
<!-- END_TF_DOCS -->
