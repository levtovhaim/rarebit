# 0053. Metrics come from kube-prometheus-stack, slimmed down to Prometheus, Grafana and kube-state-metrics

- **Status:** accepted
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **Every service already serves Prometheus metrics** on `/metrics` (CLAUDE.md rule 7): the game and the validator on their main port, the web UI's nginx on a port of its own (9113).
- **Nothing collects them yet.** A dashboard should show a live game's metrics, and alerts and SLOs need the same data (#85).
- **Argo CD deploys everything from git** (ADR 0051), so whatever collects and shows metrics comes from git too.
- **kind runs on a laptop** (ADR 0052):
  - memory is the limit;
  - kind's control plane doesn't expose its own components' metrics;
  - its nodes are containers.

## Decision

**kube-prometheus-stack (chart 93.7.0) on kind, as an add-on** (`deploy/envs/kind/platform/kube-prometheus-stack.yaml`, values in `deploy/platform/kube-prometheus-stack/values.yaml`):

- **On:**
  - Prometheus, through the Prometheus Operator, keeping 24 h of data in its pod's `emptyDir`;
  - kube-state-metrics, for the state of Kubernetes objects (replicas ready, restarts), with every default collector except Secrets;
  - Grafana:
    - its admin password a Secret the bootstrap makes, never in git;
    - its RBAC limited to its own namespace;
    - no update check, no usage reporting.
- **Off on kind:**
  - Alertmanager, until alerts come (#85);
  - the node exporter;
  - the control plane's and CoreDNS's scrapers: CoreDNS's would need a Service in `kube-system`, which no add-on may use;
  - the operator's admission webhook, along with the hook Jobs that make its certificates;
  - the default rule that fires without an Alertmanager.
- **A ServiceMonitor can't make Prometheus read its own files** (`arbitraryFSAccessThroughSMs.deny`), such as its token, and send them to a target.
- **The CRDs stay on.** The render test refuses `crds.enabled: false`: Argo CD would prune them, and every ServiceMonitor, rule and the Prometheus itself with them.
- **Every image by digest,** and the render test renders the chart to prove it.

How each service gets scraped and how dashboards live in git is ADR 0055.

## Alternatives considered

| Option | Why not |
|---|---|
| Prometheus and Grafana as separate charts | kube-prometheus-stack wires the operator, kube-state-metrics, Grafana's data source and the Kubernetes dashboards together, at versions tested with each other |
| The VictoriaMetrics stack | Lighter on memory, but the operator, the ServiceMonitor kind and the alerting rules most charts ship are Prometheus's |
| A managed service (Amazon Managed Prometheus, Grafana Cloud) | It costs money even while no environment is up, and this project's cost follows its work sessions (`docs/cost.md`) |

## Consequences

- **Good:**
  - the services' metrics, kube-state-metrics and the chart's Kubernetes dashboards, from one add-on;
  - no component in the stack can read Secrets outside its own namespace, except the operator, which manages Prometheus's.
- **Bad / risks:**
  - **Memory:** the monitoring namespace used about 0.8–1 GiB on kind (819 MiB right after the install, 969 MiB two hours later, on 2026-11-29), and Prometheus may grow to its 1.5 GiB limit.
  - **The data is lost with its pod:** the 24 h are kept in the pod's `emptyDir`, not on a volume.
  - **Prod has no metrics until it runs the same add-on (#78),** with an ExternalSecret for Grafana's password.
- **Follow-ups:**
  - alerts and SLOs (#85);
  - metrics in prod (#78).

## How we'll know it was right

- A bots game shows on the dashboards while it runs.
- The monitoring namespace stays under 1.5 GiB through a day of sessions on kind.
