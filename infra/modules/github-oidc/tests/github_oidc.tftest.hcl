# `terraform test` in the module directory (make infra). The AWS provider is mocked: nothing reaches
# AWS and no credentials are needed. The trust assertions are the specification of who may take
# which role; the permission assertions say what each role may do.

mock_provider "aws" {
  override_during = plan

  mock_resource "aws_iam_openid_connect_provider" {
    defaults = {
      arn = "arn:aws:iam::000000000000:oidc-provider/token.actions.githubusercontent.com"
    }
  }
}

variables {
  github_repository    = "example-org/example-repo"
  github_owner_id      = "1001"
  github_repository_id = "2002"
  account_id           = "000000000000"
  region               = "eu-central-1"
  roles                = { pr = "gha-ci-pr", main = "gha-ci-main", tf_plan = "gha-tf-plan", teardown = "gha-teardown" }
  main_repositories    = ["rarebit/game"]
  pr_repositories      = ["rarebit/pr/game"]
  state_bucket         = "test-tfstate"
}

run "the_provider_trusts_github_actions_for_sts" {
  command = plan

  assert {
    condition     = aws_iam_openid_connect_provider.github.url == "https://token.actions.githubusercontent.com"
    error_message = "The provider is GitHub Actions' token issuer."
  }

  assert {
    condition     = aws_iam_openid_connect_provider.github.client_id_list == toset(["sts.amazonaws.com"])
    error_message = "Tokens are accepted only for the audience sts.amazonaws.com."
  }
}

