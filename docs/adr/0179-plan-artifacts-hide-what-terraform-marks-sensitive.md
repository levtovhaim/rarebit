# 0179. Plan artifacts hide what Terraform marks sensitive

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

## Context

The pull request plan (`_tf-plan.yml`, ADR 0062) hands its plans to the comment job as an artifact. For each planned unit, the artifact holds two files:

- **the plan's text**, which Terraform prints with every sensitive value as `(sensitive value)`, and which is posted in the pull request comment;
- **`terraform show -json` of the plan**, which Infracost prices. Terraform's JSON output holds sensitive values in clear: a sensitive input variable's value, a sensitive output, and every resource attribute a provider marks sensitive, in the planned values, the prior state and each change's before and after.

The repository is public, so its workflow runs' artifacts can be downloaded by any signed-in GitHub user while they last (one day, the shortest GitHub keeps them).

What the JSON holds today, checked on 2026-12-14 against the providers' schemas (aws 6.73.0, cloudinit 2.4.1, and the fck-nat module 1.6.1) for the 53 resource and data source types the planned units use:

- The units with secrets or personal data are private (`private_state_units`, ADR 0042) and are never planned on a pull request; their secrets are write-only or ephemeral, never in state.
- The 8 planned units declare no sensitive variable or output. Of the attributes their types have, providers mark two sensitive: an imported certificate's `private_key` (the two certificates here are issued by ACM, so it's empty) and an SSM parameter's `value`, which only fck-nat's CloudWatch agent configuration would use, and that is turned off.

So no artifact carries a secret today. But the first sensitive value added to a planned unit would be published in clear, in a file nobody reads, while its plan text and comment hide it.

## Decision

- **The plan job hides every value Terraform marks sensitive before the JSON is written:** `terragrunt show -json tfplan | jq -e -c -f ci/tf-plan-redact.jq`. The filter follows each of Terraform's marks wherever it appears: `sensitive_values` beside a resource's values; `before_sensitive` and `after_sensitive` beside a change, each side masked with both marks, as the text masks both sides of a value that becomes or stops being sensitive; `config_sensitive` beside an action invocation's config; `sensitive: true` on an output; and a root variable declared `sensitive`. Where a mark and its value differ in shape, the whole value is hidden. A hidden value becomes `(sensitive value)`, as in the text. `checks` is dropped (no reader needs it, and a check's message can quote a value). Everything else is unchanged, so Infracost prices the same plan.
- **It fails closed.** Input that isn't one `terraform show -json` document, no output at all (`-e`), or a top-level field the filter doesn't list as reviewed (a newer Terraform's) makes jq fail, naming the field, never a value; with pipefail the step fails before anything is uploaded. A Terraform bump that adds a field is reviewed in the filter first.
- **Tests** (`ci/test-tf-plan-redact.sh`, in `make check`): every kind of mark, at the root and in a child module, in the prior state, the planned values, changes, drift, deferred changes, output changes and action invocations; a value that becomes sensitive; a mark shaped unlike its value; nothing else changes; anything that isn't a plan, empty input and an unreviewed field fail.

## Alternatives considered

| Option | Why not |
|---|---|
| Don't upload the JSON | Infracost needs it, and its key belongs in the comment job, which runs no Terraform: the plan job runs the pull request's Terraform, providers and modules while it holds the plan role |
| Price in the plan job | The Infracost key would then be in the job that runs the pull request's Terraform code and holds the plan role |
| Encrypt the JSON to a public key in the repository, its private key a secret only the comment job gets | Also hides what no mark covers, but adds a secret to rotate and a step to maintain, for units that hold no secret today (see Context). The first choice if a planned unit ever must hold unmarked secrets |
| Delete the artifact at the end of the comment job | Shortens the window from a day to minutes, but gives the comment job `actions: write`, and a re-run of the comment job alone would then find nothing. Worth it only if the JSON still held secrets |
| Upload only the parts Infracost reads | Ties the job to Infracost's internals; dropping the prior state would price every resource as new |

## Consequences

- **Good:** a value Terraform marks sensitive in a planned unit stays hidden in the uploaded JSON, as it is in the comment.
- **Bad / risks:**
  - **Only Terraform's marks count, and the JSON shows more than the text.** It holds every root input and the whole prior state of each planned unit (every attribute of every resource, and every data source's result), where the text shows only what changes. A value nothing marks sensitive is there in clear: an output read through `terraform_remote_state` isn't marked (checked), and Terraform drops the mark from an import block's `id`, which is then in clear in the text and the log too. For the 8 planned units that state is resource names, identifiers and settings, open to any signed-in user for a day. The control for secrets stays the same: they live in private units, as write-only or ephemeral values (ADRs 0042, 0110).
  - **A mistake, not an attack:** a pull request's author controls the plan job and could upload anything (ADR 0038). This protects the plans of honest changes.
  - A literal written in the code stays in the JSON's `configuration`, as it is in git.

## How we'll know it was right

- A plan artifact's JSON has `(sensitive value)` for every value its plan's text hides.
- The Infracost comment on an infrastructure pull request is unchanged.
