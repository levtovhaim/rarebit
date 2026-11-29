# 0053. Metrics come from kube-prometheus-stack, scraping each service through a ServiceMonitor from the shared chart, with Grafana's dashboards kept in git

- **Status:** accepted
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **Every service already serves Prometheus metrics** on `/metrics` (CLAUDE.md rule 7): the game and the validator on their main port, the web UI's nginx on a port of its own (9113).
- **Nothing collects them yet.** A dashboard should show a live game's metrics, and alerts and SLOs need the same data (#85).
- **Argo CD deploys everything from git** (ADR 0051), so whatever collects and shows metrics should come from git too, dashboards included.
- **kind runs on a laptop** (ADR 0052): memory is the limit, and kind's control plane doesn't expose its own components' metrics.

## Decision

**kube-prometheus-stack (chart 93.7.0) on kind, as an add-on** (`deploy/envs/kind/platform/kube-prometheus-stack.yaml`, values in `deploy/platform/kube-prometheus-stack/values.yaml`):

- **Prometheus, through the Prometheus Operator,** keeping 24 h of data;
- **kube-state-metrics,** for the state of Kubernetes objects (replicas ready, restarts);
- **Grafana,** its admin password a Secret the bootstrap makes, never in git;
- **off on kind:**
  - Alertmanager: alerts come later (#85);
  - the node exporter: kind's nodes are containers;
  - the control plane's scrapers, which kind doesn't expose;
  - the operator's admission webhook, along with the hook Jobs that make its certificates.
- **Every image by digest,** and the render test renders the chart to prove it.

**The shared chart renders a ServiceMonitor when `serviceMonitor.enabled`:**

- Prometheus scrapes `/metrics` on the service's `metrics` port when it has one, or else on its own port, every 30 s.
- It's off by default, and on for the game, the validator and the web UI only in `deploy/envs/kind/`. Its kind comes from the operator's CRDs, which prod doesn't have yet, so a Helm install there would fail on it. The render test checks both sides.
- kubeconform validates it against the CRD's own schema, kept in `deploy/test/schemas/`.

**Prometheus selects every ServiceMonitor, rule and probe in the cluster,** not only those labeled with its own release, because the services' ServiceMonitors come from their own Applications.

**Dashboards are code:**
- each is a ConfigMap labeled `grafana_dashboard: "1"` in `deploy/platform/dashboards/`;
- Grafana's sidecar loads them from the `monitoring` namespace;
- the first one is "Game overview": players, rooms, rounds, answer acknowledgement latency, answers by result, the validator's traffic and latency, disconnects, refused connections, and "did you mean …?" lookups.

## Alternatives considered

| Option | Why not |
|---|---|
| Prometheus and Grafana as separate charts | kube-prometheus-stack wires the operator, kube-state-metrics, Grafana's data source and the Kubernetes dashboards together, at versions tested with each other |
| A scrape config in Prometheus's values that finds pods by label | It works without a CRD, but each service's scraping would live in the monitoring stack instead of next to the service; a ServiceMonitor ships with the service |
| PodMonitors | A Service already exists for every service; a ServiceMonitor uses its named ports |
| Dashboards made in Grafana's UI | They vanish with the cluster, and nobody reviews them |
| A managed service (Amazon Managed Prometheus, Grafana Cloud) | It costs money even when no environment is up, and the plan keeps cost tied to sessions |

## Consequences

- **Good:**
  - a live game shows in Grafana within a minute of starting;
  - every service's metrics follow from one value in the chart;
  - dashboards are reviewed like code.
- **Bad / risks:**
  - **Memory:** the monitoring namespace used about 0.8 GiB on kind (819 MiB measured on 2026-11-29: Prometheus, Grafana, kube-state-metrics and the operator), and Prometheus may grow to its 1.5 GiB limit.
  - **The data is lost with its pod:** the 24 h are kept in the pod's emptyDir, not on a volume.
  - **Prod has no metrics until it runs the same add-on (#78);** the ServiceMonitors stay off there until then.
  - **The CRD schemas in `deploy/test/schemas/` must be taken again** when the chart's version changes (their README).
- **Follow-ups:**
  - alerts and SLOs (#85);
  - metrics in prod (#78).

## How we'll know it was right

- A bots game shows in "Game overview" while it runs.
- A new service gets its metrics scraped by setting `serviceMonitor.enabled`, without touching the monitoring stack.