run "each_role_trusts_exactly_one_kind_of_run" {
  command = plan

  assert {
    condition = alltrue([
      for k, r in aws_iam_role.this :
      length(jsondecode(r.assume_role_policy).Statement) == 1 &&
      jsondecode(r.assume_role_policy).Statement[0].Effect == "Allow" &&
      jsondecode(r.assume_role_policy).Statement[0].Action == "sts:AssumeRoleWithWebIdentity" &&
      jsondecode(r.assume_role_policy).Statement[0].Principal.Federated == "arn:aws:iam::000000000000:oidc-provider/token.actions.githubusercontent.com"
    ])
    error_message = "Each role has one trust statement: AssumeRoleWithWebIdentity, by the GitHub OIDC provider only."
  }

  assert {
    condition = alltrue([
      for k, r in aws_iam_role.this :
      keys(jsondecode(r.assume_role_policy).Statement[0].Condition) == ["StringEquals"]
    ])
    error_message = "Trust conditions use StringEquals only: no StringLike or other wildcards, so a claim must match exactly."
  }

  assert {
    condition = alltrue([
      for k, r in aws_iam_role.this :
      try(jsondecode(r.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:aud"], "") == "sts.amazonaws.com"
    ])
    error_message = "Every role requires the token's audience (aud) to be sts.amazonaws.com."
  }

  # GitHub's immutable subject: repo:<owner>@<owner-id>/<name>@<repository-id>:<context>. The
  # name-only form (repo:<owner>/<name>:...) never matches a token of this repository.
  assert {
    condition     = try(jsondecode(aws_iam_role.this["pr"].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"], "") == "repo:example-org@1001/example-repo@2002:pull_request"
    error_message = "The pr role: only pull_request runs of this repository (sub = repo:<owner>@<owner-id>/<name>@<repository-id>:pull_request)."
  }

  assert {
    condition     = try(jsondecode(aws_iam_role.this["main"].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"], "") == "repo:example-org@1001/example-repo@2002:ref:refs/heads/main"
    error_message = "The main role: only runs for the main branch of this repository (sub = repo:<owner>@<owner-id>/<name>@<repository-id>:ref:refs/heads/main)."
  }

  assert {
    condition     = try(jsondecode(aws_iam_role.this["tf_plan"].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"], "") == "repo:example-org@1001/example-repo@2002:pull_request"
    error_message = "The tf_plan role: only pull_request runs of this repository (sub = repo:<owner>@<owner-id>/<name>@<repository-id>:pull_request)."
  }

  assert {
    condition     = try(jsondecode(aws_iam_role.this["teardown"].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"], "") == "repo:example-org@1001/example-repo@2002:environment:teardown"
    error_message = "The teardown role: only jobs in this repository's GitHub environment teardown (sub = repo:<owner>@<owner-id>/<name>@<repository-id>:environment:teardown)."
  }
}

run "each_role_may_do_only_its_job" {
  command = plan

  assert {
    condition = !anytrue([
      for s in jsondecode(aws_iam_role_policy.this["pr"].policy).Statement :
      contains(flatten([s.Resource]), "arn:aws:ecr:eu-central-1:000000000000:repository/rarebit/game")
    ])
    error_message = "The pr role has no rights on a main repository."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["pr"].policy).Statement :
      s.Effect == "Allow" && contains(flatten([s.Action]), "ecr:PutImage") && s.Resource == ["arn:aws:ecr:eu-central-1:000000000000:repository/rarebit/pr/game"]
    ])
    error_message = "The pr role may push to the PR repositories."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["main"].policy).Statement :
      s.Effect == "Allow" && contains(flatten([s.Action]), "ecr:PutImage") && s.Resource == ["arn:aws:ecr:eu-central-1:000000000000:repository/rarebit/game"]
    ])
    error_message = "The main role may push to the main repositories, and only those."
  }

  assert {
    condition = !anytrue(flatten([
      for k, p in aws_iam_role_policy.this : [
        for s in jsondecode(p.policy).Statement :
        k != "teardown" && s.Effect == "Allow" && anytrue([
          for a in flatten([s.Action]) : can(regex("^(iam:|ecr:(Set|Delete|Put(Lifecycle|ImageTagMutability|Registry|ImageScanning|Replication))|ecr:\\*$|\\*$)", a))
        ])
      ]
    ]))
    error_message = "No CI role's inline policy may change IAM, repository policies, lifecycle rules, tag mutability, scanning or replication, or allow a * action (the teardown's removals are checked on their own)."
  }

  assert {
    condition = !anytrue([
      for s in jsondecode(aws_iam_role_policy.this["main"].policy).Statement :
      s.Effect == "Allow" && contains(flatten([s.Action]), "ecr:BatchDeleteImage")
    ])
    error_message = "The main role can't delete images: main images go only by the lifecycle rules."
  }

  assert {
    condition     = alltrue([for r in aws_iam_role.this : r.path == "/ci/" && r.max_session_duration == 3600])
    error_message = "The roles are under /ci/, with one-hour sessions."
  }
}

run "the_plan_role_reads_configuration_and_writes_nothing" {
  command = plan

  assert {
    condition     = aws_iam_role_policy_attachment.tf_plan_read_only.policy_arn == "arn:aws:iam::aws:policy/ReadOnlyAccess"
    error_message = "The tf_plan role reads through ReadOnlyAccess."
  }

  assert {
    condition     = alltrue([for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement : s.Effect == "Deny"])
    error_message = "The tf_plan role's inline policy only denies: it writes nothing, not even a lock (PR plans run with -lock=false)."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "*" && contains(flatten([s.Action]), "secretsmanager:GetSecretValue") && contains(flatten([s.Action]), "kms:Decrypt")
    ])
    error_message = "The tf_plan role can't read secret values: whoever opens a pull request controls the code that runs with it."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "arn:aws:ssm:*:000000000000:parameter/*" && contains(flatten([s.Action]), "ssm:GetParametersByPath")
    ])
    error_message = "The tf_plan role can't read this account's SSM parameter values; AWS's public parameters stay readable."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "*" && length(setsubtract(["account:*", "billing:*", "budgets:*", "ce:*", "invoicing:*", "payments:*", "tax:*"], flatten([s.Action]))) == 0
    ])
    error_message = "The tf_plan role can't read the account owner's contact, payment, tax or budget details, or call Cost Explorer (billed per request)."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "*" && length(setsubtract(["sqs:ReceiveMessage", "logs:StartQuery", "logs:GetLogEvents", "dynamodb:Scan", "cloudwatch:GetMetricData"], flatten([s.Action]))) == 0
    ])
    error_message = "The tf_plan role can't read data (messages, logs, table items, metrics): a plan needs configuration only."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "*" && length(setsubtract(["cloudtrail:LookupEvents", "cloudtrail:GetQueryResults"], flatten([s.Action]))) == 0
    ])
    error_message = "The tf_plan role can't read CloudTrail's event history: it holds every management call's parameters, alert addresses among them."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "*" && length(setsubtract(["eks:DescribeCluster", "eks:ListAccessEntries", "eks:DescribeAccessEntry"], flatten([s.Action]))) == 0
    ])
    error_message = "The tf_plan role can't describe a cluster or its access entries: they hold the operator's home address and IAM user."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Action == "s3:GetObject*" && try(s.NotResource, []) == ["arn:aws:s3:::test-tfstate/*"]
    ])
    error_message = "The tf_plan role reads objects only in the state bucket."
  }
}

