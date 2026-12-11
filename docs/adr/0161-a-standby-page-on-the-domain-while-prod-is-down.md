# 0161. A standby page on the domain while prod is down: CloudFront and a private bucket, behind Route 53 failover records

- **Status:** accepted; supersedes ADR 0143's "the UI doesn't change" and its rejected "holding page" row
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **Prod is down most of the day** (ADR 0143): `env.sh down` or the nightly teardown deletes the load balancer, and `env.sh up` makes a new one. The domain's simple A record (ADR 0125) kept pointing at the deleted one, so between sessions `https://<domain>` answered nothing, and the browser showed a connection error with no explanation.
- **What may stay up costs about nothing:** everything that bills by the hour goes at night, and the always-on extras are cents a month (`docs/cost.md`). A page has to be served by something that isn't the cluster, and costs nothing while nobody visits.
- **The browser already insists on HTTPS** for the domain: `.app` is on the HSTS preload list, and the load balancer sends HSTS (`max-age=86400`). So the page must be served over HTTPS, with a certificate for the domain itself.
- **Up takes 5 to 15 minutes** between the load balancer getting its address and the game's targets being healthy (`env.sh up`). Until now the domain pointed at the load balancer as soon as it had an address, and players who came early got errors.

## Decision

- **A module and a `_global` unit:** `infra/modules/standby-page`, applied from `infra/live/_global/standby-page`, which keeps the page's files (`page/index.html`, `page/style.css`) and reads the zone from `_global/dns`. `_global` units never take a destroy (ADR 0037), so the page outlives every teardown.
- **The files** are objects in a private S3 bucket: all four public access block settings, ACLs off, SSE-S3, HTTPS only. Its policy lets in only this CloudFront distribution, through an origin access control that signs every request.
- **CloudFront serves them** under the domain, with a certificate of its own in us-east-1, validated by DNS in the domain's zone (the zone's CAA record already lets Amazon issue it). HTTP redirects to HTTPS, TLS 1.2 or later (`TLSv1.2_2021`), `PriceClass_100`, `index.html` at the root, and every other path (S3's 403 or 404) answers with `index.html`, status 200.
- **One response headers policy:** the load balancer's HSTS (the unit reads its `max-age` from the shared chart's Ingress, so the two can't drift), a CSP with no script (`default-src 'none'; style-src 'self'; img-src data:; ...`), `nosniff`, `DENY` framing, `no-referrer`, and the web UI's own Permissions-Policy and Cross-Origin-Opener-Policy (`apps/web/nginx.conf`). **`Cache-Control: no-store`** goes to browsers only, so none keeps showing the page after prod is back; the edge keeps each file 5 minutes, so a changed page shows within 5 minutes of an apply, with no invalidation.
- **Route 53 failover routing for the domain's A record:**
  - the module owns the **SECONDARY** record (set `standby`), an alias to the distribution;
  - `env.sh up` writes the **PRIMARY** record (set `prod`), an alias to the new load balancer with **`EvaluateTargetHealth` true**, instead of the simple record. The page also shows while the game's targets aren't healthy yet, and whenever a target group of the shared load balancer has no healthy target;
  - `env.sh down` deletes the PRIMARY record once the load balancer is gone, so the SECONDARY answers alone. A failure there only warns: it must never stop a teardown and leave prod billing.
- **The migration** from the simple record happens on its own. A simple record and failover records can't share a name and type, and a change batch is applied whole or not at all. So `up` deletes a simple record it finds in the batch that writes the PRIMARY, and `down` deletes it like a PRIMARY. Before the unit's first apply, the simple record goes with one `env.sh down` (prod is down already, so it does nothing else) or one `aws route53` command (`docs/runbooks/eks.md` → The domain).
- **CI's teardown role** (`infra/modules/github-oidc`) may call `route53:ChangeResourceRecordSets` only to DELETE A records whose normalized name is the domain: `ForAllValues:StringEquals` on the record names, types and actions, with a `Null` check on each key, so a request without them doesn't pass vacuously. It covers every hosted zone (`hostedzone/*`), because the record name already pins it, and naming the zone would make the CI roles' unit depend on `_global/dns`. **The pull request plan role** may also read the page's objects, which anyone can read once served: a plan refreshes them, and its deny on objects outside the state bucket would fail every infra plan after the first apply.
- **The page:** Hebrew, right to left, the game's notebook look (`apps/web/src/styles.css`'s colors and grid), system fonts, no script, nothing from another site. It says the game isn't available right now and will be back at the same link, with no time promised, and shows the paper version of the game as something to do meanwhile. `noindex`, so search engines don't keep it as the site's content.
- **Its strings live in `page/index.html`, not in `apps/web/src/locales/he.ts`** (an exception to ADR 0136). The page is served exactly when the app isn't. It has no build step, and Terraform uploads the file as written. Reading the locale map would need a build of the web app before every apply, and a change to the page would rebuild and redeploy the web image.
- **No IPv6 on the distribution:** the load balancer answers on IPv4 only, so the domain has no AAAA record. An AAAA SECONDARY with no PRIMARY beside it would send IPv6 clients to the page while prod is up.
- **The certificate's region is the resource's own** (`region = "us-east-1"`, AWS provider 6), not a second, aliased provider: the unit keeps one provider with one set of `default_tags` and one account check, root.hcl generates nothing more, and the tests can assert the region itself.
- **CloudFront isn't a load balancer** (CLAUDE.md rule 6, "no new load balancers"): it's a CDN in front of a bucket, billed per request and byte with an always-free tier, and nothing in front of the game changes. The game keeps its one shared load balancer.

