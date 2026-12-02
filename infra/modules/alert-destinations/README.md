# alert-destinations

Where Alertmanager's notifications go (ADR 0110): the Slack incoming webhook's URL and the heartbeat (dead man's switch) check's ping URL, as two SecureString parameters in SSM Parameter Store. prod's External Secrets reads them into the Secrets Alertmanager mounts (`deploy/platform/external-secrets-config`), on every new cluster.

- **Write-only:** each URL comes from the shell of the person applying (`TF_VAR_slack_webhook_url`, `TF_VAR_heartbeat_url`), as an ephemeral variable, and reaches SSM through the parameter's write-only `value_wo`: it's in neither the plan nor the state. Terraform can't see a new value, so a version says when to write one: raise `slack_webhook_url_version` or `heartbeat_url_version` by one, with the new URL in the shell.
- **Every plan needs both URLs:** the AWS provider wants a value in the config even when it sends nothing (a value is sent only when its version changes).
- **Checked before anything is written:** the Slack URL must be an incoming webhook (`https://hooks.slack.com/services/...`); the heartbeat URL must be https with a path and no query, fragment or trailing slash, since External Secrets appends `/fail` to it for the failure path.
- **Encryption:** AWS's own key for SSM (`alias/aws/ssm`): no KMS key to pay for, and no KMS permission for the readers.
- **Cost:** the standard tier, free; reads are free at the standard throughput (`docs/cost.md`).
- **Deletion:** `prevent_destroy` on both. They belong to no environment (`Env=global`), so prod's teardown role can't remove them (ADR 0075).
- **A change other than tags** (a new description, say) needs a version raise with the value: the provider rewrites the whole parameter and has no value to send otherwise, so the apply fails (it never blanks the parameter).

It's applied from `infra/live/_global/alerting`, by a person (CLAUDE.md rule 2), with the steps in `docs/runbooks/alerts.md` → Turn delivery on.

## Usage

```hcl
include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//alert-destinations"
}

inputs = {
  parameter_names = {
    slack_webhook_url = "/rarebit/global/alerting/slack-webhook-url"
    heartbeat_url     = "/rarebit/global/alerting/heartbeat-url"
  }
}
```

<!-- BEGIN_TF_DOCS -->
## Requirements

| Name | Version |
| ---- | ------- |
| terraform | ~> 1.17 |
| aws | 6.73.0 |

## Providers

| Name | Version |
| ---- | ------- |
| aws | 6.73.0 |

## Resources

| Name | Type |
| ---- | ---- |
| [aws_ssm_parameter.heartbeat_url](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/ssm_parameter) | resource |
| [aws_ssm_parameter.slack_webhook_url](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/ssm_parameter) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| heartbeat\_url | The heartbeat (dead man's switch) check's ping URL, which Alertmanager calls about every minute while it runs, from Watchdog. Its failure path is the same URL plus /fail (healthchecks.io's). | `string` | n/a | yes |
| parameter\_names | Each parameter's name in SSM Parameter Store. External Secrets reads them by these names (deploy/platform/external-secrets-config), and prod's External Secrets role may read exactly these (infra/live/prod/eks). | ```object({ slack_webhook_url = string heartbeat_url = string })``` | n/a | yes |
| slack\_webhook\_url | The Slack incoming webhook's URL that Alertmanager posts every alert to (https://hooks.slack.com/services/...). A credential: anyone who has it can post to the channel. | `string` | n/a | yes |
| heartbeat\_url\_version | Raise it by one to write a new heartbeat\_url (a new check). | `number` | `1` | no |
| slack\_webhook\_url\_version | Raise it by one to write a new slack\_webhook\_url (the old webhook replaced or revoked). | `number` | `1` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| parameter\_arns | Each parameter's ARN, by key: what prod's External Secrets role may read (infra/live/prod/eks builds the same ARNs from shared.hcl). |
| versions | The version of each value last written (value\_wo\_version). The values themselves are never in state. |
<!-- END_TF_DOCS -->
