# Runbook: who read or wrote Terraform state, and is the audit trail recording?

- **Alert(s):** none yet; you come here to answer "who touched state, and when?", or because the checks below found the trail not logging.
- **Service:** the account's audit trail from `infra/live/_global/audit` (ADR 0158): every management event, and every object-level call on the Terraform state bucket
- **Severity:** ticket (players aren't affected; while the trail is off, reads and writes of state go unrecorded)
- **Last fired on purpose:** not yet: the trail isn't applied. After its first apply, the Verify steps below are its first proof (#58).

## What it means

The trail `rarebit-audit` writes gzipped JSON files to the log bucket `rarebit-audit-<account>-eu-central-1`, under `AWSLogs/<account>/CloudTrail/<region>/<yyyy>/<mm>/<dd>/`, one file every few minutes for each region that had events, and an hourly digest file per region under `CloudTrail-Digest/`. Files usually arrive within 5 minutes of the call, sometimes 15. They're kept 365 days.

| What you see | Probably |
|---|---|
| No new file for today in `eu-central-1` while the platform is up | The trail stopped (`IsLogging: false`), or it can't write (`LatestDeliveryError`) |
| `LatestDeliveryError: AccessDenied` | The log bucket's policy no longer matches the trail: its `aws:SourceArn` must be this trail's ARN |
| Files, but no `s3.amazonaws.com` events for the state bucket | The data-event selector changed (`get-event-selectors`), or nobody ran Terraform in that window |
| `validate-logs` reports a file `INVALID` or missing | A log file was changed or deleted after delivery: treat it as a security incident |

## Impact on players

None.

## Diagnose (first 5 minutes)

Run these in WSL, inside the repo, where mise is active (`RAREBIT_AWS_ACCOUNT_ID` comes from `.mise.local.toml`). All are read-only.

```bash
aws sts get-caller-identity --profile rarebit                     # your user, in the project account
aws cloudtrail get-trail-status --profile rarebit --name rarebit-audit \
  --query '{logging: IsLogging, delivered: LatestDeliveryTime, error: LatestDeliveryError}'
aws cloudtrail get-event-selectors --profile rarebit --trail-name rarebit-audit   # two selectors: management, and the state bucket's objects
```

**Who read or wrote state** on a given UTC day. The output names IAM users and role sessions and their source IP addresses: read it, don't paste it anywhere public.

```bash
B="rarebit-audit-${RAREBIT_AWS_ACCOUNT_ID}-eu-central-1"
D="$(date -u +%Y/%m/%d)"                                          # or the day you want, as yyyy/mm/dd
d="$(mktemp -d)"
aws s3 cp --profile rarebit --recursive --quiet "s3://$B/AWSLogs/${RAREBIT_AWS_ACCOUNT_ID}/CloudTrail/eu-central-1/$D/" "$d"
zcat "$d"/*.json.gz | jq -r '.Records[]
  | select(.eventSource == "s3.amazonaws.com" and (.requestParameters.bucketName // "" | startswith("rarebit-tfstate-")))
  | [.eventTime, .eventName, .requestParameters.key, (.userIdentity.arn // .userIdentity.invokedBy), .sourceIPAddress, (.errorCode // "")]
  | @tsv' | sort
rm -rf "$d"
```

A plan shows `GetObject` on `<unit>/terraform.tfstate`; a local plan or an apply also `PutObject` and `DeleteObject` on `<unit>/terraform.tfstate.tflock`; an apply a `PutObject` on the state itself. A pull request's plan appears as `assumed-role/gha-tf-plan/gha-<run id>-plan`, with no lock calls (`-lock=false`); the nightly teardown as `assumed-role/gha-teardown/...`. An `AccessDenied` in the last column is someone refused.

## Fix

Each state-changing command below is marked, and a human runs it or approves the exact command (CLAUDE.md → Rules, rule 2).

### The trail isn't there yet, or was removed

1. In WSL: `cd infra/live/_global/audit && terragrunt plan`. A first apply shows `Plan: 8 to add, 0 to change, 0 to destroy.`: the trail, the log bucket and its six settings (ownership, public access block, versioning, encryption, lifecycle, policy).
2. **State-changing:** `terragrunt apply`, after reading the same 8. It costs cents a month (ADR 0158), nothing per hour.
3. Verify (below).

### The trail stopped logging

1. Find who stopped it and when: CloudTrail's own event history still has it (`aws cloudtrail lookup-events --profile rarebit --region eu-central-1 --lookup-attributes AttributeKey=EventName,AttributeValue=StopLogging`).
2. **State-changing:** `aws cloudtrail start-logging --profile rarebit --name rarebit-audit`. Then `terragrunt plan` in `infra/live/_global/audit` says `No changes` (the module keeps `enable_logging = true`, so a plan after a stop shows the change back).

### A delivery error

`terragrunt plan` in `infra/live/_global/audit`: a policy drifted from the code shows as a change. **State-changing:** `terragrunt apply` puts it back. If the plan shows nothing, compare `LatestDeliveryError` with the policy (`aws s3api get-bucket-policy --profile rarebit --bucket "$B"`).

## Verify

1. `get-trail-status` shows `logging: true`, a `delivered` time within the last 15 minutes while anything runs, and no `error`.
2. Run `terragrunt plan` in any unit, wait 5 to 15 minutes, and run "Who read or wrote state" above: the plan's `GetObject` on that unit's `terraform.tfstate`, and the lock's `PutObject` and `DeleteObject` on its `.tflock`, appear with your user's ARN. This is #58's proof.
3. The files haven't been changed since delivery (it reads the hourly digests; give it a start time after the trail's creation):

   ```bash
   aws cloudtrail validate-logs --profile rarebit \
     --trail-arn "arn:aws:cloudtrail:eu-central-1:${RAREBIT_AWS_ACCOUNT_ID}:trail/rarebit-audit" \
     --start-time "$(date -u -d '-1 day' +%Y-%m-%dT%H:%M:%SZ)"
   ```

## Roll back or escalate

- An `INVALID` or missing file in `validate-logs`, or a `StopLogging`, `DeleteTrail` or `PutEventSelectors` nobody planned: treat it as a security incident. Check the IAM users' and roles' recent activity in the files and the event history, and write a postmortem.
- Removing the trail on purpose takes a reviewed PR that lifts `prevent_destroy` in the module (trail, bucket, versioning, policy) and the bucket policy's `DenyDeletingLogsOrTheBucket` statement.

## Prevention

- `prevent_destroy` on the trail, the bucket, its versioning and its policy; a bucket policy that lets only this trail write and nobody delete a log file; log file validation (ADR 0158).
- `gha-tf-plan` and `gha-teardown` can't read the log files (they read no object outside the state bucket).
- Not yet: an alert when the trail stops or changes (ADR 0158 → Follow-ups).
