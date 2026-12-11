# 0153. The cluster pulls Docker Official Images from their mirror on ECR Public, not Docker Hub, and Redis loads no bundled modules

- **Status:** accepted; supersedes ADRs 0045, 0054 and 0086 in part (Docker Hub as an allowed registry: the chart's rule for upstream images, and the official Redis in Kyverno's image rule and the previews' fence)
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **Redis came from Docker Hub, pulled without an account,** for two pods: the game's Redis (`deploy/apps/redis`) and Argo CD's cache (`deploy/argocd/values.yaml`), both the same image by digest.
- **Docker Hub limits anonymous pulls by address:** 100 every 6 hours per IPv4 address. Every node in prod reaches the internet through the one NAT instance (ADR 0046), so the whole cluster shares one address and one allowance with Grafana's images, which come from Docker Hub too. Running out means `ImagePullBackOff` at the worst time: a `plat env up`, a replaced node, a rollout. Without Redis the game is down (`GameNotReady`).
- **ECR Public mirrors the Docker Official Images** under `public.ecr.aws/docker/library/<name>`. For the Redis we run it serves the same index as Docker Hub: `8.10.3-alpine` is `sha256:7958cfbb…911935c3` in both, the digest we already pin. Its own limits on anonymous pulls are per Region, 1 pull a second and 500 GB of data a month (the ECR Public quotas page), far above what a cluster this size pulls.
- **The image's entrypoint loads every module it bundles** (RedisBloom, RediSearch, RedisTimeSeries, RedisJSON): it adds `--loadmodule` for each `.so` in `/usr/local/lib/redis/modules`, and none when that folder is empty. The game uses only core commands and Lua scripts, and nothing else connects to its Redis; Argo CD uses its cache as a key-value store. The modules add commands that nothing calls, their threads and memory (1.40 MB used at idle with them, 0.78 MB without, on the pinned image), and code that runs in Redis's process.

## Decision

- **Both Redis pods pull `public.ecr.aws/docker/library/redis`** at the same tag and digest as before. Nothing else changes: the bytes that run are the same.
- **Docker Hub stops being an allowed registry** in the shared chart (`values.schema.json` and the render guard in `_helpers.tpl`), in Kyverno's `restrict-image-registries` and in the previews' fence. The one upstream image the chart accepts is `public.ecr.aws`'s `docker/library/redis`.
- **Both Redis pods mount an empty, read-only folder over `/usr/local/lib/redis/modules`,** so the entrypoint finds no module to load. `vectorset`, which Redis 8 builds in, stays: it isn't a file in that folder.
- **`make deploy` checks both** for the game's Redis and Argo CD's: the image comes from ECR Public, and the modules folder is an empty, read-only volume. The render test refuses a Redis from Docker Hub.

## Alternatives considered

| Option | Why not |
|---|---|
| An ECR pull-through cache rule for Docker Hub | It needs a Docker Hub account and its token in Secrets Manager, the rule and a repository template in Terraform, and the node role's right to create repositories and import images: an apply and a secret, for an image AWS already mirrors |
| Copy the digest into our own ECR from CI | New repositories in `_global/ecr` (an apply) and a copy job to keep up, for the same bytes ECR Public serves |
| Log the nodes in to Docker Hub | A Docker Hub credential on every node, and the authenticated limit still applies per account |
| Keep Docker Hub and accept the limit | A teardown and an up a day stay well under 100 pulls, but a burst of node replacements, or another image on the same address, can use it up, and the game's path would depend on it |
| Turn the modules off in a config file | The image has no config file; we start `redis-server` with arguments, and the entrypoint adds `--loadmodule` for each file whatever the arguments say. An empty folder is the entrypoint's own "no modules" case |

## Consequences

- **Good:** the game's path pulls nothing from Docker Hub; the pinned digest is unchanged, so the switch changes no running bytes; Redis runs only the code the game needs.
- **Bad / risks:** ECR Public becomes a dependency the cluster pulls from at start. If it fails, the same digest is still on Docker Hub: reverting the pull request that made this change brings Docker Hub back (runbook `ecr.md` → Redis's image). A new Redis version needs its digest checked on ECR Public, where `docker/library` carries the same official images as Docker Hub.
- **Not covered:** Grafana's images (`grafana/grafana`, `grafana/loki`, `grafana/alloy`) aren't on ECR Public and stay on Docker Hub until a decision in #72 (a pull-through rule with a Docker Hub token, or copies in our ECR). The local stack and CI's browser tests (`compose/`) pull their images from Docker Hub as before.
