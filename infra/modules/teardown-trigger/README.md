# teardown-trigger

The GitHub App that lets prod start its own nightly teardown (ADR 0118): its App ID and private key, as two SecureString parameters in SSM Parameter Store. prod's External Secrets reads them into the Secret of the CronJob that starts `teardown.yml` (`deploy/platform/teardown-trigger`), on every new cluster.

- **Write-only:** each value comes from the shell of the person applying (`TF_VAR_app_id`, `TF_VAR_private_key`), as an ephemeral variable, and reaches SSM through the parameter's write-only `value_wo`: it's in neither the plan nor the state. Terraform can't see a new value, so a version says when to write one: raise `app_id_version` or `private_key_version` by one, with the new value in the shell.
- **Every plan needs both values:** the AWS provider wants a value in the config even when it sends nothing (a value is sent only when its version changes).
- **Checked before anything is written:** the App ID is digits only (not the Client ID); the key is one PEM block with Unix line endings.
- **Encryption:** AWS's own key for SSM (`alias/aws/ssm`): no KMS key to pay for, and no KMS permission for the readers.
- **Cost:** the standard tier, free.
- **Deletion:** `prevent_destroy` on both. They belong to no environment (`Env=global`), so prod's teardown role can't remove them (ADR 0075).

It's applied from `infra/live/_global/teardown-trigger`, by a person (CLAUDE.md rule 2), with the steps in `docs/runbooks/eks.md` → The nightly teardown.

## Usage

```hcl
include "root" {
  path   = find_in_parent_folders("root.hcl")
  expose = true
}

terraform {
  source = "${get_repo_root()}/infra/modules//teardown-trigger"
}

inputs = {
  parameter_names = {
    app_id      = "/rarebit/global/teardown-trigger/app-id"
    private_key = "/rarebit/global/teardown-trigger/private-key"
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
| [aws_ssm_parameter.app_id](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/ssm_parameter) | resource |
| [aws_ssm_parameter.private_key](https://registry.terraform.io/providers/hashicorp/aws/6.73.0/docs/resources/ssm_parameter) | resource |

## Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| app\_id | The GitHub App's numeric ID (its settings page, About). Not a secret on its own, kept with its key. | `string` | n/a | yes |
| parameter\_names | Each parameter's name in SSM Parameter Store. External Secrets reads them by these names (deploy/platform/teardown-trigger), and prod's External Secrets role may read exactly these (infra/live/prod/eks). | ```object({ app_id = string private_key = string })``` | n/a | yes |
| private\_key | The GitHub App's private key, the whole PEM file GitHub downloads. A credential: anyone who has it can start this repository's workflows as the App. | `string` | n/a | yes |
| app\_id\_version | Raise it by one to write a new app\_id (a new App). | `number` | `1` | no |
| private\_key\_version | Raise it by one to write a new private\_key (a key rotated or revoked). | `number` | `1` | no |

## Outputs

| Name | Description |
| ---- | ----------- |
| parameter\_arns | Each parameter's ARN, by key: what prod's External Secrets role may read (infra/live/prod/eks builds the same ARNs from shared.hcl). |
| versions | The version of each value last written (value\_wo\_version). The values themselves are never in state. |
<!-- END_TF_DOCS -->