# ADR 0161: a plan refreshes the standby page's files, which anyone can read once served; no other bucket opens.
run "the_plan_role_reads_the_public_pages_files_too" {
  command = plan

  variables {
    public_content_buckets = ["test-standby"]
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Action == "s3:GetObject*" && try(s.NotResource, []) == ["arn:aws:s3:::test-tfstate/*", "arn:aws:s3:::test-standby/*"]
    ])
    error_message = "The tf_plan role reads objects in the state bucket and the public page's bucket only."
  }
}

run "refuses_the_state_bucket_as_public_content" {
  command = plan

  variables {
    public_content_buckets = ["test-tfstate"]
  }

  expect_failures = [var.public_content_buckets]
}

# ADR 0161: once the load balancer is gone, env.sh down deletes the domain's A record to it. The teardown role may
# delete exactly that: no create or upsert, no other name or type, and no request without the keys.
run "the_teardown_role_deletes_only_the_domains_a_records" {
  command = plan

  variables {
    teardown_domain = "example.com"
  }

  assert {
    condition = [
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : s
      if anytrue([for a in flatten([s.Action]) : startswith(a, "route53:")])
      ] == [{
        Sid      = "RemoveTheDomainsRecordToProd"
        Effect   = "Allow"
        Action   = "route53:ChangeResourceRecordSets"
        Resource = "arn:aws:route53:::hostedzone/*"
        Condition = {
          "ForAllValues:StringEquals" = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = ["example.com"]
            "route53:ChangeResourceRecordSetsRecordTypes"           = ["A"]
            "route53:ChangeResourceRecordSetsActions"               = ["DELETE"]
          }
          Null = {
            "route53:ChangeResourceRecordSetsNormalizedRecordNames" = "false"
            "route53:ChangeResourceRecordSetsRecordTypes"           = "false"
            "route53:ChangeResourceRecordSetsActions"               = "false"
          }
        }
    }]
    error_message = "The teardown role's one Route 53 right: DELETE of the domain's A records, every key present (Null false: ForAllValues alone passes a request without them)."
  }
}

run "the_teardown_role_has_no_route53_rights_without_a_domain" {
  command = plan

  assert {
    condition = !anytrue(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : [
        for a in flatten([s.Action]) : startswith(a, "route53:") if s.Effect == "Allow"
      ]
    ]))
    error_message = "No domain, no Route 53 rights for the teardown role."
  }
}

run "refuses_a_teardown_domain_with_a_trailing_dot" {
  command = plan

  variables {
    teardown_domain = "example.com."
  }

  expect_failures = [var.teardown_domain]
}

