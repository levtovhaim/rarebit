# 0139. The game's and the validator's logs in Loki, sent by Alloy

- **Status:** accepted; supersedes ADR 0134 in part (where reports are read, and how long one lives)
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- **Both services write JSON logs to stdout** (CLAUDE.md rule 7): the game with pino (`apps/game/src/log.ts`), the validator with `slog`. Until now nothing collected them: `kubectl logs` read a pod's lines while the pod lived. A rollout, a scale-down or a lost node took them away.
- **Some lines matter after the pod is gone:** a player report (ADR 0134) is one log line on the pod that took it, and the errors before a crash or a drain explain it.
- **What the logs hold** (checked in the code): the game logs room codes, rounds, error strings and settings, and in a report both players' ids and nicknames and the reported answer; never a client address. The validator logs categories, letters and errors, never the answer. The web server's access log holds every client's address.
- **Prod exists only while a session runs**, and the nightly teardown removes it (ADRs 0075, 0118). Nothing in it lives past a night, so logs need no long-term store. New AWS resources would need Terraform and a human's apply (rule 2).
- **Grafana already runs** with Prometheus (ADR 0053), namespaced, behind a port-forward.
- **The privacy notice** (`apps/web/src/locales/he.ts`, legal) said the logs stay on the server that wrote them. Anything that keeps them longer has to change it in the same pull request.

## Decision

**Loki in the cluster keeps the game's and the validator's logs for 24 hours. Alloy sends them, and Grafana queries them.** Two Argo CD add-ons on kind and prod, in their own project, `logging`.

- **Loki** (chart `grafana/loki` 7.7.0, Loki 3.6.23 by digest; `deploy/platform/loki`):
  - **One process, one replica** (SingleBinary): a few MB of logs a day need no more.
  - **Chunks and index on a 2 GiB volume** from the cluster's default StorageClass (gp3 in prod), the tsdb v13 schema with a 24-hour index.
  - **Kept 24 hours** (`retention_period`), deleted by the compactor: every line is gone within about a day and a few hours (chunk span, compaction interval, its one-hour delete delay). The notice says "up to two days". With the cluster, sooner: the volume goes when the StatefulSet does (`persistentVolumeClaimRetentionPolicy: Delete`), and `platform/env.sh down` deletes both and waits for the volume before it goes on.
  - **No authentication, one tenant** (`auth_enabled: false`). Instead, **a NetworkPolicy** lets only Alloy, Grafana, Prometheus (its metrics, on the same port) and Loki itself reach the pod. Ingress only, like the cluster's other policies (ADR 0108).
  - **None of the chart's extras:** no gateway, no memcached caches, no canary, no Helm test, no ruler or rules sidecar, no usage report. Its service account gets no token and no rights.
  - **Its rate limit** (1 MB/s, bursts of 4 MB) cuts a log loop at the door, before it fills the volume.
- **Alloy** (chart `grafana/alloy` 1.16.0, Alloy v1.22.0 by digest; `deploy/platform/alloy`):
  - **One Deployment, one pod, reading the logs through the Kubernetes API** (`loki.source.kubernetes`), as `kubectl logs` does. No DaemonSet, no hostPath and no node access, so it meets the namespace's restricted Pod Security Standard.
  - **Which pods:** the app namespace's `game`, `validator` and `validator-migrate`, by their `app.kubernetes.io/name`. Not the web server, whose access log holds addresses; not Redis or Postgres.
  - **Its rights:** one Role in `rarebit` (list and watch pods, read their logs), bound to its service account. Nothing cluster-wide: the chart's default ClusterRole reads Secrets and ConfigMaps in every namespace.
  - **Labels per stream:** namespace, app, pod, container and level, all bounded. Room codes and ids stay inside the JSON line, searchable with `| json`.
  - **Its HTTP port** (metrics and its UI) is reachable from Prometheus only.
