# Runbook: AWS on demand: move the domain off it, empty the account, and come back

- **Alert(s):** none: this is a procedure. "What it means" covers what goes wrong in it.
- **Service:** the AWS account (ADR 0186): `infra/live/_global`, the domain, and CI's two jobs that need the account
- **Severity:** ticket
- **Last fired on purpose:** not yet. The scripts are tested against stand-ins for AWS, the registry and the resolvers (`platform/test-aws-empty.sh`, `platform/test-env.sh`), and the destroy guards offline (`infra/test-deliberate-destroy.sh`). The first real run is the owner's.

The game runs on a server outside AWS. AWS is for sessions on EKS, and costs $0 between them. Everything here changes AWS or public DNS, so **a person runs it** (CLAUDE.md rule 2): in WSL, from the repo root, on an up-to-date `main`, right after `aws login --profile rarebit`.

The order, and how long each takes:

| Step | Your time | Then wait |
|---|---|---|
| [Move the domain](#move-the-domain): two applies, then the registrar | 15 min | up to a day for everyone to follow |
| [Empty the account](#empty-the-account): `list`, `empty` | 20 min | |
| [Destroy the zone](#destroy-the-zone): `domain` | 5 min | at least 51 hours after the registrar's switch |

Don't empty the account first: the domain would answer nothing until it's moved.

**One value for both the move and the last step:** the server's address, in `.mise.local.toml` in the repo root, which git ignores. Keep it there until `domain` has run. It never goes into the repo, a pull request or an issue.

```toml
# under the [env] that's already there
RAREBIT_SERVER_IP = "<the server's public IPv4 address>"
```

## What it means

| Symptom | What's wrong |
|---|---|
| CI's plan job or the nightly `teardown.yml` ends green with the notice `AWS is off` | Expected while the repository variable `AWS_ENABLED` isn't exactly `true` |
| `teardown.yml` fails with `AWS is off … prod may be up and billing`, and an issue opens | Someone started it, or prod's own CronJob did, which runs only while prod is up: the variable was turned off under a running prod. `bash platform/env.sh down`, or set the variable to `true` and run it again |
| `env.sh up` stops: `the repository variable AWS_ENABLED isn't true` | The nightly teardown is off too, so a forgotten prod would keep billing. [Go back to AWS](#go-back-to-aws), step 4 |
| `env.sh up` stops at a record it didn't write | `prod_domain` is set while something else answers for the domain. Empty it, or move the domain back first |
| An apply in `_global/dns` fails: `RRSet with DNS name … already exists` or `… conflicting` | Another A record of the domain is still in the zone. Step 1 of Move the domain lists them: `standby` goes with step 2, and `prod`, which a teardown couldn't delete, by hand ([eks.md](eks.md#the-standby-page), step 1). Nothing changed |
| A plan in `_global/dns` wants to destroy `aws_route53_record.server[0]` | The shell has no `RAREBIT_SERVER_IP`. Answer `no`, and set it |
| A destroy in a `_global` unit prints `Early exit … no_run = true` and ends with success | The guard (ADR 0037): nothing was destroyed. `platform/aws-empty.sh` is the way through |
| `aws-empty: … is locked` | Another run holds the unit, or one that was cut off left its lock. Make sure none is running, then run the command it prints, and the same `aws-empty.sh` command again |
| `aws-empty: … its destroy stopped part way` | Read Terraform's error above it, then run the same command again: it goes on from what's left |
| `list` ends with `VERDICT: unknown` | A check failed, and its line says which. Often an expired login: `aws login --profile rarebit`, and again |
| `domain` stops: `still delegated to AWS`, `still asks AWS`, or `changed at the registry … hours ago` | Too early. It says when to try again, and nothing changed |
| `domain` stops: `something else than the server's address` | The A record at the registrar differs from `RAREBIT_SERVER_IP`, or there are two. The registrar's parking page adds one: delete it |

## Impact on players

- **During the move:** each player gets either the old answer or the new one. After step 3 both are the server's address, so it makes no difference which.
- **If the server isn't answering yet,** the domain shows a connection error instead of the standby page. `.app` works only over HTTPS, so the server also needs its certificate.
- **Emptying the account** takes nothing from players once the domain has moved.

## Move the domain

The registrar is Name.com. The domain uses custom name servers there, which point at the zone in Route 53. First the old zone gets the server's address, then the registrar does, then the name servers switch.

1. **Set `RAREBIT_SERVER_IP`** (above), and look before changing anything:

   ```bash
   cd infra/live/_global/dns
   terragrunt plan     # Plan: 1 to add, 1 to change, 0 to destroy
   aws route53 list-resource-record-sets --hosted-zone-id "$(terragrunt output -raw zone_id)" --query "ResourceRecordSets[?Type=='A'].[Name,SetIdentifier]" --output text     # one line, ending in standby
   cd -
   ```

   The plan refuses an address that isn't public, here rather than half way through. If the second command prints another line, delete that record first ([What it means](#what-it-means)).

2. **The standby page stops answering for the domain:**

   ```bash
   cd infra/live/_global/standby-page && terragrunt apply     # Plan: 0 to add, 0 to change, 1 to destroy
   ```

   The one to destroy is `aws_route53_record.standby`. If the plan shows anything else, answer `no` and stop. From here until step 3 the domain has no address, and a resolver that asks meanwhile remembers that for up to 15 minutes, so go straight on.

3. **The old zone answers with the server's address,** and lets Let's Encrypt issue for the domain:

   ```bash
   cd ../dns && terragrunt apply     # Plan: 1 to add, 1 to change, 0 to destroy
   cd ../../../..                    # back to the repo root
   ```

   Added: `aws_route53_record.server[0]`, whose address shows as `(sensitive value)`. Changed: `aws_route53_record.caa[0]`. Check, a minute later (up to 15 if the resolver asked between the two applies):

   ```bash
   curl -s 'https://dns.google/resolve?name=<domain>&type=A' | jq -r '.Answer[].data'       # the server's address, alone
   curl -s 'https://dns.google/resolve?name=<domain>&type=CAA' | jq -r '.Answer[].data'     # amazon.com and letsencrypt.org, within the hour
   ```

   The server can get its certificate once both answers are right.

4. **The same record at Name.com** ([its guide](https://cs.name.com/hc/en-us/articles/115004893508-Adding-an-A-record)). Log in, then:
   - **MY DOMAINS** (top right) → the domain → **Manage DNS Records**;
   - **Type** `A`, **Host** empty, **Answer** the server's address, **TTL** 300 → **Add Record**;
   - delete any other `A`, `AAAA`, `ANAME` or `CNAME` record there with an empty host. Skip the guide's second record (`*`): the domain has no subdomains.

   The page may warn that the domain doesn't use Name.com's name servers. That's right until the next step.

5. **Switch to Name.com's name servers** ([its guide](https://cs.name.com/hc/en-us/articles/205188648-Using-name-com-s-default-nameservers)): **MY DOMAINS** → the domain → **Manage Nameservers** (under **Domain Actions**, lower left) → **Default Nameservers** → **Save Changes**.

6. **Check,** a few minutes later and again the next day:

   ```bash
   curl -s https://pubapi.registry.google/rdap/domain/<domain> | jq -r '.nameservers[].ldhName'     # Name.com's, no awsdns
   curl -s 'https://dns.google/resolve?name=<domain>&type=A' | jq -r '.Answer[].data'               # the server's address
   ```

7. **When convenient,** `cd infra/live/_global/github-oidc && terragrunt apply`: the teardown role loses its right to delete the domain's A record, which it no longer needs.

**To undo** steps 4 and 5 while the zone exists: **Manage Nameservers** → **Delete All** → add the zone's four (`terragrunt output -json name_servers` in `_global/dns`) → **Save Changes**. To undo steps 2 and 3, remove `RAREBIT_SERVER_IP` and apply `_global/dns`, then `_global/standby-page`: the reverse order.

**What changes for good:** Name.com supports neither [CAA records](https://cs.name.com/hc/en-us/articles/115013650207) nor DNSSEC on its own name servers, so any certificate authority may issue for the domain (ADR 0186).

## Empty the account

1. **Prod is down:** `bash platform/env.sh status` shows nothing.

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

   It lists every resource that goes, says it can't be undone, and waits for you to type `empty rarebit`. Anything else stops it with nothing changed. Then it destroys the standby page (most of the time goes to CloudFront; Terraform's output names the account's ID, so don't share this screen), the image repositories, the backups and the audit trail, and runs `list` again. What's left on the list should be the hosted zone alone.

   **If it stops, or the terminal closes,** run the same command again.

`github-oidc`, `cost-alerts`, `alerting`, `teardown-trigger` and the state bucket stay. They cost nothing, and coming back needs them.

## Destroy the zone

At least 51 hours after the name servers switched. The zone bills $0.50 on the first of each month, so before then if you can.

```bash
bash platform/aws-empty.sh domain
```

It checks that the other units are gone, that the registry and two public resolvers no longer name AWS, and that both answer with `RAREBIT_SERVER_IP`. Then it shows the zone's resources and waits for you to type the domain's name. The list at the end says `VERDICT: nothing can bill but the state bucket`.

Remove `RAREBIT_SERVER_IP` from `.mise.local.toml` afterwards.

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

**If prod on AWS should answer for the domain again:** remove `RAREBIT_SERVER_IP`, apply `_global/dns`, set the zone's four name servers at the registrar ([eks.md](eks.md#the-domain), steps 2 to 4), apply `_global/standby-page`, and set `prod_domain` in `infra/live/_global/shared.hcl` in a pull request. After it merges, apply `_global/github-oidc`, so the teardown role may delete prod's own record. The server then stops being reachable by the domain.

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
