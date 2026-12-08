# `terraform test` in the module directory (make infra). Every provider is mocked: nothing reaches AWS
# or a cluster. What's tested is what the module hands Argo CD: the cluster Secret, the root, and the
# choice of Postgres's backup generation.

mock_provider "aws" {
  override_during = plan

  # A cluster created at 15:04:05 on 2026-11-30: its generation is pg-20261130150405.
  mock_data "aws_eks_cluster" {
    defaults = {
      created_at = "2026-11-30T15:04:05Z"
      endpoint   = "https://example.eks.amazonaws.com"
      certificate_authority = [{
        data = "Y2VydGlmaWNhdGU="
      }]
    }
  }

  mock_data "aws_caller_identity" {
    defaults = { account_id = "000000000000" }
  }

  mock_data "aws_region" {
    defaults = { region = "eu-central-1" }
  }

  # The domain's issued certificate (ADR 0125)
  mock_data "aws_acm_certificate" {
    defaults = { domain = "example.com" }
  }

  # Three older generations and one newer (a clock skew, say), each with a base backup; and a folder
  # that isn't a generation.
  mock_data "aws_s3_objects" {
    defaults = {
      common_prefixes = [
        "test/pg-20261128080000/",
        "test/pg-20261129080000/",
        "test/pg-20261130100000/",
        "test/pg-20261201000000/",
        "test/notes/",
      ]
      keys = ["test/any/base/20261130T100500/backup.info", "test/any/base/20261130T100500/data.tar.gz"]
    }
  }
}

mock_provider "helm" {}
mock_provider "random" {}

variables {
  cluster_name      = "rarebit-test"
  env               = "test"
  argocd_chart      = { repository = "https://argoproj.github.io/argo-helm", name = "argo-cd", version = "10.19.1" }
  argocd_values     = "global: {}\n"
  root_manifests    = file("../../../deploy/argocd/root.yaml")
  backup_bucket     = "test-backups"
  backup_prefix     = "test"
  parameter_path    = "/rarebit/test"
  generated_secrets = ["redis-password", "grafana-admin-password"]
}

run "bootstraps_the_cluster" {
  command = plan

  assert {
    condition     = output.postgres_generation == "pg-20261130150405"
    error_message = "The generation is named after the cluster's creation time."
  }

  assert {
    condition     = output.postgres_restored_from == "pg-20261130100000"
    error_message = "A new cluster restores from the newest older generation with a base backup, never a newer one."
  }

  assert {
    condition     = yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.labels["rarebit/env"] == "test"
    error_message = "The cluster Secret names the environment."
  }

  assert {
    condition     = yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.labels["argocd.argoproj.io/secret-type"] == "cluster"
    error_message = "The first manifest is Argo CD's cluster Secret."
  }

  assert {
    condition     = yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.annotations["rarebit/registry"] == "000000000000.dkr.ecr.eu-central-1.amazonaws.com"
    error_message = "The registry is this account's ECR in this region."
  }

  assert {
    condition     = yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.annotations["rarebit/revision"] == "main"
    error_message = "prod deploys main unless told otherwise."
  }

  assert {
    condition = jsondecode(yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.annotations["rarebit/values-postgres"]) == {
      backup  = { destinationPath = "s3://test-backups/test", serverName = "pg-20261130150405" }
      restore = { destinationPath = "s3://test-backups/test", serverName = "pg-20261130100000" }
    }
    error_message = "Postgres writes to its own generation and restores from the previous one."
  }

  assert {
    condition = [
      for m in yamldecode(helm_release.bootstrap.values[0]).manifests : m.spec.source.targetRevision if m.kind == "Application"
    ] == ["main"]
    error_message = "The root Application, the only one, deploys the revision."
  }

  assert {
    condition     = [for m in yamldecode(helm_release.bootstrap.values[0]).manifests : m.kind] == ["Secret", "AppProject", "Application"]
    error_message = "The release holds the cluster Secret, the root project and the root Application, nothing else."
  }

  assert {
    condition     = output.parameters == ["/rarebit/test/grafana-admin-password", "/rarebit/test/redis-password"]
    error_message = "One SecureString parameter per generated secret, under the environment's path."
  }

  assert {
    condition     = alltrue([for p in aws_ssm_parameter.this : p.type == "SecureString" && p.value_wo_version == 1])
    error_message = "The secrets are SecureStrings, written once."
  }

  assert {
    condition     = helm_release.argocd.version == "10.19.1" && helm_release.argocd.namespace == "argocd"
    error_message = "Argo CD comes from the pinned chart, into argocd."
  }
}

run "names_no_domain_without_one" {
  command = plan

  assert {
    condition     = length(data.aws_acm_certificate.domain) == 0
    error_message = "No domain: no certificate is looked up."
  }

  assert {
    condition     = !contains(keys(yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.annotations), "rarebit/domain")
    error_message = "No domain: the cluster Secret has no rarebit/domain, so the Ingresses keep plain HTTP."
  }
}

run "names_the_domain_once_its_certificate_is_issued" {
  command = plan

  variables {
    domain = "example.com"
  }

  assert {
    condition     = data.aws_acm_certificate.domain[0].domain == "example.com" && toset(data.aws_acm_certificate.domain[0].statuses) == toset(["ISSUED"])
    error_message = "Only an issued certificate for the domain counts."
  }

  assert {
    condition     = yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.annotations["rarebit/domain"] == "example.com"
    error_message = "The cluster Secret names the domain for the services' Ingresses."
  }
}

run "refuses_a_url_as_the_domain" {
  command = plan

  variables {
    domain = "https://example.com"
  }

  expect_failures = [var.domain]
}

run "deploys_another_branch_when_asked" {
  command = plan

  variables {
    revision = "infra/prod-argocd"
  }

  assert {
    condition = [
      for m in yamldecode(helm_release.bootstrap.values[0]).manifests : m.spec.source.targetRevision if m.kind == "Application"
    ] == ["infra/prod-argocd"]
    error_message = "The root follows the revision."
  }
}

run "starts_empty_when_told_to" {
  command = plan

  variables {
    restore_from = "none"
  }

  assert {
    condition     = output.postgres_restored_from == null
    error_message = "restore_from = none: a new, empty database."
  }

  assert {
    condition     = jsondecode(yamldecode(helm_release.bootstrap.values[0]).manifests[0].metadata.annotations["rarebit/values-postgres"]).restore == null
    error_message = "No restore section without a source."
  }
}

run "restores_the_generation_it_is_given" {
  command = plan

  variables {
    restore_from = "pg-20261128080000"
  }

  assert {
    condition     = output.postgres_restored_from == "pg-20261128080000"
    error_message = "restore_from picks the generation by hand (docs/runbooks/eks.md)."
  }
}

run "refuses_a_generation_that_isnt_one" {
  command = plan

  variables {
    restore_from = "../other"
  }

  expect_failures = [var.restore_from]
}

run "refuses_an_option_as_a_revision" {
  command = plan

  variables {
    revision = "--upload-pack=x"
  }

  expect_failures = [var.revision]
}

run "refuses_root_manifests_without_the_root_application" {
  command = plan

  variables {
    root_manifests = "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: x\n"
  }

  expect_failures = [var.root_manifests]
}

run "refuses_an_unpinned_argocd_chart" {
  command = plan

  variables {
    argocd_chart = { repository = "https://argoproj.github.io/argo-helm", name = "argo-cd", version = "10.x" }
  }

  expect_failures = [var.argocd_chart]
}
