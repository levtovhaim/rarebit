# 0055. KEDA is installed for event-driven scaling, so the game can scale on its players per pod

- **Status:** accepted
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **The game's load is players, not CPU.** A pod holds WebSockets that mostly wait, so CPU says little about how full it is. The game exports `game_players_connected` per pod (`apps/game/README.md`).
- **Kubernetes' Horizontal Pod Autoscaler scales on CPU and memory out of the box.** Scaling on a Prometheus metric needs an adapter that serves it through the external metrics API.
- **Prometheus now runs on kind** (ADR 0053).
- **Scaling the game on players per pod is a change of its own** (#83), with the scaling rule written then.

## Decision

**KEDA (chart 2.21.1) on kind, as an add-on** (`deploy/envs/kind/platform/keda.yaml`, values in `deploy/platform/keda/values.yaml`):

- **Its three images** (the operator, the metrics API server, the admission webhooks) are pinned by digest.
- **Its external metrics API** is registered with an `APIService`, which the `platform` project allows.
- **No ScaledObject yet:** KEDA is installed so that one, a file in git, is all the game's scaling takes later.

## Alternatives considered

| Option | Why not |
|---|---|
| The Prometheus Adapter, with a plain HPA | A rule file mapping PromQL to metric names, one more component to tune; KEDA reads the query straight from the ScaledObject |
| The HPA on CPU | CPU doesn't follow players on a pod that's mostly waiting on sockets |
| Installing KEDA together with the ScaledObject (#83) | Installing it now proves the add-on, its project and its images while kind is being built, so #83 is only the scaling rule |

## Consequences

- **Good:** the game's scaling becomes one reviewed file, a ScaledObject with a PromQL query, when its time comes.
- **Bad / risks:**
  - **KEDA runs without anything to scale** until then: about 70 MiB on kind (73 MiB measured on 2026-11-29).
  - **Its API service is cluster-wide:** if KEDA is down, discovery of the external metrics API fails for every client, which `kubectl` reports as a warning.
- **Follow-ups:** the game's ScaledObject (#83); KEDA in prod (#78).

## How we'll know it was right

- The game's ScaledObject, when it's written, works without changes to KEDA's install.
