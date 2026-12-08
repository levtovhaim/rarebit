# The IaC/GitOps boundary (ADR 0070): Terraform installs Argo CD into an environment's cluster, tells it
# what this cluster is (its cluster Secret), applies the root Application, and stops. Everything else in
# the cluster, Argo CD's own projects and ApplicationSets included, comes from git through the root
# (deploy/argocd, ADR 0051). Only what git can't hold is written here: the registry's host (it holds the
# account ID, ADR 0035), the branch to deploy, Postgres's backup generation (ADR 0073), the passwords
# External Secrets hands to the cluster (ADR 0071), and the domain, once its certificate is issued (ADR 0125).

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

data "aws_eks_cluster" "this" {
  name = var.cluster_name
}

# A token for the cluster's API, valid 15 minutes: enough for the two releases, which wait at most 10.
data "aws_eks_cluster_auth" "this" {
  name = var.cluster_name
}

# The domain's certificate (ADR 0125) must be issued before an Ingress names the domain as its host: without
# one, the load balancer controller can't make the HTTPS listener and stops reconciling the whole group, the
# game and the page with it. None issued: this plan fails here, before anything in the cluster changes
# (docs/runbooks/eks.md → The domain).
data "aws_acm_certificate" "domain" {
  count = var.domain == "" ? 0 : 1

  domain      = var.domain
  statuses    = ["ISSUED"]
  most_recent = true
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
    token                  = data.aws_eks_cluster_auth.this.token
  }
}

locals {
  registry = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.region}.amazonaws.com"

  # Postgres's backups (ADR 0073). Each cluster is a generation, named after the cluster's creation time,
  # so every run of this unit while the cluster lives names the same one. A generation writes only to its
  # own folder, s3://<bucket>/<prefix>/<generation>/, and restores from the newest older one that holds
  # a base backup: the one the last cluster wrote, unless it never finished one.
  generation = "pg-${formatdate("YYYYMMDDhhmmss", data.aws_eks_cluster.this.created_at)}"
  generations = [
    for p in data.aws_s3_objects.generations.common_prefixes : trimsuffix(trimprefix(p, "${var.backup_prefix}/"), "/")
  ]
  # A generation counts once it has a backup.info under base/: barman-cloud writes it with each base
  # backup. A failed backup writes one too (status FAILED), which this can't tell from a good one: the
  # runbook's recovery sets restore_from by hand (docs/runbooks/eks.md).
  restorable = sort([
    for g in local.generations : g
    if can(regex("^pg-[0-9]{14}$", g)) && tonumber(trimprefix(g, "pg-")) < tonumber(trimprefix(local.generation, "pg-")) &&
    anytrue([for k in data.aws_s3_objects.base[g].keys : endswith(k, "/backup.info")])
  ])
  restore_from = (
    var.restore_from == "none" ? null :
    var.restore_from != "" ? var.restore_from :
    length(local.restorable) > 0 ? local.restorable[length(local.restorable) - 1] : null
  )
  destination = "s3://${var.backup_bucket}/${var.backup_prefix}"

  # The Postgres add-on's Helm values (deploy/platform/postgres), which the platform ApplicationSet reads
  # from this cluster's annotation rarebit/values-postgres (ADR 0073).
  postgres_values = {
    backup = {
      destinationPath = local.destination
      serverName      = local.generation
    }
    restore = local.restore_from == null ? null : {
      destinationPath = local.destination
      serverName      = local.restore_from
    }
  }

  # This cluster as Argo CD's ApplicationSets see it (deploy/argocd/apps): the same label and
  # annotations kind's bootstrap writes (deploy/kind/kind.sh), but no image tags, which prod takes
  # from git (deploy/envs/<env>/<service>/image-tags.yaml).
  cluster_secret = {
    apiVersion = "v1"
    kind       = "Secret"
    metadata = {
      name      = "in-cluster"
      namespace = "argocd"
      labels = {
        "argocd.argoproj.io/secret-type" = "cluster"
        "rarebit/env"                    = var.env
      }
      # rarebit/domain only with a domain: the services' Ingresses take it as their host, with HTTPS.
      annotations = merge({
        "rarebit/revision"        = var.revision
        "rarebit/registry"        = local.registry
        "rarebit/values-postgres" = jsonencode(local.postgres_values)
        }, {
        for c in data.aws_acm_certificate.domain : "rarebit/domain" => c.domain
      })
    }
    type = "Opaque"
    stringData = {
      name   = "in-cluster"
      server = "https://kubernetes.default.svc"
    }
  }

  # deploy/argocd/root.yaml, the same file kind's bootstrap applies, with the branch to deploy set on the
  # root Application.
  root_documents = [
    for d in split("\n---\n", var.root_manifests) : yamldecode(d) if trimspace(replace(d, "/(?m)^#.*$/", "")) != ""
  ]
  root = [
    for d in local.root_documents : d.kind == "Application" ? merge(d, {
      spec = merge(d.spec, { source = merge(d.spec.source, { targetRevision = var.revision }) })
    }) : d
  ]
}

# Every generation's folder, and each one's base backups
data "aws_s3_objects" "generations" {
  bucket    = var.backup_bucket
  prefix    = "${var.backup_prefix}/"
  delimiter = "/"
}

data "aws_s3_objects" "base" {
  for_each = toset(local.generations)

  bucket   = var.backup_bucket
  prefix   = "${var.backup_prefix}/${each.key}/base/"
  max_keys = 1000
}

# The passwords the cluster needs and git can't hold (ADR 0071): made here, written to SSM Parameter
# Store, and read by External Secrets inside the cluster. Ephemeral and write-only: the value never
# reaches Terraform's state or plan. A new cluster gets new ones (this unit is created with it); none
# outlives anything it protects (Redis's rooms, Grafana's login).
ephemeral "random_password" "this" {
  for_each = toset(var.generated_secrets)

  length  = 32
  special = false
}

resource "aws_ssm_parameter" "this" {
  for_each = toset(var.generated_secrets)

  name             = "${var.parameter_path}/${each.key}"
  description      = "Generated by infra/modules/gitops for ${var.cluster_name}; read by External Secrets (ADR 0071)"
  type             = "SecureString" # with AWS's own key for SSM (alias/aws/ssm)
  value_wo         = ephemeral.random_password.this[each.key].result
  value_wo_version = 1
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = var.argocd_chart.repository
  chart            = var.argocd_chart.name
  version          = var.argocd_chart.version
  values           = [var.argocd_values]

  # Every component ready before the root goes in, so its first sync doesn't wait on a crash loop.
  wait    = true
  timeout = 600
}

# The cluster Secret and the root, as one release of a chart that renders what it's given
# (infra/modules/gitops/chart). Not kubernetes_manifest: that resource needs the Application CRD at
# plan time, which doesn't exist before Argo CD's first install.
resource "helm_release" "bootstrap" {
  name      = "rarebit-bootstrap"
  namespace = "argocd"
  chart     = "${path.module}/chart"
  values    = [yamlencode({ manifests = concat([local.cluster_secret], local.root) })]

  depends_on = [helm_release.argocd, aws_ssm_parameter.this]
}
