# Runbook: the game's server (k3s on one machine)

- **Alert(s):** `PostgresBackupTooOld`, `PostgresNotArchiving`. Each service's alerts link their own runbooks ([alerts](alerts.md)). When the whole server is away, the heartbeat's service is what tells you
- **Service:** the environment `ovh`, on <https://tiktakot.app> (ADR 0187)
- **Severity:** page when the page doesn't open; ticket for the rest
- **Last fired on purpose:** not yet

## What it means

One rented server runs k3s, a one-node Kubernetes. Argo CD on it deploys [`deploy/envs/ovh`](../../deploy/envs/ovh) from `main`, so a merge is a deploy, within about 90 seconds. Three things live only on the server, and git can't bring them back: the database, the Secrets, and the certificate.

`platform/server.sh` does everything that isn't in git, from a person's machine, over SSH:

| Command | What it does |
|---|---|
| `bash platform/server.sh install` | The fence, `ufw`'s rules and k3s; also the k3s upgrade |
| `bash platform/server.sh secrets` | Asks for the alerts' addresses and the backup storage's key. Before or after `up`; each can be skipped |
| `bash platform/server.sh up` | Redis's and Grafana's passwords, made once, Argo CD, the cluster's settings, the root application; then waits for all of it and checks the page. `--only namespace,traefik,web` waits for those three only |
| `bash platform/server.sh backup` | A backup of the database now, besides the one each night |
| `bash platform/server.sh restore-test` | Takes a backup, restores it into a throwaway database, and compares every table's rows |
| `bash platform/server.sh status` | Read-only: the machine, the applications, the pods that aren't ready, memory, the certificate, the last backup |

All but `status` change the server: a person runs them (CLAUDE.md, rule 2). Each can run again, also after it was cut off at any point: a lost connection, Ctrl-C, a power cut.

**What answers from the internet:** TCP 22, 80 and 443. The Kubernetes API doesn't, so `kubectl` goes through SSH. For a look around, on the server itself:

```bash
sudo k3s kubectl get pods -A
```

From your machine, keep a tunnel open in one terminal (the values are in your `.mise.local.toml`):

```bash
ssh -i "$RAREBIT_SERVER_KEY" -N -L 127.0.0.1:16443:127.0.0.1:6443 "$RAREBIT_SERVER_USER@$RAREBIT_SERVER_IP"
```

and in another:

```bash
kubectl --kubeconfig ~/.config/rarebit/server.kubeconfig get pods -A
```

That file is an administrator's key to the cluster. It stays outside the repo.

## Impact on players

One machine: when it's down, so is the game. While only Kubernetes' API is down (a k3s restart or upgrade), the game goes on: the pods keep running.

## Install

Before: an Ubuntu 24.04 server with your SSH key on a user with `sudo`, and `ufw` on with SSH allowed (`sudo ufw allow 22/tcp`, then `sudo ufw enable`). On your machine, in WSL:

1. The key inside WSL, readable by you only. On a Windows drive ssh refuses it:

   ```bash
   install -D -m 600 /mnt/c/Users/<you>/.ssh/<key> ~/.ssh/<key>
   ```

2. In `.mise.local.toml`, which git ignores:

   ```toml
   [env]
   RAREBIT_SERVER_IP = "<its IPv4 address>"
   RAREBIT_SERVER_USER = "<the user>"
   RAREBIT_SERVER_KEY = "/home/<you>/.ssh/<key>"
   ```

