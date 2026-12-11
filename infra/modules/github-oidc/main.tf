# GitHub Actions reaches AWS with short-lived credentials and no stored keys (ADR 0038; CLAUDE.md →
# Rules, rule 5). Each workflow run gets a token signed by GitHub's OIDC issuer; STS trades it
# (AssumeRoleWithWebIdentity) for a role's credentials, valid for one hour. Which runs may take
# which role is decided by the token's claims, in each role's trust policy.

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # No thumbprint_list: AWS verifies this issuer's certificate against its own trusted CAs.

  # Every CI job's way into AWS (ADR 0037: _global modules guard what matters).
  lifecycle {
    prevent_destroy = true
  }
}

locals {
  ecr_repository_arn   = "arn:aws:ecr:${var.region}:${var.account_id}:repository"
  main_repository_arns = [for name in var.main_repositories : "${local.ecr_repository_arn}/${name}"]
  pr_repository_arns   = [for name in var.pr_repositories : "${local.ecr_repository_arn}/${name}"]

  # The repository as GitHub writes it in the token's sub: owner@owner-id/name@repository-id.
  # GitHub's immutable subject (the default for repositories created after 2026-07-15) adds the
  # numeric IDs, so whoever takes over the name of a deleted or renamed repository doesn't get the roles.
  github_subject = format("%s@%s/%s@%s",
    split("/", var.github_repository)[0], var.github_owner_id,
    split("/", var.github_repository)[1], var.github_repository_id,
  )

  # Which workflow runs may take each role: the token must be issued for STS (aud) and come from
  # exactly this repository and event or branch (sub). StringEquals, never StringLike: a wildcard
  # would let another branch, or a pull request, act as main.
  trust_conditions = {
    pr = {
      StringEquals = {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        "token.actions.githubusercontent.com:sub" = "repo:${local.github_subject}:pull_request"
      }
    }
    main = {
      StringEquals = {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        "token.actions.githubusercontent.com:sub" = "repo:${local.github_subject}:ref:refs/heads/main"
      }
    }
    tf_plan = {
      StringEquals = {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        "token.actions.githubusercontent.com:sub" = "repo:${local.github_subject}:pull_request"
      }
    }
    # Only a job that runs in the GitHub environment named here, whose deployment rule admits main only
    # (a repository setting, docs/runbooks/eks.md): a pull request's code can't reach it (ADR 0075).
    teardown = {
      StringEquals = {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        "token.actions.githubusercontent.com:sub" = "repo:${local.github_subject}:environment:${var.teardown_github_environment}"
      }
    }
  }

  ecr_pull = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:DescribeImages", "ecr:GetDownloadUrlForLayer"]
  ecr_push = ["ecr:CompleteLayerUpload", "ecr:InitiateLayerUpload", "ecr:PutImage", "ecr:UploadLayerPart"]

  # ecr:GetAuthorizationToken has no resource-level permissions: it logs in to the registry, and
  # which repositories the login may touch is decided by the statements after it.
  ecr_login = {
    Sid      = "EcrLogin"
    Effect   = "Allow"
    Action   = "ecr:GetAuthorizationToken"
    Resource = "*"
  }

  # What ReadOnlyAccess would give away, denied to both roles built on it (tf_plan and teardown): their
  # code runs from this repository's branches, and its logs are public. read_denies(eks) leaves out the
  # cluster reads when eks is false: the teardown needs them to reach the cluster it takes down.
  secret_denies = [
    {
      Sid      = "NoSecretValues"
      Effect   = "Deny"
      Action   = ["kms:Decrypt", "secretsmanager:GetSecretValue"]
      Resource = "*"
    },
    {
      # This account's parameters only: AWS's public ones (EKS AMI IDs, say) stay readable.
      Sid      = "NoParameterValues"
      Effect   = "Deny"
      Action   = ["ssm:GetParameter", "ssm:GetParameterHistory", "ssm:GetParameters", "ssm:GetParametersByPath"]
      Resource = "arn:aws:ssm:*:${var.account_id}:parameter/*"
    },
    {
      # The account owner's contact, payment and tax details, the budgets' and anomaly alerts'
      # subscribers, and Cost Explorer, which bills every request.
      Sid    = "NoAccountOrBillingData"
      Effect = "Deny"
      Action = [
        "account:*",
        "aws-portal:*",
        "billing:*",
        "budgets:*",
        "ce:*",
        "cur:*",
        "freetier:*",
        "invoicing:*",
        "payments:*",
        "support:*",
        "tax:*",
      ]
      Resource = "*"
    },
  ]
  # Data, not configuration: a plan or a destroy never needs it. Some of these bill per request
  # (GetMetricData, StartQuery) or change state (ReceiveMessage hides a message from its consumer).
  # CloudTrail's event history holds the parameters of every management call, an alert subscription's
  # address among them, and the callers' source addresses (ADR 0042).
  data_reads = [
    "cloudtrail:GetQueryResults",
    "cloudtrail:LookupEvents",
    "cloudwatch:GetMetricData",
    "cloudwatch:GetMetricWidgetImage",
    "dynamodb:BatchGetItem",
    "dynamodb:GetItem",
    "dynamodb:GetRecords",
    "dynamodb:PartiQLSelect",
    "dynamodb:Query",
    "dynamodb:Scan",
    "ec2:GetConsoleOutput",
    "ec2:GetConsoleScreenshot",
    "ec2:GetPasswordData",
    "kinesis:GetRecords",
    "kinesis:GetShardIterator",
    "logs:FilterLogEvents",
    "logs:GetLogEvents",
    "logs:GetLogRecord",
    "logs:GetQueryResults",
    "logs:StartLiveTail",
    "logs:StartQuery",
    "sqs:ReceiveMessage",
  ]
  # A cluster's description holds its API's allowed addresses (an operator's home address), and its
  # access entries name people's IAM users (ADR 0047)
  cluster_reads = ["eks:DescribeAccessEntry", "eks:DescribeCluster", "eks:ListAccessEntries"]
  bucket_denies = [
    {
      # Objects in any bucket but the state bucket and those whose files anyone can read anyway (the standby
      # page's, ADR 0161: a plan refreshes them): backups and data stay out of reach.
      Sid    = "NoObjectsButState"
      Effect = "Deny"
      Action = "s3:GetObject*"
      NotResource = concat(
        ["arn:aws:s3:::${var.state_bucket}/*"],
        [for b in var.public_content_buckets : "arn:aws:s3:::${b}/*"],
      )
    },
    {
      Sid       = "OnlyThisAccountsBuckets"
      Effect    = "Deny"
      Action    = "s3:*"
      Resource  = "*"
      Condition = { StringNotEquals = { "s3:ResourceAccount" = var.account_id } }
    },
  ]

  # What the teardown takes down: every resource of the environment, as Terraform's destroy and the
  # controllers' cleanup need, and nothing tagged as anything else (ADRs 0075, 0109, 0151). The verbs only
  # remove; none creates, attaches, passes a role or writes data. Every resource these act on carries the
  # environment's tag, so they need it (StringEquals, not IfExists): the units' resources take it from the
  # provider's default_tags, and the NAT instance's Auto Scaling group, which default_tags don't reach,
  # from infra/modules/network. A route table association or a rule inside a security group isn't a
  # resource of its own: the call is checked against the route table, the subnet or the security group,
  # which are tagged. Only two kinds of resource the units don't make themselves may lack the tag; each
  # has its own narrow statement in the policy below.
  teardown_verbs = [
    "autoscaling:DeleteAutoScalingGroup",
    "autoscaling:DeleteLifecycleHook",
    "autoscaling:DeleteTags",
    "ec2:DeleteLaunchTemplate",
    "ec2:DeleteRoute",
    "ec2:DeleteRouteTable",
    "ec2:DeleteSecurityGroup",
    "ec2:DeleteTags",
    "ec2:DeleteVpcEndpoints",
    "ec2:DetachNetworkInterface", # checked against the instance too: the NAT instance, tagged at launch
    "ec2:DisassociateAddress",
    "ec2:DisassociateRouteTable",
    "ec2:ReleaseAddress",
    "ec2:RevokeSecurityGroupEgress",
    "ec2:RevokeSecurityGroupIngress",
    "events:DeleteRule",
    "events:RemoveTargets",
    "sqs:DeleteQueue",
    "sqs:SetQueueAttributes", # deleting a queue policy (Karpenter's) sets the queue's Policy to empty
    "ssm:DeleteParameter",
    "ssm:DeleteParameters",
  ]

  # EKS's part, by the cluster's name as well as its tag: every EKS resource's ARN starts with its
  # cluster's name, so the role reaches its environment's cluster, node groups, add-ons, access entries
  # and Pod Identity associations, and nothing in another cluster, tagged or not.
  teardown_eks_resources = [
    "arn:aws:eks:${var.region}:${var.account_id}:cluster/${var.teardown_name}",
    "arn:aws:eks:${var.region}:${var.account_id}:nodegroup/${var.teardown_name}/*",
    "arn:aws:eks:${var.region}:${var.account_id}:addon/${var.teardown_name}/*",
    "arn:aws:eks:${var.region}:${var.account_id}:access-entry/${var.teardown_name}/*",
    "arn:aws:eks:${var.region}:${var.account_id}:podidentityassociation/${var.teardown_name}/*",
  ]
  teardown_eks_verbs = [
    "eks:DeleteAccessEntry",
    "eks:DeleteAddon",
    "eks:DeleteCluster",
    "eks:DeleteNodegroup",
    "eks:DeletePodIdentityAssociation",
    "eks:DisassociateAccessPolicy",
    "eks:UpdateClusterConfig", # adds the runner's own address to the API's allowed ones, for kubectl
  ]

  # The network itself: the VPC, its subnets and its internet gateway. The environment's network unit
  # tags each one (provider default_tags), so these need the Env tag, not IfExists: an untagged VPC (a
  # region's default VPC) or subnet is out of reach (ADR 0109).
  teardown_network_verbs = [
    "ec2:DeleteInternetGateway",
    "ec2:DeleteSubnet",
    "ec2:DeleteVpc",
    "ec2:DetachInternetGateway",
  ]

  # IAM's part of the teardown, apart: IAM is global, so its calls carry no region to check. They need
  # the environment's name as well as its tag (ADR 0109): every role, policy and instance profile its
  # units make is named <name>-... at IAM's root path, and Karpenter puts the instance profiles it makes
  # under /karpenter/<region>/<cluster>/. The account's other roles (the CI roles, AWS's service roles)
  # are out of reach by name, tagged or not.
  teardown_iam_resources = [
    "arn:aws:iam::${var.account_id}:role/${var.teardown_name}-*",
    "arn:aws:iam::${var.account_id}:policy/${var.teardown_name}-*",
    "arn:aws:iam::${var.account_id}:instance-profile/${var.teardown_name}-*",
    "arn:aws:iam::${var.account_id}:instance-profile/karpenter/${var.region}/${var.teardown_name}/*",
  ]
  teardown_iam_verbs = [
    "iam:DeleteInstanceProfile",
    "iam:DeletePolicy",
    "iam:DeletePolicyVersion",
    "iam:DeleteRole",
    "iam:DeleteRolePolicy",
    "iam:DetachRolePolicy",
    "iam:RemoveRoleFromInstanceProfile",
  ]

  # What each role may do. No CI role but the teardown gets rights on IAM, and the teardown's only
  # remove what's tagged as its environment's. None gets rights on lifecycle rules, repository
  # policies, tag mutability or registry scanning.
  permissions = {
    # Pull request builds push and read PR images, and delete a PR's images when it closes.
    pr = jsonencode({
      Version = "2012-10-17"
      Statement = [
        local.ecr_login,
        {
          Sid      = "PushPrImages"
          Effect   = "Allow"
          Action   = concat(local.ecr_pull, local.ecr_push, ["ecr:BatchDeleteImage"])
          Resource = local.pr_repository_arns
        },
      ]
    })

    # main's builds push and read main images. No delete: main images go only by the lifecycle rules.
    main = jsonencode({
      Version = "2012-10-17"
      Statement = [
        local.ecr_login,
        {
          Sid      = "PushMainImages"
          Effect   = "Allow"
          Action   = concat(local.ecr_pull, local.ecr_push)
          Resource = local.main_repository_arns
        },
      ]
    })

    # Pull request plans read through ReadOnlyAccess (attached below) and write nothing: they run
    # with -lock=false (ADR 0038). Whoever opens a pull request controls the code that runs with this
    # role, and the repository's logs are public, so the role is denied what ReadOnlyAccess would
    # otherwise give away.
    tf_plan = jsonencode({
      Version = "2012-10-17"
      Statement = concat(
        local.secret_denies,
        [{
          Sid      = "NoDataReads"
          Effect   = "Deny"
          Action   = concat(local.data_reads, local.cluster_reads)
          Resource = "*"
        }],
        local.bucket_denies,
        # State that holds personal data (the alert address): pull request plans can't read it, in the
        # default workspace or any other (env:/<workspace>/<key>), and the plan workflow must skip
        # those units (ADR 0042, #62).
        length(var.private_state_prefixes) == 0 ? [] : [{
          Sid    = "NoPrivateState"
          Effect = "Deny"
          Action = "s3:GetObject*"
          Resource = flatten([for p in var.private_state_prefixes : [
            "arn:aws:s3:::${var.state_bucket}/${p}/*",
            "arn:aws:s3:::${var.state_bucket}/env:/*/${p}/*",
          ]])
      }])
    })

    # The nightly teardown (ADR 0075) reads through ReadOnlyAccess too, with the same denies but the
    # cluster's description and access entries: it masks the addresses and names they hold in its log
    # before anything else runs (.github/workflows/teardown.yml). It writes only its environment's
    # state, and removes only what that environment's tags mark as its own: in IAM, only what also
    # carries the environment's name.
    teardown = jsonencode({
      Version = "2012-10-17"
      Statement = concat(
        local.secret_denies,
        [{
          Sid      = "NoDataReads"
          Effect   = "Deny"
          Action   = local.data_reads
          Resource = "*"
        }],
        [
          {
            # Its environment's state only: not another unit's (the cost alerts' address), not a backup.
            Sid         = "NoObjectsButItsEnvironmentsState"
            Effect      = "Deny"
            Action      = "s3:GetObject*"
            NotResource = "arn:aws:s3:::${var.state_bucket}/${var.teardown_env}/*"
          },
          local.bucket_denies[1],
          {
            Sid    = "ItsEnvironmentsState"
            Effect = "Allow"
            Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
            # The units' state and their lockfiles (<key>.tflock), in the default workspace
            Resource = "arn:aws:s3:::${var.state_bucket}/${var.teardown_env}/*"
          },
          {
            Sid      = "RemoveWhatItsEnvironmentTagsAsItsOwn"
            Effect   = "Allow"
            Action   = local.teardown_verbs
            Resource = "*"
            Condition = {
              StringEquals = {
                "aws:ResourceTag/Env" = var.teardown_env
                # The environment's region only
                "aws:RequestedRegion" = var.region
              }
            }
          },
          {
            Sid      = "RemoveItsEnvironmentsCluster"
            Effect   = "Allow"
            Action   = local.teardown_eks_verbs
            Resource = local.teardown_eks_resources
            Condition = {
              StringEquals = {
                "aws:ResourceTag/Env" = var.teardown_env
                "aws:RequestedRegion" = var.region
              }
            }
          },
          {
            # Exception: network interfaces the nodes left behind. The VPC CNI makes a node's extra
            # interfaces and tags them with its own keys (the cluster's and the node's), not the
            # environment's; one still there when Terraform deletes its subnet or security group is
            # removed by the AWS provider first, or the destroy stops there. So no Env tag passes, in the
            # region only, and another environment's tag is refused. An interface in use can't be
            # deleted, and detaching it needs its instance tagged as the environment's (above).
            Sid      = "RemoveNetworkInterfacesItsNodesLeft"
            Effect   = "Allow"
            Action   = ["ec2:DeleteNetworkInterface", "ec2:DetachNetworkInterface"]
            Resource = "arn:aws:ec2:${var.region}:${var.account_id}:network-interface/*"
            Condition = {
              StringEqualsIfExists = { "aws:ResourceTag/Env" = var.teardown_env }
              StringEquals         = { "aws:RequestedRegion" = var.region }
            }
          },
          {
            # Exception: the Pod Identity association EKS makes for an add-on (the EBS CSI driver's,
            # infra/modules/eks). EKS creates it from the add-on's settings, so its tags aren't
            # Terraform's, and deleting the add-on deletes it under the caller's own rights. In the
            # environment's cluster only (its ARN names the cluster); another environment's tag is refused.
            Sid      = "RemoveItsClustersAddonAssociations"
            Effect   = "Allow"
            Action   = ["eks:DeleteAddon", "eks:DeletePodIdentityAssociation"]
            Resource = "arn:aws:eks:${var.region}:${var.account_id}:podidentityassociation/${var.teardown_name}/*"
            Condition = {
              StringEqualsIfExists = { "aws:ResourceTag/Env" = var.teardown_env }
              StringEquals         = { "aws:RequestedRegion" = var.region }
            }
          },
          {
            Sid      = "RemoveItsEnvironmentsNetwork"
            Effect   = "Allow"
            Action   = local.teardown_network_verbs
            Resource = "*"
            Condition = {
              StringEquals = {
                "aws:ResourceTag/Env" = var.teardown_env
                "aws:RequestedRegion" = var.region
              }
            }
          },
          {
            Sid       = "RemoveItsEnvironmentsRoles"
            Effect    = "Allow"
            Action    = local.teardown_iam_verbs
            Resource  = local.teardown_iam_resources
            Condition = { StringEquals = { "aws:ResourceTag/Env" = var.teardown_env } }
          },
          {
            # Terraform empties an Auto Scaling group (the NAT instance's) before it deletes it: only ever to
            # zero, so the role can't use the call to start instances.
            Sid      = "EmptyItsEnvironmentsGroups"
            Effect   = "Allow"
            Action   = "autoscaling:UpdateAutoScalingGroup"
            Resource = "*"
            Condition = {
              StringEquals = {
                "aws:ResourceTag/Env" = var.teardown_env
                "aws:RequestedRegion" = var.region
              }
              NumericEquals = { "autoscaling:MaxSize" = "0" }
            }
          },
        ],
        # Once the load balancer is gone, env.sh down deletes the domain's A record to it, so the standby page
        # answers alone (ADR 0161). Deletes of that one name and type only: never a create or a change, so never
        # the domain to anywhere else. Route 53 has no key for the set identifier, so the standby page's own
        # SECONDARY is within reach too: env.sh never deletes it, and its unit's next plan would show it missing.
        # Records carry no tags, and Route 53 is global: the conditions name the record instead.
        # Null: with a key missing from the request, ForAllValues would match nothing and pass.
        var.teardown_domain == "" ? [] : [{
          Sid      = "RemoveTheDomainsRecordToProd"
          Effect   = "Allow"
          Action   = "route53:ChangeResourceRecordSets"
          Resource = "arn:aws:route53:::hostedzone/*"
          Condition = {
            "ForAllValues:StringEquals" = {
              "route53:ChangeResourceRecordSetsNormalizedRecordNames" = [var.teardown_domain]
              "route53:ChangeResourceRecordSetsRecordTypes"           = ["A"]
              "route53:ChangeResourceRecordSetsActions"               = ["DELETE"]
            }
            Null = {
              "route53:ChangeResourceRecordSetsNormalizedRecordNames" = "false"
              "route53:ChangeResourceRecordSetsRecordTypes"           = "false"
              "route53:ChangeResourceRecordSetsActions"               = "false"
            }
          }
        }],
      )
    })
  }

  descriptions = {
    pr       = "GitHub Actions, pull requests: push PR images (ADR 0038)"
    main     = "GitHub Actions, main: push main images (ADR 0038)"
    tf_plan  = "GitHub Actions, pull requests: terraform plan, read-only (ADR 0038)"
    teardown = "GitHub Actions, environment teardown: take the environment down (ADR 0075)"
  }

  # The roles that read through AWS's ReadOnlyAccess
  read_only_roles = ["tf_plan", "teardown"]
}

