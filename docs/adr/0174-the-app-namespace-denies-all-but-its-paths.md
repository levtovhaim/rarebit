# 0174. The app namespace denies all traffic but its own paths, each allowed at both ends

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

Part of #72. Closes the follow-up [0108](0108-prod-enforces-networkpolicies-with-the-vpc-cni.md) left open: prod and kind enforce NetworkPolicies, and nothing selected the app namespace's pods.

## Context

- **No policy selected a pod in `rarebit`,** so every pod there accepted any connection and opened any: a pod of a preview, of another add-on or of the namespace itself could reach Redis (its password is the only lock), Postgres's port, the validator, and the internet. kube-linter's `non-isolated-pod` check was off, with "#72 adds them" as its reason.
- **The paths, read from the code and the renders, not guessed:**
  - the game calls Redis (`REDIS_URL`, 6379) and the validator (`VALIDATOR_URL`, 8080); the canary plays the game through its Service (`BOTS_URL`, 8080);
  - ingest reads the answers' stream from Redis (`REDIS_URL`, 6379) and adds rows in Postgres (`DATABASE_URL` from the Secret `rarebit-pg-ingest`, 5432);
  - the validator and its migrate Job reach Postgres (`DATABASE_URL` from the Secrets `rarebit-pg-validator` and `rarebit-pg-app`, 5432);
  - players reach the game and the web UI through the environment's entry point: Traefik in its namespace on kind, and in prod the ALB, which sends to the pods' own addresses (target type `ip`) from its interfaces in the two public subnets, health checks included;
  - Prometheus scrapes what the ServiceMonitors name: 8080, and the web UI's 9113;
  - CloudNativePG's operator asks each Postgres instance for its status on 8000; the instance manager watches its Cluster through the Kubernetes API; in prod the instance sends its backups and WAL to S3 (ADR 0073), with credentials from EKS Pod Identity's agent on the node, at 169.254.170.23:80;
  - every pod resolves names through the cluster's DNS.
- **What reaches nothing in the namespace:** Alloy reads the logs through the Kubernetes API (ADR 0139), Argo CD and Kyverno talk only to the API, KEDA asks Prometheus, `kubectl port-forward` and `exec` don't cross the pod's network, and the kubelet's probes come from the pod's node, which both plugins let in (ADR 0108). No service mounts a token for the API (the chart), and none calls outside the cluster.
- **The services' own project (`rarebit`) can't deploy a NetworkPolicy,** and the previews' services can't either (ADR 0081): a policy in the service chart would mean letting a service's values change the namespace's network.

## Decision

