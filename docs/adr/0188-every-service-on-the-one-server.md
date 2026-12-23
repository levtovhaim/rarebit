# 0188. Every service on the one server: sized for one node, and backed up with a key that can't delete

- **Status:** accepted; completes ADR 0187 and supersedes it in part (how much memory is kept from the pods), supersedes ADR 0174 in part (the paths only AWS has are a folder of prod's own) and gives ADR 0073's backups a second storage
- **Date:** 2026-12-23
- **Deciders:** platform owner

## Context

- **ADR 0187 set up the server and the web UI.** The game needs Redis, the validator and Postgres, and the platform its metrics, logs, alerts and policies.
- **All of it shares one machine:** 7.6 GiB of memory, for the pods, k3s and Ubuntu. Prod has several nodes and adds more by itself.
- **Prod's add-ons assume AWS in five places:** Karpenter's nodes, the load balancer's controller, External Secrets reading SSM, the nightly teardown, and Postgres's backups, which log in to S3 with a pod's AWS role.
- **The database is the one thing git can't bring back,** and the server's disk is the only copy of it. The server is also the most exposed machine there is: whoever breaks into it holds every key on it.

## Decision

**The environment runs what kind runs, but for KEDA, with prod's settings where they aren't about AWS.** Its add-ons are the files in `deploy/envs/ovh/platform`.

- **Left out:** Karpenter, the AWS load balancer controller, External Secrets, the teardown's two add-ons, and KEDA. More game pods on the same machine add no capacity, so the game runs a fixed two: one drains while the other serves.
- **Sizes, in MiB:**

| Component | Pods | Request, each | Limit, each | Note |
|---|---|---|---|---|
| Prometheus | 1 | 512 | 1024 | 7 days or 4 GB on a volume, whichever ends first; prod keeps 1 day, loses it with the pod, and may use 1536 |
| Argo CD | 6 | 32 to 256 | 128 to 1536 | as everywhere: its controller peaks when a new cluster's CRDs arrive (ADR 0183) |
| Kyverno | 4 | 64 to 128 | 256 to 384 | **one admission controller, not three** |
| Postgres | 1 | 256 | 512 | as prod |
| Redis | 1 | 256 | 256 | as prod |
| Game | 2 | 128 | 256 | as prod's minimum |
| Loki, Alloy | 1 + 1 | 192, 112 | 512, 320 | logs kept 24 hours, as prod |
| Grafana | 1 | 384 | 1024 | with its two helpers; its program file alone is 490 MB |
| Validator, ingest, web | 2 each | 64, 32, 16 | 128, 64, 64 | a second pod costs little, and covers a pod that crashes |
| Traefik, CloudNativePG's operator | 1 each | 128 | 256 | |
| Prometheus's operator, kube-state-metrics, Alertmanager, the canary | 1 each | 32 to 64 | 128 to 256 | |
| **All** | **30** | **about 3500** | **about 9800** | of about 5200 for pods |

  - **2.3 GiB is kept from the pods, not ADR 0187's 1.3.** That was a guess from before anything ran. With every service running, k3s with containerd holds 1.9 GiB, on a test server of this size; the pods' programs hold 2.2.
  - The limits add up to more than there is. They're what a component may reach on a bad day, not all on the same one; the kubelet ends the pods furthest over their request first.
  - **Three of Kyverno's admission controllers protect against losing a node.** With one node, all three would go at once. While the one restarts, no pod can be created in the app namespace; running pods aren't touched.
- **Postgres backs up to S3-compatible storage outside the server,** the way prod does (ADR 0073): its changes all the time, a full backup each night, each server to a folder of its own. `server.sh up` writes the settings, as Terraform does for prod.
  - **The key on the server may add and read, not delete.** Bucket versioning keeps what an overwrite would destroy, and the bucket's own lifecycle rule removes what's older than 30 days, so CloudNativePG's retention is off here.
  - **A person says what a new server starts from.** When earlier servers left backups, `up` names the newest finished one and stops, before it installs anything; `--restore` takes that one, another, or none. Starting empty by mistake would look like success. And someone who broke into the old server, or has its key, could have put a newer folder there: a backup is a whole database, with code of its own.
  - `up` stops too when the storage doesn't answer, and it ends only when the changes reach the storage and a backup of this server's own is finished.
  - **Two alerts watch it:** the last finished backup is older than 26 hours, or the changes haven't reached the storage for an hour. kube-state-metrics reads both from CloudNativePG's own objects.
  - `server.sh restore-test` restores the backup it has just taken into a throwaway database, in a namespace with the same network rules, and compares every table's rows.
- **NetworkPolicies: the paths only AWS has move to a folder that only prod runs,** `deploy/platform/network-policies-aws`: the load balancer's subnets, and the agent that hands Postgres its AWS login. Policies add up, so prod allows what it did.
- **The passwords of Redis and Grafana are made by `up`,** once. The alerts' addresses and the backup key are typed by a person (`secrets`). None of them is in git.

## Alternatives considered

| Option | Why not |
|---|---|
| `pg_dump` each night, copied off the server | Loses up to a day, and needs a job, a copy and a restore procedure of its own; CloudNativePG does all three |
| A full-access key, with CloudNativePG's own retention, as in prod | One stolen server would lose the game's data and every backup of it |
| The backups on the server's own disk, or the provider's machine snapshot | The same disk, or a copy of the disk with every Secret on it that only the whole machine can be restored from |
| A new server takes the newest backup by itself, as prod does | Prod's backups are made and read with roles no pod can hand on. Here one key sits on the most exposed machine, and the newest folder may be the attacker's |
| KEDA with a maximum of two | An operator and an API of its own, to keep a number that never changes |
| No Kyverno here | Its two enforced rules are what keeps an image that isn't ours from running in the app namespace |
| Prometheus and Loki as a hosted service | Another account and another key; the volumes are small and nothing depends on them |

## Consequences

- **Good:** the whole game on one fixed-price machine, with the same charts, policies, dashboards and alerts as prod and kind; and a server that can be thrown away, since a new one starts from the last backup.
- **Bad / risks:**
  - the lifecycle rule goes by age alone: 30 days without a new backup, and the last one goes too;
  - CloudNativePG gives up on a backup when the storage doesn't answer for 10 minutes, and makes no other while that one is there (ADR 0073). A person clears it with `backup`; the alert below tells them;
  - a database that wrote for less than 5 minutes since its last upload loses that;
  - metrics, logs and Alertmanager's silences live on the server's disk or in memory, and go with it. The heartbeat's service outside is what notices a dead server;
  - storage that refuses the backups fills the disk: Postgres keeps what it couldn't archive, up to 4.5 GB a day, so about ten days until the kubelet acts;
  - Kyverno down means no new pods in the app namespace until it's back.
- **Follow-ups:** a restore to an earlier point in time as a command (CloudNativePG can, `server.sh` can't yet).

## How we'll know it was right

- `make deploy` renders this environment like the others: its add-ons, its network paths tried one by one, and its images against the policies.
- `server.sh restore-test` ends with the same rows.
- `server.sh status`: every application Synced and Healthy, and at least 1 GB of memory available in the evening. Not Kubernetes' own percentage: it counts the file cache as used, so it can say more than 100% on a machine that's fine.
