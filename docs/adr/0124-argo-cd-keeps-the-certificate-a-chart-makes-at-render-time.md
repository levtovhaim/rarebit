# 0124. Argo CD keeps the certificate a chart makes at render time

- **Status:** accepted; adds to ADR 0051 (Argo CD deploys each environment from git: the platform ApplicationSet) and ADR 0070 (Argo CD deploys the add-ons in AWS)
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **The AWS Load Balancer Controller's chart makes its webhook's certificates itself.** In one render, Helm's `genCA` makes a CA and a serving certificate signed by it, valid ten years. The chart puts both, with the key, in the Secret `aws-load-balancer-tls`, which the controller's pods mount. It puts the CA in the `caBundle` of its two webhook configurations, which the API server uses to check the webhook it calls. The pair is only valid when both come from the same render.
- **Argo CD renders the chart again whenever its manifest cache misses:** a new commit, a refresh, a restart of its repo server, and every retry of a sync, since our retries refresh (ADR 0060). Every render makes a new CA.
- **On 2026-12-08 the pair came apart** (postmortem 2026-12-08):
  - the first sync created all three objects at 10:36 from one render;
  - a sync at 10:37:31 applied both webhook configurations from a new render and left the Secret as it was;
  - from 10:39 the API server refused the controller's own webhook (`x509: certificate signed by unknown authority`), so every update to the game's TargetGroupBinding failed;
  - no game pod was registered with the ALB, which answered `/socket.io` with 503, and the page stayed on "connecting".
- The chart and its values hadn't changed since prod's first up on Argo CD (#93): every earlier up won the same race.
- **Not established:** why that sync applied the webhook configurations and not the Secret. The Application keeps only its last operation. The decision below holds either way.

## Decision

**What a chart makes at render time is made once, when the object is created, and Argo CD leaves it alone after that.**

- **An add-on file may list `ignoreDifferences`** (`deploy/envs/<env>/platform/<addon>.yaml`). Each entry names one object, by kind and name, and its fields, as JSON pointers or jq paths. The platform ApplicationSet copies the list into the add-on's Application (`deploy/argocd/apps/platform.yaml`).
- **Every add-on syncs with `RespectIgnoreDifferences=true`:** Argo CD neither compares those fields nor changes them on a sync. It keeps the live value. An object that doesn't exist yet is created whole, so objects created in one sync come from one render.
- **The ALB controller lists:**
  - its Secret's `/data`;
  - the `caBundle` of both its webhook configurations.

  Keeping only one side would fail the same way, the other way round.
- **`make deploy` checks it** (`deploy/test/render.sh`):
  - each webhook configuration that an add-on's chart renders with a `caBundle`, and each Secret it renders with a TLS key, is listed with those fields;
  - each entry names an object the chart renders, so an entry a chart update left behind fails;
  - an entry without a name (a whole kind) is refused;
  - the ApplicationSet syncs with `RespectIgnoreDifferences=true`.

## Alternatives considered

| Option | Why not |
|---|---|
| cert-manager, through the chart's `enableCertManager` | A new operator, with its own webhook and CRDs, to make one certificate. Worth it once something else needs certificates in the cluster; the ALB's own come from ACM |
| The certificates in the values (`webhookTLS`) | A private key in git (rule 5) |
| The chart's `keepTLSSecret` | It reads the live Secret with Helm's `lookup`, which finds nothing when Argo CD renders: there is no cluster at render time |
| Ignore the webhooks' `caBundle` only | A later render's Secret would replace the key while the webhooks keep the old CA: the same refusal |
| Let Argo CD apply every render and restart the controller after | The webhook is down between the two, and nothing in a sync orders a restart after a Secret |

## Consequences

- **A pair that is already broken stays broken until it's deleted.** Argo CD no longer looks at it. The repair is in `docs/runbooks/eks.md` (Roll back or escalate):
  - delete the Secret and both webhook configurations in one command;
  - Argo CD recreates the three from one render;
  - restart the controller so it loads the new certificate.
- **The certificate doesn't renew itself.** It lasts ten years, and prod is recreated at every up.
- **An update of the chart that changes its webhooks still applies,** but for the `caBundle`.
- **Another add-on with a chart like this one fails `make deploy`** until its file lists those fields.