- **A folder add-on, `deploy/platform/network-policies`,** in project `rarebit-platform`, which deploys the namespace itself and its Postgres. The same manifests in kind and prod, and in no preview (previews keep their own, ADR 0081). The project, and its sync account's role (ADR 0156), gain NetworkPolicy; the services' project doesn't.
- **Deny all, both ways, for every pod;** then DNS for every pod, then each path allowed twice: where it leaves (an egress policy selecting the caller) and where it arrives (an ingress policy selecting the callee), the pattern of Argo CD's own policies (ADR 0160). Thirteen policies:
  - `deny-all`, applied in a later sync wave than the rest, and removed first by a prune. The rest come in one wave together: `dns` and `metrics` already isolate the chart's pods there, and their paths arrive in the same apply;
  - `dns` (every pod to kube-dns, 53 over UDP and TCP) and `metrics` (Prometheus to every pod the chart renders, on 8080 and 9113): the two a new service gets without asking;
  - `game` and `web`: the entry point on 8080: Traefik's namespace, or prod's two public subnets by address. Each peer matches nothing in the other environment. The game also admits the canary;
  - `redis` (from the game and ingest), `validator` (from the game), `game-clients` (the canary's way out), `redis-clients` (the game's and ingest's) and `validator-clients` (the game's);
  - `postgres` (ingest, the validator and the migrate Job on 5432, the operator's namespace on 8000, its own pods on both), `postgres-clients`, and `postgres-out`: its own pods; the API at a private address on 443 or 6443; S3 over public HTTPS (any public address on 443: S3 has no range a policy can name); Pod Identity's agent.
- **Numbers, not port names,** in every rule: the same meaning on both plugins.
- **`make deploy` holds the policy and tries it** (`deploy/test/render.sh`, with `deploy/test/netpol.jq`, which reads NetworkPolicy semantics offline):
  - every policy as one line, against the list above: a rule added, widened or dropped fails;
  - the entry addresses are exactly the public subnets in `infra/live/prod/network`, Prometheus's pods are those kube-prometheus-stack's own Alertmanager policy admits, and Prometheus is let in on exactly the ports the ServiceMonitors scrape;
  - each path the renders imply is allowed: each `*_URL` naming another service, each Postgres Secret, each ServiceMonitor's port, each Ingress's backend, from Traefik on kind and from an address in each public subnet in prod. A `*_URL` that names anything else fails: no policy would let it out;
  - every other pair is refused: each pod of the namespace, Postgres, Prometheus, the entry points, a pod no path names and a pod of another namespace, to each port a pod here listens on; and the internet, Alertmanager, the metadata service.
- **kube-linter's `non-isolated-pod` check is on,** with each render linted next to the default deny of the namespace it runs in. Only the deny: the other policies name pods of other renders and Postgres's, so kube-linter's dangling-policy checks would fire on any one render; `make deploy`'s path checks above cover them.
- **A new service** gets DNS and the scrape; whoever calls it, and whatever it calls, is a path added to the folder in the same pull request (runbook `network-policies.md`, and `new-service.md`).

## Alternatives considered

| Option | Why not |
|---|---|
| A policy per service in the shared chart, from its values | A service's values, and the chart in a preview's pull request, could then widen the namespace's network (the reason the previews' services can't deploy one, ADR 0081); Postgres isn't a chart service, so its rules would live elsewhere anyway |
| The previews' shape: deny everything leaving the namespace, allow everything inside it | Any pod of the namespace, the web UI's included, would reach Redis and Postgres; the paths are few enough to list |
| Ingress rules only, egress open | A pod taken over could reach the internet and every other namespace; Argo CD's policies already limit both ways (ADR 0160) |
| The VPC's whole range for the ALB, not the two public subnets | It holds the pods' own addresses, which an ipBlock treats differently on each plugin; the subnets are the ALB's exact source, and `make deploy` ties them to Terraform's |
| Strict mode on the VPC CNI, a pod closed until its policies arrive | ADR 0108's reasons stand; with a deny-all over the namespace, standard mode leaves a new pod open for seconds at most |

## Consequences

- **Good:** each pod of `rarebit` reaches only what it uses, and only what uses it reaches it; a preview's pod, an add-on's, or a pod started by hand in the namespace reaches nothing there. The network map is one file, and `make deploy` fails when a service's settings and that file disagree. $0.
- **Bad / risks:**
  - **not yet seen in prod:** the next `up` proves it (runbook `eks.md` → Verify): the ALB's health checks and players through the two public subnets, the game reaching Redis and the validator by their Services' addresses, Postgres's backups through Pod Identity's agent. If a path fails, the policy is fixed in git. To open the namespace at once, a policy that allows everything (every pod, `ingress: [{}]`, `egress: [{}]`) goes into the folder, with its line in the table: policies add up, so it opens every path, and removing it closes them again. Reverting this change wouldn't: the platform ApplicationSet keeps what a removed Application deployed (ADR 0058);
  - **a pod run by hand in `rarebit`** (a debug pod, an in-cluster load test like the one in `docs/benchmarks/game-load.md`) reaches nothing: run it through the entry point, or add its path in a pull request;
  - **Postgres may open HTTPS to any public address** (accepted): S3's addresses in the region are AWS's published ranges, many and changing; a pinned list gone stale would stop the backups without a word. Argo CD's pods have the same rule (ADR 0160);
  - **and 443 or 6443 to any private address** (accepted): the API's addresses behind its Service aren't fixed (EKS's interfaces in the private subnets, kind's node), and each plugin applies an ipBlock to pod addresses too, so Postgres may reach any pod in the cluster that listens on those ports (KEDA's metrics server listens on 6443);
  - **who can label a pod `cnpg.io/cluster: rarebit-pg` in `rarebit`** gets Postgres's paths: CloudNativePG's operator, and any project that may write a workload there (the services', KEDA's and logging's, all reviewed in git). The previews' fence refuses that label from anyone but the operator in `pr-*` only (ADR 0086);
  - **one more place to change** when a service gains a caller or a dependency, and `make deploy` names it.
- **Follow-ups:**
  - the rarity job (#450), once it lands, adds its path to Postgres here;
  - the previews' fence's `cnpg.io/` rule extended to `rarebit`, so only the operator may label a workload as Postgres's;
  - Postgres's private-address rule narrowed to the API's own addresses, once prod shows which addresses the VPC CNI sees after the Service's translation;
  - `netpol.jq` matching ipBlocks against pod addresses too, so the refused checks see a wide ipBlock (today the rule table catches it);
  - the sync account's NetworkPolicy rights through a Role in `rarebit` instead of its ClusterRole (ADR 0156 grants each project's kinds cluster-wide; the AppProject's destinations are the limit today).

## How we'll know it was right

- On kind: `make kind-smoke` passes with the policies on, and a pod started in `rarebit` without a path times out on Redis, the validator and Postgres (runbook `network-policies.md`).
- At the next `up`: every Application Synced and Healthy, the ALB's targets healthy, the bots' game through the ALB `ok`, today's base backup completed, and the same off-path pod refused.
