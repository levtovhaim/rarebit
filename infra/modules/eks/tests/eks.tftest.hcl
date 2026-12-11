# `terraform test` in the module directory (make infra). The AWS provider is mocked and the community
# modules are overridden: nothing reaches AWS and no credentials are needed. What's tested is this
# module's own rules, its inputs' validations.

mock_provider "aws" {}
mock_provider "tls" {}
mock_provider "time" {}
mock_provider "cloudinit" {}
mock_provider "null" {}

override_module {
  target = module.eks
  outputs = {
    cluster_name           = "rarebit-test"
    cluster_endpoint       = "https://example.eks.amazonaws.com"
    node_security_group_id = "sg-00000000000000000"
  }
}

override_module {
  target  = module.ebs_csi_pod_identity
  outputs = { iam_role_arn = "arn:aws:iam::000000000000:role/rarebit-test-ebs-csi" }
}

override_module {
  target  = module.lb_controller_pod_identity
  outputs = { iam_role_arn = "arn:aws:iam::000000000000:role/rarebit-test-aws-lb-controller" }
}

override_module {
  target = module.karpenter
  outputs = {
    queue_name         = "rarebit-test-karpenter"
    node_iam_role_name = "rarebit-test-karpenter-node"
  }
}

override_module {
  target  = module.external_secrets_pod_identity
  outputs = { iam_role_arn = "arn:aws:iam::000000000000:role/rarebit-test-external-secrets" }
}

override_module {
  target  = module.postgres_pod_identity
  outputs = { iam_role_arn = "arn:aws:iam::000000000000:role/rarebit-test-postgres-backups" }
}

variables {
  name               = "rarebit-test"
  kubernetes_version = "1.37"
  vpc_id             = "vpc-00000000000000000"
  subnet_ids         = ["subnet-00000000000000001", "subnet-00000000000000002"]
  admin_cidrs        = ["192.0.2.10/32"]
  backup_bucket_arn  = "arn:aws:s3:::test-backups-000000000000-eu-central-1"
  backup_prefix      = "test"
  parameter_path     = "/rarebit/test"
}

run "plans" {
  command = plan

  assert {
    condition     = output.cluster_name == "rarebit-test"
    error_message = "The cluster's name comes through."
  }
}

# ADR 0108: without enableNetworkPolicy, the cluster accepts every NetworkPolicy and enforces none.
run "enforces_network_policies" {
  command = plan

  assert {
    condition     = local.vpc_cni_configuration.enableNetworkPolicy == "true"
    error_message = "The VPC CNI add-on enforces NetworkPolicies (enableNetworkPolicy = \"true\")."
  }

  assert {
    condition     = local.vpc_cni_configuration.env.NETWORK_POLICY_ENFORCING_MODE == "standard"
    error_message = "Standard mode: strict would start every pod closed, and rarebit's pods have no policy of their own."
  }

  assert {
    condition     = local.vpc_cni_configuration.env.ENABLE_PREFIX_DELEGATION == "true"
    error_message = "Prefix delegation stays on: the nodes' pod density depends on it."
  }
}

run "refuses_an_api_open_to_the_world" {
  command = plan

  variables {
    admin_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.admin_cidrs]
}

run "refuses_a_wide_api_range" {
  command = plan

  variables {
    admin_cidrs = ["10.0.0.0/8"]
  }

  expect_failures = [var.admin_cidrs]
}

run "refuses_no_admin_range" {
  command = plan

  variables {
    admin_cidrs = []
  }

  expect_failures = [var.admin_cidrs]
}

run "refuses_one_subnet" {
  command = plan

  variables {
    subnet_ids = ["subnet-00000000000000001"]
  }

  expect_failures = [var.subnet_ids]
}

run "refuses_no_node" {
  command = plan

  variables {
    node_count = 0
  }

  expect_failures = [var.node_count]
}

