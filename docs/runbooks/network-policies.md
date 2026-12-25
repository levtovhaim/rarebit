# Runbook: a connection in the app namespace is refused

- **Alert(s):** none of its own. A path the policies refuse shows up as the alert of the service that lost it: [`GameNotReady`](game.md#gamenotready) (Redis or the validator), [`ValidatorNotReady`](validator.md#validatornotready) (Postgres), [`ValidatorMigrateFailed`](validator.md#validatormigratefailed), [`IngestDown`](ingest.md#ingestdown) (Redis or Postgres), the canary's, or a scrape target down in Prometheus.
- **Service:** the platform: the NetworkPolicies of namespace `rarebit`, in [`deploy/platform/network-policies`](../../deploy/platform/network-policies) (ADR 0174), and in prod also [`network-policies-aws`](../../deploy/platform/network-policies-aws) (ADR 0188), enforced by k3s's own controller on the server (`platform/server/k3s-config.yaml` leaves it on), by kindnet on kind, and by the VPC CNI's agent in prod (ADR 0108)
- **Severity:** as the service's alert
- **Last fired on purpose:** 2026-12-23 on the server, from the pods that run there (Verify, below): every path outside the list that was tried from the web and game pods was refused. The kind proof refuses an off-path pod; the first prod `up` with the policies is their live proof there (`eks.md` → Verify).

## What it means

Every pod in `rarebit` is denied all traffic, both ways, except DNS, Prometheus's scrape, and the paths listed in [`network-policies.yaml`](../../deploy/platform/network-policies/network-policies.yaml). Each path is allowed at both ends: an egress policy on the caller and an ingress policy on the callee. What the caller sees depends on who enforces them:
- **on the server,** k3s's controller rejects the connection: `connection refused` or `ECONNREFUSED`, at once, the same as from a service with no ready pod. Check the callee's pods first;
- **on kind and in prod,** it's dropped, so it times out: `i/o timeout`, `ETIMEDOUT`, `TimeoutError` or `context deadline exceeded`, never `connection refused`.

The paths today: the entry point (Traefik on kind and the server, the ALB from prod's two public subnets) to the game and the web UI on 8080; Traefik to the validator on 8080, for the two paths its Ingress names (ADRs 0192, 0195); the canary to the game; the game to Redis (6379) and the validator (8080); ingest to Redis (6379) and Postgres (5432); the validator and its migrate Job to Postgres (5432); CloudNativePG's operator to Postgres (8000); Postgres to the Kubernetes API, its backup storage and, in prod, EKS Pod Identity's agent; Prometheus to 8080 and 9113 on every service.

## Impact on players

Depends on the path: the entry point lost means nobody can load the page or play; Redis or the validator lost, every game stops; Postgres lost, answers can't be checked; ingest's path lost, answers wait in Redis's stream (about 100,000 entries) until it's back. A path that was never allowed (a new service, a new caller) breaks only what's new.

## Diagnose (first 5 minutes)

1. A timeout, or on the server a refused connection, to a name in the namespace right after a change to `deploy/apps`, `deploy/envs` or `deploy/platform/network-policies`: compare the call with the table in `deploy/test/render.sh` (search for "exactly ADR 0174's"). `make deploy` names the missing path when a `*_URL`, a Postgres Secret, a ServiceMonitor or an Ingress has none.
2. What's there, read-only:

   ```bash
   kubectl -n rarebit get networkpolicies                     # deny-all among them; prod has two more than kind and the server
   kubectl -n rarebit describe networkpolicy <name>
   kubectl -n rarebit get pods --show-labels                  # the policies select by app.kubernetes.io/name and cnpg.io/cluster
   kubectl get policyendpoints -n rarebit                     # prod: one or more per policy, as the VPC CNI's controller made them
   ```

3. Try the path from the caller's own pod (the policies don't apply to `exec` itself, only to the connection it opens):

   ```bash
   kubectl -n rarebit exec deploy/game -- /nodejs/bin/node -e "require('net').connect({host:'redis',port:6379}).on('connect',()=>{console.log('open');process.exit()}).on('error',e=>console.log(e.code));setTimeout(()=>{console.log('timeout');process.exit()},5000)"   # open
   ```

4. In prod, the node agent says what it dropped: `kubectl -n kube-system logs ds/aws-node -c aws-eks-nodeagent | grep -i deny`.

## Fix

- **A path the services really use is missing:** add it in a pull request, at both ends (an egress rule on the caller, an ingress rule on the callee, ports by number), and its line in render.sh's table; `make deploy`, then the kind proof below. Argo CD syncs it (project `rarebit-platform`); nobody applies a policy by hand.
- **A new service:** it gets DNS and the scrape without a change here. Whoever calls it, and whatever it calls, is a path added here in the same pull request (`new-service.md`).
- **A pod started by hand in `rarebit`** (a debug pod, an in-cluster load test) reaches nothing: no path names it. Use `kubectl exec` into the pod that owns the path, `kubectl port-forward`, or the entry point. A load test that has to run in the cluster gets its own path in a pull request.
- **Open the namespace at once** (an outage the policies cause, and no time to find the path): a pull request adding one policy that allows everything (`podSelector: {}`, `ingress: [{}]`, `egress: [{}]`, both types) and its line in the table. Policies add up, so it opens every path; removing it closes them again. Reverting the policies' own change doesn't: the platform ApplicationSet keeps what a removed Application deployed (ADR 0058). Deleting a policy by hand is a `kubectl delete` (rule 2), and Argo CD puts it back.

## Verify

On the server, from the pods that run there, so nothing is made. The web pod may reach nothing but DNS, and the game pod Redis and the validator: a target that's open from one and refused from the other proves the policy, not a dead target.

```bash
kubectl -n rarebit exec deploy/web -- sh -c 'nslookup redis.rarebit.svc.cluster.local >/dev/null && echo dns-ok; for t in redis:6379 validator:8080 game:8080 rarebit-pg-rw:5432 1.1.1.1:443; do nc -z -w 3 ${t%:*} ${t#*:} && echo $t open || echo $t refused; done'
# dns-ok, then each one "refused"
```

Then step 3 of Diagnose from the game's pod: `redis` 6379 and `validator` 8080 open, `rarebit-pg-rw` 5432 and `web` 8080 `ECONNREFUSED`. Seen on 2026-12-23, with thirteen policies in the namespace.

On kind (`make kind-up`, runbook `kind.md`):

```bash
make kind-smoke                                               # bots play a full game through Traefik: the entry point, Redis, the validator, Postgres
kubectl -n rarebit get networkpolicies                        # thirteen
```

Then a pod no path names: its DNS works, and every connection in the namespace times out. It runs Redis's image (Kyverno admits only images by digest from our registries in `rarebit`, ADR 0162; that one has BusyBox's `nc`), as the namespace's restricted Pod Security asks:

