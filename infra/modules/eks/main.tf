# An environment's EKS cluster (ADR 0047): terraform-aws-modules/eks with one small managed node for
# the system pods, the add-ons every workload needs, Karpenter's AWS side for every other node (ADR
# 0072), and Pod Identity roles for what calls AWS from the cluster. What runs in the cluster comes from
# git through Argo CD (infra/modules/gitops, ADR 0070).
#
# Every IAM role and policy here is named <name>-..., and everything carries the provider's tags: the
# nightly teardown's role may delete only what's tagged with this environment, and in IAM only what's
# also named <name>-... (ADRs 0075, 0109, 0151). A role or policy named otherwise, or a resource without
# the tag, would stop its destroy.

# The provider's default_tags (root.hcl) don't reach launch templates' tag specifications or the
# volumes the EBS CSI driver makes, so those take them explicitly (CLAUDE.md rule 6).
data "aws_default_tags" "current" {}

locals {
  # The nightly teardown's access entry (ADR 0151): the Kubernetes group rarebit-teardown and no EKS
  # access policy. What the group may do comes from the RBAC Argo CD deploys
  # (deploy/platform/teardown-access): what platform/env.sh down does in the cluster, and no Secret
  # outside Argo CD's namespace. No EKS access policy fits: the cluster admin one reads every Secret,
  # the admin and edit ones read Secrets in their namespaces and reach nothing cluster-wide (volumes,
  # Karpenter's node pools), and the view one deletes nothing.
  teardown_access_entries = var.teardown_role_arn == null ? {} : {
    teardown = {
      principal_arn     = var.teardown_role_arn
      kubernetes_groups = ["rarebit-teardown"]
    }
  }

  # The VPC CNI add-on's settings.
  vpc_cni_configuration = {
    # Prefix delegation: each network interface gets /28 prefixes, so a node runs far more pods than its
    # interfaces' single addresses would allow.
    env = {
      ENABLE_PREFIX_DELEGATION = "true"
      WARM_PREFIX_TARGET       = "1"
      # A new pod starts open and gets its policies within seconds (EKS's default, written down so an
      # upgrade can't change it). Strict mode would start every pod closed, and every pod without a policy
      # of its own (all of rarebit's) would reach nothing, not even CoreDNS.
      NETWORK_POLICY_ENFORCING_MODE = "standard"
    }
    # NetworkPolicies are enforced (ADR 0108): the add-on's node agent (a second container in aws-node)
    # applies them with eBPF on each node, and EKS's control plane runs the controller that resolves them.
    # Off, the cluster accepts every NetworkPolicy and enforces none.
    enableNetworkPolicy = "true"
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.name
  kubernetes_version = var.kubernetes_version
  vpc_id             = var.vpc_id
  subnet_ids         = var.subnet_ids

  # The API: public, but only from the operators' addresses; the nodes use the private endpoint.
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.admin_cidrs
  endpoint_private_access      = true

  # Access entries, not the aws-auth ConfigMap. Whoever runs the apply becomes the cluster's admin, so
  # no person's IAM name is written in git.
  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true
  # And the nightly teardown's CI role (ADRs 0075, 0151): it deletes the services and the nodes Karpenter
  # made before the cluster goes, which takes the cluster's own API.
  access_entries = local.teardown_access_entries

  # Karpenter finds the security group for its nodes by this tag (deploy/platform/karpenter-nodes).
  node_security_group_tags = { "karpenter.sh/discovery" = var.name }

  # Cost: no control-plane logs and no customer-managed KMS key (EKS already encrypts secrets with a key
  # AWS owns). No IRSA OIDC provider either: the controllers use Pod Identity.
  enabled_log_types           = []
  create_cloudwatch_log_group = false
  create_kms_key              = false
  encryption_config           = null
  enable_irsa                 = false
  # The environment is torn down every night (rule 2: by a person).
  deletion_protection = false
  # Never into extended support (CLAUDE.md rule 6): at the end of standard support, EKS upgrades the
  # cluster instead of billing it at the extended rate.
  upgrade_policy = { support_type = "STANDARD" }

  # Each add-on's version is EKS's default for 1.37 on 2026-11-27 (aws eks describe-addon-versions),
  # pinned, so a new cluster gets the same versions as the last one (rule 4).
  addons = {
    # Prefix delegation and NetworkPolicies (local.vpc_cni_configuration). Installed before the nodes, so
    # they come up with it. Network policies need 1.21 or later (EKS user guide).
    vpc-cni = {
      addon_version        = "v1.22.4-eksbuild.14"
      before_compute       = true
      configuration_values = jsonencode(local.vpc_cni_configuration)
    }
    eks-pod-identity-agent = { addon_version = "v1.4.1-eksbuild.3", before_compute = true }
    kube-proxy             = { addon_version = "v1.37.0-eksbuild.39" }
    coredns                = { addon_version = "v1.14.7-eksbuild.35" }
    # Volumes for Postgres (CloudNativePG); its controller calls the EC2 API through Pod Identity.
    # EKS has no default StorageClass since 1.30: the add-on's gp3 class is made the default, so
    # Postgres's volume claim gets a volume.
    aws-ebs-csi-driver = {
      addon_version = "v1.68.1-eksbuild.1"
      configuration_values = jsonencode({
        defaultStorageClass = { enabled = true }
        controller          = { extraVolumeTags = data.aws_default_tags.current.tags }
      })
      pod_identity_association = [{
        role_arn        = module.ebs_csi_pod_identity.iam_role_arn
        service_account = "ebs-csi-controller-sa"
      }]
      # The module's default, preserve = true, keeps the driver and its Pod Identity association when the
      # add-on is deleted: EKS then updates the association with the caller's rights, which needs
      # eks:UpdatePodIdentityAssociation and iam:PassRole, and the teardown role has neither (ADR 0075).
      # Without preserve, EKS deletes the association with the add-on. The cluster goes right after anyway.
      preserve = false
    }
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = var.node_instance_types
      # On-demand: Karpenter runs here, and it can't start the node it runs on. The services' nodes come
      # from Karpenter, spot first (ADR 0072).
      capacity_type = "ON_DEMAND"
      # Named after the cluster, like every role here (ADR 0075), not the module's default-eks-node-group-.
      iam_role_name            = "${var.name}-node"
      iam_role_use_name_prefix = false
      # The nodes, their volumes and network interfaces carry the project's tags.
      launch_template_tags = data.aws_default_tags.current.tags
      # IMDSv2 only, and one network hop: a pod (not on the host network) can't reach the node's
      # credentials. The module's default today, written down so an upgrade can't change it.
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }
      min_size     = var.node_count
      max_size     = var.node_count + 1
      desired_size = var.node_count
    }
  }
}