run "the_teardown_role_only_removes_what_its_environment_tags_as_its_own" {
  command = plan

  assert {
    condition     = aws_iam_role_policy_attachment.teardown_read_only.policy_arn == "arn:aws:iam::aws:policy/ReadOnlyAccess"
    error_message = "The teardown role reads through ReadOnlyAccess."
  }

  # Every allowed action removes something: no create, attach, put (but its own state), run or pass role.
  assert {
    condition = alltrue(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : [
        for a in flatten([s.Action]) :
        s.Effect == "Deny" || try(s.Sid, "") == "ItsEnvironmentsState" ||
        can(regex("^[a-z0-9-]+:(Delete|Detach|Disassociate|Remove|Revoke|Release)[A-Za-z]+$|^eks:UpdateClusterConfig$|^autoscaling:UpdateAutoScalingGroup$|^sqs:SetQueueAttributes$", a))
      ]
    ]))
    error_message = "The teardown role's allowed actions only remove things (plus the API's allowed addresses, a group's size and a queue's policy)."
  }

  # Everything but IAM, which is global, only in the environment's region
  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      s.Effect == "Deny" || try(s.Sid, "") == "ItsEnvironmentsState" || alltrue([for a in flatten([s.Action]) : startswith(a, "iam:")]) ||
      try(s.Condition.StringEquals["aws:RequestedRegion"], "") == "eu-central-1"
    ])
    error_message = "Every removal outside IAM is limited to the environment's region."
  }

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Condition.NumericEquals["autoscaling:MaxSize"], "") == "0" if s.Effect == "Allow" && contains(flatten([s.Action]), "autoscaling:UpdateAutoScalingGroup")
    ])
    error_message = "An Auto Scaling group may only be emptied (MaxSize 0), never grown."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      s.Effect == "Deny" && s.Action == "s3:GetObject*" && try(s.NotResource, "") == "arn:aws:s3:::test-tfstate/prod/*"
    ])
    error_message = "The teardown role reads no object but its environment's state (not the cost alerts' state, not a backup)."
  }

  # ADR 0151: StringEquals, so a resource with no Env tag at all is refused, but for the two named
  # exceptions (the run below pins them).
  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      s.Effect == "Deny" || try(s.Sid, "") == "ItsEnvironmentsState" ||
      contains(["RemoveNetworkInterfacesItsNodesLeft", "RemoveItsClustersAddonAssociations"], try(s.Sid, "")) ||
      (try(s.Condition.StringEquals["aws:ResourceTag/Env"], "") == "prod" && !contains(keys(try(s.Condition, {})), "StringEqualsIfExists"))
    ])
    error_message = "Every removal needs the Env=prod tag (StringEquals, not IfExists), but in the two named exceptions."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Sid, "") == "ItsEnvironmentsState" && s.Effect == "Allow" && s.Resource == "arn:aws:s3:::test-tfstate/prod/*"
    ])
    error_message = "The teardown role writes only its environment's state (infra/live/prod)."
  }

  assert {
    condition = !anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      s.Effect == "Allow" && anytrue([for a in flatten([s.Action]) : can(regex("^(s3:Delete(Bucket|ObjectVersion)|ecr:|iam:(Create|Put|Attach|PassRole|Update)|.*\\*$)", a))])
    ])
    error_message = "The teardown role never deletes a bucket or an old version, touches a registry, grants IAM, or allows a wildcard action."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "*" && length(setsubtract(["budgets:*", "ce:*", "account:*"], flatten([s.Action]))) == 0
    ])
    error_message = "The teardown role can't read the account owner's details, the budgets' subscribers or Cost Explorer."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      s.Effect == "Deny" && s.Resource == "*" && contains(flatten([s.Action]), "kms:Decrypt")
    ])
    error_message = "The teardown role can't read secret values."
  }
}

