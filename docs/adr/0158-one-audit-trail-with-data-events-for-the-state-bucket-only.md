# 0158. One audit trail for the account, with data events for the Terraform state bucket only, kept a year

- **Status:** accepted
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **ADR 0032 left the state bucket without S3 server access logs** and said reads and writes of state would be audited with CloudTrail data events instead (#58). Nothing records them yet: on 2026-12-10 the account had no trail in eu-central-1 or us-east-1 and no CloudTrail Lake event data store (`describe-trails`, `list-event-data-stores`).
- **CloudTrail's event history is not an audit of state:** it keeps 90 days of management events and no data events at all, so a `GetObject` of a state file, or a lock written and deleted, appears nowhere. The pull request plan role may not read it anyway (ADR 0042).
- **State is read by people, `gha-tf-plan` and `gha-teardown`** (ADRs 0038, 0075), and a state file can hold secrets in outputs (ADR 0032). Whether only they read it is today a matter of IAM alone; the bucket policy that would enforce it (#62) is only as good as the evidence that nobody else does.
- **Cost:** the first copy of management events is free; data events cost $0.10 per 100,000; S3 bills the log files' storage and PUTs. The account has 18 enabled regions.
- **The account runs on a Free plan until 2027-02-26:** a monthly charge has to stay in cents.

## Decision

**One trail for the account, `rarebit-audit`, in every region,** with global service events (IAM, STS) and log file validation, made by `infra/live/_global/audit` (module `infra/modules/audit-trail`). In `_global`, so no environment's teardown reaches it (ADR 0037).

**What it records, through advanced event selectors:**
- every management event, read and write: this trail is the account's first copy, so it's free;
- data events for the state bucket's objects alone (`resources.type` `AWS::S3::Object`, `resources.ARN` starting with `arn:aws:s3:::<state bucket>/`), every event name, reads and writes: a plan's `GetObject` of `terraform.tfstate`, an apply's `PutObject`, a lock's `PutObject` and `DeleteObject`. No other bucket.

**Where:** a log bucket of its own, `rarebit-audit-<account>-<region>`, with the state bucket's baseline (versioning, no ACLs, the public access block, TLS 1.2 or later, SSE-S3 with SSE-C blocked). Its policy lets only this trail write (`aws:SourceArn`), only under this account's `AWSLogs/` prefix, and denies everyone deleting a log file, a version or the bucket. **Retention: 365 days**, then 30 more for the expired file's version; lifecycle expiry is the only way a file leaves.

**Not private:** the unit's state holds names and ARNs only, so pull request plans cover it. The log files do hold callers' source IP addresses and IAM user names; `gha-tf-plan` reads no object outside the state bucket (its `NoObjectsButState` deny), and `gha-teardown` likewise.

**`prevent_destroy`** on the trail, the bucket, its versioning and its policy.

## Alternatives considered

| Option | Why not |
|---|---|
| S3 server access logs on the state bucket | A second bucket that needs logging of its own, and S3 delivers them best-effort (ADR 0032) |
| Data events for every S3 bucket | Charged per event, and the backups' WAL archive (ADR 0073) would be most of them; state is what this is for |
| Data events for write calls only (`readOnly = false`) | A read of state is exactly the question: who has seen what a state file holds |
| A CloudTrail Lake event data store instead of a bucket | Ingestion is billed per GB and every query per GB scanned; a bucket of gzipped files read with `aws s3 cp` and `jq` answers the same questions here for cents |
| Event history alone | 90 days, management events only |
| A trail in eu-central-1 alone | IAM and STS's global events are recorded in us-east-1, and an action in a region nobody watches is the one worth seeing; a single-region trail misses both |
| Two trails (management, and the state bucket's data events) | The second copy of management events is charged; one trail with two selectors does both |
| A KMS key for the log files | $1 a month and a key policy CloudTrail and every reader would need; SSE-S3, as the state bucket |
| CloudWatch Logs delivery, with metric filters and alarms | Ingestion is billed per GB, and nothing would read the alarms yet (a follow-up) |
| S3 Object Lock on the log bucket | Compliance mode can't be undone and governance mode adds a bypass permission to manage; the digest files already prove whether a log file was changed or deleted |
| A 90-day retention | Shorter than a quarter's review, and a year of these files costs cents |

## Consequences

- **Good:**
  - every read and write of state names its caller (role session or IAM user), source address and time, kept a year;
  - management events past event history's 90 days, in every region, including the IAM changes in us-east-1;
  - the evidence the state bucket policy (#62) needs: who actually reads state, before access is narrowed to them.
- **Bad / risks:**
  - **personal data:** the operator's IP address and IAM user name sit in the log files for a year, readable by anyone with S3 read on the bucket in this account (people with admin rights);
  - **an admin can still stop it** (`StopLogging`, `DeleteTrail`, changing the selectors): `prevent_destroy` stops Terraform only, and nothing alerts on it yet;
  - **cost**, from the issue's and AWS's prices: data events well under $0.05 a month (a plan or apply makes a handful of state requests per unit); management events free; S3 about $0.07 a month for the hourly digest files of 18 regions and a few cents for the log files' PUTs and storage. About $0.10 to $0.20 a month in all, to be checked against Cost Explorer after the first full month.
- **Follow-ups:**
  - an alert on `StopLogging`, `DeleteTrail` and `PutEventSelectors` (an EventBridge rule, or a CloudWatch Logs metric filter if this trail ever delivers there);
  - the state bucket policy (#62), once a month of this audit shows which principals read state.

## How we'll know it was right

- After the apply, a `terragrunt plan` of a unit appears in the log files as a `GetObject` on its `terraform.tfstate`, and an apply's lock as `PutObject` and `DeleteObject` on `terraform.tfstate.tflock`, each with the caller's identity ([runbook](../runbooks/audit-trail.md) → Verify).
- `aws cloudtrail validate-logs` finds every file valid.
- The month's CloudTrail and S3 lines in Cost Explorer stay under $0.50. If they don't, narrow the management events (drop read events from the noisiest service) before anything else.
