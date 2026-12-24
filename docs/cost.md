# Cost

What the platform costs: the server it runs on, and the AWS account resource by resource, with the model and the actuals from Cost Explorer once they exist. Update it in the same PR when the server's plan, instance types, sizing or always-on resources change (CLAUDE.md → Documentation map).

## What runs now

| What | Price | Note |
|---|---|---|
| The server (OVHcloud, 4 vCPU, 7.6 GiB of memory, a 75 GB disk, ADR 0187) | EUR 8.49 a month plus VAT (the plan's price in December 2026) | fixed, whatever the traffic; everything the game needs runs on it |
| AWS, while it's off | $0 | once a person has emptied the account (ADR 0186) |
| Images, CI, alerts | $0 | public packages and hosted runners on GitHub, and the free plans of Slack and healthchecks.io |
| Backup storage outside the server | not used | optional (ADR 0189); how often each word was answered is saved in the repository, for $0 (ADR 0192) |

The domain itself is the registrar's yearly price.

**Compared with AWS:** prod on EKS for a whole month would be about $270 with spot nodes and about $410 with on-demand ones: 730 hours at the rates [below](#the-platform-hourly-only-while-up). That's why it only ever ran for a session at a time, and why the game moved.

**Everything from here on is about AWS,** which is on demand since 2026-12-23. The rates and measurements are AWS's, and hold for a session there ([how it ran](legacy/aws-eks.md), [how to start it](runbooks/aws-on-demand.md#go-back-to-aws)).

## Always on in AWS

Resources managed in `infra/live` that exist whether or not the platform is up. Infracost diffs on infra PRs come with the CI plan workflow, while the repository variable `AWS_ENABLED` is `true`.

**Since ADR 0186 AWS is on demand, and the account costs $0 between sessions.** `platform/aws-empty.sh` destroys the audit trail, the image registries, the backups, the standby page and the hosted zone, and lists what's left ([runbook](runbooks/aws-on-demand.md)). Those rows then cost nothing until someone applies the units again; until a person has run it, they still bill as below. The state bucket, the CI roles, the budgets and the four SSM parameters stay.

| Resource | Unit | Model | Actual |
|---|---|---|---|
| Terraform state bucket (S3 Standard, eu-central-1) | `infra/live/_global/bootstrap` | Under $0.01/month. State files are kilobytes. Every old version from the last 90 days is kept, plus the newest 20 of each file however old. Each plan or apply writes and deletes a lock and reads the state, and an apply also writes it: at S3 Standard rates, well under a cent. | 2026-11-26: $0.0011 for all of the account's S3 usage, before credits (Cost Explorer, estimated) |
| The account's audit trail (CloudTrail) and its log bucket (S3 Standard, eu-central-1, ADR 0158) | `infra/live/_global/audit` | About $0.10–0.20/month. Management events: $0, this trail is the account's first copy. Data events, for the state bucket's objects only: $0.10 per 100,000, and a plan or apply makes a handful of state requests per unit, so well under $0.05. S3: one digest file an hour in each of the 18 enabled regions (about 13,000 PUTs a month, $0.07 at $0.0054 per 1,000), the log files' PUTs, and their storage, gzipped and kept 365 days: a few cents. | Applied; no actual recorded here |
| Image registries (ECR: 4 main and 4 PR repositories) | `infra/live/_global/ecr` | Cents a month. ECR bills storage per GB-month. The images are 9.5 MB (web), 15.2 MB (validator), 57.7 MB (bots) and 61.5 MB (game) compressed (`docker save`, gzipped, 2026-11-26), and layers shared between tags of a repository are stored once. PR images expire after 7 days and each main repository keeps the newest 50, so the total stays at a few GB at most. Basic scanning is free; pushes from CI (data in) and pulls inside eu-central-1 cost nothing; pulls from outside AWS (a laptop, a GitHub runner) count as internet egress, within the account's free 100 GB a month. | 2026-11-26: $0 (no ECR usage in Cost Explorer; the repositories are empty) |
| GitHub OIDC provider and CI roles (IAM) | `infra/live/_global/github-oidc` | $0: IAM, OIDC providers and STS calls are free. The pull request plan role is denied Cost Explorer (billed $0.01 a request), CloudWatch `GetMetricData` and Logs Insights queries (both billed), so a pull request can't spend money through it (ADR 0038). | 2026-11-26: $0 (no IAM line in Cost Explorer) |
| Alertmanager's destinations: two SSM SecureString parameters, the Slack webhook's and the heartbeat check's URLs (ADR 0110) | `infra/live/_global/alerting` | $0 expected: standard-tier parameters are free (up to 10,000), and so are their API calls at the standard throughput. AWS's own key for SSM has no monthly fee, and the decrypts SSM asks of it (External Secrets reads each parameter once an hour while prod is up) stay far inside KMS's free 20,000 requests a month. Outside AWS, Slack's incoming webhooks and healthchecks.io's Hobbyist plan (20 checks) are free. | Applied; no actual recorded here |
| The nightly teardown trigger's GitHub App: two SSM SecureString parameters, its ID and key (ADR 0118) | `infra/live/_global/teardown-trigger` | $0: standard-tier parameters and their reads are free, as for the alert destinations above |
| The domain's hosted zone (Route 53) and its certificate (ACM), once a domain is set (ADR 0125) | `infra/live/_global/dns` | $0.50/month for the hosted zone, billed for the whole month on its first day, plus $0.40 per million queries: players' lookups of an alias record to an ALB are free, so only the validation and CAA records' are billed, cents at most. ACM's public certificates are free. The domain itself is the registrar's yearly price, outside AWS. | Applied; no actual recorded here. Not used since the domain points at the server |
| The standby page while prod is down: a CloudFront distribution, its private S3 bucket and a second ACM certificate in us-east-1, the domain's SECONDARY record (ADR 0161) | `infra/live/_global/standby-page` | $0 expected. CloudFront's always-free tier covers 1 TB out and 10 million requests a month, and the page is a few KB. S3 holds two small files, and the edge keeps each for 5 minutes, so the bucket sees at most a few thousand GETs a month (under a cent); S3 to CloudFront transfer is free. ACM's public certificates are free. Route 53 answers alias queries to CloudFront and to the ALB for free, and `EvaluateTargetHealth` on an alias is not a billed health check. No distribution logs, no WAF. | Applied; no actual recorded here. Not used since the domain points at the server |
| Budgets (monthly $30, daily $4, credits $110) and the cost anomaly monitor | `infra/live/_global/cost-alerts` | $0: budgets without actions are free, and so is Cost Anomaly Detection ([AWS Budgets pricing](https://aws.amazon.com/aws-cost-management/aws-budgets/pricing/)). A plan of the unit reads the monitor and the subscription through the Cost Explorer API, $0.01 a request: a few cents a plan (ADR 0041). | Made or last changed in the console on 2026-11-23/24, imported 2026-11-27; no Budgets line in Cost Explorer for 2026-11-26 |

**The account as a whole,** usage before credits (Cost Explorer, `RECORD_TYPE` Usage, estimated): 2026-11-23 $0.00002, 2026-11-24 $0.104, 2026-11-25 $0.00001, 2026-11-26 $0.0011. The $0.104 is an Aurora Serverless v2 cluster made in the console and deleted 41 minutes later, outside `infra/live`; it's most of the $0.105 the monthly and credits budgets show for November.

## The platform (hourly, only while up)

Prod on AWS (`infra/live/prod`, ADRs 0046, 0047, 0070–0073) exists only while a session runs: it's created and destroyed with `platform/env.sh` (`docs/runbooks/eks.md`), and the nightly teardown takes it down if nobody did (ADR 0075, only while `AWS_ENABLED` is `true`), started by a CronJob in prod itself (ADR 0118). Rates for eu-central-1, on-demand, from the AWS Price List API (2026-11-23 and 2026-11-27); spot from `describe-spot-price-history` (2026-11-30):

| Resource | $/h |
|---|---|
| EKS control plane (standard support) | 0.100 |
| 1 × c7i-flex.large managed node, on-demand, for Karpenter and the system pods (the AWS Free plan refuses t3.medium) | 0.097 |
| Karpenter's nodes for everything else, about 2 × m7i-flex.large on spot at 0.051 (ADR 0072); on-demand c7i-flex.large instead, about 3 × 0.097, when the account gets no spot | 0.102 |
| ALB (hourly, plus about 0.004 of capacity units at this traffic) | 0.031 |
| 4 public IPv4 addresses (the NAT instance's Elastic IP and the public address its launch template also gives it, the ALB's two) | 0.020 |
| NAT instance (t4g.micro, fck-nat; the Free plan refuses t4g.nano) | 0.010 |
| EBS: the nodes' and the NAT instance's root volumes, Postgres's 2 GiB and Loki's 2 GiB (ADR 0139), about 72 GB | 0.009 |
| **Total** | **≈ 0.37 (≈ 0.56 with on-demand nodes)** |

Since ADR 0070 the platform also runs Argo CD, kube-prometheus-stack, Kyverno and External Secrets: they're why Karpenter's nodes add up to about two. The count is an estimate until the first `up` on Argo CD measures it (`kubectl get nodes`). Alertmanager (ADR 0100) and KEDA's four pods (ADR 0101; its metrics server runs two, ADR 0112) add about 0.1 vCPU and 0.31 GiB of requests, which should fit in those nodes' headroom, so no node and no cost of their own (an estimate: the next `up` measures it). Loki and Alloy (ADR 0139) request 75m CPU and 304 MiB in all, and their 2 GiB gp3 volume costs about $0.0003 an hour (gp3 at $0.0952 per GB-month in eu-central-1): they should fit the same headroom, so about $0.0003/h more; if they don't, Karpenter adds a node while prod is up, $0.051/h on spot or $0.097/h on-demand (an estimate until the next `up`). The synthetic canary (ADR 0140) is one more pod, 20m CPU and 64 MiB requested (128 MiB limit), running all the time the environment is up: it fits in the same headroom, so no node and no cost of its own (an estimate: the next `up` measures it). Its games add 3 connections to one game pod while they run, far under the 100 players a pod is scaled for. Ingest (ADR 0168) is two more pods, 10m CPU and 32 MiB requested each, a 64 MiB limit (`deploy/apps/ingest/values.yaml`): they fit in the same headroom, so no node and no cost of their own (an estimate: the next `up` measures it). Each answer is a row of about 160 bytes with its primary-key entry (an estimate from the columns in migration `0003_ingest_answers.sql`: a 24-byte row header, about 70 bytes of columns, a 60-byte index entry), so 100,000 answers a month add about 16 MB to Postgres's 2 GiB volume (`deploy/platform/postgres/templates/cluster.yaml`) and to each backup: no new cost. Kyverno's admission controller runs three replicas since ADR 0162, two more than before: 100m CPU and 256 MiB more requested (50m and 128 MiB each, a 384 MiB limit each), spread over the nodes when they can be. They should fit the same headroom, so no node and no cost of their own (an estimate: the next `up` measures it); if they don't, Karpenter adds a node while prod is up, $0.051/h on spot or $0.097/h on-demand. Enforcing NetworkPolicies (ADR 0108) costs nothing: the VPC CNI's node agent runs inside the `aws-node` DaemonSet already on every node, and EKS runs the policy controller in its control plane. The game's autoscaling can add up to 4 game pods (0.1 vCPU, 128 MiB each) under load, which Karpenter places on more nodes for the duration. Measured on 2026-12-01 (`docs/benchmarks/game-load.md`): 600 players and the 30 load-test pods that made them took Karpenter from 2 to 5 nodes, all on-demand `c7i-flex.large` (no spot), about $0.29/h more for the test's 15 minutes; it consolidated back once the test ended.

**Always on, for the platform, until the account is emptied (ADR 0186):** the Postgres backup bucket (ADR 0073), a few MB per generation, under $0.01 a month. The SSM parameters, standard tier, are free and stay.

No NAT Gateway ($0.052/h and $0.052/GB, ADR 0046), no interface endpoints ($0.012/h per zone each), no control-plane logs. This table is the estimate; the next day's Cost Explorer actuals are compared with it.

## Quotas

The account's EC2 vCPU quotas in eu-central-1, raised on 2026-11-23. The Karpenter NodePool limits must stay below them.

| Quota | Code | Value |
|---|---|---|
| Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances | `L-1216C47A` | 16 vCPU |
| All Standard (A, C, D, H, I, M, R, T, Z) Spot Instance Requests | `L-34B43A08` | 32 vCPU |