# ADR 0109: with StringEqualsIfExists alone, an untagged role or policy anywhere in the account, or an
# untagged VPC in the region (its default VPC), was in reach.
run "the_teardown_role_removes_iam_only_by_its_environments_name_and_tag" {
  command = plan

  assert {
    condition = alltrue(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : [
        for a in flatten([s.Action]) : s.Resource == [
          "arn:aws:iam::000000000000:role/rarebit-prod-*",
          "arn:aws:iam::000000000000:policy/rarebit-prod-*",
          "arn:aws:iam::000000000000:instance-profile/rarebit-prod-*",
          "arn:aws:iam::000000000000:instance-profile/karpenter/eu-central-1/rarebit-prod/*",
        ] if s.Effect == "Allow" && startswith(a, "iam:")
      ]
    ]))
    error_message = "Every IAM removal names its resources: the environment's roles, policies and instance profiles (rarebit-prod-*) and Karpenter's instance profiles for its cluster, never *."
  }

  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      keys(s.Condition) == ["StringEquals"] && s.Condition.StringEquals == { "aws:ResourceTag/Env" = "prod" }
      if s.Effect == "Allow" && anytrue([for a in flatten([s.Action]) : startswith(a, "iam:")])
    ])
    error_message = "IAM removals need the Env=prod tag too (StringEquals, not IfExists): a role named like prod but tagged as another environment is refused."
  }

  assert {
    condition = length(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      [for a in flatten([s.Action]) : a if startswith(a, "iam:")] if s.Effect == "Allow"
    ])) == 7
    error_message = "All seven IAM removal verbs are still allowed (the destroy of prod/eks and prod/network needs them)."
  }
}

run "the_teardown_role_removes_the_network_only_when_its_tagged" {
  command = plan

  assert {
    condition = alltrue(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : [
        for a in ["ec2:DeleteVpc", "ec2:DeleteSubnet", "ec2:DeleteInternetGateway", "ec2:DetachInternetGateway"] :
        !contains(keys(try(s.Condition, {})), "StringEqualsIfExists") &&
        try(s.Condition.StringEquals["aws:ResourceTag/Env"], "") == "prod" &&
        try(s.Condition.StringEquals["aws:RequestedRegion"], "") == "eu-central-1"
        if s.Effect == "Allow" && contains(flatten([s.Action]), a)
      ]
    ]))
    error_message = "A VPC, subnet or internet gateway is removed only if it's tagged Env=prod (StringEquals, not IfExists), in the environment's region: never the region's untagged default VPC."
  }

  assert {
    condition = length(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : [
        for a in flatten([s.Action]) : a if contains(["ec2:DeleteVpc", "ec2:DeleteSubnet", "ec2:DeleteInternetGateway", "ec2:DetachInternetGateway"], a)
      ] if s.Effect == "Allow"
    ])) == 4
    error_message = "The four network removals are each allowed once (the destroy of prod/network needs them)."
  }
}

