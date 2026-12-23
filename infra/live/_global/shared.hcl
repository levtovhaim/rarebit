# Names that more than one _global unit needs, so they're written once.
locals {
  # The services whose images were in ECR until they moved to GitHub's container registry (ADR 0185). Nothing pushes
  # to or pulls from these repositories any more, and a new service isn't added here: they stay until a person empties
  # and removes them (docs/runbooks/ecr.md).
  image_services = ["validator", "game", "web", "bots", "ingest"]

  # Their image repositories, name => kind: rarebit/<name> for main's images, rarebit/pr/<name> for pull
  # requests' (ADR 0036). The ecr unit creates them; the github-oidc unit gives the CI roles push rights on them.
  ecr_repositories = merge(
    { for name in local.image_services : "rarebit/${name}" => "main" },
    { for name in local.image_services : "rarebit/pr/${name}" => "pr" },
  )

  # The CI roles (ADR 0038), under one IAM path. The github-oidc unit creates them; the ecr unit's
  # repository policies name them.
  ci_role_path = "/ci/"
  ci_roles = {
    pr       = "gha-ci-pr"    # pull requests: push PR images
    main     = "gha-ci-main"  # main: push main images
    tf_plan  = "gha-tf-plan"  # pull requests: terraform plan, read-only
    teardown = "gha-teardown" # environment teardown: take prod down at night (ADR 0075)
  }

  # Units whose state holds personal data, or whose plan reads what the pull request plan role is denied:
  # that role may not read their state, and the plan workflow must skip them (ADR 0042, #62). List a unit
  # here and apply github-oidc before the unit's first apply.
  #   _global/alerting: its plan reads the parameters' values to refresh them (denied to the role), and
  #     needs the URLs themselves, which only the person applying has (ADR 0110)
  #   _global/cost-alerts: the alert address
  #   _global/teardown-trigger: as _global/alerting, with the GitHub App's key (ADR 0118)
  #   prod/eks: the operator's home address (the API's allowed /32) and IAM user (its access entry)
  #   prod/gitops: its plan reads the cluster's description and prod/eks's outputs (ADR 0070)
  private_state_units = ["_global/alerting", "_global/cost-alerts", "_global/teardown-trigger", "prod/eks", "prod/gitops"]

  # Where Alertmanager's notifications go (ADR 0110): SecureString parameters that the _global/alerting
  # unit writes, prod's External Secrets role may read by these exact names (prod/eks), and the
  # ExternalSecrets in deploy/platform/external-secrets-config name (deploy/test/render.sh checks they match).
  alerting_parameters = {
    slack_webhook_url = "/rarebit/global/alerting/slack-webhook-url"
    heartbeat_url     = "/rarebit/global/alerting/heartbeat-url"
  }

  # The GitHub App that lets prod start its own nightly teardown (ADR 0118): SecureString parameters that the
  # _global/teardown-trigger unit writes, prod's External Secrets role may read by these exact names
  # (prod/eks), and the ExternalSecret in deploy/platform/teardown-trigger names (deploy/test/render.sh checks).
  teardown_trigger_parameters = {
    app_id      = "/rarebit/global/teardown-trigger/app-id"
    private_key = "/rarebit/global/teardown-trigger/private-key"
  }

  # The domain players open the game at (ADR 0125). Its hosted zone and certificate (_global/dns) and the standby
  # page (_global/standby-page) are named after it, for as long as those two units exist. Whether prod on AWS
  # answers for it is prod_domain's to say.
  domain = "tiktakot.app"

  # The domain prod on AWS serves the game at (ADR 0186). Empty, the default: the game is on the load balancer's own
  # address over HTTP, and neither an up nor a down reads or writes a DNS record, so another server can answer for
  # the domain above. Set to that domain (docs/runbooks/aws-on-demand.md → Go back to AWS): prod's gitops unit puts
  # it on the cluster, where it becomes the Ingresses' host, with HTTPS, a redirect from HTTP and HSTS;
  # platform/env.sh points its record at each new load balancer; and the teardown role may delete that record.
  prod_domain = ""

  # The repository on GitHub whose workflows may take these roles, with the numeric IDs GitHub puts
  # in its tokens' sub (immutable subject, ADR 0038). They're public: gh api repos/levtovhaim/rarebit
  # → .owner.id and .id. A rename changes the name part of the sub (update github_repository); a
  # repository deleted and created again gets a new ID.
  github_repository    = "levtovhaim/rarebit"
  github_owner_id      = "360220203"
  github_repository_id = "1468801318"
}