3. From the repo root, on an up-to-date `main`:

   ```bash
   bash platform/server.sh install
   ```

   About 5 minutes. The first time, it shows the server's own key and waits: run `sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server's console (the provider's panel), and type `yes` only if the two are the same. It ends with `closed from here, over IPv4: 6443 …`.

4. ```bash
   bash platform/server.sh secrets
   ```

   It asks for the alerts' addresses, and for a backup storage's bucket and key: that one is optional (ADR 0189; **The backup storage**, below), and Enter skips it. Nothing you type shows. You can run it again later for what you skipped.

5. The domain's records, at whoever serves its DNS: one A record with the server's address, no AAAA record, and a CAA record that allows `letsencrypt.org` (or none).

6. ```bash
   bash platform/server.sh up
   ```

   10 to 20 minutes the first time. Without backup storage it says so in one line and goes on: the database is then on this server only, and a dead disk loses every stored answer but their counts per word (ADR 0192). It stops before Argo CD if the domain doesn't point here yet, as the domain's own name servers have it: `python3 platform/dns_now.py tiktakot.app NS A AAAA CAA` shows what they say. Your browser may still remember the old address for a while. It ends with `The game is on https://tiktakot.app` and the certificate's issuer.

## Rebuild from an empty server

For a server that's lost, broken into, or that you no longer trust:

1. Reinstall Ubuntu 24.04 from the provider's panel, or order a new server. Change `RAREBIT_SERVER_IP` if the address changed, and the domain's A record.
2. Forget the old server's key and kubeconfig here:

   ```bash
   rm ~/.config/rarebit/server.known_hosts ~/.config/rarebit/server.kubeconfig
   ```

3. **Install**, above, from step 3. **Run `secrets` before `up`, with the same bucket.** `up` then names the newest backup of the server before and stops: run it again with `--restore <that folder>`. If the old server was broken into, or its storage key leaked, read **Which backup to trust** first. Without the storage the database starts empty, and one that exists is never replaced.

New passwords for Redis and Grafana are fine: nothing outside the cluster knows the old ones. If the old server was broken into, reinstall it (step 1) before you run any of the script's commands against it, compare the new server's key as **Install** says, then make a new Slack webhook and a new backup key, and delete the old ones where they were made. The certificate is issued anew; Let's Encrypt allows that 5 times a week.

## Diagnose (first 5 minutes)

1. ```bash
   bash platform/server.sh status
   ```

2. It can't log in: **Lost access**, below.
3. The page doesn't open, and `status` shows Traefik and web ready: **The certificate isn't issued**, below.
4. An application isn't Synced and Healthy: its events, then its pods. On the server:

   ```bash
   sudo k3s kubectl -n argocd describe application web
   sudo k3s kubectl -n rarebit describe pod -l app.kubernetes.io/name=web
   sudo k3s kubectl -n rarebit logs -l app.kubernetes.io/name=web --tail=50
   ```

5. k3s itself, on the server:

   ```bash
   sudo journalctl -u k3s -n 100 --no-pager
   ```

## Fix

### Reboot

Ubuntu installs its security updates by itself. A new kernel waits for a reboot, and `status` says so. On the server:

```bash
sudo reboot
```

The fence, k3s and every pod come back by themselves. The page is away until Traefik and the web UI are ready again: measured on 2026-12-23, it answered 56 s after the reboot was asked for, players could join after 66 s, and all 21 applications were Synced and Healthy after about 4 minutes (245 s). Then run `status`.

### Upgrade k3s

1. In a pull request, change `k3s_version`, `k3s_sha256` and `images_sha256` in `platform/server/node.sh`. The checksums are in the release's `sha256sum-amd64.txt`. The version is at least 7 days old, and one minor version up at most; kind's and prod's minor move with it, or `make deploy` fails.
2. Read the release's notes and Kubernetes' for that minor.
3. After the merge, from an up-to-date `main`:

   ```bash
   bash platform/server.sh install
   ```

The pods keep running while k3s stops, is copied and starts again; for that minute or two there's no Kubernetes API.

**If the new version doesn't start,** go back to the copy `install` made of the old one: its binary, its database and its keys. What changed in the cluster since then is lost, and Argo CD makes it again from git. On the server:

```bash
sudo cat /var/lib/rancher/k3s/before-upgrade/version
sudo systemctl stop k3s
sudo mv /var/lib/rancher/k3s/server /var/lib/rancher/k3s/server-failed
sudo cp -a /var/lib/rancher/k3s/before-upgrade/server /var/lib/rancher/k3s/server
sudo cp -a /var/lib/rancher/k3s/before-upgrade/k3s /usr/local/bin/k3s
sudo systemctl start k3s
```

Then revert the pull request, so the next `install` doesn't upgrade again, and delete `server-failed` once all is well.

### Lost access

- **`Permission denied`:** the key, the user or its file mode. The script names a key others can read.
- **`REMOTE HOST IDENTIFICATION HAS CHANGED`:** after your own reinstall, delete `~/.config/rarebit/server.known_hosts`. Otherwise stop: something else answers at that address.
- **No answer at all:** the provider's panel. Its console (KVM) works without the network. Log in there and look at `sudo ufw status`, `sudo nft list table inet rarebit_edge` and `systemctl status ssh`. If you locked yourself out with a rule of your own, `sudo ufw allow 22/tcp` there lets you back in.
- **The panel's rescue mode** boots another system with this one's disk attached, to copy files off it.
- **The key itself is lost:** the console, or rescue mode, to add a new one to the user's `~/.ssh/authorized_keys`.

### A key leaked

Someone else may have the SSH key, or `server.kubeconfig`:

1. **The SSH key:** make a new one, add it to the user's `~/.ssh/authorized_keys` on the server, check that it logs in, then delete the old line. Point `RAREBIT_SERVER_KEY` at the new one.
2. **The kubeconfig** is an administrator's certificate, good for about a year, and Kubernetes can't revoke one. It's of use only through SSH, or from a pod. If the SSH key leaked with it, someone could have used both: **Rebuild**.
3. **The backup storage's key** reads every backup, and can't delete one, but it can add one. At the provider, make a new key for that user and delete the old one, then `bash platform/server.sh secrets` with the new one. CloudNativePG reads the Secret again by itself. Then compare the bucket's `ovh/` folder with `status`, which names this server's own folder: delete, as the bucket's owner, any folder no server of ours made.

### The fence

If `install` ends with `open to the internet, and must not be: …`, or `status` says `fence: NOT LOADED`, the table is missing or was changed (`nft flush ruleset` empties it, and so does starting `nftables.service`). `bash platform/server.sh install` loads it again. What's there now, on the server:

```bash
sudo nft list table inet rarebit_edge
systemctl status rarebit-edge
```

The counter on the last line is how many connections it has dropped, over IPv4 and IPv6. `ufw`'s log has `[UFW BLOCK]` lines for forwarded packets too: Kubernetes' own rules let those through after `ufw` logged them.

### The disk is full

The kubelet removes old images at 70 %, and stops pods when less than 10 % is free. What takes the room, on the server:

```bash
df -h /
sudo du -xsh /var/lib/rancher/k3s/agent/containerd /var/lib/rancher/k3s/storage /var/log
sudo k3s kubectl get pvc -A
```

- **Images:** `sudo k3s crictl rmi --prune` deletes those no container uses.
- **Logs:** `sudo journalctl --vacuum-size=200M`.
- **`before-upgrade`**, next to them, is the copy from the last k3s upgrade: `sudo rm -r /var/lib/rancher/k3s/before-upgrade` once the new version has run for a while.
- **`storage`** is the volumes: the database, the metrics, the certificate. Never delete there by hand. If the database is what grows, its backup storage refuses or doesn't answer: Postgres keeps every change until it's archived, up to 4.5 GB a day. `status` says `NOT ARCHIVED` under the last backup, and `sudo k3s kubectl -n rarebit describe clusters.postgresql.cnpg.io rarebit-pg` says why (`ContinuousArchiving`). Fix the storage or its key, and the disk empties by itself. Only a running Postgres can do that: if its pod was evicted already, free some room first (images, logs, `before-upgrade`) until it runs again.

### Argo CD gave up

| You see | Why | Do |
|---|---|---|
| `up` ends with `lost the connection to the server` | The SSH tunnel is gone: this machine slept, or its network did | Run `up` again. Argo CD goes on by itself meanwhile |
| `validator-migrate` Degraded, its Job `Failed` | The Job ran before its database was there, or its 6 tries failed (`sudo k3s kubectl -n rarebit logs job/<name>`). Its name is a hash of its template, so nothing makes a new one | Fix the cause, then delete the Job (this changes the cluster, so a person runs it): `sudo k3s kubectl -n rarebit delete job -l app.kubernetes.io/name=validator-migrate`. Argo CD makes a new one |
| `up` says `still missing after 4 min` and `Argo CD's controller starts again`, or a service has no metrics while its Application is Synced and Healthy | Argo CD missed Prometheus's kinds as they were installed, so it never rendered the services' ServiceMonitors (ADR 0183). It happened on 2026-12-23: `install` restarted k3s while Argo CD deployed a merge, and the API was away for the 7 seconds in which 48 of the events about new kinds were handled | Nothing: `up` restarts the controller once and waits again. Without `up`, Argo CD reads the kinds again within an hour. To avoid it, run `install` when no merge is being deployed. If `up` ends with `still has no metrics`, look for the kind's name (`servicemonitors`) in the two logs: the one from before the restart, which `up` keeps in `~/.config/rarebit/argocd-controller.log`, and today's, on the server: `sudo k3s kubectl -n argocd logs argocd-application-controller-0` |
| An application `OutOfSync`, its last sync `Failed`, and no new attempt | It used up its retries (about 20 minutes), and Argo CD doesn't try the same commit again by itself; `up` again doesn't either | Merge the fix, or start a sync in Argo CD's UI |

### The certificate isn't issued

The page opens with a warning about `TRAEFIK DEFAULT CERT`. On the server:

```bash
sudo k3s kubectl -n traefik logs deploy/traefik --tail=200 | grep -i acme
```

| The log says | Then |
|---|---|
| `NXDOMAIN`, a wrong address, `connection refused` or a timeout | The domain's records: one A record with the server's address, no AAAA record. `up` checks them as it starts |
| `CAA` | The CAA record must allow `letsencrypt.org` |
| `rateLimited` | Wait for the time it names: 5 failures an hour, 5 certificates a week for the same name. Don't restart Traefik meanwhile |

Traefik doesn't soon ask again after a refusal. Once the cause is fixed, run `up` again: after 2 minutes without a certificate it starts Traefik again, once, which makes it ask.

### Restore

**Without backup storage** there's nothing to restore: a new server starts with an empty database, `up` loads the word lists again, and the players' stored answers are gone (ADR 0189). How often each word was answered isn't: it's on the repository's branch `answer-counts`, up to the last save (ADR 0192), and the new database's counts go beside it in files of their own. `status` says `no backup storage is set`. The rest of this section is for a server that has one.

Every change to the database goes to the backup storage within 5 minutes, and a full backup each night at 03:00 UTC. Each server writes to a folder of its own, `ovh/pg-<when its cluster was made>`.

**Prove that it works,** any time, in about 5 minutes. Nothing touches the real database:

```bash
bash platform/server.sh restore-test
```

It ends with `the same: <n> tables, <n> rows`. It takes up to 512 MiB of memory while it runs.

**A lost server:** **Rebuild from an empty server**, above. It loses at most the last 5 minutes.

**Which backup to trust:** a backup is a whole database, with code that runs in the new one. If someone was on the server or had its storage key, the newest folder may be theirs, or hold what they changed.

- **The key leaked, the server is clean:** use the folder that server wrote to (`status` named it; its name is when the cluster was made). With versioning on, the provider's panel shows every file's older versions, should one have been overwritten after the leak.
- **The server was broken into:** its own folder isn't to be trusted from that day on. Restore an earlier server's folder, or start empty with `--restore none` and copy back what you've checked by hand. The players' answers are all there is to lose: the word lists come from git.

**Postgres stays in `Setting up primary` after `up --restore`:** its restore failed. The log of the pod `rarebit-pg-1-full-recovery-…` in `rarebit` says why. The database never held anything, so it can be made again:

- **The storage didn't answer:** when it does, run the same `up --restore` again.
- **That backup can't be restored:** `up --restore` with another folder.

Either way `up` deletes the database that never started and makes the one you asked for, and the migration that gave up waiting for it runs again. It refuses once a database has run.

**The server is fine but the data is wrong** (something deleted what it shouldn't have): a restore replays every change, that one too, so none of the commands here helps. Take a `backup` first, so nothing more is lost. CloudNativePG can stop a restore at a point in time (`bootstrap.recovery.recoveryTarget.targetTime`): in a throwaway cluster like the one `restore-test` makes, from which the lost rows are copied back. That's work by hand, with its documentation open.

**After any restore,** the public counts of the answers ([ADR 0192](../adr/0192-the-counts-of-the-answers-are-saved-in-the-repository.md)) stay as they were saved: a word's new answers show there only once they pass its saved count, since a restored database keeps its name.

**An older backup than the newest:** `up --restore pg-<14 digits>` takes any folder with a finished backup on a new server, and `--restore none` starts empty on purpose.

**A new bucket or a new provider:** `secrets` with the four answers, `up`, which makes the first backup there. The old bucket keeps what it has until its lifecycle rule removes it.

### PostgresBackupTooOld

The last finished backup is more than 26 hours old, and there's one each night. `status` says `TOO OLD`, and `STUCK` when the storage didn't answer for 10 minutes one night: that backup never started, and holds up every later one.

```bash
bash platform/server.sh backup
```

It deletes the stuck one and makes a new one. If it fails too, the storage or its key is the cause: `secrets` tests both, and Enter keeps what's set. There's time, but not for ever: the bucket deletes what is older than 30 days.

### PostgresNotArchiving

For an hour, the database's changes haven't reached the backup storage. A server lost now loses them, and they pile up on its disk, up to 4.5 GB a day, which is about ten days. `status` says `NOT ARCHIVED` and why. Usually it's the storage (the provider's status page), or its key: `secrets` tests both. What piled up is sent by itself afterwards. If the disk is nearly full already: **The disk is full**.

### The backup storage

Optional, and off until `secrets` has its four answers (ADR 0189). It's a paid service: look at the provider's price first. Once, at the provider. The names here are OVHcloud's; any S3-compatible storage has the same parts:

1. A bucket for this only, in another place than the server's, private, with **versioning on**. `secrets` warns when it isn't: the server's key can overwrite a file, and only an older version brings it back.
2. A user of its own for the server, which doesn't own the bucket, with this policy. There's no delete in it on purpose: the key lives on the server, and whoever takes the server must not be able to destroy the backups.

   ```json
   {
     "Statement": [
       {
         "Effect": "Allow",
         "Action": ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:GetBucketLocation", "s3:GetBucketVersioning", "s3:ListMultipartUploadParts", "s3:ListBucketMultipartUploads", "s3:AbortMultipartUpload"],
         "Resource": ["arn:aws:s3:::<bucket>", "arn:aws:s3:::<bucket>/*"]
       }
     ]
   }
   ```

3. A lifecycle rule on the bucket, since the server can't delete: objects expire after 30 days, versions that aren't current after 30 days, and unfinished uploads after 7. **It goes by age alone:** 30 days without a new backup, and the last one goes too. `status` shows the last backup.
4. Its endpoint, `https://s3.<region>.<provider>`, the bucket's name and the user's key are what `secrets` asks for.

**To go back to no backups:** `up` refuses when the storage was set and its Secret is gone, since the backups, and their alerts, would end without a word. If that's what you want, delete the Secret and the setting on the server, then run `up`:

```bash
sudo k3s kubectl -n rarebit delete secret backup-storage
sudo k3s kubectl -n argocd annotate secret in-cluster rarebit/values-postgres-
```

## Verify

```bash
bash platform/server.sh status
curl -sSI https://tiktakot.app/ | grep -iE '^(HTTP|strict-transport)'
curl -sSI http://tiktakot.app/ | grep -iE '^(HTTP|location)'
```

Every application Synced and Healthy, no pod in the list, a certificate from Let's Encrypt; then `200` with `max-age=86400`, and `301` to `https://tiktakot.app/`.

## Roll back or escalate

A bad change to `deploy/`: revert its pull request, and Argo CD puts the old state back. A server that can't be fixed in an hour: **Rebuild**. The provider's own faults: its status page and its support.

## Prevention

`status` once a week: the certificate, the disk, a pending reboot.
