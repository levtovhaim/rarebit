# 0187. An always-on environment on one rented server: k3s, reached over SSH only, with Traefik as the way in

- **Status:** accepted; adds an environment to ADR 0051's layout, gives ADR 0166's Traefik a second home, and answers ADR 0147 for a page without stickiness
- **Date:** 2026-12-23
- **Deciders:** platform owner

## Context

- **Prod on EKS is brought up for a work session and taken down after it** (ADRs 0049, 0075): about $0.37 an hour, so nobody can play in between. The game should be on its domain all the time, for a fixed few euros a month, and with nothing in AWS.
- **The machine is one virtual server at OVH:** 4 vCPU, 7.6 GiB of memory, a 72 GB disk, Ubuntu 24.04, one public IPv4 address on its own interface, an SSH login, and `ufw` on. There's no cloud API behind it: no load balancer, no managed certificate, no identity for a pod, and no second machine.
- **Everything above the cluster exists already:** Argo CD deploys an environment from a folder in `deploy/envs/` onto any cluster that says which one it is (ADR 0051). kind proves that without a cloud, with Traefik in the ALB's place.
- **What the ALB does in prod is written as annotations on each Ingress** (ADR 0125): HTTPS with the domain's certificate, TLS 1.2 and up, HTTP that redirects, HSTS, a sticky cookie for the page. Traefik reads none of them.
- **The game counts players by address** (ADR 0130) and believes one proxy, the one in front of it (`TRUSTED_PROXY_HOPS=1`). A proxy that hides the sender would make every player one.
- **Kubernetes opens ports past a host's firewall.** `ufw` filters what arrives for the host; a NodePort, a `hostPort` or a load balancer's port is rewritten before that point and forwarded to a pod.

## Decision

**A new environment, `ovh`, on a one-node k3s cluster that `platform/server.sh` sets up from a person's machine.** Argo CD deploys the rest from git, as everywhere.

- **k3s v1.37.3+k3s1, one node, its own datastore (SQLite).** Kubernetes 1.37 is prod's minor and kind's; `make deploy` fails when they differ.
  - Before an upgrade, the old binary and the database are copied aside with k3s stopped: a k3s database only moves forward.
  - `platform/server/node.sh` downloads the binary and the archive of k3s's own images from the release, and checks each against a sha256 in the repo. No install script is piped into a shell, and no system image comes from Docker Hub.
  - Off: the bundled Traefik (ours is in git), the service load balancer and the Helm controller. On: encryption of Secrets in the datastore.
  - 1.3 GiB of memory is kept from the pods for k3s and Ubuntu, and the kubelet evicts pods at 200 MiB free, before the kernel picks a victim. **No swap:** it would hide a shortage as slowness in a game with a timer, and every workload has a memory limit already.
- **Nothing but SSH, HTTP and HTTPS answers from the internet, by three layers:**
  1. **the fence**, an nftables table (`platform/server/edge.nft`) that sees each new connection before any address is rewritten, and drops all but TCP 22, 80 and 443 to the server's own addresses. It loads before the network is up, and k3s loads it again at each start: if it doesn't load, k3s doesn't start, and tries again every 5 seconds;
  2. **k3s asks for nothing else:** no service load balancer, and NodePorts only from 80 to 443. `make deploy` fails when anything but Traefik asks for a port of the node;
  3. **`ufw`** stays on, with k3s's documented rules for the pods and the Services.

  `server.sh install` ends by trying the closed ports from outside.
- **The Kubernetes API is reached through SSH.** The script opens a tunnel and uses its own kubeconfig file (mode 600, outside the repo). It refuses one that names another context or another server, or that holds anything but certificates and a key: the file comes from the server, and a kubeconfig can also name a command to run. A person compares the server's own SSH key once, before the first login.
- **Inside the cluster the API server has a private address**, 10.44.0.1 on the loopback interface. By default pods reach it at the node's address, which is public here, and the NetworkPolicies of Argo CD and Postgres allow it at private addresses only (ADRs 0160, 0174). The policies stay as they are.
- **Traefik is the way in, on NodePorts 80 and 443** (`deploy/platform/traefik/values-ovh.yaml`):
  - `externalTrafficPolicy: Local`, so the sender's address arrives unchanged, and no trusted forwarded headers, so a player can't write their own;
  - Let's Encrypt's certificate for `tiktakot.app` and no other name, by the TLS-ALPN challenge on 443, kept on a volume that Argo CD never deletes. It waits 15 seconds before it lets Let's Encrypt look, since its pod gets no connection before it's ready. `up` first asks the domain's own name servers (`platform/dns_now.py`), as Let's Encrypt will: a public resolver may repeat what the previous name servers said for two days after a move;
  - an update starts the new pod before it stops the old one, so an image that can't be pulled leaves the old one serving. One node lets two pods share the volume;
  - TLS 1.2 and up, HTTP that only redirects, and HSTS for one day, as the ALB sends it, set once on the entry points and not on each Ingress.