# ADR 0151: an untagged resource passed every removal but the network's and IAM's. Now only two kinds
# may lack the tag, each in its own statement, for exactly the calls and resources that need it.
run "the_teardown_role_needs_the_tag_but_in_two_narrow_exceptions" {
  command = plan

  assert {
    condition = toset([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      s.Sid if contains(keys(try(s.Condition, {})), "StringEqualsIfExists")
    ]) == toset(["RemoveNetworkInterfacesItsNodesLeft", "RemoveItsClustersAddonAssociations"])
    error_message = "Only the two named exceptions use StringEqualsIfExists."
  }

  # The network interfaces the VPC CNI made: delete or detach one, in the region, nothing else.
  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Sid, "") == "RemoveNetworkInterfacesItsNodesLeft" && s.Effect == "Allow" &&
      s.Action == ["ec2:DeleteNetworkInterface", "ec2:DetachNetworkInterface"] &&
      s.Resource == "arn:aws:ec2:eu-central-1:000000000000:network-interface/*" &&
      s.Condition == {
        StringEqualsIfExists = { "aws:ResourceTag/Env" = "prod" }
        StringEquals         = { "aws:RequestedRegion" = "eu-central-1" }
      }
    ])
    error_message = "The network interface exception allows only DeleteNetworkInterface and DetachNetworkInterface, on network interfaces in the region, refusing another environment's tag."
  }

  # The add-on's Pod Identity association: in the environment's cluster only.
  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Sid, "") == "RemoveItsClustersAddonAssociations" && s.Effect == "Allow" &&
      s.Action == ["eks:DeleteAddon", "eks:DeletePodIdentityAssociation"] &&
      s.Resource == "arn:aws:eks:eu-central-1:000000000000:podidentityassociation/rarebit-prod/*" &&
      s.Condition == {
        StringEqualsIfExists = { "aws:ResourceTag/Env" = "prod" }
        StringEquals         = { "aws:RequestedRegion" = "eu-central-1" }
      }
    ])
    error_message = "The add-on association exception allows only DeleteAddon and DeletePodIdentityAssociation, on the Pod Identity associations of the environment's cluster, refusing another environment's tag."
  }

  # The NAT instance's group is emptied only if it's tagged: infra/modules/network tags it.
  assert {
    condition = alltrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Condition.StringEquals["aws:ResourceTag/Env"], "") == "prod" &&
      !contains(keys(try(s.Condition, {})), "StringEqualsIfExists")
      if s.Effect == "Allow" && anytrue([for a in flatten([s.Action]) : startswith(a, "autoscaling:")])
    ])
    error_message = "Every Auto Scaling call needs the Env=prod tag (StringEquals): an untagged group is refused."
  }

  # EKS by the cluster's name too: every EKS resource's ARN starts with its cluster's name.
  assert {
    condition = alltrue(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : [
        for r in flatten([s.Resource]) :
        r == "arn:aws:eks:eu-central-1:000000000000:cluster/rarebit-prod" ||
        can(regex("^arn:aws:eks:eu-central-1:000000000000:(nodegroup|addon|access-entry|podidentityassociation)/rarebit-prod/\\*$", r))
      ] if s.Effect == "Allow" && anytrue([for a in flatten([s.Action]) : startswith(a, "eks:")])
    ]))
    error_message = "Every EKS removal names the environment's cluster (rarebit-prod) in its resources, never *."
  }

  assert {
    condition = length(distinct(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      [for a in flatten([s.Action]) : a if startswith(a, "eks:")] if s.Effect == "Allow"
    ]))) == 7
    error_message = "All seven EKS calls are still allowed (the destroy of prod/eks and the runner's API address need them)."
  }

  assert {
    condition = length(flatten([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement : [
        for a in flatten([s.Action]) : a if startswith(a, "eks:")
      ] if s.Effect == "Allow" && s.Resource == "*"
    ])) == 0
    error_message = "No EKS call is allowed on every resource."
  }
}

run "the_teardown_role_follows_its_environments_name" {
  command = plan

  variables {
    teardown_env  = "dev"
    teardown_name = "rarebit-dev"
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Sid, "") == "RemoveItsEnvironmentsRoles" &&
      contains(s.Resource, "arn:aws:iam::000000000000:role/rarebit-dev-*") &&
      contains(s.Resource, "arn:aws:iam::000000000000:instance-profile/karpenter/eu-central-1/rarebit-dev/*") &&
      s.Condition.StringEquals["aws:ResourceTag/Env"] == "dev"
    ])
    error_message = "The IAM removals follow teardown_name and teardown_env."
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Sid, "") == "RemoveItsEnvironmentsCluster" &&
      contains(s.Resource, "arn:aws:eks:eu-central-1:000000000000:cluster/rarebit-dev") &&
      contains(s.Resource, "arn:aws:eks:eu-central-1:000000000000:nodegroup/rarebit-dev/*") &&
      s.Condition.StringEquals["aws:ResourceTag/Env"] == "dev"
      ]) && anytrue([
      for s in jsondecode(aws_iam_role_policy.this["teardown"].policy).Statement :
      try(s.Sid, "") == "RemoveItsClustersAddonAssociations" &&
      s.Resource == "arn:aws:eks:eu-central-1:000000000000:podidentityassociation/rarebit-dev/*"
    ])
    error_message = "The EKS removals follow teardown_name and teardown_env."
  }
}

run "rejects_a_teardown_name_with_a_wildcard" {
  command = plan

  variables {
    teardown_name = "rarebit-*-prod"
  }

  expect_failures = [var.teardown_name]
}

run "rejects_a_teardown_name_of_another_environment" {
  command = plan

  variables {
    teardown_name = "rarebit-dev"
  }

  expect_failures = [var.teardown_name]
}