## Alternatives considered

| Option | Why not |
|---|---|
| Nothing; the README says it (ADR 0143) | A shared link still fails with a connection error; the owner asked for a message on the domain |
| An S3 website endpoint as the record's target, without CloudFront | No HTTPS for a custom domain, which the browser requires here (HSTS preload); the bucket would have to be public |
| `down` repoints the simple record at CloudFront, `up` back at the load balancer | Players would still reach a load balancer with no healthy target for the 5 to 15 minutes of an up, and again whenever its targets fail. If a `down` stopped early, the record would stay on a deleted load balancer. Failover routing covers all three with one record |
| A Route 53 health check on the game | $0.50 a month and more per check, and an endpoint to check. The alias's own target health is free and already knows the load balancer's targets |
| A CloudFront Function answering 503 for every path | Correct status for crawlers, but code to keep and test for a static page; `noindex` and status 200 are enough for a page nobody indexes |
| The page hosted outside AWS (GitHub Pages, another CDN) | Another provider, account and certificate outside the infrastructure as code, and the domain's apex still needs an alias record only Route 53 gives for free |
| The page's strings in `he.ts`, with a build step | A web build before every apply, and every change to the page would ship a new web image (above) |
| A provider alias for us-east-1 | A second generated provider in the unit, its `default_tags` copied from root.hcl, and nothing the per-resource region doesn't do |

## Consequences

- **Good:**
  - the domain always answers: the page while prod is down or starting, the game once its targets are healthy, without anyone touching DNS;
  - nothing bills by the hour: CloudFront's always-free tier (1 TB and 10 million requests a month) covers the page many times over, the bucket is cents, ACM is free, and alias queries are free (`docs/cost.md`);
  - an up no longer sends early players to a load balancer that can't serve them yet.
- **Bad / risks:**
  - **Every target group counts:** with `EvaluateTargetHealth`, Route 53 takes the load balancer as unhealthy when any of its target groups has targets and none of them is healthy, and AWS's documentation also counts a target group with no targets as unhealthy. So a service scaled to zero, or a preview sharing the load balancer, would send the whole domain to the page. Today previews in AWS wait for a domain (ADR 0080); when they come, they need a load balancer of their own or a check of this.
  - **DNS answers live 60 seconds,** and browsers reuse open connections: right after an up, a visitor may see the page for a minute or so; right after a down, an error until the record's TTL runs out.
  - **A PRIMARY left on a deleted load balancer** (down's delete failed): AWS doesn't document how Route 53 treats that target. Down warns, and the runbook says how to delete it by hand.
  - **Two certificates for one domain,** one per region. ACM renews both through the same validation record, which both `_global` units write.
  - **The page's text is apart from the app's locale map,** and its look is a copy of the app's colors: a redesign of the app doesn't reach it on its own.
  - **The account's Free plan:** AWS lists CloudFront, ACM and Route 53 as available on it. Using us-east-1 for the certificate is proved only by the first apply.
- **Revisit** when previews or another service join the shared load balancer in AWS, or when the game gets players of its own (ADR 0143's "product" row).

## How we'll know it was right

While prod is down, `curl -sI https://<domain>` shows `via: … (CloudFront)` and the page's headers, and a phone shows the page. After an `up`, the domain serves the game within a minute of the targets turning healthy. After a `down`, the domain's only A record is the SECONDARY.
