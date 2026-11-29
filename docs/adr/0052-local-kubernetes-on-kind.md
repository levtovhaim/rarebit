# 0052. The local Kubernetes environment is a kind cluster with Traefik and a local registry, running images built from the checkout

- **Status:** accepted
- **Date:** 2026-11-29
- **Deciders:** platform owner

## Context

- **Changes to `deploy/` need a Kubernetes cluster before prod.** Prod costs about $0.36 an hour while it's up (`docs/cost.md`), and the plan's drills break things on purpose.
- **Argo CD deploys an environment from git** (ADR 0051). A local one has to work the same way, from the same files.
- **Prod's entry point is the ALB:**
  - the AWS Load Balancer Controller reads two Ingress objects, the game's (`/socket.io`) and the web UI's (`/`);
  - the ALB exists only in AWS.
- **Images:**
  - prod pulls `main-<sha7>` images from ECR, and the registry's host holds the account ID (ADR 0035);
  - a developer wants their own changes, not main's;
  - a laptop shouldn't need an AWS login to run the game.
- **WSL on this machine has 8 CPUs and about 15 GiB of memory** for Docker.

## Decision

**`make kind-up` (`deploy/kind/kind.sh`) builds the local environment, and `make kind-down` deletes it:**

- **The cluster:**
  - kind 0.33.0's node image for Kubernetes 1.37, by digest, the same minor version as EKS (ADR 0047);
  - one control plane and two workers, so spreading and draining pods across nodes behaves as it does in prod.
- **The entry point:**
  - Traefik, chart 42.4.1, serves the same two Ingress objects with ingress class `traefik`;
  - it listens on NodePort 30080, which kind publishes on 127.0.0.1:8090;
  - each Ingress reports 127.0.0.1 as its address, so Argo CD sees it Healthy.
- **The images:**
  - a registry container, `registry` 3.1.2 by digest, on 127.0.0.1:5001, the same name inside the nodes (kind's documented setup);
  - the validator, game and web images, built from the checkout and pushed there;
  - tagged `local-<sha7>`, or `local-<sha7>-dirty` from a working tree with changes;
  - pinned by digest on the cluster Secret (ADR 0051), never in git.
- **The shared chart** accepts the class `traefik` and the registry `localhost:5001`, and the render test refuses that registry outside `deploy/envs/kind/`.
- **The game's per-address cap on kind is 1000** (`deploy/envs/kind/game/values.yaml`): every connection reaches the pods from the node's address.
- **Argo CD deploys the branch as pushed to GitHub.** `kind.sh` checks that the branch exists there, and says so when the checkout is ahead of it.
- **`make kind-smoke`:** the bots image plays a full game through Traefik.

## Alternatives considered

| Option | Why not |
|---|---|
| ingress-nginx | Retired, its repository archived in March 2026 |
| The Gateway API | Prod's controller reads Ingress objects; a second kind of route object would be a second set of files to keep alike |
| `kind load docker-image` instead of a registry | Pods couldn't pull by digest: a loaded image has no registry digest to pin |
| Pulling prod's images from ECR | An AWS login and the account ID on every laptop, and main's images instead of the checkout's |
| k3d or minikube | kind is what the plan's tooling pins (`.mise.toml`), and its multi-node clusters are plain containers |
| One node | Spreading, draining and node loss couldn't be tried |

## Consequences

- **Good:**
  - **$0:** no AWS at all, and the same Argo CD files as any other environment.
  - **What runs is the checkout's code with the branch's configuration,** in about 7 minutes from nothing (6 min 34 s on 2026-11-29, with the node image pulled the first time).
  - **The drills can break the cluster freely:** `make kind-down && make kind-up` restores it.
- **Bad / risks:**
  - **Configuration comes from GitHub and images from the checkout;** the two differ until a push.
  - **The branch is deleted on merge,** so a cluster that tracked it stops syncing until `up` runs again on `main`.
  - **Traefik's ClusterRole can read Secrets in every namespace.** It's kind only, and limiting it is part of #79.
  - **An existing cluster is reused as it is:** a change to `deploy/kind/cluster.yaml` takes `make kind-down` first.
  - **kind's nodes are privileged containers:** a privileged pod would reach Docker's VM. Pod Security `restricted` on the app namespace and on every namespace Argo CD creates keeps ours from being one.
- **Follow-ups:** the rest of the platform on kind (#79).

## How we'll know it was right

- `make kind-up` from nothing stays within 15 minutes, and `make kind-smoke` passes.
- The drills run on kind, not on prod.