run "the_teardown_role_never_takes_down_global" {
  command = plan

  variables {
    teardown_env = "global"
  }

  expect_failures = [var.teardown_env]
}

run "the_plan_role_cant_read_private_state" {
  command = plan

  variables {
    private_state_prefixes = ["_global/cost-alerts"]
  }

  assert {
    condition = anytrue([
      for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement :
      s.Effect == "Deny" && s.Action == "s3:GetObject*" && try(s.Resource, []) == [
        "arn:aws:s3:::test-tfstate/_global/cost-alerts/*",
        "arn:aws:s3:::test-tfstate/env:/*/_global/cost-alerts/*",
      ]
    ])
    error_message = "The tf_plan role can't read the state of a unit whose state holds personal data, in any workspace."
  }
}

run "rejects_a_private_state_prefix_with_a_slash_or_wildcard" {
  command = plan

  variables {
    private_state_prefixes = ["/_global/cost-alerts", "_global/*"]
  }

  expect_failures = [var.private_state_prefixes]
}

run "no_private_state_statement_without_private_units" {
  command = plan

  assert {
    condition     = !anytrue([for s in jsondecode(aws_iam_role_policy.this["tf_plan"].policy).Statement : try(s.Sid, "") == "NoPrivateState"])
    error_message = "With no private units, the policy has no empty NoPrivateState statement (AWS refuses one without a resource)."
  }
}

run "each_role_has_exactly_its_policies" {
  command = plan

  assert {
    condition     = alltrue([for k, e in aws_iam_role_policies_exclusive.this : e.policy_names == toset(["permissions"])])
    error_message = "Each role has exactly one inline policy, permissions: anything added outside Terraform shows up in the plan."
  }

  assert {
    condition = (
      aws_iam_role_policy_attachments_exclusive.this["tf_plan"].policy_arns == toset(["arn:aws:iam::aws:policy/ReadOnlyAccess"]) &&
      aws_iam_role_policy_attachments_exclusive.this["teardown"].policy_arns == toset(["arn:aws:iam::aws:policy/ReadOnlyAccess"]) &&
      length(aws_iam_role_policy_attachments_exclusive.this["pr"].policy_arns) == 0 &&
      length(aws_iam_role_policy_attachments_exclusive.this["main"].policy_arns) == 0
    )
    error_message = "Only the tf_plan and teardown roles have a managed policy (ReadOnlyAccess); a managed policy attached outside Terraform shows up in the plan."
  }
}

run "rejects_a_missing_role" {
  command = plan

  variables {
    roles = { pr = "gha-ci-pr", main = "gha-ci-main", tf_plan = "gha-tf-plan" }
  }

  expect_failures = [var.roles]
}

run "rejects_an_extra_role" {
  command = plan

  variables {
    roles = { pr = "gha-ci-pr", main = "gha-ci-main", tf_plan = "gha-tf-plan", teardown = "gha-teardown", apply = "gha-tf-apply" }
  }

  expect_failures = [var.roles]
}

run "rejects_an_invalid_account_id" {
  command = plan

  variables {
    account_id = ""
  }

  expect_failures = [var.account_id]
}

run "rejects_a_repository_without_its_owner" {
  command = plan

  variables {
    github_repository = "example-repo"
  }

  expect_failures = [var.github_repository]
}

run "rejects_non_numeric_github_ids" {
  command = plan

  variables {
    github_owner_id      = "example-org"
    github_repository_id = ""
  }

  expect_failures = [var.github_owner_id, var.github_repository_id]
}

run "rejects_a_role_path_without_slashes" {
  command = plan

  variables {
    role_path = "ci"
  }

  expect_failures = [var.role_path]
}

run "rejects_an_empty_repository_list" {
  command = plan

  variables {
    main_repositories = []
  }

  expect_failures = [var.main_repositories]
}

run "rejects_a_repository_that_is_both_main_and_pr" {
  command = plan

  variables {
    pr_repositories = ["rarebit/pr/game", "rarebit/game"]
  }

  expect_failures = [var.pr_repositories]
}
