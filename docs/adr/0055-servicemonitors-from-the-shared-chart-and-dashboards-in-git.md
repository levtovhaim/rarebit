# 0055. Each service is scraped through a ServiceMonitor from the shared chart, and Grafana's dashboards are ConfigMaps in git

- **Status:** accepted; the ServiceMonitor's sync wave 1 superseded by ADR 0059 (the ServiceMonitor syncs in its workload's wave)
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **Prometheus runs on kind** (ADR 0053), through the Prometheus Operator, which turns ServiceMonitor objects into scrape jobs.
- **Every service deploys with the shared chart** (ADR 0045), and each has a Service with named ports: `http` for its own, `metrics` where nginx serves metrics apart (the web UI).
- **The ServiceMonitor kind exists only where the operator's CRDs are installed:**
  - on kind, they're installed by an add-on Argo CD syncs alongside the services, so they may not exist yet;
  - prod has none: a Helm install there fails on any object of that kind.
- **A dashboard made by hand in Grafana's UI** vanishes with the cluster, and nobody reviews it.

## Decision

**The shared chart renders a ServiceMonitor when `serviceMonitor.enabled`** (`deploy/charts/service/templates/servicemonitor.yaml`):

- **What Prometheus scrapes:** `/metrics` on the service's `metrics` port when it has one, or else on its own port, every 30 s.
- **Off by default.** On for the game, the validator and the web UI only in `deploy/envs/kind/`. The render test checks both sides.
- **Rendered only when the cluster serves the kind** (`.Capabilities.APIVersions`, which Argo CD fills from the cluster). Until the operator's CRDs exist, the service deploys without its ServiceMonitor, and Argo CD adds it on a later sync.
- **In sync wave 1,** after the workload, and with `SkipDryRunOnMissingResource`: a failure here never holds up the service.
- **kubeconform validates it** against the CRD's own schema, made strict, in `deploy/test/schemas/`.

**Prometheus selects every ServiceMonitor, rule and probe in the cluster,** not only those labeled with its own Helm release, because the services' ServiceMonitors come from their own Applications.

**Dashboards are code:**
- each is a ConfigMap labeled `grafana_dashboard: "1"` in `deploy/platform/dashboards/`;
- Grafana's sidecar loads them from the `monitoring` namespace;
- the first one is "Game overview": players, rooms, rounds, answer acknowledgement latency, answers by result, the validator's traffic and latency, disconnects, refused connections, and "did you mean …?" lookups.

## Alternatives considered

| Option | Why not |
|---|---|
| A scrape config in Prometheus's values that finds pods by label | It works without a CRD, but each service's scraping would live in the monitoring stack instead of next to the service |
| PodMonitors | Every service already has a Service; a ServiceMonitor uses its named ports |
| A ServiceMonitor that always renders when enabled | A service would wait for the monitoring stack on every bring-up from zero, and exhaust its retries if that stack is slow |
| Dashboards made in Grafana's UI, or provisioned from Grafana's API | They vanish with the cluster, or need credentials in CI; a ConfigMap is reviewed like any file |

## Consequences

- **Good:**
  - a new service gets its metrics scraped by setting one value;
  - the monitoring stack never holds up a service's deploy;
  - dashboards are reviewed like code.
- **Bad / risks:**
  - **New scrape jobs arrive late:** the operator writes them, and Prometheus loads them on its config reloader's next round, a few minutes after a sync (runbook).
  - **The stored CRD schema must be taken again** when kube-prometheus-stack's version changes (`deploy/test/schemas/README.md`).
  - **A counter that appears with its first increment** (a labeled series the service creates on first use) shows no rate until it changes again: `rate()` never saw it start from 0. Panels built on such counters stay empty for the first minutes of a game.
- **Follow-ups:** ServiceMonitors in prod with #78.

## How we'll know it was right

- `up{namespace="rarebit"}` shows every service pod at 1 within minutes of a bring-up.
- A bring-up from zero never waits on the monitoring stack.