run "takes_the_teardown_role_from_the_ci_path" {
  command = plan

  variables {
    teardown_role_arn = "arn:aws:iam::000000000000:role/ci/gha-teardown"
  }

  assert {
    condition     = output.karpenter_queue_name == "rarebit-test-karpenter"
    error_message = "Karpenter's queue name comes through."
  }

  # ADR 0151: a Kubernetes group whose rights the RBAC in deploy/platform/teardown-access sets, not the
  # cluster admin access policy (which reads every Secret).
  assert {
    condition     = length(local.teardown_access_entries) == 1 && local.teardown_access_entries.teardown.principal_arn == "arn:aws:iam::000000000000:role/ci/gha-teardown"
    error_message = "The teardown role gets one access entry."
  }

  assert {
    condition     = tolist(local.teardown_access_entries.teardown.kubernetes_groups) == tolist(["rarebit-teardown"])
    error_message = "The teardown role is in the Kubernetes group rarebit-teardown (the RBAC in deploy/platform/teardown-access binds that group), and in no other."
  }

  assert {
    condition     = length(try(local.teardown_access_entries.teardown.policy_associations, {})) == 0
    error_message = "The teardown role's access entry has no EKS access policy: not cluster admin, not admin, edit or view."
  }
}

run "gives_no_teardown_access_without_the_role" {
  command = plan

  assert {
    condition     = length(local.teardown_access_entries) == 0
    error_message = "No teardown role, no access entry for it."
  }
}

run "refuses_a_teardown_role_outside_the_ci_path" {
  command = plan

  variables {
    teardown_role_arn = "arn:aws:iam::000000000000:role/Admin"
  }

  expect_failures = [var.teardown_role_arn]
}

run "refuses_a_backup_prefix_with_a_slash" {
  command = plan

  variables {
    backup_prefix = "prod/other"
  }

  expect_failures = [var.backup_prefix]
}

run "refuses_a_parameter_path_with_a_trailing_slash" {
  command = plan

  variables {
    parameter_path = "/rarebit/prod/"
  }

  expect_failures = [var.parameter_path]
}

run "reads_no_shared_parameter_unless_given" {
  command = plan

  assert {
    condition     = [for s in local.external_secrets_statements : s.sid] == ["ReadThisEnvironmentsParameters"]
    error_message = "Without shared_parameter_arns, External Secrets reads its environment's path only."
  }
}

run "reads_exactly_the_shared_parameters_it_is_given" {
  command = plan

  variables {
    shared_parameter_arns = [
      "arn:aws:ssm:eu-central-1:000000000000:parameter/rarebit/global/alerting/slack-webhook-url",
      "arn:aws:ssm:eu-central-1:000000000000:parameter/rarebit/global/alerting/heartbeat-url",
    ]
  }

  assert {
    # tolist: the variable is a list, a literal is a tuple, and == between the two is always false
    condition = one([for s in local.external_secrets_statements : s if s.sid == "ReadTheSharedParametersItIsGiven"]).resources == tolist([
      "arn:aws:ssm:eu-central-1:000000000000:parameter/rarebit/global/alerting/slack-webhook-url",
      "arn:aws:ssm:eu-central-1:000000000000:parameter/rarebit/global/alerting/heartbeat-url",
    ])
    error_message = "External Secrets may read exactly the shared parameters it's given."
  }

  # By name only: listing a path would read every parameter under it.
  assert {
    condition     = one([for s in local.external_secrets_statements : s if s.sid == "ReadTheSharedParametersItIsGiven"]).actions == ["ssm:GetParameter", "ssm:GetParameters"]
    error_message = "The shared parameters are read by name, never by path."
  }
}

run "refuses_a_shared_parameter_wildcard" {
  command = plan

  variables {
    shared_parameter_arns = ["arn:aws:ssm:eu-central-1:000000000000:parameter/rarebit/global/*"]
  }

  expect_failures = [var.shared_parameter_arns]
}

run "refuses_a_patch_version" {
  command = plan

  variables {
    kubernetes_version = "1.37.2"
  }

  expect_failures = [var.kubernetes_version]
}