- **Grafana** gets Loki as a second data source (`grafana.additionalDataSources` in kube-prometheus-stack's values).
- **`make deploy` checks it** (`deploy/test/render.sh`): no ClusterRole, ClusterRoleBinding or CRD in either chart; in `rarebit` only Alloy's Role and RoleBinding; what the Role allows; which pods and which source Alloy's config names, and that it sends only to Loki; who each NetworkPolicy lets in, and that it selects the right pods; the 24-hour retention; the volume going with the StatefulSet; the project listing every kind. `platform/test-env.sh` checks the teardown step.
- **The privacy notice** now says that the game's and the validator's logs are collected into one store in the system, kept a day and deleted within two at the latest, and deleted entirely when the servers are shut down; that the web server's log isn't collected; and that a report is kept like the other lines.
- **Where reports are read** (superseding ADR 0134 in part): in Grafana, `{app="game"} | json | msg="player reported"`, for up to a day, whatever happened to the pod. `kubectl logs` still works while the pod lives.

## Alternatives considered

- **CloudWatch Logs** (Fluent Bit to a log group): durable, and nothing to run in the cluster, but it needs Terraform, an IAM role for the agent and a human's apply. It also bills per GB ingested and stored, and its retention outlives the cluster, so the notice's "deleted with the cluster" would not hold.
- **Loki with S3 storage:** survives the teardown, which is the opposite of what the notice promises and what's needed. It's also a bucket and a role in Terraform.
- **Alloy as a DaemonSet reading `/var/log/pods`:** cheaper per line at scale and the usual layout. It needs a hostPath and root on every node, so it can't run in a restricted namespace. Two services' logs don't need it.
- **Promtail:** Grafana deprecated it in favour of Alloy.
- **Every pod's logs** (the add-ons' too): more to read when an operator breaks, but it would take the web server's addresses unless filtered, and a ClusterRole. The add-ons' logs are still a `kubectl logs` away.
- **Loki's multi-tenant mode with a gateway and basic auth:** a password to manage and a gateway pod, for a store that three in-cluster clients use. The NetworkPolicy gives the same boundary.

## Consequences

- **Good:**
  - A report and the lines around a crash outlive their pod for a day. Grafana shows logs next to the metrics that point at them.
  - No AWS resource, no Terraform, no apply: it comes and goes with the cluster.
  - The rights are small and checked in every pull request: one Role in `rarebit`, a NetworkPolicy on each pod.
- **Bad / risks:**
  - **Loki is a single pod:** while it restarts, Grafana shows no logs, and Alloy retries each batch it can't send with a backoff, then drops it.
  - **Anything that reaches Loki's port can read every line, or write lines.** The NetworkPolicy is the only guard, and `make deploy` checks its peers and ports. Loki's delete API is off (`deletion_mode: disabled`): only retention deletes. In prod the VPC CNI enforces the policy (ADR 0108), and kind enforces it too.
  - **Prometheus is let in on the same port**, for Loki's metrics. Any ServiceMonitor or PodMonitor in the cluster can point a scrape (a GET) at any of Loki's paths; that takes a pull request under `deploy/`, which code owners review.
  - **Egress is open** for both pods, like the cluster's other policies, which are ingress only (ADR 0108). What keeps the logs in the cluster is Alloy's config, which `make deploy` checks: its components, its one URL.
  - **The project `logging` may write into `rarebit`** (Alloy's Role is there), and Argo CD applies a project's kinds to every destination it allows. `make deploy` checks that Loki and Alloy are the project's only add-ons and that only Alloy's Role and RoleBinding land in `rarebit`; nothing at runtime enforces it.
  - **Nicknames and a reported answer now leave the pod.** They are kept in the cluster for up to two days and read by whoever can open Grafana. The notice says so.
  - **Alloy's positions are on an emptyDir:** after Alloy restarts, it may send a pod's recent lines again. Loki drops a line identical to one it holds (same stream, time and text); not verified live.
  - **Its requests** (75m CPU, 304 Mi in all) should fit the nodes' headroom. If they don't, Karpenter adds a node while prod is up (docs/cost.md).
- **Follow-ups:**
  - An alert when Alloy stops sending or Loki refuses lines (`loki_discarded_samples_total`, Alloy's `loki_write_dropped_entries_total`), and one when the compactor hasn't applied retention for hours (`loki_compactor_apply_retention_last_successful_run_timestamp_seconds`), once a live run shows their normal values.
  - Egress policies for both pods (Alloy: DNS, Loki, the API server; Loki: DNS).
  - A runtime fence on what the project `logging` may write into `rarebit` (sync impersonation, or an admission policy like ADR 0105); the same for `keda`, whose checks are by file name too.
  - A log panel on the game's dashboard.

## How we'll know it was right

On the first kind run and the next prod `up`: in Grafana's Explore, `{app="game"}` and `{app="validator"}` show the pods' lines within a minute, each line once; a report made in a game shows as `msg="player reported"` after its pod is deleted; `{app="web"}` shows nothing; and `env.sh down` passes its new step with no volume left.