# Karpenter's AWS side (ADR 0072): its controller's role, through Pod Identity in the karpenter
# namespace; the role its nodes run with, and their access entry; the SQS queue EventBridge sends spot
# interruptions, rebalance hints and instance state changes to, so Karpenter drains a node before AWS
# takes it. Karpenter itself, its NodePool and its EC2NodeClass come from git (deploy/platform/karpenter*).
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name = module.eks.cluster_name

  iam_role_name              = "${var.name}-karpenter"
  iam_role_use_name_prefix   = false
  iam_policy_name            = "${var.name}-karpenter"
  iam_policy_use_name_prefix = false
  # An inline policy on the role: the controller's policy is longer than the 6,144 characters a managed policy
  # may hold (IAM refused it, LimitExceeded); an inline one may hold 10,240. It goes with the role.
  enable_inline_policy = true

  namespace       = "karpenter"
  service_account = "karpenter"

  # The role in EC2NodeClass.spec.role (deploy/platform/karpenter-nodes): Karpenter makes the instance
  # profile from it.
  node_iam_role_name            = "${var.name}-karpenter-node"
  node_iam_role_use_name_prefix = false

  queue_name       = "${var.name}-karpenter"
  rule_name_prefix = "${var.name}-"
}

# Pod Identity roles for what reads or writes AWS from inside the cluster. Each module names its policy
# <name>-..., not the module's default AmazonEKS_ (ADR 0075).

