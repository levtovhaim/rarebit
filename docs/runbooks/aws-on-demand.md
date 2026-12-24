# Runbook: AWS on demand: move the domain off it, empty the account, and come back

- **Alert(s):** none: this is a procedure. "What it means" covers what goes wrong in it.
- **Service:** the AWS account (ADR 0186): `infra/live/_global`, the domain, and CI's two jobs that need the account
- **Severity:** ticket
- **Last fired on purpose:** not yet. The scripts are tested against stand-ins for AWS, the registry and the resolvers (`platform/test-aws-empty.sh`, `platform/test-env.sh`), and the destroy guards offline (`infra/test-deliberate-destroy.sh`). The first real run is the owner's.

The game runs on a server outside AWS. AWS is for sessions on EKS, and costs $0 between them. Everything here changes AWS or public DNS, so **a person runs it** (CLAUDE.md rule 2): in WSL, from the repo root, on an up-to-date `main`, right after `aws login --profile rarebit`.

The order, and how long each takes:

| Step | Your time | Then wait |
|---|---|---|
| [Move the domain](#move-the-domain): two changes at the registrar | 10 min | up to two days for everyone to follow |
| [Empty the account](#empty-the-account): `list`, `empty` | 20 min | until nobody is sent to AWS any more, then `empty` again if the zone had to stay |

Don't empty the account first: the domain would answer nothing until it's moved.

## What it means

| Symptom | What's wrong |
|---|---|
| CI's plan job or the nightly `teardown.yml` ends green with the notice `AWS is off` | Expected while the repository variable `AWS_ENABLED` isn't exactly `true` |
| `teardown.yml` fails with `AWS is off … prod may be up and billing`, and an issue opens | Someone started it, or prod's own CronJob did, which runs only while prod is up: the variable was turned off under a running prod. `bash platform/env.sh down`, or set the variable to `true` and run it again |
| `env.sh up` stops: `the repository variable AWS_ENABLED isn't true` | The nightly teardown is off too, so a forgotten prod would keep billing. [Go back to AWS](#go-back-to-aws), step 4 |
| `env.sh up` stops at a record it didn't write | `prod_domain` is set while something else answers for the domain. Empty it, or move the domain back first |
| A destroy in a `_global` unit prints `Early exit … no_run = true` and ends with success | The guard (ADR 0037): nothing was destroyed. `platform/aws-empty.sh empty` is the way through for all five units, and [Destroy one unit alone](#destroy-one-unit-alone) for one |
| `aws-empty: couldn't tell whether … is locked` | S3 refused the lock's file or didn't answer. Often an expired login: `aws login --profile rarebit`, and again. Nothing changed |
| `aws-empty: the hosted zone is …'s, but the domain in …shared.hcl is …` | `domain` was changed before the old zone was destroyed. Set it back in your checkout, without committing, for this run. Nothing changed |
| `aws-empty: … is locked` | Another run holds the unit, or one that was cut off left its lock. Make sure none is running, then run the command it prints, and the same `aws-empty.sh` command again |
| `aws-empty: … its destroy stopped part way` | Read Terraform's error above it, then run the same command again: it goes on from what's left |
| `list` ends with `VERDICT: unknown` | A check failed, and its line says which. Often an expired login: `aws login --profile rarebit`, and again. A service AWS keeps from free accounts (registering domains) isn't a failed check: a free account can have nothing there |
| `empty` ends with `NOT FINISHED` | Everything else is gone, and the hosted zone had to stay: the registry or a public resolver still sends people to AWS for the domain, or didn't answer. Its lines under "Who answers for the domain" say which. [Empty the account](#empty-the-account), step 5 |

## Impact on players

- **During the move,** for up to two days, a player gets either the old answer (the standby page) or the new one (the server), depending on what their resolver remembers. Once the account is emptied, the old answer is an error.
- **If the server isn't answering yet,** the domain shows a connection error instead of the standby page. `.app` works only over HTTPS, so the server also needs its certificate, and Let's Encrypt can issue it only after the switch: the old zone's CAA record allows Amazon alone.
- **Emptying the account** takes nothing from players once the domain has moved.

## Move the domain

The registrar is Name.com. The domain uses custom name servers there, which point at the zone in Route 53. Nothing changes in AWS: the server's record goes in at the registrar first, then the name servers switch.

1. **The record** ([Name.com's guide](https://cs.name.com/hc/en-us/articles/115004893508-Adding-an-A-record)). Log in, then:
   - **MY DOMAINS** (top right) → the domain → **Manage DNS Records**;
   - **Type** `A`, **Host** empty, **Answer** the server's address, **TTL** 300 → **Add Record**;
   - delete any other `A`, `AAAA`, `ANAME` or `CNAME` record there with an empty host, a parking page's for example. Skip the guide's second record (`*`): the domain has no subdomains, `www` included.

   The page may warn that the domain doesn't use Name.com's name servers. That's right until the next step.

2. **The name servers** ([its guide](https://cs.name.com/hc/en-us/articles/205188648-Using-name-com-s-default-nameservers)): **MY DOMAINS** → the domain → **Manage Nameservers** (under **Domain Actions**, lower left) → **Default Nameservers** → **Save Changes**.

3. **Check,** a few minutes later and again the next day:

   ```bash
   curl -s https://pubapi.registry.google/rdap/domain/<domain> | jq -r '.nameservers[].ldhName'     # Name.com's, no awsdns
   curl -s 'https://dns.google/resolve?name=<domain>&type=A' | jq -r '.Answer[].data'               # the server's address, alone
   ```

   The first is the registry, which changes first. A resolver may remember the old name servers for 48 hours. Two forget at once when asked to, for the domain's `NS` and `A` records: [Google](https://dns.google/cache) and [Cloudflare](https://one.one.one.one/purge-cache/).

4. **The server's certificate,** once the first check is clean. Before that a request fails, and failed ones count against Let's Encrypt's limit.

**To undo** while the zone exists: **Manage Nameservers** → **Delete All** → add the zone's four (`terragrunt output -json name_servers` in `_global/dns`) → **Save Changes**.

**What changes for good:** Name.com supports neither [CAA records](https://cs.name.com/hc/en-us/articles/115013650207) nor DNSSEC on its own name servers, so any certificate authority may issue for the domain (ADR 0186).

## Empty the account

1. **Prod is down:** `bash platform/env.sh status` shows nothing. **And its images aren't only in AWS:** `bash deploy/check-images.sh prod` finds each one on GitHub's container registry ([images.md](images.md)).

2. **See what bills.** It only reads, and takes a minute or two:

   ```bash
   bash platform/aws-empty.sh list
   ```

   Before emptying, expect the hosted zone, the CloudFront distribution, the trail, the page's, backups' and audit buckets and the image repositories, then `VERDICT: … things can bill`. **Anything else on the list wasn't made by this repo's `_global` units:** find out what it is, and delete it by hand.

3. **Anything in the backups worth keeping?** This is the last chance. They hold the database of the old test sessions.

4. **Empty it:**

   ```bash
   bash platform/aws-empty.sh empty
   ```

   First it asks the registry and two public resolvers who answers for the domain, and says what each one said. Then it lists every resource that goes, says it can't be undone, and waits for you to type `empty rarebit`. Anything else stops it with nothing changed. Then it destroys the standby page (most of the time goes to CloudFront; Terraform's output names the account's ID, so don't share this screen), the image repositories, the backups, the audit trail and the hosted zone, and runs `list` again: `VERDICT: nothing can bill but the state bucket`.

   **If it stops, or the terminal closes,** run the same command again.

5. **If it ends with `NOT FINISHED`,** the hosted zone stayed, because somebody may still be sent to it, and the rest is gone. Run the same command again later: it takes the zone alone. If only a resolver still names AWS, ask it to forget the domain's `NS` records (Move the domain, step 3) instead of waiting out the 48 hours. The zone bills $0.50 on the first of each month, so finish before then.

`github-oidc`, `cost-alerts`, `alerting`, `teardown-trigger` and the state bucket stay. They cost nothing, and coming back needs them.

## Destroy one unit alone

For one of the five units `empty` takes, when the others should stay. It can't be undone either. One destroy isn't enough for a unit with a bucket, image repositories or the zone: Terraform reads from the **state** whether they may go with what they hold, so an apply of that resource alone says so first. `RAREBIT_DESTROY_UNIT` names the unit, on each command.

The hosted zone, for another domain or one that has lapsed. Do it **before** `domain` changes in `shared.hcl`, and once nobody is sent to the zone (Move the domain, step 3). The standby page goes first, because its record is in the zone and it reads the zone's ID:

```bash
cd infra/live/_global/standby-page
RAREBIT_DESTROY_UNIT=_global/standby-page terragrunt destroy
cd ../dns
RAREBIT_DESTROY_UNIT=_global/dns terragrunt apply -target='aws_route53_zone.this[0]'     # Plan: 0 to add, 1 to change, 0 to destroy
RAREBIT_DESTROY_UNIT=_global/dns terragrunt destroy
```

The others need no other unit gone first. What to name in the apply: `aws_s3_bucket.backups` in `backups`, `aws_s3_bucket.logs` in `audit`, `aws_ecr_repository.this` in `ecr`. `standby-page` needs none.

## Go back to AWS

An EKS session costs about $0.37 to $0.56 an hour (`docs/cost.md`), and the bring-up takes about 25 minutes. The preparation below is an hour the first time, less in the same account. The game on the server isn't touched: prod on AWS answers at its load balancer's own address.

1. **An account that can be used:**
   - **the same one:** AWS closes a free-plan account when the plan ends, and reopens it if it's upgraded to the paid plan within 90 days (Billing and Cost Management → Free tier → Upgrade plan). On the paid plan, everything above the credits bills the card;
   - **or a new one:** an admin user with MFA and no access key, `aws login --profile rarebit` as that user (ADR 0002), its ID as `RAREBIT_AWS_ACCOUNT_ID` in `.mise.local.toml` and in the repository's secret of the same name (`gh secret set RAREBIT_AWS_ACCOUNT_ID`), and the state bucket ([terraform-state.md](terraform-state.md) → Bootstrap from nothing). Ask for the EC2 quotas in `docs/cost.md` → Quotas on the first day: this one started with 5 vCPUs, which isn't enough.

2. **What's there:** `bash platform/aws-empty.sh list`, and `terragrunt plan` in the units that stayed. `No changes` is what you want; drift is read and settled first.

3. **The foundation,** in this order, each with `cd infra/live/_global/<unit> && terragrunt apply && cd -`:

   | Unit | In the same account | Notes |
   |---|---|---|
   | `github-oidc` | only if its plan shows changes | The CI roles, the teardown's included. First, because it names the private states |
   | `cost-alerts` | only if its plan shows changes | Budgets before anything bills. Needs `RAREBIT_ALERT_EMAIL` |
   | `audit` | yes | A new trail and an empty log bucket |
   | `backups` | yes | Empty: the first Postgres starts with no data |
   | `alerting`, `teardown-trigger` | no, they stayed | In a new account: [alerts.md](alerts.md) → Turn delivery on, and [eks.md](eks.md#the-nightly-trigger) |

   Not `dns` or `standby-page`, unless prod on AWS should answer for the domain again (below). The images aren't in AWS (ADR 0185), so `ecr` isn't needed either.

4. **CI may use AWS again.** In a new account, the GitHub environment `teardown` must admit `main` only ([eks.md](eks.md#bring-up), step 0). Then:

   ```bash
   gh variable set AWS_ENABLED --body true
   ```

   From now on infrastructure pull requests are planned, and prod is torn down every night. A unit that was emptied and not applied again shows as "to add" in those plans, `standby-page` with a made-up zone.

5. **Bring prod up:** `plat doctor`, then `plat env up` ([eks.md](eks.md#bring-up)). Expect old pins to have aged: a Kubernetes version in extended support, an add-on's chart, an AMI. Fix those in pull requests first.

6. **Afterwards:** `plat env down`. Leave `AWS_ENABLED` at `true` while sessions go on. When they end, and only with prod down, empty the account again and `gh variable delete AWS_ENABLED`.

**If prod on AWS should answer for the domain again:** apply `_global/dns`, set the zone's four name servers at the registrar ([eks.md](eks.md#the-domain), steps 2 to 4), apply `_global/standby-page`, and set `prod_domain` in `infra/live/_global/shared.hcl` in a pull request. After it merges, apply `_global/github-oidc`, so the teardown role may delete prod's own record. The server then stops being reachable by the domain.

## Verify

- `bash platform/aws-empty.sh list` ends with `nothing can bill but the state bucket` and exits 0.
- Two days later, Billing and Cost Management → Bills shows no new usage. Billing data lags by up to a day, so the list is the first word and the bill the last.
- An infrastructure pull request: its plan job says `AWS is off`, and `ci-ok` is green.

## Roll back or escalate

- **The page's files and every unit's code** are in git: an apply brings a unit back, empty.
- **The backups, the images and the audit logs** don't come back.
- **The zone** comes back with other name servers, which then go in at the registrar.
- **`empty` keeps stopping at the same resource:** `terragrunt state list` in that unit shows what's left (rule 2: a person runs it). A bucket that still fills while it empties, or a certificate still in use by a distribution that's being deleted, goes on the next run a few minutes later.

## Prevention

- `make check` runs the scripts' tests, and `make infra` proves that nothing but naming a unit lifts its guards.
- Add a kind of resource to the project, and add its check to `check_region` or `check_global` in `platform/aws-empty.sh`, with a line in its test.