- **The chart's Ingress carries the ALB's annotations for class `alb` only.** Traefik's Ingresses, kind's included, have none. Traefik tries the longest path first, so `/socket.io` needs no order.
- **No sticky cookie.** It kept a page and its files on one version during a rollout. The page now reloads itself when it meets two (ADR 0147), as kind has always run, and without the cookie the site sets none.
- **An add-on may have values for one environment:** `envValues: ovh` in `deploy/envs/ovh/platform/<addon>.yaml` adds `deploy/platform/<addon>/values-ovh.yaml` after the shared file. An add-on file without the key renders as before. A file nobody names, or a name without its file, fails `make deploy`.

## Alternatives considered

| Option | Why not |
|---|---|
| `ufw` alone | It never sees a port Kubernetes opens. Docker hosts are known for this, and k3s does the same |
| k3s's service load balancer | A privileged pod per Service that opens host ports for any Service of type LoadBalancer, which is what the fence is there to stop |
| `hostPort` on Traefik's pod | Keeps the sender's address too, but breaks the restricted Pod Security Standard its namespace enforces |
| `hostNetwork` for Traefik | `ufw` would see its ports, but the pod facing the internet would sit in the host's network, next to the kubelet and the API server |
| Allow the server's own address in the NetworkPolicies | A public address in a public repo, and a rule to change with every new server |
| cert-manager | Another operator with its webhook and CRDs, for one certificate that Traefik can get itself |
| kubeadm, or EKS's cheapest shape | kubeadm: more parts to run and upgrade by hand on one node. EKS: the control plane alone costs several times the server |
| Docker Compose on the server | No Argo CD, no policies, no shared chart: a second way to deploy everything |

## Consequences

- **Good:**
  - the game can be up all the time, at a fixed price;
  - the environment is a folder in git; an empty server becomes this one with three commands;
  - the same charts, policies and checks as prod and kind.
- **Bad / risks:**
  - **one machine:** a reboot, a k3s upgrade gone wrong or a dead disk is an outage. A second replica protects against a bad pod, not against the node;
  - **the server is ours to patch:** Ubuntu's security updates are automatic, a kernel's needs a reboot (the runbook), and k3s is upgraded by hand;
  - an update of Traefik ends the connections of the pod it replaces, and the players' browsers reconnect; for that minute two pods could both write the certificate's file, and at worst one renewal is asked for twice;
  - at a reboot the pods get a SIGTERM and 90 seconds from systemd, but no drain of their own: the kubelet's graceful shutdown would leave each of them Failed, and the way back would depend on every controller making a new one;
  - Let's Encrypt has limits (5 failures an hour, 5 certificates a week for one name), and Traefik doesn't soon ask again after a refusal, so `up` checks the domain's records before Traefik starts;
  - someone with the SSH key and `sudo` has the whole cluster;
  - **Traefik can read every Secret in `rarebit`** (ADR 0166 accepted that for kind; here Traefik faces the internet). Code running in its pod would get Redis's password, the backup storage's key and the database owner's login. So the backup key must not be able to destroy backups: ADR 0188 sets that. Routes in a file, with no access to the Kubernetes API, would close it, at the price of a second way to write a route;
  - the Secrets' encryption key is on the same disk as the database: it protects a copied file, not a copied disk;
  - IPv4 only: the domain must have no AAAA record.
- **Follow-ups:** the rest of the services, their data and its backups, the metrics and the alerts on this environment are the next change (ADR 0188). Until it's in, the services that need them show as failing there.

## How we'll know it was right

- `make deploy` renders the environment like the others, and checks each part of the way in above.
- `platform/test-server.sh` tries each of the script's guards both ways.
- On the server: `server.sh install` reports the closed ports, `up` ends with the page over HTTPS and a trusted certificate, and `status` shows the certificate's last day move by itself every two months.
- In play: `game_address_limited_total` stays at 0 while many people play. If it rises for all at once, the players' addresses are lost on the way.