# External Secrets reads this environment's parameters from SSM Parameter Store (ADR 0071), and the shared
# ones it's given by exact ARN, one by one, like Alertmanager's destinations in _global (ADR 0110). No KMS
# permission: the parameters are encrypted with AWS's own key for SSM, whose key policy lets any role
# allowed to read them decrypt through SSM.
locals {
  external_secrets_statements = concat([
    {
      sid       = "ReadThisEnvironmentsParameters"
      actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
      resources = ["arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter${var.parameter_path}/*"]
    },
    ], length(var.shared_parameter_arns) == 0 ? [] : [
    {
      sid       = "ReadTheSharedParametersItIsGiven"
      actions   = ["ssm:GetParameter", "ssm:GetParameters"]
      resources = var.shared_parameter_arns
    },
  ])
}

module "external_secrets_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.11.0"

  name               = "${var.name}-external-secrets"
  use_name_prefix    = false
  policy_name_prefix = "${var.name}-"

  attach_custom_policy = true
  policy_statements    = local.external_secrets_statements

  associations = {
    controller = {
      cluster_name    = module.eks.cluster_name
      namespace       = "external-secrets"
      service_account = "external-secrets"
    }
  }
}

# Postgres's backups (ADR 0073): CloudNativePG runs barman-cloud in the database's own pod, under the
# service account it names after the cluster. It writes this environment's folder of the backup
# bucket, and reads it to restore.
module "postgres_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.11.0"

  name               = "${var.name}-postgres-backups"
  use_name_prefix    = false
  policy_name_prefix = "${var.name}-"

  attach_custom_policy = true
  policy_statements = [
    {
      # IfExists: barman-cloud first checks the bucket with HeadBucket, which IAM authorizes as ListBucket with
      # no prefix at all; a plain StringLike refused it (prod, 2026-11-30). A listing with any other prefix is
      # still refused; one with none shows object names, never contents.
      sid       = "ListThisEnvironmentsBackups"
      actions   = ["s3:ListBucket"]
      resources = [var.backup_bucket_arn]
      condition = [{ test = "StringLikeIfExists", variable = "s3:prefix", values = ["${var.backup_prefix}/*", var.backup_prefix] }]
    },
    {
      sid       = "FindTheBucketsRegion"
      actions   = ["s3:GetBucketLocation"]
      resources = [var.backup_bucket_arn]
    },
    {
      sid       = "ReadAndWriteThisEnvironmentsBackups"
      actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
      resources = ["${var.backup_bucket_arn}/${var.backup_prefix}/*"]
    },
  ]

  associations = {
    postgres = {
      cluster_name    = module.eks.cluster_name
      namespace       = var.postgres_namespace
      service_account = var.postgres_cluster
    }
  }
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

# Pod Identity: an IAM role a Kubernetes service account assumes through the EKS Pod Identity agent,
# with no OIDC provider and no annotation on the service account.
module "ebs_csi_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.11.0"

  name                      = "${var.name}-ebs-csi"
  use_name_prefix           = false
  policy_name_prefix        = "${var.name}-"
  attach_aws_ebs_csi_policy = true
}

# The AWS Load Balancer Controller turns the Ingresses into the one ALB (IngressGroup rarebit). It runs
# in its own namespace, as every add-on Argo CD deploys (deploy/argocd/apps/projects.yaml).
module "lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.11.0"

  name                            = "${var.name}-aws-lb-controller"
  use_name_prefix                 = false
  policy_name_prefix              = "${var.name}-"
  attach_aws_lb_controller_policy = true

  associations = {
    controller = {
      cluster_name    = module.eks.cluster_name
      namespace       = "aws-load-balancer-controller"
      service_account = "aws-load-balancer-controller"
    }
  }
}