```bash
img="$(yq '.image.registry + "/" + .image.repository + ":" + .image.tag' deploy/apps/redis/values.yaml)"
kubectl -n rarebit run np-probe --rm -i --restart=Never --image="$img" --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":999,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"np-probe","image":"'"$img"'","command":["sh","-c","nslookup redis >/dev/null && echo dns-ok; for t in redis:6379 validator:8080 game:8080 web:8080 rarebit-pg-rw:5432; do nc -w 3 ${t%:*} ${t#*:} </dev/null && echo $t open || echo $t refused; done"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"readOnlyRootFilesystem":true}}]}}'
# dns-ok, then each one "refused"
```

`kubectl run` in `rarebit` is a write in the namespace: on kind it's yours, in prod it's rule 2 (a human runs it).

In prod, at the next `up`: `eks.md` → Verify → NetworkPolicies.

## Roll back or escalate

The policies are git: a pull request changes them, Argo CD applies them. To open everything at once, see Fix. If enforcement itself misbehaves in prod (the node agent's logs show drops no policy explains), ADR 0108's switch turns it off for the whole cluster: `enableNetworkPolicy = "false"` in `infra/modules/eks`, then an apply of `prod/eks` (rule 2).

## Prevention

`make deploy` tries every path the services' settings imply, and refuses every other pair (`deploy/test/render.sh`, `deploy/test/netpol.jq`); kube-linter's `non-isolated-pod` fails a workload no policy selects.
