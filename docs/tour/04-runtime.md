# Runtime: one server

Where the game runs: <https://tiktakot.app>, on one rented server, all the time.

![Runtime: one server with k3s, Traefik, the game's services, Postgres, Redis and the add-ons](../diagrams/runtime.svg)

## What it is

The game runs on one virtual server at OVHcloud in Germany: 4 vCPU, 7.6 GiB of memory, a 75 GB disk (72 GB as Ubuntu counts it), Ubuntu 24.04. On it runs k3s, a Kubernetes with one node. Until 2026-12-23 the game ran on EKS, a session at a time: [how that worked, and how to start it again](../legacy/aws-eks.md).

- **Setup:** one script, [`platform/server.sh`](../../platform/server.sh), over SSH. `install` puts the firewall and k3s there, `secrets` asks for what git can't hold, and `up` installs Argo CD. Argo CD deploys the rest from [`deploy/envs/ovh`](../../deploy/envs/ovh/), so a merge is a deploy ([page 5](05-gitops-promotion-previews.md)).
- **The way in:** Traefik on ports 80 and 443, with a Let's Encrypt certificate it renews itself. It sends `/` to the web UI, `/socket.io` to the game and two paths, `/answer-counts.json` and `/voted-words.json`, to the validator, and hands on each player's own address.
- **The fence:** an nftables table drops every new connection from the internet but TCP 22, 80 and 443, before Kubernetes sees it. The Kubernetes API is reached through SSH only.
- **Services:** the web UI, the game, the validator and ingest run two pods each. The second covers a pod that crashes or is being replaced, not the machine.
- **State:** rooms are in Redis, so any game pod serves any room. The word lists and the stored answers are in Postgres, run by CloudNativePG, on the server's disk.
- **Secrets:** `up` makes Redis's and Grafana's passwords once. A person types the alerts' addresses. None of them is in git.

## Why

| Choice | Reason | ADR |
|---|---|---|
| One rented server | online all the time for a fixed price; the same charts, policies and checks as everywhere else | [0187](../adr/0187-an-always-on-environment-on-one-rented-server.md) |
| A fence in front of Kubernetes | `ufw` never sees a port that Kubernetes opens | [0187](../adr/0187-an-always-on-environment-on-one-rented-server.md) |
| Traefik gets the certificate itself | one name, one certificate: no second operator for it | [0187](../adr/0187-an-always-on-environment-on-one-rented-server.md) |
| A fixed two game pods, no KEDA | more pods on the same machine add no capacity | [0188](../adr/0188-every-service-on-the-one-server.md) |
| Requests and limits set for one node | about 3.5 GiB requested by 30 pods, and 2.3 GiB kept for k3s and Ubuntu | [0188](../adr/0188-every-service-on-the-one-server.md) |
| No backup outside the server by default | what it holds is the word lists, which are in git too, and answers with no player in them; the storage would be a second bill | [0189](../adr/0189-the-server-runs-without-backup-storage-by-default.md) |
| How often each word was answered is saved in the repository | it's the part of the answers that can't be made again; a scheduled GitHub job reads one public path, so it costs nothing and neither side holds the other's key | [0192](../adr/0192-the-counts-of-the-answers-are-saved-in-the-repository.md) |
| A word accepted by vote in two games is proposed for the lists | the lists grow by what players answer; a vote alone proves little, so a person reads every word and merges | [0195](../adr/0195-words-players-voted-in-are-proposed-for-the-lists.md) |
| Game pods replace their Redis connections themselves; Redis keeps nothing on disk | a connection that hangs costs a pod a few seconds, not a restart | [0163](../adr/0163-the-game-replaces-its-redis-connections-after-a-failover-or-a-hang.md) |
| AWS kept, switched off | it costs $0 while it's off, once a person has emptied the account, and a session on EKS is one runbook away | [0186](../adr/0186-aws-on-demand-at-zero-when-off.md) |

## How it fails

| Failure | What happens | Runbook |
|---|---|---|
| The server is down | so is the game. The heartbeat's service outside emails when the pings stop | [server: impact on players](../runbooks/server.md#impact-on-players) |
| It reboots | everything comes back by itself; games in play end, since Redis keeps nothing on disk | [server: reboot](../runbooks/server.md#reboot) |
| The disk dies | the stored answers are gone, but how often each word was answered is on the branch `answer-counts`, up to the last save; a new server starts empty and the game plays as before | [server: rebuild](../runbooks/server.md#rebuild-from-an-empty-server) |
| The disk fills up | the kubelet removes old images, then stops pods | [server: the disk is full](../runbooks/server.md#the-disk-is-full) |
| The certificate isn't issued | the page doesn't open: `.app` works over HTTPS only | [server: the certificate](../runbooks/server.md#the-certificate-isnt-issued) |
| An application isn't Synced and Healthy | `server.sh status` names it | [server: diagnose](../runbooks/server.md#diagnose-first-5-minutes) |
| A bad k3s upgrade | the old binary and the database were copied aside first | [server: upgrade k3s](../runbooks/server.md#upgrade-k3s) |
| Redis restarts, or a game pod's connection to it hangs | a restart ends the games in play; a connection is replaced within 2–4 s, and the pod is unready meanwhile | [game: fix](../runbooks/game.md#fix) |

Known limits:
- One machine. Nothing takes over when it's gone, and nothing grows with the players.
- The person with the SSH key has the whole cluster.
- Ubuntu's security updates install themselves. A new kernel waits for a person's reboot, and k3s is upgraded by hand.

## Proof

- **Everything runs on it:** on 2026-12-23, all 21 Argo CD applications were Synced and Healthy.
- **It plays 12 games at once with room to spare:** 36 bots played them against the public address on 2026-12-23, from a home connection about 80 ms away. All 12 finished, with no reconnects ([the run](../benchmarks/game-load.md#on-the-server-2026-12-23)).
  - Answers were acknowledged in 74 ms at p50, 85 ms at p95 and 92 ms at p99, network included. Measured on the server they took under 5 ms at p99, and all were within the 250 ms objective.
  - The pods used about 0.3 of the 4 cores. 4.6 GB of memory was in use, and 3.1 GB available.
- **It comes back from a reboot by itself:** on 2026-12-23 the page answered 56 s after the reboot was asked for, and players could join after 66 s. Every pod was ready, and every application Synced and Healthy, after 245 s.
- **Only the three ports answer:** from outside, only TCP 22, 80 and 443 did, before and after that reboot.
- **The script's guards are tested** both ways by `make check` ([`platform/test-server.sh`](../../platform/test-server.sh)), and `make deploy` renders and checks this environment like the others.