resource "aws_iam_role" "this" {
  for_each = var.roles

  name                 = each.value
  path                 = var.role_path
  description          = local.descriptions[each.key]
  max_session_duration = 3600

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "GitHubActions"
        Effect    = "Allow"
        Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
        Action    = "sts:AssumeRoleWithWebIdentity"
        Condition = local.trust_conditions[each.key]
      },
    ]
  })

  # CI's access to AWS. Renaming a role or changing its path replaces it, so that's a reviewed change
  # that lifts this first (ADR 0037).
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_iam_role_policy" "this" {
  for_each = aws_iam_role.this

  name   = "permissions"
  role   = each.value.id
  policy = local.permissions[each.key]
}

resource "aws_iam_role_policy_attachment" "tf_plan_read_only" {
  role       = aws_iam_role.this["tf_plan"].id
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

resource "aws_iam_role_policy_attachment" "teardown_read_only" {
  role       = aws_iam_role.this["teardown"].id
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# Each role has exactly these policies. An inline or managed policy added outside Terraform (in the
# console, say) shows up in the next plan, and the next apply removes it.
resource "aws_iam_role_policies_exclusive" "this" {
  for_each = aws_iam_role.this

  role_name    = each.value.name
  policy_names = [aws_iam_role_policy.this[each.key].name]
}

resource "aws_iam_role_policy_attachments_exclusive" "this" {
  for_each = aws_iam_role.this

  role_name   = each.value.name
  policy_arns = contains(local.read_only_roles, each.key) ? ["arn:aws:iam::aws:policy/ReadOnlyAccess"] : []
}
