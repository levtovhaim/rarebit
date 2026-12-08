# 0125. The game on its own domain over HTTPS, from one value

- **Status:** accepted; adds to ADR 0029 (the `Strict-Transport-Security` header comes from the load balancer, where TLS ends) and ADR 0070 (the gitops unit writes one more setting on the cluster Secret)
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **Players open the game on the ALB's own address, over plain HTTP:** `http://k8s-rarebit-…-<number>.eu-central-1.elb.amazonaws.com`. Each `up` makes a new ALB (ADRs 0075, 0118), so the link changes every day, and resume tokens and answers travel unencrypted (#45).
- **A shared link didn't open on some players' phones.** One likely cause: browsers that try HTTPS first get no answer on 443, since the ALB listens only on 80 and its security group allows nothing else. Not proven, but HTTPS removes that whole class of failure, and a stable, readable link is what people share.
- **TLS needs a name we control.** ACM issues certificates only for domains whose DNS we can write to (DNS validation), so not for the ALB's `elb.amazonaws.com` name. An ALB's HTTPS listener takes only ACM (or IAM) certificates, not a Kubernetes Secret.
- **The ALB is made by the AWS Load Balancer Controller**, from the Ingresses of IngressGroup `rarebit` (rule 6), at every `up`, and deleted at every `down`. Terraform never knows its name.
- **#45:** HSTS and the redirect from HTTP belong where TLS ends, which is the ALB.

## Decision

**One value, `domain` in `infra/live/_global/shared.hcl`. Empty, nothing changes. Set, the game is at `https://<domain>`.**

- **`_global/dns` (`infra/modules/dns`):** the domain's public hosted zone, an ACM certificate for the domain and `*.<domain>` with its DNS validation records in the zone, and a CAA record that lets only Amazon issue for it. In `_global`, so it outlives every environment (ADR 0037): the registrar points the domain at this zone's name servers, and ACM renews the certificate through the same records. No `aws_acm_certificate_validation`: it would hold the first apply until the registrar delegates the domain, which a person does after it.
- **`prod/gitops` writes `rarebit/domain` on the cluster Secret,** but only after it finds an **issued** certificate for the domain. Otherwise the plan fails there, before anything in the cluster changes. An Ingress whose host has no certificate would stop the controller from reconciling the whole IngressGroup: the page and the game with it.
- **The services ApplicationSet passes it to the shared chart as `global.domain`,** a JSON string like the registry. Every Ingress then gets:
  - the domain as its host, in its rules and under `tls`;
  - `listen-ports` HTTP 80 and HTTPS 443, with `ssl-redirect: "443"`, so HTTP only redirects;
  - `ssl-policy: ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`, AWS's recommended policy (TLS 1.2 and 1.3). The controller's default, `ELBSecurityPolicy-2016-08`, still allows TLS 1.0 and 1.1;
  - HSTS through the HTTPS listener's attribute `routing.http.response.strict_transport_security.header_value=max-age=86400`. One day, while the domain settles (#45).

  No certificate ARN: the controller finds the certificate by the host. An ARN in git would hold the account ID (ADR 0035). These are IngressGroup-wide settings, the same on every Ingress, so they're the chart's, not a service's.
- **`env.sh up` points the domain at the new ALB:** an alias `A` record, upserted in the zone once the ALB has its address, then it waits until Route 53 has it everywhere (`INSYNC`). The game's origin becomes `https://<domain>`. Its final check reaches the ALB directly, with the domain's name and certificate, so a name some resolver cached as missing can't fail it. It checks the page, the redirect from HTTP and the HSTS header.
- **`down` leaves the record.** It then points at a deleted ALB, so the domain answers nothing until the next `up`. No one else can take that name: AWS chose it, with a random part. The teardown roles need no new rights.

## Alternatives considered

- **external-dns,** the usual way to keep DNS in step with Ingresses. It would be a controller, a Pod Identity role scoped to the zone, a pinned chart and a project allowance, for one record that changes once per `up`, at a moment `env.sh` already waits for (the ALB's address, for the game's origin). The platform ApplicationSet gives remote charts only their git values, so the domain would be in git a second time; and without a domain, its zone lookups would fail. Worth it once records change while a cluster runs, for example a host per preview on EKS.
- **cert-manager and Let's Encrypt:** the ALB can't use a certificate from a Kubernetes Secret. It would mean an NLB, with TLS in the pods.
- **The certificate's ARN in the Ingress annotations:** it holds the account ID (ADR 0035). The controller's discovery by host needs nothing in git.
- **CloudFront in front of the ALB:** another always-on service and another TLS hop, and nothing here needs a CDN.
- **A free subdomain service:** we wouldn't control the zone, so ACM couldn't validate a certificate, and a third party would stand between players and the game.
- **HSTS from the web UI's nginx** (when `X-Forwarded-Proto` is `https`): only the page's responses would carry it, and the header belongs where TLS ends (#45).

## Consequences

- **Cost:** $0.50 a month for the hosted zone, plus cents of queries (alias queries to an ALB are free); ACM's public certificates are free; the domain at the registrar's yearly price (`docs/cost.md`).
- **The link is the same every day:** `https://<domain>`.
- **Setting the domain is a person's sequence:** buy it, set it, apply `_global/dns`, set the name servers at the registrar, wait for the certificate, `up` (`docs/runbooks/eks.md` → The domain). Until the certificate is issued, `up` stops at `gitops` with "no matching ACM Certificate found".
- **The ALB's own address stops serving the game.** Its rules match the domain's host, and a request with another host gets the controller's default 404.
- **HSTS:** after one visit, a browser refuses plain HTTP to the domain for `max-age`. One day, raised later. `includeSubDomains` waits until the domain's other names are known; `preload` needs its own decision, since it can't be taken back quickly.
- **Unchanged:** kind and previews, whose clusters have no domain; and every service without an Ingress.
- **Another domain** needs the old zone removed deliberately (`prevent_destroy`), since the registrar points at it.

## How we'll know it was right

- At the first `up` with a domain, `https://<domain>` opens on the phones that couldn't open the old link, the game plays through `wss://`, and `env.sh`'s checks pass (the page, the 301, the HSTS header).
- The certificate renews without anyone touching it (ACM, 60 days before it expires).
